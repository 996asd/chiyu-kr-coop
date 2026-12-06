param(
    [string]$TargetDir = "",
    [switch]$AutoFind,
    [switch]$Silent,
    [switch]$NoDesktopShortcut,
    [switch]$InstallSakura,
    [switch]$SkipPatch,
    [switch]$SkipSakuraPrompt,
    [string]$SourceDir = ""
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$tlsProto = [Net.SecurityProtocolType]::Tls12
try { $tlsProto = $tlsProto -bor [Net.SecurityProtocolType]::Tls13 } catch {}
[Net.ServicePointManager]::SecurityProtocol = $tlsProto

$TargetFlVersion = "8.2.0"
$PreferredExe = "Kingdom Rush FL_Alliance-FL8.1.0.exe"
$Mirrors = @(
    "https://gitee.com/chiyu-studio/chiyu-kr-coop/raw/main/client",
    "https://raw.githubusercontent.com/996asd/chiyu-kr-coop/main/client"
)

function Ensure-Dir([string]$dir) {
    if ($dir -and -not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
}

function Test-DirWritable([string]$dir) {
    try {
        $probe = [System.IO.Path]::Combine($dir, ".krmp_write_probe_" + [Guid]::NewGuid().ToString("N").Substring(0, 6))
        [System.IO.File]::WriteAllText($probe, "ok")
        [System.IO.File]::Delete($probe)
        return $true
    } catch {
        return $false
    }
}

function Get-FlExe([string]$dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return $null }
    $p = Join-Path $dir $PreferredExe
    if (Test-Path -LiteralPath $p) { return (Get-Item -LiteralPath $p) }
    return (Get-ChildItem -LiteralPath $dir -Filter "Kingdom Rush FL_Alliance*.exe" -File -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Get-FlVersion([string]$dir) {
    $mg = Join-Path $dir "main_globals.lua"
    if (Test-Path -LiteralPath $mg) {
        $m = Select-String -LiteralPath $mg -Pattern 'KR_FL_VERSION\s*=\s*"([^"]+)"' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { return $m.Matches[0].Groups[1].Value }
    }
    return ""
}

function Find-FlGameDirs {
    $found = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    function Add-IfValid([string]$cand) {
        if (-not $cand -or -not (Test-Path -LiteralPath $cand -PathType Container)) { return }
        try { $full = (Resolve-Path -LiteralPath $cand -ErrorAction Stop).Path } catch { return }
        if ($seen.Contains($full)) { return }
        $exe = Get-FlExe $full
        if ($exe) {
            [void]$seen.Add($full)
            $ver = Get-FlVersion $full
            $found.Add([PSCustomObject]@{ Path = $full; Version = $ver; IsExact = ($ver -eq $TargetFlVersion) })
        }
    }

    foreach ($d in @((Get-Location).Path, "D:\FL8.2.0", "C:\FL8.2.0", "E:\FL8.2.0", "F:\FL8.2.0", "G:\FL8.2.0",
                     "C:\Program Files (x86)\Steam\steamapps\common\Kingdom Rush Alliance",
                     "D:\SteamLibrary\steamapps\common\Kingdom Rush Alliance",
                     "E:\SteamLibrary\steamapps\common\Kingdom Rush Alliance")) {
        Add-IfValid $d
    }
    foreach ($sp in @([Environment]::GetFolderPath("Desktop"),
                      (Join-Path $env:USERPROFILE "Downloads"),
                      [Environment]::GetFolderPath("MyDocuments"),
                      "D:\Downloads", "D:\BaiduNetdiskDownload", "E:\BaiduNetdiskDownload", "D:\Games", "E:\Games")) {
        if ($sp -and (Test-Path -LiteralPath $sp -PathType Container)) {
            Add-IfValid $sp
            Get-ChildItem -LiteralPath $sp -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                Add-IfValid $_.FullName
                if ($_.Name -match "FL|Kingdom|KR|王国|保卫战|Alliance") {
                    Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                        Add-IfValid $_.FullName
                    }
                }
            }
        }
    }
    foreach ($drv in @("C:\", "D:\", "E:\", "F:\", "G:\")) {
        if (Test-Path -LiteralPath $drv) {
            Get-ChildItem -LiteralPath $drv -Directory -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -match "FL|Kingdom|KR|王国|保卫战|Game" -and $_.Name -notmatch "^(Windows|Program Files|ProgramData|Users|\$)"
            } | ForEach-Object {
                Add-IfValid $_.FullName
                Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    Add-IfValid $_.FullName
                }
            }
        }
    }

    $exact = @($found | Where-Object { $_.IsExact })
    if ($exact.Count -gt 0) { return $exact }
    return @($found)
}

