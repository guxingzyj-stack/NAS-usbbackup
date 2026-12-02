#Requires -Version 5.1
<#
.SYNOPSIS
    Install / uninstall the "plug USB -> backup to NAS" scheduled task on this PC.
.EXAMPLE
    # install, will prompt for the NAS password once
    powershell -ExecutionPolicy Bypass -File Install-UsbBackupTask.ps1 -Dest "\\192.168.0.31\home\USB-Backup" -User zyj

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Install-UsbBackupTask.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$Dest   = "\\192.168.0.31\home\USB-Backup",
    [string]$User   = "zyj",
    [string]$NasHost = "192.168.0.31",
    [string]$TaskName = "UsbAutoBackupToNAS",
    [switch]$Uninstall,
    [switch]$NoCredential,
    [string]$Password
)

$ErrorActionPreference = 'Stop'
$taskPath = "\"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script = Join-Path $here 'USB-AutoBackup-ToNAS.ps1'

if ($Uninstall) {
    Write-Host "== removing scheduled task =="
    schtasks /Delete /TN "$TaskName" /F 2>$null | Out-Null
    if ($Password) { }
    cmdkey /delete:$NasHost 2>$null | Out-Null
    Write-Host "removed. log kept at $env:ProgramData\UsbAutoBackup\backup.log"
    return
}

if (-not (Test-Path $script)) { throw "missing $script" }

# ---------- 1. NAS credentials ----------
if (-not $NoCredential) {
    if (-not $Password) {
        $sec = Read-Host -AsSecureString "Password for $User@$NasHost"
        $Password = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    Write-Host "== storing credential for $NasHost =="
    cmdkey /add:$NasHost /user:$User /pass:$Password | Out-Null
    Write-Host "  stored (visible in Credential Manager)"
}

# ---------- 2. verify destination ----------
Write-Host "== checking destination $Dest =="
try {
    if (-not (Test-Path -LiteralPath $Dest)) {
        New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    }
    Get-ChildItem -LiteralPath $Dest -ErrorAction Stop | Out-Null
    Write-Host "  OK, destination writable"
} catch {
    Write-Warning "  cannot access $Dest : $($_.Exception.Message)"
    Write-Warning "  make sure the SMB share exists on the NAS and the account has permission"
}

# ---------- 3. scheduled task ----------
Write-Host "== registering scheduled task $TaskName =="
$psExe = (Get-Command powershell.exe).Source
$argLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Once -Dest "{1}"' -f $script, $Dest

$action = New-ScheduledTaskAction -Execute $psExe -Argument $argLine

# trigger A: at logon
$t1 = New-ScheduledTaskTrigger -AtLogOn
# trigger B: every minute, forever (safety net if a drive is already inserted)
$t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes 1) `
        -RepetitionDuration ([TimeSpan]::MaxValue)

$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 12) `
    -Hidden

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) `
    -Settings $settings -Principal $principal -Description "Backup USB drives to NAS when plugged in" `
    -Force | Out-Null

Write-Host "  registered"
Write-Host ""
Write-Host "Done. Plug a USB drive in and watch:"
Write-Host "  Get-Content -Wait '$env:ProgramData\UsbAutoBackup\backup.log'"
Write-Host ""
Write-Host "Run it once right now to test:"
Write-Host "  powershell -NoProfile -File `"$script`" -Once -Dest `"$Dest`""
