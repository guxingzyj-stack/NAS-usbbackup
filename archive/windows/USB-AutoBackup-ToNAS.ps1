#Requires -Version 5.1
<#
.SYNOPSIS
    Plug a USB drive / portable HDD into this PC -> auto backup to the NAS share.
.DESCRIPTION
    Two modes:
      -Once    : scan removable drives now, backup any that are present, exit. (used by scheduler)
      -Watch   : stay resident, react to Win32_VolumeChangeEvent insert events. (used at logon)
.EXAMPLE
    powershell -NoProfile -File USB-AutoBackup-ToNAS.ps1 -Dest "\\192.168.0.31\home\USB-Backup" -Once
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Dest = "\\192.168.0.31\home\USB-Backup",

    [Parameter(Mandatory = $false)]
    [string]$LogFile = "$env:ProgramData\UsbAutoBackup\backup.log",

    [Parameter(Mandatory = $false)]
    [switch]$Once,

    [Parameter(Mandatory = $false)]
    [switch]$Watch,

    [Parameter(Mandatory = $false)]
    [int]$MinFreeMB = 512
)

$ErrorActionPreference = 'Continue'

# ---------- logging ----------
$logDir = Split-Path -Parent $LogFile
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

function Write-Log {
    param([string]$Msg)
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

# ---------- helpers ----------
function Get-RemovableDrives {
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=2" -ErrorAction SilentlyContinue |
        Where-Object { $_.Size -gt 0 }
}

function Test-DestReachable {
    param([string]$Path)
    try {
        $root = ([System.Uri]$Path).Host
        if ($root) {
            if (-not (Test-Connection -ComputerName $root -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
                # fall back to tcp 445
                $c = New-Object System.Net.Sockets.TcpClient
                $ok = $c.ConnectAsync($root, 445).Wait(3000)
                $c.Close()
                if (-not $ok) { return $false }
            }
        }
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -ItemType Directory -Force -Path $Path -ErrorAction Stop | Out-Null
        }
        return $true
    } catch {
        return $false
    }
}

function Backup-Drive {
    param([string]$DriveLetter)

    $srcRoot = "${DriveLetter}:\"
    $vol = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='${DriveLetter}:'" -ErrorAction SilentlyContinue
    if (-not $vol) { return }

    $label = $vol.VolumeName
    if ([string]::IsNullOrWhiteSpace($label)) { $label = "USB_$DriveLetter" }
    $safe = ($label -replace '[^\w\.\-]', '_')
    if ($safe.Length -gt 40) { $safe = $safe.Substring(0, 40) }

    $target = Join-Path $Dest $safe

    if (-not (Test-DestReachable -Path $Dest)) {
        Write-Log "SKIP ${DriveLetter}: NAS destination unreachable -> $Dest"
        return
    }

    # free space guard on destination
    try {
        $dst = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$((Split-Path -Qualifier $Dest))'" -ErrorAction SilentlyContinue
        if ($dst -and $dst.FreeSpace -and ($dst.FreeSpace / 1MB) -lt $MinFreeMB) {
            Write-Log "SKIP ${DriveLetter}: destination free space below ${MinFreeMB}MB"
            return
        }
    } catch { }

    Write-Log "START ${DriveLetter}: [$safe] ($([math]::Round($vol.Size/1GB,1)) GB) -> $target"

    $args = @(
        $srcRoot, $target,
        '/E',                       # all subdirs, including empty
        '/XO',                      # skip older files -> incremental
        '/R:1', '/W:1',             # 1 retry, 1s wait
        '/XJ',                      # skip junctions (avoid symlink loops)
        '/DCOPY:T',                 # keep timestamps
        '/MT:8',                    # 8 threads
        '/NP',                      # no percent noise in log
        '/XD', 'System Volume Information', '$RECYCLE.BIN', '.Trashes', 'lost+found',
        '/XF', 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys',
        "/LOG+:$LogFile"
    )

    $p = Start-Process -FilePath "$env:SystemRoot\System32\robocopy.exe" -ArgumentList $args -Wait -PassThru -WindowStyle Hidden
    $rc = $p.ExitCode

    # robocopy: 0-7 = success, >=8 = real failure
    if ($rc -lt 8) {
        Write-Log "DONE  ${DriveLetter}: OK (rc=$rc)"
        $stamp = @(
            "finished_at=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
            "label=$safe",
            "drive=${DriveLetter}:",
            "robocopy_rc=$rc"
        )
        $stamp | Set-Content -LiteralPath (Join-Path $target '.last-backup') -Encoding UTF8
    } else {
        Write-Log "DONE  ${DriveLetter}: FAILED (rc=$rc) - check log"
    }
}

function Invoke-Scan {
    $drives = Get-RemovableDrives
    if (-not $drives) { Write-Log "scan: no removable drives attached"; return }
    foreach ($d in $drives) {
        $letter = $d.DeviceID.TrimEnd(':')
        Backup-Drive -DriveLetter $letter
    }
}

# ---------- entry ----------
Write-Log "=== session start (Once=$Once Watch=$Watch) dest=$Dest ==="

if ($Once) {
    Invoke-Scan
    Write-Log "=== session end ==="
    exit 0
}

if ($Watch) {
    # initial sweep, then react to insert events
    Invoke-Scan

    $query = "SELECT * FROM Win32_VolumeChangeEvent WHERE EventType = 2 AND DriveType = 2"
    Write-Log "watching for USB insert events..."

    while ($true) {
        try {
            $evt = Register-CimIndicationEvent -Query $query -SourceIdentifier 'UsbInsert' -ErrorAction Stop
            # block until an event, with timeout handled by Wait-Event
            while ($true) {
                $e = Wait-Event -SourceIdentifier 'UsbInsert' -Timeout 60
                if ($e) {
                    Remove-Event -EventIdentifier $e.EventIdentifier
                    $letter = $e.SourceEventArgs.NewEvent.DriveName
                    if ($letter) { $letter = $letter.TrimEnd('\', ':') }
                    Write-Log "insert event: drive $letter"
                    Start-Sleep -Seconds 3   # let the volume mount & settle
                    if ($letter) {
                        Backup-Drive -DriveLetter $letter
                    } else {
                        Invoke-Scan
                    }
                } else {
                    # 60s idle tick: fire a periodic safety scan once every ~10 min
                    if (((Get-Date).Minute % 10) -eq 0) { Invoke-Scan }
                }
            }
        } catch {
            Write-Log "watcher error: $($_.Exception.Message) - restarting in 15s"
            Unregister-Event -SourceIdentifier 'UsbInsert' -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 15
        }
    }
}

# default: single scan
Invoke-Scan