function Test-SakuraInstalled {
    foreach ($dir in @(
        (Join-Path $env:ProgramFiles "SakuraFrpLauncher"),
        (Join-Path ${env:ProgramFiles(x86)} "SakuraFrpLauncher"),
        (Join-Path $env:LOCALAPPDATA "SakuraFrpLauncher")
    )) {
        if ($dir -and (Test-Path -LiteralPath (Join-Path $dir "SakuraLauncher.exe"))) {
            return $true
        }
    }
    return $false
}

function Install-OfficialSakuraLauncher {
    Write-Host ""
    Write-Host "[樱花映射] 正在从官方接口获取最新 SakuraLauncher.exe..." -ForegroundColor Cyan
    $meta = $null
    foreach ($api in @("https://api.natfrp.com/v4/system/clients", "https://natfrp-api.globalslb.net/v4/system/clients")) {
        try {
            $resp = Invoke-RestMethod -Uri $api -TimeoutSec 12
            if ($resp -and $resp.windows -and $resp.windows.archs -and $resp.windows.archs.default) {
                $meta = $resp.windows
                break
            }
        } catch {}
    }
    if (-not $meta) {
        Write-Host "[警告] 无法连接樱花官方接口，请手动前往 https://www.natfrp.com/tunnel/download 下载。" -ForegroundColor Yellow
        return $false
    }
    $arch = $meta.archs.default
    $dlUrl = [string]$arch.url
    $expectMd5 = ([string]$arch.hash).ToLowerInvariant()
    $ver = ([string]$meta.ver) -replace '[^0-9A-Za-z\.\-]', ''
    $uriObj = [Uri]$dlUrl
    $hostOk = ($uriObj.Scheme -eq "https") -and ($uriObj.Host -eq "nya.globalslb.net" -or $uriObj.Host -like "*.natfrp.com" -or $uriObj.Host -like "*.globalslb.net")
    if (-not $hostOk) {
        Write-Host "[警告] 官方下载域名校验未通过，已中止。" -ForegroundColor Yellow
        return $false
    }
    $outPath = Join-Path $env:TEMP ("SakuraLauncher_v{0}_official.exe" -f $ver)
    $needDownload = $true
    if ((Test-Path -LiteralPath $outPath) -and $expectMd5.Length -eq 32) {
        $curHash = (Get-FileHash -LiteralPath $outPath -Algorithm MD5).Hash.ToLowerInvariant()
        if ($curHash -eq $expectMd5) { $needDownload = $false }
    }
    if ($needDownload) {
        Write-Host ("  正在下载 SakuraLauncher v{0} ({1:N1} MB)..." -f $ver, ([double]$arch.size / 1MB)) -ForegroundColor Gray
        Invoke-WebRequest -UseBasicParsing -Uri $dlUrl -OutFile $outPath -TimeoutSec 120
        if ($expectMd5.Length -eq 32) {
            $gotMd5 = (Get-FileHash -LiteralPath $outPath -Algorithm MD5).Hash.ToLowerInvariant()
            if ($gotMd5 -ne $expectMd5) {
                Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue
                Write-Host "[错误] 官方樱花安装包 MD5 校验不一致，已删除损坏文件。" -ForegroundColor Red
                return $false
            }
        }
    }
    Write-Host "[樱花映射] 官方安装包 MD5 校验通过 √，正在拉起安装向导..." -ForegroundColor Green
    Write-Host "  提示：如弹出管理员 UAC 请点「是」，按向导点下一步即可完成安装。" -ForegroundColor Yellow
    Start-Process -FilePath $outPath
    return $true
}

function Test-Pe64Dll([string]$DllPath) {
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) { return "missing" }
    try {
        $fs = [System.IO.File]::Open($DllPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buf = New-Object byte[] 4096
            $n = $fs.Read($buf, 0, $buf.Length)
        } finally {
            $fs.Dispose()
        }
        if ($n -lt 64 -or $buf[0] -ne 0x4D -or $buf[1] -ne 0x5A) { return "bad_pe" }
        $peOff = [BitConverter]::ToUInt32($buf, 60)
        if ($peOff -lt 64 -or $peOff -gt ($n - 6)) { return "bad_pe" }
        $off = [int]$peOff
        if ($buf[$off] -ne 0x50 -or $buf[$off + 1] -ne 0x45 -or $buf[$off + 2] -ne 0 -or $buf[$off + 3] -ne 0) { return "bad_pe" }
        $machine = [BitConverter]::ToUInt16($buf, $off + 4)
        if ($machine -ne 0x8664) { return "bad_pe" }
        return "ok"
    } catch {
        return "bad_pe"
    }
}

