param(
    [string]$Version = "",
    [switch]$SkipGenerateManifest
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $Version) {
    $vObj = Get-Content -LiteralPath (Join-Path $Root "version.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $Version = [string]$vObj.version
}
$DistDir = Join-Path $Root "dist"
$StageClient = Join-Path $DistDir "_stage_client"
$StageFull = Join-Path $DistDir "_stage_full"

# 1. Ensure official file checksum manifest (files + assets) is fresh and synchronized
if (-not $SkipGenerateManifest) {
    & powershell -ExecutionPolicy Bypass -File (Join-Path $Root "tools\generate_manifest.ps1") -Root $Root
    if ($LASTEXITCODE -ne 0) { throw "generate_manifest.ps1 执行失败" }
}

$ManifestPath = Join-Path $Root "client\kr_mp\manifest.json"
if (-not (Test-Path -LiteralPath $ManifestPath)) {
    throw "未找到 client\kr_mp\manifest.json，请先运行 tools\generate_manifest.ps1"
}
$ManifestObj = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ([string]$ManifestObj.version -ne $Version) {
    throw "manifest.json 版本 ($($ManifestObj.version)) 与打包版本 ($Version) 不一致！"
}

# Verify every manifest files & assets entry matches disk SHA-256 and no disk file is unregistered
$ExpectedFiles = @{}
$ExpectedAssets = @{}
$ClientDir = Join-Path $Root "client"

if ($ManifestObj.files) {
    foreach ($prop in $ManifestObj.files.PSObject.Properties) {
        $rel = ([string]$prop.Name) -replace "\\", "/"
        $wantHash = ([string]$prop.Value).ToUpperInvariant()
        $full = Join-Path $ClientDir ($rel -replace "/", "\")
        if (-not (Test-Path -LiteralPath $full)) {
            throw "manifest.json 登记的文件缺失: $rel"
        }
        $actualHash = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($actualHash -ne $wantHash) {
            throw "manifest.json 文件哈希不一致: $rel (manifest=$wantHash actual=$actualHash)，请重新运行 tools\generate_manifest.ps1"
        }
        $ExpectedFiles[$rel] = $full
    }
}
if ($ManifestObj.assets) {
    foreach ($prop in $ManifestObj.assets.PSObject.Properties) {
        $rel = ([string]$prop.Name) -replace "\\", "/"
        $wantHash = ([string]$prop.Value).ToUpperInvariant()
        $full = Join-Path $ClientDir ($rel -replace "/", "\")
        if (-not (Test-Path -LiteralPath $full)) {
            throw "manifest.json 登记的资源文件缺失: $rel"
        }
        $actualHash = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($actualHash -ne $wantHash) {
            throw "manifest.json 资源哈希不一致: $rel (manifest=$wantHash actual=$actualHash)，请重新运行 tools\generate_manifest.ps1"
        }
        $ExpectedAssets[$rel] = $full
    }
}

# Ensure no Lua script or asset on disk was missed in manifest.json
if ((Test-Path -LiteralPath (Join-Path $ClientDir "UH.lua")) -and (-not $ExpectedFiles.ContainsKey("UH.lua"))) {
    throw "client\UH.lua 未登记在 manifest.json 中！"
}
foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $ClientDir "kr_mp") -Filter "*.lua" -File)) {
    $rel = "kr_mp/$($f.Name)"
    if (-not $ExpectedFiles.ContainsKey($rel)) {
        throw "磁盘脚本 $rel 未登记在 manifest.json 中，请运行 tools\generate_manifest.ps1"
    }
}
$AssetDiskDir = Join-Path $ClientDir "kr_mp\assets"
if (Test-Path -LiteralPath $AssetDiskDir) {
    foreach ($a in (Get-ChildItem -LiteralPath $AssetDiskDir -File)) {
        $rel = "kr_mp/assets/$($a.Name)"
        if (-not $ExpectedAssets.ContainsKey($rel)) {
            throw "磁盘资源 $rel 未登记在 manifest.json 中，请运行 tools\generate_manifest.ps1"
        }
    }
}
Write-Host "[打包] manifest.json 校验通过 √ ($($ExpectedFiles.Count) 个脚本 + $($ExpectedAssets.Count) 个资源)" -ForegroundColor Green

