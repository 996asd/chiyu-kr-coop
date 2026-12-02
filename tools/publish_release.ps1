param(
    [string]$Version = "",
    [string]$Title = "",
    [string]$Body = "",
    [string]$BodyFile = "",
    [switch]$SkipPackage,
    [switch]$SkipGitPush,
    [switch]$SkipChecks,
    [switch]$AllowDirty,
    [switch]$GitHubOnly,
    [switch]$GiteeOnly,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http

$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location $Root

try {
    function Get-EnvToken([string[]]$names) {
        foreach ($n in $names) {
            $v = [Environment]::GetEnvironmentVariable($n, "Process")
            if (-not $v) { $v = [Environment]::GetEnvironmentVariable($n, "User") }
            if ($v -and $v.Trim().Length -gt 0) { return $v.Trim() }
        }
        return ""
    }

    function Parse-RemoteRepo([string]$remoteName) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $url = (& git remote get-url $remoteName 2>$null | Select-Object -First 1)
        } finally {
            $ErrorActionPreference = $prev
        }
        if (-not $url) { return $null }
        $url = $url.Trim()
        if ($url -match "(?:github\.com|gitee\.com)[:/]([^/]+)/([^/\.]+)(?:\.git)?/?$") {
            return [PSCustomObject]@{ Owner = $Matches[1]; Repo = $Matches[2]; Url = $url }
        }
        return $null
    }

    function Invoke-HttpJson(
        [string]$Method,
        [string]$Url,
        [hashtable]$Headers = @{},
        [object]$BodyObj = $null
    ) {
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromSeconds(60)
        try {
            $httpMethod = New-Object System.Net.Http.HttpMethod($Method)
            $req = New-Object System.Net.Http.HttpRequestMessage($httpMethod, $Url)
            $req.Headers.TryAddWithoutValidation("User-Agent", "KR-MP-Release-Bot/1.0") | Out-Null
            foreach ($k in $Headers.Keys) {
                $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) | Out-Null
            }
            if ($null -ne $BodyObj) {
                $json = $BodyObj | ConvertTo-Json -Depth 6 -Compress
                $req.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, "application/json")
            }
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $parsed = $null
            if ($text -and ($text.TrimStart().StartsWith("{") -or $text.TrimStart().StartsWith("["))) {
                try { $parsed = $text | ConvertFrom-Json } catch {}
            }
            return [PSCustomObject]@{
                StatusCode = [int]$resp.StatusCode
                Ok         = $resp.IsSuccessStatusCode
                Body       = $text
                Json       = $parsed
            }
        } finally {
            $client.Dispose()
        }
    }

    function Upload-GitHubAsset([string]$UploadBaseUrl, [string]$Token, [string]$FilePath) {
        $fileName = [System.IO.Path]::GetFileName($FilePath)
        $cleanBase = $UploadBaseUrl -replace "\{.*\}$", ""
        $targetUrl = "${cleanBase}?name=$([Uri]::EscapeDataString($fileName))"

        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromMinutes(5)
        $fs = [System.IO.File]::OpenRead($FilePath)
        try {
            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $targetUrl)
            $req.Headers.TryAddWithoutValidation("User-Agent", "KR-MP-Release-Bot/1.0") | Out-Null
            $req.Headers.TryAddWithoutValidation("Authorization", "Bearer $Token") | Out-Null
            $req.Headers.TryAddWithoutValidation("Accept", "application/vnd.github+json") | Out-Null
            $req.Headers.TryAddWithoutValidation("X-GitHub-Api-Version", "2022-11-28") | Out-Null
            $content = New-Object System.Net.Http.StreamContent($fs)
            $mime = if ($fileName.EndsWith(".zip")) { "application/zip" } else { "application/octet-stream" }
            $content.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue($mime)
            $req.Content = $content

            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) {
                throw "GitHub 附件上传失败 [$fileName] (HTTP $([int]$resp.StatusCode)): $text"
            }
            return ($text | ConvertFrom-Json)
        } finally {
            $fs.Dispose()
            $client.Dispose()
        }
    }

    function Upload-GiteeAsset([string]$Owner, [string]$Repo, [string]$ReleaseId, [string]$Token, [string]$FilePath) {
        $fileName = [System.IO.Path]::GetFileName($FilePath)
        $encTok = [Uri]::EscapeDataString($Token)
        $targetUrl = "https://gitee.com/api/v5/repos/$Owner/$Repo/releases/$ReleaseId/attach_files?access_token=$encTok"

        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromMinutes(5)
        $fs = [System.IO.File]::OpenRead($FilePath)
        $multipart = New-Object System.Net.Http.MultipartFormDataContent
        try {
            $fileContent = New-Object System.Net.Http.StreamContent($fs)
            $mime = if ($fileName.EndsWith(".zip")) { "application/zip" } else { "application/octet-stream" }
            $fileContent.Headers.ContentType = New-Object System.Net.Http.Headers.MediaTypeHeaderValue($mime)
            $multipart.Add($fileContent, "file", $fileName)

            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $targetUrl)
            $req.Headers.TryAddWithoutValidation("User-Agent", "KR-MP-Release-Bot/1.0") | Out-Null
            $req.Headers.TryAddWithoutValidation("Authorization", "Bearer $Token") | Out-Null
            $req.Content = $multipart

            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) {
                throw "Gitee 附件上传失败 [$fileName] (HTTP $([int]$resp.StatusCode)): $text"
            }
            return ($text | ConvertFrom-Json)
        } finally {
            $multipart.Dispose()
            $fs.Dispose()
            $client.Dispose()
        }
    }

    # --- 1. Load version & notes ---
    $verObj = Get-Content -LiteralPath (Join-Path $Root "version.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $Version) { $Version = [string]$verObj.version }
    $Tag = if ($Version.StartsWith("v")) { $Version } else { "v$Version" }
    $VerNum = $Tag.TrimStart("v")

    if (-not $Title) {
        $Title = "$Tag 赤羽的王国保卫战联机器 (FL 8.2.0)"
    }
    if ($BodyFile -and (Test-Path -LiteralPath $BodyFile)) {
        $Body = Get-Content -LiteralPath $BodyFile -Raw -Encoding UTF8
    }

    function Resolve-ToolExe([string[]]$CmdNames, [string[]]$FallbackPaths = @()) {
        foreach ($p in $FallbackPaths) {
            if ($p -and (Test-Path -LiteralPath $p)) { return $p }
        }
        foreach ($n in $CmdNames) {
            $c = Get-Command $n -ErrorAction SilentlyContinue
            if ($c -and $c.Source) { return $c.Source }
        }
        return $null
    }

    function Ensure-LocalGitTag([string]$TagName) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & git rev-parse -q --verify "refs/tags/$TagName" *> $null
            $exists = ($LASTEXITCODE -eq 0)
        } finally {
            $ErrorActionPreference = $prev
        }
        if (-not $exists) {
            Write-Host "  本地尚未创建标签 $TagName，正在基于 HEAD 创建..." -ForegroundColor Yellow
            & git tag $TagName
            if ($LASTEXITCODE -ne 0) { throw "创建本地标签 $TagName 失败" }
        }
    }

    function Invoke-ReleasePreflightGate([string]$RootDir, [object]$VerMeta, [bool]$AllowDirtyTree) {
        Write-Host ""
        Write-Host ">>> [预检] 正在执行 Release Pre-flight Gate..." -ForegroundColor Cyan

        # Gate 1: Git clean working tree check (unless -AllowDirty)
        if (-not $AllowDirtyTree) {
            Write-Host "  [1/6] 检查 Git 工作区洁净度 (git status --porcelain)..." -ForegroundColor Gray
            $prev = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $dirtyLines = @(& git status --porcelain)
                $gitRc = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prev
            }
            if ($gitRc -ne 0) { throw "git status 执行失败 (exit=$gitRc)" }
            if ($dirtyLines.Count -gt 0) {
                Write-Host "  [FAIL] 检测到未提交或未追踪的文件：" -ForegroundColor Red
                foreach ($dl in $dirtyLines) {
                    Write-Host "    $dl" -ForegroundColor Yellow
                }
                throw "发版拦停：Git 工作区不洁净！请先提交全部改动（含 manifest.json / version.json），或显式传入 -AllowDirty 跳过。"
            }
            Write-Host "  [OK] Git 工作区洁净 √" -ForegroundColor Green
        } else {
            Write-Host "  [1/6] 已传入 -AllowDirty，跳过 Git 工作区洁净检查。" -ForegroundColor Yellow
        }

        $pyExe = Resolve-ToolExe @("python", "python3")
        if (-not $pyExe) { throw "发版预检失败：未找到 python / python3 命令！" }
        $goExe = Resolve-ToolExe @("go") @("C:\Program Files\Go\bin\go.exe")
        if (-not $goExe) { throw "发版预检失败：未找到 Go 工具链！" }
        $nodeExe = Resolve-ToolExe @("node")
        if (-not $nodeExe) { throw "发版预检失败：未找到 Node.js 工具链！" }

        # Gate 2: Static constitution lint + version/protocol consistency + manifest SHA-256
        Write-Host "  [2/6] 运行静态宪法检查与清单校验 (tools/lint_krmp.py --check-manifest)..." -ForegroundColor Gray
        & $pyExe (Join-Path $RootDir "tools\lint_krmp.py") --check-manifest
        if ($LASTEXITCODE -ne 0) { throw "发版拦停：lint_krmp.py 静态检查或清单校验失败！" }

        # Gate 3: Full LuaJIT unit tests
        Write-Host "  [3/6] 运行全量 LuaJIT 单元测试 (tools/run_unit_tests.py --no-lint)..." -ForegroundColor Gray
        & $pyExe (Join-Path $RootDir "tools\run_unit_tests.py") --no-lint
        if ($LASTEXITCODE -ne 0) { throw "发版拦停：LuaJIT 单元测试未全部通过！" }

        # Gate 4: Go server vet + test
        Write-Host "  [4/6] 运行 Go 服务端 vet 与单元测试 (server/: go vet & go test)..." -ForegroundColor Gray
        Push-Location (Join-Path $RootDir "server")
        try {
            & $goExe vet ./...
            if ($LASTEXITCODE -ne 0) { throw "发版拦停：server go vet ./... 失败！" }
            & $goExe test ./...
            if ($LASTEXITCODE -ne 0) { throw "发版拦停：server go test ./... 失败！" }
        } finally {
            Pop-Location
        }
        Write-Host "  [OK] Go 服务端测试通过 √" -ForegroundColor Green

        # Gate 5: EdgeOne cloud report Node tests
        Write-Host "  [5/6] 运行 EdgeOne 云端报错单测 (tests/verify_cloud_report_edgeone.mjs)..." -ForegroundColor Gray
        & $nodeExe (Join-Path $RootDir "tests\verify_cloud_report_edgeone.mjs")
        if ($LASTEXITCODE -ne 0) { throw "发版拦停：verify_cloud_report_edgeone.mjs 失败！" }

        # Gate 6: Go server binaries freshness & version.json SHA-256 verification
        Write-Host "  [6/6] 检查 Go 服务端二进制新鲜度与哈希一致性..." -ForegroundColor Gray
        $winBin = Join-Path $RootDir "server\kr-mp-server.exe"
        $linBin = Join-Path $RootDir "server\kr-mp-server-linux-amd64"
        $needRebuild = (-not (Test-Path -LiteralPath $winBin)) -or (-not (Test-Path -LiteralPath $linBin))
        if (-not $needRebuild) {
            $goSrcs = @(Get-ChildItem -LiteralPath (Join-Path $RootDir "server") -Filter "*.go" -File | Where-Object { $_.Name -notlike "*_test.go" })
            $goMod = Join-Path $RootDir "server\go.mod"
            if (Test-Path -LiteralPath $goMod) { $goSrcs += (Get-Item -LiteralPath $goMod) }
            $newestGo = ($goSrcs | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
            if ($newestGo) {
                $winTs = (Get-Item -LiteralPath $winBin).LastWriteTimeUtc
                $linTs = (Get-Item -LiteralPath $linBin).LastWriteTimeUtc
                if ($newestGo.LastWriteTimeUtc -gt $winTs -or $newestGo.LastWriteTimeUtc -gt $linTs) {
                    Write-Host "  [重编] server/$($newestGo.Name) 新于现有服务端二进制，正在自动重编..." -ForegroundColor Yellow
                    $needRebuild = $true
                }
            }
        } else {
            Write-Host "  [重编] 缺少 Windows/Linux 服务端二进制，正在自动编译..." -ForegroundColor Yellow
        }
        if ($needRebuild) {
            & powershell -ExecutionPolicy Bypass -File (Join-Path $RootDir "tools\build_server.ps1") -Linux
            if ($LASTEXITCODE -ne 0) { throw "发版拦停：自动重编 Go 服务端失败！" }
        }

        if ($VerMeta.server_win_sha256) {
            $actualWinSha = (Get-FileHash -LiteralPath $winBin -Algorithm SHA256).Hash.ToUpperInvariant()
            $wantWinSha = ([string]$VerMeta.server_win_sha256).ToUpperInvariant()
            if ($actualWinSha -ne $wantWinSha) {
                $winSz = (Get-Item -LiteralPath $winBin).Length
                throw "发版拦停：server/kr-mp-server.exe SHA-256 与 version.json 不一致！`n  version.json: $wantWinSha`n  实际产物    : $actualWinSha (size=$winSz)`n请先更新 version.json 并提交后再发版。"
            }
        }
        if ($VerMeta.server_linux_sha256) {
            $actualLinSha = (Get-FileHash -LiteralPath $linBin -Algorithm SHA256).Hash.ToUpperInvariant()
            $wantLinSha = ([string]$VerMeta.server_linux_sha256).ToUpperInvariant()
            if ($actualLinSha -ne $wantLinSha) {
                $linSz = (Get-Item -LiteralPath $linBin).Length
                throw "发版拦停：server/kr-mp-server-linux-amd64 SHA-256 与 version.json 不一致！`n  version.json: $wantLinSha`n  实际产物    : $actualLinSha (size=$linSz)`n请先更新 version.json 并提交后再发版。"
            }
        }
        Write-Host "  [OK] 服务端二进制新鲜度与 SHA-256 校验通过 √" -ForegroundColor Green
        Write-Host ">>> [预检 √] Release Pre-flight Gate 全部通过！" -ForegroundColor Green
    }

    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  KR-MP 官方 API 双平台自动发版工具 ($Tag)" -ForegroundColor Yellow
    Write-Host "============================================================" -ForegroundColor Cyan

    # --- 1.5 Release Pre-flight Gate ---
    if (-not $SkipChecks) {
        Invoke-ReleasePreflightGate -RootDir $Root -VerMeta $verObj -AllowDirtyTree:$AllowDirty.IsPresent
    } else {
        Write-Host "[警告] 已显式传入 -SkipChecks，跳过 Release Pre-flight Gate（仅限维护者紧急发版）！" -ForegroundColor Yellow
    }

    # --- 2. Build/verify dist zips ---
    $ClientZip = Join-Path $Root "dist\KR-MP-FL8.2.0-$Tag-client-patch.zip"
    $FullZip   = Join-Path $Root "dist\KR-MP-FL8.2.0-$Tag-full-and-server.zip"
    if (-not $SkipPackage -or -not (Test-Path -LiteralPath $ClientZip) -or -not (Test-Path -LiteralPath $FullZip)) {
        Write-Host "[打包] 正在生成 $Tag 双份发行压缩包..." -ForegroundColor Cyan
        $pkgArgs = @("-ExecutionPolicy", "Bypass", "-File", (Join-Path $Root "tools\package_release.ps1"), "-Version", $VerNum)
        if (-not $SkipChecks) {
            $pkgArgs += "-SkipGenerateManifest"
        }
        & powershell @pkgArgs
        if ($LASTEXITCODE -ne 0) { throw "package_release.ps1 失败" }
    }
    $Assets = @($ClientZip, $FullZip)
    $WinSrvBin   = Join-Path $Root "server\kr-mp-server.exe"
    $LinuxSrvBin = Join-Path $Root "server\kr-mp-server-linux-amd64"
    if (Test-Path -LiteralPath $WinSrvBin)   { $Assets += $WinSrvBin }
    if (Test-Path -LiteralPath $LinuxSrvBin) { $Assets += $LinuxSrvBin }
    foreach ($a in $Assets) {
        if (-not (Test-Path -LiteralPath $a)) { throw "未找到发布压缩包: $a" }
        Write-Host ("  [资产] {0} ({1:N1} KB)" -f (Split-Path -Leaf $a), ((Get-Item -LiteralPath $a).Length / 1KB)) -ForegroundColor Gray
    }

    if (-not $Body) {
        $clientZipKb = [Math]::Round(((Get-Item -LiteralPath $ClientZip).Length / 1KB))
        $Body = @"
> **新手下载必看（别下错了！）**
> - **99% 普通玩家只下载第 1 个**：``KR-MP-FL8.2.0-$Tag-client-patch.zip``（约 $clientZipKb KB）→ **先右键全部解压缩到桌面** → 双击 ``一键安装联机补丁.bat`` 即可！
> - **不要单独下载下方的 ``kr-mp-server.exe`` / ``kr-mp-server-linux-amd64``**，那是给游戏内「一键自建公网服」和云服务器脚本自动拉取校验用的程序。
> - **本 MOD 永久免费开源**（仅适配 Windows PC 同人改版 **FL 8.2.0**，不支持 Steam 原版）；如在闲鱼/网盘付费购买请立刻退款！

## $Tag 更新说明

$($verObj.notes)

### 附件清单说明
- ``KR-MP-FL8.2.0-$Tag-client-patch.zip``：**普通玩家双排首选**（轻量化客户端补丁，解压后双击 ``一键安装联机补丁.bat``，支持游戏内一键自动拉取独立版 frpc / 中继服）。
- ``KR-MP-FL8.2.0-$Tag-full-and-server.zip``：离线完整包（额外打包了 Windows / Linux Go 公网中继服，适合断网环境或手搭服务端）。
- ``kr-mp-server.exe`` / ``kr-mp-server-linux-amd64``：供游戏内一键开服助手与 Linux 云服 1 行部署脚本自动下载校验的独立服务端文件（普通玩家无需手动下载）。
"@
    }

    # --- 3. Resolve targets & tokens ---
    $doGitHub = -not $GiteeOnly
    $doGitee  = -not $GitHubOnly
    $ghInfo = if ($doGitHub) { Parse-RemoteRepo "github" } else { $null }
    $geInfo = if ($doGitee)  { Parse-RemoteRepo "gitee" }  else { $null }

    $ghToken = Get-EnvToken @("KR_MP_GITHUB_TOKEN", "GITHUB_TOKEN")
    $geToken = Get-EnvToken @("KR_MP_GITEE_TOKEN", "GITEE_TOKEN")

    if ($DryRun) {
        Write-Host ""
        Write-Host "[DryRun] 本地预检结果：" -ForegroundColor Yellow
        Write-Host "  Tag      : $Tag"
        Write-Host "  Title    : $Title"
        Write-Host "  GitHub   : $(if ($ghInfo) { "$($ghInfo.Owner)/$($ghInfo.Repo)" } else { '未配置' }) | Token=$(if ($ghToken) { '已配置' } else { '未配置' })"
        Write-Host "  Gitee    : $(if ($geInfo) { "$($geInfo.Owner)/$($geInfo.Repo)" } else { '未配置' }) | Token=$(if ($geToken) { '已配置' } else { '未配置' })"
        Write-Host "  Assets   : $($Assets.Count) 个 zip 就绪"
        exit 0
    }

    $publishedUrls = @()

    # --- 4. Publish GitHub Release via Official REST API ---
    if ($doGitHub) {
        if (-not $ghInfo) {
            Write-Host "[跳过] 未配置 github 远端仓库。" -ForegroundColor Yellow
        } elseif (-not $ghToken) {
            Write-Host "[跳过] 未检测到 KR_MP_GITHUB_TOKEN / GITHUB_TOKEN，请先运行【配置API发版令牌.bat】。" -ForegroundColor Yellow
        } else {
            Write-Host ""
            Write-Host ">>> [GitHub] $($ghInfo.Owner)/$($ghInfo.Repo) ($Tag)" -ForegroundColor Cyan
            if (-not $SkipGitPush) {
                Ensure-LocalGitTag $Tag
                Write-Host "  推送 main 分支与显式标签 refs/tags/$Tag 到 GitHub..." -ForegroundColor Gray
                & git push github main "refs/tags/$Tag"
                if ($LASTEXITCODE -ne 0) { throw "git push github 失败" }
            }

            $ghHeaders = @{
                "Authorization"        = "Bearer $ghToken"
                "Accept"               = "application/vnd.github+json"
                "X-GitHub-Api-Version" = "2022-11-28"
            }
            $baseApi = "https://api.github.com/repos/$($ghInfo.Owner)/$($ghInfo.Repo)"
            $getRes = Invoke-HttpJson -Method "GET" -Url "$baseApi/releases/tags/$Tag" -Headers $ghHeaders
            $rel = $null

            if ($getRes.Ok -and $getRes.Json) {
                $relId = $getRes.Json.id
                Write-Host "  已存在 GitHub Release (id=$relId)，更新标题与说明..." -ForegroundColor Yellow
                $upd = Invoke-HttpJson -Method "PATCH" -Url "$baseApi/releases/$relId" -Headers $ghHeaders -BodyObj @{
                    name = $Title
                    body = $Body
                }
                if (-not $upd.Ok) { throw "更新 GitHub Release 失败: $($upd.Body)" }
                $rel = $upd.Json
            } else {
                Write-Host "  创建 GitHub Release $Tag..." -ForegroundColor Gray
                $crt = Invoke-HttpJson -Method "POST" -Url "$baseApi/releases" -Headers $ghHeaders -BodyObj @{
                    tag_name         = $Tag
                    target_commitish = "main"
                    name             = $Title
                    body             = $Body
                    draft            = $false
                    prerelease       = $false
                }
                if (-not $crt.Ok) { throw "创建 GitHub Release 失败 (HTTP $($crt.StatusCode)): $($crt.Body)" }
                $rel = $crt.Json
            }

            # Remove stale same-name assets before uploading fresh ones
            if ($rel.assets) {
                foreach ($a in $Assets) {
                    $fn = Split-Path -Leaf $a
                    foreach ($old in $rel.assets) {
                        if ($old.name -eq $fn) {
                            Write-Host "  清理旧 GitHub 附件: $fn (id=$($old.id))" -ForegroundColor DarkGray
                            Invoke-HttpJson -Method "DELETE" -Url "$baseApi/releases/assets/$($old.id)" -Headers $ghHeaders | Out-Null
                        }
                    }
                }
            }

            foreach ($a in $Assets) {
                $fn = Split-Path -Leaf $a
                Write-Host "  上传 GitHub 附件: $fn ..." -ForegroundColor Gray
                $up = Upload-GitHubAsset -UploadBaseUrl $rel.upload_url -Token $ghToken -FilePath $a
                Write-Host "  [OK] $($up.browser_download_url)" -ForegroundColor Green
            }
            $publishedUrls += "GitHub: $($rel.html_url)"
        }
    }

    # --- 5. Publish Gitee Release via Official V5 REST API ---
    if ($doGitee) {
        if (-not $geInfo) {
            Write-Host "[跳过] 未配置 gitee 远端仓库。" -ForegroundColor Yellow
        } elseif (-not $geToken) {
            Write-Host "[跳过] 未检测到 KR_MP_GITEE_TOKEN / GITEE_TOKEN，请先运行【配置API发版令牌.bat】。" -ForegroundColor Yellow
        } else {
            Write-Host ""
            Write-Host ">>> [Gitee] $($geInfo.Owner)/$($geInfo.Repo) ($Tag)" -ForegroundColor Cyan
            if (-not $SkipGitPush) {
                Ensure-LocalGitTag $Tag
                Write-Host "  推送 main 分支与显式标签 refs/tags/$Tag 到 Gitee..." -ForegroundColor Gray
                & git push gitee main "refs/tags/$Tag"
                if ($LASTEXITCODE -ne 0) { throw "git push gitee 失败（请先运行 配置API发版令牌.bat 保存 Gitee 凭据）" }
            }

            $geBase = "https://gitee.com/api/v5/repos/$($geInfo.Owner)/$($geInfo.Repo)"
            $encTok = [Uri]::EscapeDataString($geToken)
            $getRes = Invoke-HttpJson -Method "GET" -Url "$geBase/releases/tags/${Tag}?access_token=$encTok"
            $relId = $null

            if ($getRes.Ok -and $getRes.Json -and $getRes.Json.id) {
                $relId = [string]$getRes.Json.id
                Write-Host "  已存在 Gitee Release (id=$relId)，更新标题与说明..." -ForegroundColor Yellow
                $upd = Invoke-HttpJson -Method "PATCH" -Url "$geBase/releases/$relId" -BodyObj @{
                    access_token = $geToken
                    tag_name     = $Tag
                    name         = $Title
                    body         = $Body
                    prerelease   = $false
                }
                if (-not $upd.Ok) { throw "更新 Gitee Release 失败 (HTTP $($upd.StatusCode)): $($upd.Body)" }
            } else {
                Write-Host "  创建 Gitee Release $Tag..." -ForegroundColor Gray
                $crt = Invoke-HttpJson -Method "POST" -Url "$geBase/releases" -BodyObj @{
                    access_token     = $geToken
                    tag_name         = $Tag
                    name             = $Title
                    body             = $Body
                    target_commitish = "main"
                    prerelease       = $false
                }
                if (-not $crt.Ok -or -not $crt.Json.id) {
                    throw "创建 Gitee Release 失败 (HTTP $($crt.StatusCode)): $($crt.Body)"
                }
                $relId = [string]$crt.Json.id
            }

            # List & delete duplicate attachments if re-publishing same tag
            $attRes = Invoke-HttpJson -Method "GET" -Url "$geBase/releases/$relId/attach_files?access_token=$encTok"
            if ($attRes.Ok -and $attRes.Json) {
                foreach ($a in $Assets) {
                    $fn = Split-Path -Leaf $a
                    foreach ($old in $attRes.Json) {
                        if ($old.name -eq $fn -and $old.id) {
                            Write-Host "  清理旧 Gitee 附件: $fn (id=$($old.id))" -ForegroundColor DarkGray
                            Invoke-HttpJson -Method "DELETE" -Url "$geBase/releases/$relId/attach_files/$($old.id)?access_token=$encTok" | Out-Null
                        }
                    }
                }
            }

            foreach ($a in $Assets) {
                $fn = Split-Path -Leaf $a
                Write-Host "  上传 Gitee 附件: $fn ..." -ForegroundColor Gray
                $up = Upload-GiteeAsset -Owner $geInfo.Owner -Repo $geInfo.Repo -ReleaseId $relId -Token $geToken -FilePath $a
                Write-Host "  [OK] $($up.browser_download_url)" -ForegroundColor Green
            }
            $publishedUrls += "Gitee : https://gitee.com/$($geInfo.Owner)/$($geInfo.Repo)/releases/tag/$Tag"
        }
    }

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    if ($publishedUrls.Count -gt 0) {
        Write-Host "[完成] 官方 API 发版成功（全程零浏览器弹窗）：" -ForegroundColor Green
        foreach ($u in $publishedUrls) { Write-Host "  $u" -ForegroundColor Cyan }
    } else {
        Write-Host "[提示] 未发布到任何平台，请先运行【配置API发版令牌.bat】配置令牌。" -ForegroundColor Yellow
    }
    Write-Host "============================================================" -ForegroundColor Cyan
} finally {
    Pop-Location
}