function New-DesktopShortcut([string]$GameDir, [string]$ExeFullPath) {
    $desktop = [Environment]::GetFolderPath("Desktop")
    if (-not $desktop -or -not (Test-Path -LiteralPath $desktop)) { return "" }
    $lnkPath = Join-Path $desktop "王国保卫战联机版 (FL8.2.0).lnk"
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($lnkPath)
    $sc.TargetPath = $ExeFullPath
    $sc.Arguments = "-fps 60"
    $sc.WorkingDirectory = $GameDir
    $sc.IconLocation = "$ExeFullPath,0"
    $sc.Description = "赤羽的王国保卫战 FL 8.2.0 双人联机版（自动锁定 60 FPS）"
    $sc.Save()
    return $lnkPath
}

function Get-PatchFileBytes([string]$RelPath, [string]$PreferredMirror) {
    $ordered = New-Object System.Collections.Generic.List[string]
    if ($PreferredMirror) { $ordered.Add($PreferredMirror) }
    foreach ($m in $Mirrors) {
        if (-not $ordered.Contains($m)) { $ordered.Add($m) }
    }
    $giteeApiUrl = "https://gitee.com/api/v5/repos/chiyu-studio/chiyu-kr-coop/contents/client/$RelPath?ref=main"
    $lastErr = "unknown"
    foreach ($m in $ordered) {
        $url = "$m/$RelPath"
        for ($try = 1; $try -le 2; $try++) {
            try {
                $resp = Invoke-WebRequest -UseBasicParsing -Uri $url -Headers @{ "User-Agent" = "KR-MP-OneKeyInstaller/2.5" } -TimeoutSec 20
                if ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and $resp.RawContentStream) {
                    return $resp.RawContentStream.ToArray()
                }
            } catch {
                $lastErr = $_.Exception.Message
                if ($lastErr -match '\(403\)|\(404\)|\(451\)') { break }
                if ($try -eq 1) { Start-Sleep -Milliseconds 350 }
            }
        }
        # If Gitee raw rejected with WAF 451 / transient error, try Gitee API v5 Base64 immediately (domestic, no VPN)
        if ($m -like "*gitee.com*") {
            try {
                $apiObj = Invoke-RestMethod -Uri $giteeApiUrl -Headers @{ "User-Agent" = "KR-MP-OneKeyInstaller/2.5" } -TimeoutSec 20
                if ($apiObj -and $apiObj.encoding -eq "base64" -and $apiObj.content) {
                    $clean = ([string]$apiObj.content) -replace '\s+', ''
                    return [Convert]::FromBase64String($clean)
                }
            } catch {
                $lastErr = $_.Exception.Message
            }
        }
    }
    throw "下载文件失败 ($RelPath): $lastErr"
}

