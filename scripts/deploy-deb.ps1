#Requires -Version 5.1
<#
.SYNOPSIS
    Build .deb package locally and deploy to fnOS NAS over SSH in one command (D + B workflow).
.EXAMPLE
    .\scripts\deploy-deb.ps1
    .\scripts\deploy-deb.ps1 -Dev
    .\scripts\deploy-deb.ps1 -NasHost 192.168.0.31 -User ZYJ -Version 7.2.6
#>
[CmdletBinding()]
param(
    [string]$NasHost = "192.168.0.31",
    [string]$User = "ZYJ",
    [string]$Version = "7.2.6",
    [switch]$Dev,
    [switch]$SkipSyntaxCheck
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location $repoRoot

try {
    # 1. Local bash -n syntax check (when Git Bash is available)
    $gitBash = "C:\Program Files\Git\bin\bash.exe"
    if (-not $SkipSyntaxCheck -and (Test-Path $gitBash)) {
        Write-Host "== 1/4 本地 Bash 语法检查 ==" -ForegroundColor Cyan
        $shFiles = @()
        $shFiles += Get-ChildItem -Path "nas" -Recurse -Filter "*.sh" | ForEach-Object {
            $_.FullName.Substring($repoRoot.Length + 1).Replace('\', '/')
        }
        $shFiles += Get-ChildItem -Path "packaging/deb" -File | ForEach-Object {
            $_.FullName.Substring($repoRoot.Length + 1).Replace('\', '/')
        }
        foreach ($rel in $shFiles) {
            & $gitBash -n $rel
            if ($LASTEXITCODE -ne 0) {
                throw "Bash 语法检查失败: $rel"
            }
            Write-Host "  [OK] $rel"
        }
    } elseif (-not $SkipSyntaxCheck) {
        Write-Warning "未找到 $gitBash，跳过本地 bash -n 检查"
    }

    # 2. Build .deb package with Python
    Write-Host "== 2/4 本地打包 .deb ==" -ForegroundColor Cyan
    $pyExe = "C:\Python314\python.exe"
    if (-not (Test-Path $pyExe)) {
        $pyCmd = Get-Command python -ErrorAction SilentlyContinue
        if (-not $pyCmd) { $pyCmd = Get-Command python3 -ErrorAction SilentlyContinue }
        if (-not $pyCmd) { throw "未找到 Python 解释器" }
        $pyExe = $pyCmd.Source
    }

    $buildArgs = @("scripts/build-deb.py", "--version", $Version)
    if ($Dev) { $buildArgs += "--dev" }

    $buildOut = & $pyExe @buildArgs
    if ($LASTEXITCODE -ne 0) { throw "build-deb.py 执行失败" }
    $buildOut | ForEach-Object { Write-Host "  $_" }

    $debLine = $buildOut | Where-Object { $_ -like "BUILT_DEB=*" } | Select-Object -First 1
    if (-not $debLine) { throw "未能解析构建产物路径" }
    $debPath = $debLine.Substring("BUILT_DEB=".Length).Trim()
    $debName = Split-Path -Leaf $debPath

    # 3. Push .deb via SCP
    Write-Host "== 3/4 推送安装包到 ${User}@${NasHost}:/tmp/$debName ==" -ForegroundColor Cyan
    & scp $debPath "${User}@${NasHost}:/tmp/$debName"
    if ($LASTEXITCODE -ne 0) { throw "SCP 上传失败，请检查 SSH 连通性与公钥配置" }

    # 4. Install on NAS via SSH
    Write-Host "== 4/4 在 NAS 上安装并验证 ==" -ForegroundColor Cyan
    $remoteCmd = @(
        "set -e",
        "sudo dpkg -i --force-confdef --force-confold '/tmp/$debName' || sudo apt-get install -f -y",
        "rm -f '/tmp/$debName'",
        "echo '--- 软件包状态 ---'",
        "dpkg -s fnos-usb-autobackup | grep -E '^(Package|Status|Version|Architecture):'",
        "echo '--- 定时器状态 ---'",
        "systemctl list-timers usb-scan-all.timer --no-pager"
    ) -join "; "

    & ssh "${User}@${NasHost}" $remoteCmd
    if ($LASTEXITCODE -ne 0) { throw "远程安装失败 (exit=$LASTEXITCODE)" }

    Write-Host ""
    Write-Host "部署完成：$debName 已在 $NasHost 安装生效。" -ForegroundColor Green
} finally {
    Pop-Location
}