# 2. Ensure Go binaries exist AND are newer than server/*.go & go.mod
$WinSrvBin = Join-Path $Root "server\kr-mp-server.exe"
$LinuxSrvBin = Join-Path $Root "server\kr-mp-server-linux-amd64"
$NeedBuildServer = (-not (Test-Path -LiteralPath $WinSrvBin)) -or (-not (Test-Path -LiteralPath $LinuxSrvBin))
if (-not $NeedBuildServer) {
    $goSrcs = @(Get-ChildItem -LiteralPath (Join-Path $Root "server") -Filter "*.go" -File | Where-Object { $_.Name -notlike "*_test.go" })
    $goMod = Join-Path $Root "server\go.mod"
    if (Test-Path -LiteralPath $goMod) { $goSrcs += (Get-Item -LiteralPath $goMod) }
    $newestGo = ($goSrcs | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
    if ($newestGo) {
        $winTime = (Get-Item -LiteralPath $WinSrvBin).LastWriteTimeUtc
        $linuxTime = (Get-Item -LiteralPath $LinuxSrvBin).LastWriteTimeUtc
        if ($newestGo.LastWriteTimeUtc -gt $winTime -or $newestGo.LastWriteTimeUtc -gt $linuxTime) {
            Write-Host "[打包] 检测到 server 源码 ($($newestGo.Name)) 新于现有服务端二进制，自动重编 Go 服务端..." -ForegroundColor Yellow
            $NeedBuildServer = $true
        }
    }
}
if ($NeedBuildServer) {
    & powershell -ExecutionPolicy Bypass -File (Join-Path $Root "tools\build_server.ps1") -Linux
    if ($LASTEXITCODE -ne 0) { throw "build_server.ps1 执行失败" }
}

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
foreach ($stDir in @($StageClient, $StageFull)) {
    if (Test-Path -LiteralPath $stDir) { Remove-Item -LiteralPath $stDir -Recurse -Force -ErrorAction SilentlyContinue }
}

function Populate-BasePackage([string]$dest) {
    New-Item -ItemType Directory -Force -Path (Join-Path $dest "patch\kr_mp") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $dest "tools") | Out-Null

    # Copy client files strictly from verified manifest whitelist (excludes .ota_backup / .tmp / stray files)
    foreach ($rel in ($ExpectedFiles.Keys | Sort-Object)) {
        $src = $ExpectedFiles[$rel]
        $dst = Join-Path $dest ("patch\" + ($rel -replace "/", "\"))
        $dstParent = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $dstParent)) {
            New-Item -ItemType Directory -Force -Path $dstParent | Out-Null
        }
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    foreach ($rel in ($ExpectedAssets.Keys | Sort-Object)) {
        $src = $ExpectedAssets[$rel]
        $dst = Join-Path $dest ("patch\" + ($rel -replace "/", "\"))
        $dstParent = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $dstParent)) {
            New-Item -ItemType Directory -Force -Path $dstParent | Out-Null
        }
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    Copy-Item -LiteralPath $ManifestPath -Destination (Join-Path $dest "patch\kr_mp\manifest.json") -Force
    Copy-Item -LiteralPath (Join-Path $Root "tools\install_patch.ps1") -Destination (Join-Path $dest "tools\install_patch.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $Root "tools\onekey_install.ps1") -Destination (Join-Path $dest "tools\onekey_install.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $Root "tools\uninstall_patch.ps1") -Destination (Join-Path $dest "tools\uninstall_patch.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $Root "tools\collect_bug_report.ps1") -Destination (Join-Path $dest "tools\collect_bug_report.ps1") -Force
    Copy-Item -LiteralPath (Join-Path $Root "tools\export_my_fix.ps1") -Destination (Join-Path $dest "tools\export_my_fix.ps1") -Force
    if (Test-Path -LiteralPath (Join-Path $Root "00_小白必看_1分钟联机教程.txt")) {
        Copy-Item -LiteralPath (Join-Path $Root "00_小白必看_1分钟联机教程.txt") -Destination (Join-Path $dest "00_小白必看_1分钟联机教程.txt") -Force
    }
    Copy-Item -LiteralPath (Join-Path $Root "README.md") -Destination (Join-Path $dest "联机使用与自建服说明书.md") -Force
    if (Test-Path -LiteralPath (Join-Path $Root "AI_INSTALL.md")) {
        Copy-Item -LiteralPath (Join-Path $Root "AI_INSTALL.md") -Destination (Join-Path $dest "AI_INSTALL.md") -Force
    }
    Copy-Item -LiteralPath (Join-Path $Root "AI修复指南.md") -Destination (Join-Path $dest "AI修复指南.md") -Force
    Copy-Item -LiteralPath (Join-Path $Root "AGENTS.md") -Destination (Join-Path $dest "AGENTS.md") -Force
    if (Test-Path -LiteralPath (Join-Path $Root "LICENSE")) {
        Copy-Item -LiteralPath (Join-Path $Root "LICENSE") -Destination (Join-Path $dest "LICENSE") -Force
    }

    function Build-GuardBat([string]$scriptName) {
        $lines = @(
            '@echo off',
            'chcp 65001 >nul',
            'cd /d "%~dp0"',
            ('if exist "%~dp0tools\{0}" goto :run' -f $scriptName),
            'echo ============================================================',
            'echo   [Error] Please UNZIP the archive before running!',
            'echo   检测到你直接在压缩包预览窗口里双击了本程序，尚未解压！',
            'echo   请先右键压缩包选择「全部解压缩」到桌面，再双击解压出来的程序！',
            'echo ============================================================',
            'pause',
            'exit /b 1',
            ':run',
            ('powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\{0}"' -f $scriptName),
            'pause'
        )
        return ($lines -join "`r`n") + "`r`n"
    }
    $installBat   = Build-GuardBat 'install_patch.ps1'
    $uninstallBat = Build-GuardBat 'uninstall_patch.ps1'
    $bugBat       = Build-GuardBat 'collect_bug_report.ps1'
    $exportBat    = Build-GuardBat 'export_my_fix.ps1'
    [System.IO.File]::WriteAllText((Join-Path $dest "一键安装联机补丁.bat"), $installBat, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dest "一键卸载联机补丁.bat"), $uninstallBat, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dest "一键收集报错包.bat"), $bugBat, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $dest "一键导出我的修改.bat"), $exportBat, (New-Object System.Text.UTF8Encoding($false)))
}