function Try-DownloadReleaseZip([string]$Version, $ManifestObj, [string]$StageDir) {
    if (-not $Version -or -not $ManifestObj) { return $false }
    $cleanVer = $Version -replace '[^0-9A-Za-z\.\-]', ''
    if (-not $cleanVer) { return $false }
    $zipName = "KR-MP-FL8.2.0-v$cleanVer-client-patch.zip"
    $zipUrls = @(
        "https://gitee.com/chiyu-studio/chiyu-kr-coop/releases/download/v$cleanVer/$zipName",
        "https://github.com/996asd/chiyu-kr-coop/releases/download/v$cleanVer/$zipName"
    )
    $tmpRoot = Join-Path $env:TEMP ("krmp_zip_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    $zipFile = Join-Path $tmpRoot $zipName
    $extractDir = Join-Path $tmpRoot "unpacked"
    try {
        Ensure-Dir $tmpRoot
        $downloaded = $false
        foreach ($u in $zipUrls) {
            try {
                Write-Host "[下载] 尝试极速整包下载 ($zipName)..." -ForegroundColor Cyan
                Invoke-WebRequest -UseBasicParsing -Uri $u -Headers @{ "User-Agent" = "KR-MP-OneKeyInstaller/2.5" } -OutFile $zipFile -TimeoutSec 30
                if ((Test-Path -LiteralPath $zipFile) -and (Get-Item -LiteralPath $zipFile).Length -gt 8192) {
                    $downloaded = $true
                    break
                }
            } catch {
                if (Test-Path -LiteralPath $zipFile) { Remove-Item -LiteralPath $zipFile -Force -ErrorAction SilentlyContinue }
            }
        }
        if (-not $downloaded) { return $false }

        Ensure-Dir $extractDir
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
            [System.IO.Compression.ZipFile]::ExtractToDirectory($zipFile, $extractDir)
        } catch {
            Expand-Archive -LiteralPath $zipFile -DestinationPath $extractDir -Force
        }

        $patchRoot = Join-Path $extractDir "patch"
        if (-not (Test-Path -LiteralPath (Join-Path $patchRoot "UH.lua"))) { return $false }

        $checked = 0
        foreach ($section in @($ManifestObj.files, $ManifestObj.assets)) {
            if (-not $section) { continue }
            foreach ($prop in $section.PSObject.Properties) {
                $rel = $prop.Name
                if ($rel -match '\.\.' -or $rel.StartsWith("/") -or $rel.StartsWith("\")) { return $false }
                $src = Join-Path $patchRoot ($rel -replace '/', '\')
                if (-not (Test-Path -LiteralPath $src)) { return $false }
                $got = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($got -ne ([string]$prop.Value).ToLowerInvariant()) { return $false }
                $checked++
            }
        }
        if ($checked -le 0) { return $false }

        Copy-Item -LiteralPath (Join-Path $patchRoot "UH.lua") -Destination (Join-Path $StageDir "UH.lua") -Force
        $stageKrMp = Join-Path $StageDir "kr_mp"
        Ensure-Dir $stageKrMp
        Get-ChildItem -LiteralPath (Join-Path $patchRoot "kr_mp") -Force | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stageKrMp $_.Name) -Recurse -Force
        }
        Write-Host "[下载] Release 整包下载并校验全部 $checked 个文件通过 √（极速模式）" -ForegroundColor Green
        return $true
    } catch {
        return $false
    } finally {
        if (Test-Path -LiteralPath $tmpRoot) {
            Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Download-OnlinePatch([string]$StageDir) {
    $mfBytes = $null
    $activeMirror = $null
    foreach ($m in $Mirrors) {
        try {
            Write-Host "[下载] 正在连接官方源: $m" -ForegroundColor Cyan
            $resp = Invoke-WebRequest -UseBasicParsing -Uri "$m/kr_mp/manifest.json" -Headers @{ "User-Agent" = "KR-MP-OneKeyInstaller/2.5" } -TimeoutSec 15
            if ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and $resp.RawContentStream) {
                $mfBytes = $resp.RawContentStream.ToArray()
                $activeMirror = $m
                break
            }
        } catch {
            Write-Host "  源暂不可达，尝试备用源..." -ForegroundColor Yellow
        }
    }
    if (-not $mfBytes) {
        try {
            $apiObj = Invoke-RestMethod -Uri "https://gitee.com/api/v5/repos/chiyu-studio/chiyu-kr-coop/contents/client/kr_mp/manifest.json?ref=main" -Headers @{ "User-Agent" = "KR-MP-OneKeyInstaller/2.5" } -TimeoutSec 15
            if ($apiObj -and $apiObj.encoding -eq "base64" -and $apiObj.content) {
                $mfBytes = [Convert]::FromBase64String((([string]$apiObj.content) -replace '\s+', ''))
                $activeMirror = $Mirrors[0]
            }
        } catch {}
    }
    if (-not $mfBytes -or -not $activeMirror) {
        throw "无法连接 Gitee/GitHub 官方更新源，请检查网络或下载离线压缩包安装。"
    }
    $mfText = [System.Text.Encoding]::UTF8.GetString($mfBytes)
    $mf = $mfText | ConvertFrom-Json
    $mfDest = Join-Path $StageDir "kr_mp\manifest.json"
    Ensure-Dir (Split-Path -Parent $mfDest)
    [System.IO.File]::WriteAllBytes($mfDest, $mfBytes)

    # Fast path: single Release client-patch.zip download + full SHA-256 verification against manifest.json
    if (Try-DownloadReleaseZip -Version ([string]$mf.version) -ManifestObj $mf -StageDir $StageDir) {
        [System.IO.File]::WriteAllBytes($mfDest, $mfBytes)
        return [string]$mf.version
    }
    Write-Host "  整包暂不可用或版本有热更差异，平滑降级为按文件拉取..." -ForegroundColor Yellow

    $props = New-Object System.Collections.Generic.List[object]
    if ($mf.files) {
        foreach ($p in $mf.files.PSObject.Properties) { $props.Add($p) }
    }
    if ($mf.assets) {
        foreach ($p in $mf.assets.PSObject.Properties) { $props.Add($p) }
    }
    $total = $props.Count
    Write-Host ("[下载] 发现官方最新版 KR-MP v{0}（共 {1} 个文件），正在下载并逐个校验 SHA-256..." -f $mf.version, $total) -ForegroundColor Green

    $idx = 0
    foreach ($prop in $props) {
        $idx++
        $rel = $prop.Name
        if ($rel -match '\.\.' -or $rel.StartsWith("/") -or $rel.StartsWith("\")) {
            throw "清单中发现非法文件路径: $rel"
        }
        $expectSha = ([string]$prop.Value).ToLowerInvariant()
        $dest = Join-Path $StageDir ($rel -replace '/', '\')
        Ensure-Dir (Split-Path -Parent $dest)
        $bytes = Get-PatchFileBytes -RelPath $rel -PreferredMirror $activeMirror
        [System.IO.File]::WriteAllBytes($dest, $bytes)
        $gotSha = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($gotSha -ne $expectSha) {
            throw "文件完整性校验失败 (SHA-256 不一致): $rel"
        }
    }
    return [string]$mf.version
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  赤羽的王国保卫战 FL $TargetFlVersion 联机补丁 · 一键全自动懒人安装器" -ForegroundColor Yellow
Write-Host "  自动定位游戏 + SHA-256 校验安装 + 自动建桌面 60FPS 快捷方式" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# If user only wants to install SakuraFrp launcher (e.g. AI agent Step 3)
if ($SkipPatch -and $InstallSakura) {
    $skNow = Test-SakuraInstalled
    if ($skNow) {
        Write-Host "[樱花映射] 本机已安装官方 SakuraFrp 启动器。" -ForegroundColor Green
    } else {
        [void](Install-OfficialSakuraLauncher)
    }
    Write-Host "SAKURA_INSTALLED=$skNow"
    exit 0
}

# Resolve target FL 8.2.0 game directory
if (-not $TargetDir) {
    $cands = @(Find-FlGameDirs)
    if ($Silent) {
        if ($cands.Count -eq 1) {
            $TargetDir = $cands[0].Path
        } elseif ($cands.Count -gt 1) {
            Write-Host "KR_MP_MULTI_CANDIDATES:" -ForegroundColor Yellow
            foreach ($c in $cands) { Write-Host ("  " + $c.Path + " (FL " + $c.Version + ")") }
            exit 2
        } else {
            Write-Host "KR_MP_NOT_FOUND" -ForegroundColor Red
            $scanDirs = @(
                (Join-Path $env:USERPROFILE "Downloads"),
                ([Environment]::GetFolderPath("Desktop"))
            ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
            $archives = New-Object System.Collections.Generic.List[object]
            foreach ($sd in $scanDirs) {
                Get-ChildItem -LiteralPath $sd -File -ErrorAction SilentlyContinue | Where-Object {
                    $_.Extension -match '^\.(zip|7z|rar)$' -and $_.Length -gt 50MB -and $_.Name -match 'FL|8\.2|Kingdom|王国|保卫战'
                } | ForEach-Object { $archives.Add($_) }
            }
            if ($archives.Count -gt 0) {
                Write-Host "KR_MP_FOUND_ARCHIVES:" -ForegroundColor Yellow
                foreach ($a in $archives) {
                    Write-Host ("  {0} ({1:N0} MB)" -f $a.FullName, ($a.Length / 1MB))
                }
            }
            $steamHits = New-Object System.Collections.Generic.List[string]
            foreach ($sr in @("C:\Program Files (x86)\Steam\steamapps\common", "D:\SteamLibrary\steamapps\common", "E:\SteamLibrary\steamapps\common")) {
                if (Test-Path -LiteralPath $sr) {
                    Get-ChildItem -LiteralPath $sr -Directory -Filter "Kingdom Rush*" -ErrorAction SilentlyContinue | ForEach-Object {
                        $steamHits.Add($_.FullName)
                    }
                }
            }
            if ($steamHits.Count -gt 0) {
                Write-Host "KR_MP_FOUND_STEAM:" -ForegroundColor Yellow
                foreach ($sh in $steamHits) { Write-Host ("  " + $sh) }
            }
            exit 3
        }
    } else {
        if ($cands.Count -eq 1) {
            Write-Host "已自动找到 FL $TargetFlVersion 游戏目录: $($cands[0].Path)" -ForegroundColor Green
            $useDet = Read-Host "直接回车安装到此目录，或输入/拖入其他 FL $TargetFlVersion 游戏目录"
            if ($useDet -eq "" -or $useDet -match "^[Yy]$") {
                $TargetDir = $cands[0].Path
            } else {
                $TargetDir = $useDet.Trim('"').Trim()
            }
        } elseif ($cands.Count -gt 1) {
            Write-Host "检测到多个候选游戏目录：" -ForegroundColor Green
            for ($i = 0; $i -lt $cands.Count; $i++) {
                Write-Host ("  [{0}] {1} (FL {2})" -f ($i + 1), $cands[$i].Path, $cands[$i].Version)
            }
            $pick = Read-Host "请输入序号（默认 1），或直接粘贴游戏目录路径"
            if ($pick -eq "") {
                $TargetDir = $cands[0].Path
            } elseif ($pick -match "^\d+$" -and [int]$pick -ge 1 -and [int]$pick -le $cands.Count) {
                $TargetDir = $cands[[int]$pick - 1].Path
            } else {
                $TargetDir = $pick.Trim('"').Trim()
            }
        } else {
            Write-Host "未自动找到 FL $TargetFlVersion 目录，请在弹窗中选择包含 $PreferredExe 的文件夹..." -ForegroundColor Yellow
            try {
                Add-Type -AssemblyName System.Windows.Forms
                $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
                $dlg.Description = "请选择王国保卫战 FL $TargetFlVersion 游戏目录（含 $PreferredExe）"
                if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    $TargetDir = $dlg.SelectedPath
                }
            } catch {}
            if (-not $TargetDir) {
                $TargetDir = (Read-Host "请粘贴或拖入 FL $TargetFlVersion 游戏目录路径").Trim('"').Trim()
            }
        }
    }
}

if (-not $TargetDir -or -not (Test-Path -LiteralPath $TargetDir)) {
    Write-Host "[错误] 未找到目标目录: $TargetDir" -ForegroundColor Red
    exit 1
}
$TargetDir = (Resolve-Path -LiteralPath $TargetDir).Path
$ExeItem = Get-FlExe $TargetDir
if (-not $ExeItem) {
    Write-Host "[错误] 目录中未找到 $PreferredExe ！请确认选择的是 FL $TargetFlVersion 解压后的游戏目录。" -ForegroundColor Red
    exit 1
}

$detVer = Get-FlVersion $TargetDir
if ($detVer -and $detVer -ne $TargetFlVersion) {
    Write-Host "[警告] 该目录的 FL 版本为 $detVer，本联机补丁仅适配 FL $TargetFlVersion！" -ForegroundColor Red
    if (-not $Silent) {
        $go = Read-Host "仍要继续吗？(输入 Y 继续，其他键取消)"
        if ($go -notmatch "^[Yy]$") { exit 1 }
    }
}

if (-not (Test-DirWritable $TargetDir)) {
    Write-Host "[错误] 目标目录没有写入权限（可能是 Program Files 或只读目录）：$TargetDir" -ForegroundColor Red
    Write-Host "  解决方法：请右键使用「以管理员身份运行」，或将 FL 8.2.0 移动到 D:\FL8.2.0 后重新安装。" -ForegroundColor Yellow
    exit 1
}

$StageDir = $null
$RollbackBak = $null
$InstallStarted = $false
$HadPrevUH = $false
$HadPrevKrMp = $false
$PatchSource = $null
$ModVer = "unknown"
try {
    if ($SourceDir -and (Test-Path -LiteralPath (Join-Path $SourceDir "UH.lua"))) {
        $PatchSource = (Resolve-Path -LiteralPath $SourceDir).Path
        $mfPath = Join-Path $PatchSource "kr_mp\manifest.json"
        if (Test-Path -LiteralPath $mfPath) {
            try { $ModVer = (Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8 | ConvertFrom-Json).version } catch {}
        }
    } else {
        $StageDir = Join-Path $env:TEMP ("krmp_stage_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        Ensure-Dir $StageDir
        $ModVer = Download-OnlinePatch -StageDir $StageDir
        $PatchSource = $StageDir
    }

    # Backup non-KR-MP third-party UH.lua if present
    $TargetUH = Join-Path $TargetDir "UH.lua"
    $BackupUH = Join-Path $TargetDir "UH.lua.kr_mp_backup"
    if (Test-Path -LiteralPath $TargetUH) {
        $existing = Get-Content -LiteralPath $TargetUH -Raw -ErrorAction SilentlyContinue
        if ($existing -and ($existing -notmatch "kr_mp\.boot") -and (-not (Test-Path -LiteralPath $BackupUH))) {
            Copy-Item -LiteralPath $TargetUH -Destination $BackupUH -Force
            Write-Host "[备份] 已将原有 UH.lua 备份为 UH.lua.kr_mp_backup" -ForegroundColor Yellow
        }
    }

    # Snapshot existing UH.lua and kr_mp/ (excluding kr_mp/bin) for automatic rollback on mid-install error
    $TargetKrMp = Join-Path $TargetDir "kr_mp"
    $RollbackBak = Join-Path $env:TEMP ("krmp_bak_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    Ensure-Dir $RollbackBak
    if (Test-Path -LiteralPath $TargetUH) {
        $HadPrevUH = $true
        Copy-Item -LiteralPath $TargetUH -Destination (Join-Path $RollbackBak "UH.lua") -Force
    }
    if (Test-Path -LiteralPath $TargetKrMp -PathType Container) {
        $HadPrevKrMp = $true
        $bakKrMp = Join-Path $RollbackBak "kr_mp"
        Ensure-Dir $bakKrMp
        Get-ChildItem -LiteralPath $TargetKrMp -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne "bin" } | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $bakKrMp $_.Name) -Recurse -Force
        }
    }

    # Install UH.lua + kr_mp/ (preserving cached/running kr_mp/bin)
    $InstallStarted = $true
    Copy-Item -LiteralPath (Join-Path $PatchSource "UH.lua") -Destination $TargetUH -Force
    Ensure-Dir $TargetKrMp
    Get-ChildItem -LiteralPath $TargetKrMp -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne "bin" } | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force
    }
    Get-ChildItem -LiteralPath (Join-Path $PatchSource "kr_mp") -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $TargetKrMp $_.Name) -Recurse -Force
    }

    # Verify installed manifest SHA-256 (files + assets)
    $TargetManifest = Join-Path $TargetKrMp "manifest.json"
    if (Test-Path -LiteralPath $TargetManifest) {
        $mf = Get-Content -LiteralPath $TargetManifest -Raw -Encoding UTF8 | ConvertFrom-Json
        $checked = 0
        foreach ($section in @($mf.files, $mf.assets)) {
            if (-not $section) { continue }
            foreach ($prop in $section.PSObject.Properties) {
                $rel = $prop.Name -replace '/', '\'
                $fp = Join-Path $TargetDir $rel
                if (-not (Test-Path -LiteralPath $fp)) { throw "安装校验失败，缺少文件: $rel" }
                $got = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($got -ne ([string]$prop.Value).ToLowerInvariant()) { throw "安装校验失败，哈希不匹配: $rel" }
                $checked++
            }
        }
        Write-Host "[校验] 全部 $checked 个补丁与资源文件 SHA-256 校验通过 √" -ForegroundColor Green
    }

    # Clear MOTW (Zone.Identifier) on root *.dll (including render_timsort.dll) and validate PE64 header
    Get-ChildItem -LiteralPath $TargetDir -Filter "*.dll" -File -ErrorAction SilentlyContinue | ForEach-Object {
        try { Unblock-File -LiteralPath $_.FullName -ErrorAction SilentlyContinue } catch {}
    }
    $timsortPath = Join-Path $TargetDir "render_timsort.dll"
    $timsortCheck = Test-Pe64Dll -DllPath $timsortPath
    if ($timsortCheck -eq "ok") {
        Write-Host "[自检] 已解除根目录 DLL 安全标记，render_timsort.dll (PE64) 校验通过 √" -ForegroundColor Green
    } else {
        Write-Host "[警告] 游戏目录 render_timsort.dll 缺失或文件头损坏（状态: $timsortCheck）！" -ForegroundColor Yellow
        Write-Host "  · KR-MP 已内置兜底渲染排序，游戏仍可正常启动游玩；建议后续重新完整解压 FL $TargetFlVersion 原包。" -ForegroundColor Yellow
    }

    # Remove obsolete FL 4.1.0 launcher if present
    $OldLauncher = Join-Path $TargetDir "启动联机版_FL4.1.0.bat"
    if (Test-Path -LiteralPath $OldLauncher) { Remove-Item -LiteralPath $OldLauncher -Force -ErrorAction SilentlyContinue }

    # Write folder-local 60 FPS launcher bat
    $LauncherPath = Join-Path $TargetDir "启动联机版_FL8.2.0.bat"
    $LauncherContent = @"
@echo off
cd /d "%~dp0"
start "" "$($ExeItem.Name)" -fps 60
"@
    [System.IO.File]::WriteAllText($LauncherPath, $LauncherContent, (New-Object System.Text.UTF8Encoding($false)))

    # Create Desktop .lnk shortcut
    $ShortcutPath = ""
    if (-not $NoDesktopShortcut) {
        try {
            $ShortcutPath = New-DesktopShortcut -GameDir $TargetDir -ExeFullPath $ExeItem.FullName
        } catch {
            Write-Host "[提示] 桌面快捷方式创建失败（可用目录内 bat 启动）：$($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    $SakuraInstalled = Test-SakuraInstalled
    if ($InstallSakura) {
        if ($SakuraInstalled) {
            Write-Host "[樱花映射] 本机已安装官方 SakuraFrp 启动器。" -ForegroundColor Green
        } else {
            [void](Install-OfficialSakuraLauncher)
        }
    } elseif (-not $Silent -and -not $SkipSakuraPrompt -and -not $SakuraInstalled) {
        Write-Host ""
        Write-Host "[可选] 检测到本机未安装官方樱花映射 (SakuraFrp)：" -ForegroundColor Cyan
        Write-Host "  · 同局域网或只当 2P 队友 -> 不需要装（直接回车跳过）。" -ForegroundColor Gray
        Write-Host "  · 异地远程当 1P 房主 -> 可现在自动从官方源下载并安装（也可进游戏点「樱花助手」一键装）。" -ForegroundColor Gray
        $ans = Read-Host "是否现在从官方源下载并启动 SakuraLauncher 安装程序？(y/N)"
        if ($ans -match "^[Yy]$") {
            [void](Install-OfficialSakuraLauncher)
        }
    }

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host "  [安装成功] 赤羽的王国保卫战联机补丁 KR-MP v$ModVer 已就绪！" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host "  游戏目录  : $TargetDir"
    if ($ShortcutPath) {
        Write-Host "  桌面图标  : $ShortcutPath  (自动锁 60 FPS，无黑框)" -ForegroundColor Cyan
    }
    Write-Host "  目录启动器: $LauncherPath"
    Write-Host "  启动方法  : 双击桌面【王国保卫战联机版 (FL8.2.0)】，进游戏按 F10 开黑！" -ForegroundColor Yellow
    Write-Host "  防骗声明  : 本联机补丁永久免费开源！如付费购买请立刻退款！" -ForegroundColor Yellow
    Write-Host "KR_MP_INSTALL_OK"
    Write-Host "MOD_VERSION=$ModVer"
    Write-Host "TARGET_DIR=$TargetDir"
    Write-Host "SHORTCUT_PATH=$ShortcutPath"
    Write-Host "SAKURA_INSTALLED=$SakuraInstalled"
    if (-not $Silent) {
        Write-Host ""
        $launchNow = Read-Host "现在直接启动联机版游戏吗？(直接回车立即启动，输入 N 仅退出)"
        if ($launchNow -eq "" -or $launchNow -match "^[Yy]$") {
            Start-Process -FilePath $ExeItem.FullName -ArgumentList "-fps 60" -WorkingDirectory $TargetDir
        }
    }
    exit 0
} catch {
    $errMsg = $_.Exception.Message
    Write-Host "[错误] 安装失败: $errMsg" -ForegroundColor Red
    if ($InstallStarted -and $RollbackBak -and (Test-Path -LiteralPath $RollbackBak)) {
        try {
            $tUH = Join-Path $TargetDir "UH.lua"
            $tKrMp = Join-Path $TargetDir "kr_mp"
            if ($HadPrevUH -and (Test-Path -LiteralPath (Join-Path $RollbackBak "UH.lua"))) {
                Copy-Item -LiteralPath (Join-Path $RollbackBak "UH.lua") -Destination $tUH -Force
            } elseif (-not $HadPrevUH -and (Test-Path -LiteralPath $tUH)) {
                Remove-Item -LiteralPath $tUH -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path -LiteralPath $tKrMp -PathType Container) {
                Get-ChildItem -LiteralPath $tKrMp -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne "bin" } | ForEach-Object {
                    Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if ($HadPrevKrMp -and (Test-Path -LiteralPath (Join-Path $RollbackBak "kr_mp"))) {
                Ensure-Dir $tKrMp
                Get-ChildItem -LiteralPath (Join-Path $RollbackBak "kr_mp") -Force -ErrorAction SilentlyContinue | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $tKrMp $_.Name) -Recurse -Force
                }
            } elseif (-not $HadPrevKrMp -and (Test-Path -LiteralPath $tKrMp -PathType Container)) {
                $left = @(Get-ChildItem -LiteralPath $tKrMp -Force -ErrorAction SilentlyContinue)
                if ($left.Count -eq 0) { Remove-Item -LiteralPath $tKrMp -Force -ErrorAction SilentlyContinue }
            }
            Write-Host "[回滚] 已自动恢复目标目录原有文件，未留下半残补丁。" -ForegroundColor Yellow
        } catch {
            Write-Host "[警告] 自动回滚时出现异常: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    exit 1
} finally {
    if ($StageDir -and (Test-Path -LiteralPath $StageDir)) {
        Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($RollbackBak -and (Test-Path -LiteralPath $RollbackBak)) {
        Remove-Item -LiteralPath $RollbackBak -Recurse -Force -ErrorAction SilentlyContinue
    }
}
