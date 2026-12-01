param(
    [string]$TargetDir = "",
    [switch]$Silent
)

$ErrorActionPreference = "Stop"

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  王国保卫战 FL 8.2.0 联机 MOD (KR-MP) 一键卸载程序" -ForegroundColor Yellow
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

if (-not $TargetDir -and -not $Silent) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = "请选择已安装联机补丁的 FL 8.2.0 游戏目录"
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $TargetDir = $dlg.SelectedPath
        }
    } catch {}
    if (-not $TargetDir) {
        $TargetDir = (Read-Host "请输入已安装补丁的 FL 8.2.0 游戏目录路径").Trim('"').Trim()
    }
}

if (-not $TargetDir -or -not (Test-Path -LiteralPath $TargetDir)) {
    Write-Host "[错误] 未找到目标目录: $TargetDir" -ForegroundColor Red
    exit 1
}
$TargetDir = (Resolve-Path -LiteralPath $TargetDir).Path

$TargetUH = Join-Path $TargetDir "UH.lua"
$BackupUH = Join-Path $TargetDir "UH.lua.kr_mp_backup"
$TargetKrMp = Join-Path $TargetDir "kr_mp"

if (Test-Path -LiteralPath $TargetKrMp) {
    Remove-Item -LiteralPath $TargetKrMp -Recurse -Force
    Write-Host "[清理] 已删除 kr_mp\" -ForegroundColor Green
}

if (Test-Path -LiteralPath $BackupUH) {
    Move-Item -LiteralPath $BackupUH -Destination $TargetUH -Force
    Write-Host "[恢复] 已从 UH.lua.kr_mp_backup 恢复你原本的 UH.lua" -ForegroundColor Yellow
} elseif (Test-Path -LiteralPath $TargetUH) {
    $content = Get-Content -LiteralPath $TargetUH -Raw -ErrorAction SilentlyContinue
    if ($content -match "kr_mp\.boot") {
        Remove-Item -LiteralPath $TargetUH -Force
        Write-Host "[清理] 已删除联机引导文件 UH.lua" -ForegroundColor Green
    }
}

foreach ($ln in @("启动联机版_FL8.2.0.bat", "启动联机版_FL4.1.0.bat")) {
    $lp = Join-Path $TargetDir $ln
    if (Test-Path -LiteralPath $lp) {
        Remove-Item -LiteralPath $lp -Force
        Write-Host "[清理] 已删除 $ln" -ForegroundColor Green
    }
}

foreach ($extra in @("kr_mp.log", "kr_mp_prev.log", "kr_mp_hashes.log", "kr_mp_prefs.json", "kr_mp_last_session.json")) {
    $ep = Join-Path $TargetDir $extra
    if (Test-Path -LiteralPath $ep) { Remove-Item -LiteralPath $ep -Force -ErrorAction SilentlyContinue }
}

# Clean up Desktop shortcut (compatible with Win11 OneDrive redirected Desktop)
$desktop = [Environment]::GetFolderPath("Desktop")
if ($desktop -and (Test-Path -LiteralPath $desktop)) {
    foreach ($scName in @("王国保卫战联机版 (FL8.2.0).lnk", "王国保卫战联机版 (FL4.1.0).lnk")) {
        $lnk = Join-Path $desktop $scName
        if (Test-Path -LiteralPath $lnk) {
            $shouldRemove = $true
            try {
                $wsh = New-Object -ComObject WScript.Shell
                $sc = $wsh.CreateShortcut($lnk)
                $wd = ([string]$sc.WorkingDirectory).TrimEnd('\', '/')
                $normTarget = $TargetDir.TrimEnd('\', '/')
                if ($wd -and (Test-Path -LiteralPath $wd) -and (-not $wd.Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase))) {
                    $shouldRemove = $false
                }
            } catch {}
            if ($shouldRemove) {
                Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue
                Write-Host "[清理] 已删除桌面快捷方式: $scName" -ForegroundColor Green
            }
        }
    }
}

# Clean up any LÖVE SaveDir OTA overlay residuals under %APPDATA%\LOVE\*
$loveRoot = if ($env:APPDATA) { Join-Path $env:APPDATA "LOVE" } else { "" }
if ($loveRoot -and (Test-Path -LiteralPath $loveRoot -PathType Container)) {
    Get-ChildItem -LiteralPath $loveRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $sd = $_.FullName
        $hasOta = (Test-Path -LiteralPath (Join-Path $sd "kr_mp_ota_active.txt")) `
            -or (Test-Path -LiteralPath (Join-Path $sd "kr_mp_ota_pending.json")) `
            -or (Test-Path -LiteralPath (Join-Path $sd "kr_mp_ota_bad_ver.json")) `
            -or (Test-Path -LiteralPath (Join-Path $sd "kr_mp\boot.lua"))
        if ($hasOta) {
            foreach ($item in @("kr_mp_ota_active.txt", "kr_mp_ota_pending.json", "kr_mp_ota_bad_ver.json", "kr_mp_ota_stage", "kr_mp_ota_backup", "kr_mp")) {
                $p = Join-Path $sd $item
                if (Test-Path -LiteralPath $p) {
                    Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            Write-Host "[清理] 已清理 SaveDir 热更覆盖层残留: $sd" -ForegroundColor Green
        }
    }
}

Write-Host ""
Write-Host "[完成] 联机补丁已彻底卸载，原版 FL 8.2.0 文件完好无损！" -ForegroundColor Green
exit 0
