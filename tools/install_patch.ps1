param(
    [string]$TargetDir = "",
    [switch]$AutoFind,
    [switch]$Silent,
    [switch]$NoDesktopShortcut,
    [switch]$InstallSakura,
    [switch]$SkipSakuraPrompt
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$tlsProto = [Net.SecurityProtocolType]::Tls12
try { $tlsProto = $tlsProto -bor [Net.SecurityProtocolType]::Tls13 } catch {}
[Net.ServicePointManager]::SecurityProtocol = $tlsProto

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ScriptRoot

$PatchDir = Join-Path $PkgRoot "patch"
if (-not (Test-Path -LiteralPath (Join-Path $PatchDir "UH.lua"))) {
    $PatchDir = Join-Path $PkgRoot "client"
}

$OneKey = Join-Path $ScriptRoot "onekey_install.ps1"
$TempOneKey = $null
if (-not (Test-Path -LiteralPath $OneKey)) {
    $TempOneKey = Join-Path $env:TEMP ("krmp_onekey_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".ps1")
    $downloaded = $false
    foreach ($u in @(
        "https://gitee.com/chiyu-studio/chiyu-kr-coop/raw/main/tools/onekey_install.ps1",
        "https://raw.githubusercontent.com/996asd/chiyu-kr-coop/main/tools/onekey_install.ps1"
    )) {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $TempOneKey -TimeoutSec 20
            if (Test-Path -LiteralPath $TempOneKey) { $downloaded = $true; break }
        } catch {}
    }
    if (-not $downloaded) {
        Write-Host "[错误] 未找到同目录下的 onekey_install.ps1，且无法在线拉取。请重新完整解压补丁包！" -ForegroundColor Red
        exit 1
    }
    $OneKey = $TempOneKey
}

$forwardArgs = @{}
if ($TargetDir) { $forwardArgs["TargetDir"] = $TargetDir }
if ($AutoFind) { $forwardArgs["AutoFind"] = $true }
if ($Silent) { $forwardArgs["Silent"] = $true }
if ($NoDesktopShortcut) { $forwardArgs["NoDesktopShortcut"] = $true }
if ($InstallSakura) { $forwardArgs["InstallSakura"] = $true }
if ($SkipSakuraPrompt) { $forwardArgs["SkipSakuraPrompt"] = $true }
if (Test-Path -LiteralPath (Join-Path $PatchDir "UH.lua")) {
    $forwardArgs["SourceDir"] = $PatchDir
}

try {
    & $OneKey @forwardArgs
    $rc = $LASTEXITCODE
    if ($null -eq $rc) { $rc = 0 }
    exit $rc
} finally {
    if ($TempOneKey -and (Test-Path -LiteralPath $TempOneKey)) {
        Remove-Item -LiteralPath $TempOneKey -Force -ErrorAction SilentlyContinue
    }
}