# 1. Lightweight Client-Only Patch Zip (~100 KB, ASCII filename for GitHub & Gitee Releases!)
Populate-BasePackage $StageClient
$ClientZip = Join-Path $DistDir "KR-MP-FL8.2.0-v$Version-client-patch.zip"
if (Test-Path -LiteralPath $ClientZip) { Remove-Item -LiteralPath $ClientZip -Force -ErrorAction SilentlyContinue }
Compress-Archive -Path (Join-Path $StageClient "*") -DestinationPath $ClientZip -CompressionLevel Optimal

# 2. Full Package Zip (Client Patch + Windows/Linux Go Relay Server)
Populate-BasePackage $StageFull
$SrvDest = Join-Path $StageFull "server"
New-Item -ItemType Directory -Force -Path $SrvDest | Out-Null
Copy-Item -LiteralPath (Join-Path $Root "server\kr-mp-server.exe") -Destination (Join-Path $SrvDest "kr-mp-server.exe") -Force
Copy-Item -LiteralPath (Join-Path $Root "server\kr-mp-server-linux-amd64") -Destination (Join-Path $SrvDest "kr-mp-server-linux-amd64") -Force

$srvBat = @"
@echo off
chcp 65001 >nul
title KR-MP 公网大厅与帧中继服务端 (TCP :17780)
cd /d "%~dp0"
echo [KR-MP] 启动 Go 公网中继服：TCP :17780 | 状态监控 :17781/health | 断线重连保留 300 秒
echo [KR-MP] 配合樱花映射时请映射本地 TCP 17780 端口，按 Ctrl+C 停止服务。
kr-mp-server.exe -addr :17780 -http :17781 -grace 300
pause
"@
[System.IO.File]::WriteAllText((Join-Path $SrvDest "启动公网中继服.bat"), $srvBat, (New-Object System.Text.UTF8Encoding($false)))

$FullZip = Join-Path $DistDir "KR-MP-FL8.2.0-v$Version-full-and-server.zip"
if (Test-Path -LiteralPath $FullZip) { Remove-Item -LiteralPath $FullZip -Force -ErrorAction SilentlyContinue }
Compress-Archive -Path (Join-Path $StageFull "*") -DestinationPath $FullZip -CompressionLevel Optimal

foreach ($stDir in @($StageClient, $StageFull)) {
    if (Test-Path -LiteralPath $stDir) { Remove-Item -LiteralPath $stDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "=== M3 Release Packages Built ===" -ForegroundColor Green
Get-Item -LiteralPath $ClientZip, $FullZip | Select-Object Name, @{N='SizeKB';E={[math]::Round($_.Length/1KB, 1)}}, LastWriteTime
