param(
    [Parameter(Position = 0)]
    [string]$Code = "",
    [string]$ServerHttp = "",
    [switch]$Local,
    [string]$ReportsDir = "",
    [string]$AdminToken = "",
    [int]$Limit = 20,
    [switch]$Replay,
    [switch]$TraceAroundDesync,
    [int]$Speed = 30,
    [switch]$AutoExit,
    [string]$GameDir = "D:\FL8.2.0"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$FetchedDir = Join-Path $RepoRoot "logs\fetched_reports"
New-Item -ItemType Directory -Force -Path $FetchedDir | Out-Null

# Default cloud report backend (EdgeOne Pages) with -Local fallback to 127.0.0.1:17781
if (-not $ServerHttp) {
    if ($Local) {
        $ServerHttp = "http://127.0.0.1:17781"
    } else {
        $envUrl = $env:KR_MP_REPORT_URL
        if (-not $envUrl) { $envUrl = [Environment]::GetEnvironmentVariable("KR_MP_REPORT_URL", "User") }
        $ServerHttp = if ($envUrl) { $envUrl } else { "https://kr-mp-report-eixhrorj.edgeone.dev" }
    }
}

if (-not $AdminToken) {
    $AdminToken = $env:KR_MP_REPORT_TOKEN
    if (-not $AdminToken) { $AdminToken = [Environment]::GetEnvironmentVariable("KR_MP_REPORT_TOKEN", "User") }
}

# Auth strictly uses Authorization: Bearer header (never passes secrets via URL query string).
function Get-HttpHeaders {
    $h = @{}
    if ($AdminToken) { $h["Authorization"] = "Bearer $AdminToken" }
    return $h
}

function Invoke-HttpGetUtf8([string]$Url) {
    $resp = Invoke-WebRequest -Uri $Url -Headers (Get-HttpHeaders) -TimeoutSec 12 -UseBasicParsing
    if ($resp.RawContentStream -and $resp.RawContentStream.Length -gt 0) {
        $resp.RawContentStream.Position = 0
        $reader = New-Object System.IO.StreamReader($resp.RawContentStream, [System.Text.Encoding]::UTF8, $true)
        try {
            return $reader.ReadToEnd()
        } finally {
            $reader.Dispose()
        }
    }
    return [string]$resp.Content
}

function Find-PythonExe {
    foreach ($cand in @("python", "python3", "py")) {
        $cmd = Get-Command $cand -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return ""
}

function Normalize-TicketCode([string]$raw) {
    $c = $raw.Trim().TrimStart('#').ToUpperInvariant()
    if ($c -match '^[A-Z0-9]{4}$') { $c = "R-$c" }
    return $c
}

function Find-LocalReportDir {
    if ($ReportsDir -and (Test-Path -LiteralPath $ReportsDir)) { return $ReportsDir }
    $candidates = @(
        (Join-Path $RepoRoot "server\reports"),
        (Join-Path $GameDir "server\reports"),
        (Join-Path $GameDir "kr_mp\bin\reports"),
        "C:\Users\Public\KR_MP_Bin\reports"
    )
    foreach ($d in $candidates) {
        if (Test-Path -LiteralPath $d) { return $d }
    }
    return ""
}

function Get-JsonListItems($val) {
    if ($null -eq $val) { return @() }
    if ($val -is [System.Array]) { return $val }
    if ($val -is [string]) { return @($val) }
    if (@($val.PSObject.Properties).Count -eq 0) { return @() }
    return @($val)
}

function Show-ReportSummaryFallback([object]$doc, [string]$savedPath) {
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  KR-MP 报错工单诊断速览 (PowerShell Fallback)" -ForegroundColor Yellow
    Write-Host "============================================================" -ForegroundColor Cyan
    if ($doc.ticket -and $doc.ticket.code) {
        Write-Host "  反馈码   : #$($doc.ticket.code)  (接收时间: $($doc.ticket.received_at))" -ForegroundColor Green
    }
    if ($doc._summary) {
        $sm = $doc._summary
        $tagItems = @(Get-JsonListItems $sm.tags)
        $tagTxt = if ($tagItems.Count -gt 0) { $tagItems -join ", " } else { "无" }
        Write-Host "  自动归因 : $($sm.fingerprint)  [$tagTxt]" -ForegroundColor Cyan
        if ($sm.desync_first_sub) {
            Write-Host "  首分叉域 : $($sm.desync_first_sub)" -ForegroundColor Red
        }
    }
    Write-Host "  本地文件 : $savedPath" -ForegroundColor Gray
    $noteVal = if ($doc.ticket -and $doc.ticket.note) { $doc.ticket.note } elseif ($doc.note) { $doc.note } elseif ($doc.upload -and $doc.upload.note) { $doc.upload.note } else { $doc.user_note }
    if ($noteVal) {
        Write-Host "  玩家备注 : $noteVal" -ForegroundColor Yellow
    }
    Write-Host "  触发原因 : $($doc.reason) | 创建时间: $($doc.created_at)" -ForegroundColor White
    Write-Host "============================================================" -ForegroundColor Cyan
}

function Render-ReportListWithPython([string]$pyExe, [string]$rawListJson, [string]$url) {
    $tmpList = Join-Path $FetchedDir "_last_list.json"
    $tmpPy = Join-Path $FetchedDir ("_render_list_{0}.py" -f $PID)
    $tmpOut = Join-Path $FetchedDir ("_render_list_{0}.txt" -f $PID)
    [System.IO.File]::WriteAllText($tmpList, $rawListJson, (New-Object System.Text.UTF8Encoding($false)))
    $pyCode = @'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
url = sys.argv[2]
out_path = sys.argv[3]
reports = data.get('reports') or []
count = data.get('count', len(reports))
lines = [f'=== 云端报错工单列表 ({url} · 共 {count} 份) ===']
if not reports:
    lines.append('  (暂无报错工单)')
else:
    for r in reports:
        if not isinstance(r, dict):
            continue
        flags = []
        if r.get('has_crash'):
            flags.append('CRASH')
        dt = int(r.get('desync_tick') or 0)
        if dt > 0:
            flags.append(f'DESYNC@{dt}')
        sub = r.get('desync_first_sub') or ''
        if sub:
            flags.append(f'sub={sub}')
        if not flags:
            flags.append(str(r.get('reason') or '?'))
        lvl_idx = int(r.get('level_idx') or 0)
        lvl_name = r.get('level_name') or ''
        lvl_str = f'L{lvl_idx} {lvl_name}'.strip() if lvl_idx > 0 else '大厅'
        ver = r.get('ver') or r.get('mod_ver') or '?'
        arch = r.get('arch') or r.get('os') or ''
        arch_str = f'/{arch}' if arch else ''
        fp = r.get('fingerprint') or ''
        fp_str = f' [{fp}]' if fp else ''
        note = (r.get('note') or '').strip()
        note_str = f' | 备注: {note}' if note else ''
        kb = float(r.get('bytes') or 0) / 1024.0
        code = r.get('code', '?')
        received_at = r.get('received_at', '')
        flags_str = ','.join(flags)
        lines.append(f'  #{code}  [{flags_str}]{fp_str}  v{ver}{arch_str}  {lvl_str}  ({kb:.1f} KB)  {received_at}{note_str}')
with open(out_path, 'w', encoding='utf-8', newline='\n') as out_f:
    out_f.write('\n'.join(lines) + '\n')
'@
    [System.IO.File]::WriteAllText($tmpPy, $pyCode, (New-Object System.Text.UTF8Encoding($false)))
    try {
        & $pyExe $tmpPy $tmpList $url $tmpOut
        $ok = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $tmpOut)
        if ($ok) {
            $rendered = [System.IO.File]::ReadAllLines($tmpOut, [System.Text.Encoding]::UTF8)
            for ($i = 0; $i -lt $rendered.Length; $i++) {
                $color = if ($i -eq 0) { "Cyan" } elseif ($rendered[$i] -match '暂无报错工单') { "Gray" } else { "White" }
                Write-Host $rendered[$i] -ForegroundColor $color
            }
        }
        return $ok
    } finally {
        Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
    }
}

function Extract-ReportReplayMetaWithPython([string]$pyExe, [string]$jsonPath) {
    $tmpPy = Join-Path $FetchedDir ("_extract_meta_{0}.py" -f $PID)
    $pyCode = @'
import json, sys
with open(sys.argv[1], encoding='utf-8', errors='replace') as f:
    doc = json.load(f)
bb = doc.get('blackbox') or {}
cfg = bb.get('cfg') or {}
print(json.dumps({
    'has_cfg': bool(cfg),
    'turn_count': len(bb.get('turns') or []),
    'truncated_tail': bool(bb.get('truncated_tail')),
    'omitted_reason': str(bb.get('omitted_reason') or ''),
}))
'@
    [System.IO.File]::WriteAllText($tmpPy, $pyCode, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $out = & $pyExe $tmpPy $jsonPath 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) {
            return ($out | ConvertFrom-Json)
        }
        return $null
    } finally {
        Remove-Item -LiteralPath $tmpPy -Force -ErrorAction SilentlyContinue
    }
}

$pyExe = Find-PythonExe
$localDir = Find-LocalReportDir

# Mode 1: List recent tickets
if (-not $Code) {
    $listed = $false
    if ($ServerHttp) {
        try {
            $url = "$($ServerHttp.TrimEnd('/'))/reports?limit=$Limit"
            $rawList = Invoke-HttpGetUtf8 $url
            if ($pyExe -and (Render-ReportListWithPython -pyExe $pyExe -rawListJson $rawList -url $url)) {
                $listed = $true
            } else {
                $resp = $rawList | ConvertFrom-Json
                Write-Host "=== 云端报错工单列表 ($url · 共 $($resp.count) 份) ===" -ForegroundColor Cyan
                if (-not $resp.reports -or $resp.reports.Count -eq 0) {
                    Write-Host "  (暂无报错工单)" -ForegroundColor Gray
                } else {
                    foreach ($r in $resp.reports) {
                        $flags = @()
                        if ($r.has_crash) { $flags += "CRASH" }
                        if ($r.desync_tick -gt 0) { $flags += "DESYNC@$($r.desync_tick)" }
                        if ($r.desync_first_sub) { $flags += "sub=$($r.desync_first_sub)" }
                        if ($flags.Count -eq 0) { $flags += $r.reason }
                        $lvlStr = if ($r.level_idx -gt 0) { "L$($r.level_idx) $($r.level_name)" } else { "大厅" }
                        $verStr = if ($r.ver) { $r.ver } else { $r.mod_ver }
                        $fpStr = if ($r.fingerprint) { " [$($r.fingerprint)]" } else { "" }
                        $noteStr = if ($r.note) { " | 备注: $($r.note)" } else { "" }
                        Write-Host ("  #{0}  [{1}]{2}  v{3}  {4}  ({5:N1} KB)  {6}{7}" -f $r.code, ($flags -join ","), $fpStr, $verStr, $lvlStr, ($r.bytes / 1024.0), $r.received_at, $noteStr) -ForegroundColor White
                    }
                }
                $listed = $true
            }
        } catch {
            Write-Host "[提示] HTTP 查询 $ServerHttp 不可达 ($($_.Exception.Message))，尝试扫描本地目录..." -ForegroundColor Yellow
        }
    }
    if (-not $listed) {
        if (-not $localDir) {
            Write-Host "[错误] 未找到本地 reports 目录且无法访问 $ServerHttp。" -ForegroundColor Red
            exit 1
        }
        Write-Host "=== 本地服务端报错工单目录 ($localDir) ===" -ForegroundColor Cyan
        $files = Get-ChildItem -LiteralPath $localDir -Filter "R-*.json" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First $Limit
        if (-not $files) {
            Write-Host "  (暂无报错工单)" -ForegroundColor Gray
        } else {
            foreach ($f in $files) {
                Write-Host ("  {0}  ({1:N1} KB)  {2}" -f $f.Name, ($f.Length / 1024.0), $f.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")) -ForegroundColor White
            }
        }
    }
    Write-Host ""
    Write-Host "用法示例: powershell -ExecutionPolicy Bypass -File tools\fetch_report.ps1 R-4K9A -Replay" -ForegroundColor DarkGray
    exit 0
}

# Mode 2: Fetch & inspect specific ticket code
$normCode = Normalize-TicketCode $Code
if ($normCode -notmatch '^R-[A-Z0-9]{4,6}$') {
    Write-Host "[错误] 反馈码格式无效: $Code（正确示例: R-4K9A 或 #R-4K9A 或 4K9A）" -ForegroundColor Red
    exit 1
}

$rawJson = $null
$savedPath = Join-Path $FetchedDir "$normCode.json"

if ($localDir) {
    $hit = Get-ChildItem -LiteralPath $localDir -Filter "${normCode}_*.json" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($hit) {
        $rawJson = [System.IO.File]::ReadAllText($hit.FullName, [System.Text.Encoding]::UTF8)
        Copy-Item -LiteralPath $hit.FullName -Destination $savedPath -Force
    }
}

if (-not $rawJson -and $ServerHttp) {
    $url = "$($ServerHttp.TrimEnd('/'))/reports/$normCode"
    try {
        $rawJson = Invoke-HttpGetUtf8 $url
        [System.IO.File]::WriteAllText($savedPath, $rawJson, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Host "[错误] 从 $url 拉取工单 #$normCode 失败: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

if (-not $rawJson) {
    Write-Host "[错误] 未找到工单 #$normCode（已查本地目录与 $ServerHttp）。" -ForegroundColor Red
    exit 1
}

# Avoid Windows PS 5.1 ConvertFrom-Json crash on case-insensitive duplicate keys inside slot_snapshot.seen
# (e.g. TOWER_ARCHMAGE vs tower_archmage): inspect & extract replay header via Python first!
$hasBlackboxCfg = $false
$inspectScript = Join-Path $RepoRoot "tools\inspect_report.py"
if ($pyExe -and (Test-Path -LiteralPath $inspectScript)) {
    & $pyExe $inspectScript $savedPath
    $meta = Extract-ReportReplayMetaWithPython -pyExe $pyExe -jsonPath $savedPath
    if ($meta) {
        $hasBlackboxCfg = [bool]$meta.has_cfg
        if ($meta.truncated_tail) {
            Write-Host "[提示] 该工单黑匣子尾部因体积超限已截断（保留了从 Turn 0 起的完整前缀 $($meta.turn_count) 回合）。" -ForegroundColor Yellow
        }
    }
} else {
    try {
        $doc = $rawJson | ConvertFrom-Json
        Show-ReportSummaryFallback -doc $doc -savedPath $savedPath
        $hasBlackboxCfg = ($null -ne $doc.blackbox -and $null -ne $doc.blackbox.cfg)
    } catch {
        Write-Host "[警告] PowerShell 5.1 ConvertFrom-Json 解析失败（常见于 slot_snapshot.seen 大小写重键），请安装 Python 或用 python tools\inspect_report.py `"$savedPath`" 查看。" -ForegroundColor Yellow
        Write-Host "  已保存原始报告: $savedPath" -ForegroundColor Cyan
        $hasBlackboxCfg = ($rawJson -match '"blackbox"\s*:\s*\{' -and $rawJson -match '"cfg"\s*:\s*\{')
    }
}

if ($Replay) {
    if (-not $hasBlackboxCfg) {
        Write-Host "[警告] 该工单不包含可回放对局黑匣子 (blackbox.cfg 缺失)，跳过自动复现。" -ForegroundColor Yellow
        exit 0
    }
    $replayScript = Join-Path $RepoRoot "tools\replay_blackbox.ps1"
    $rpArgs = @("-ExecutionPolicy", "Bypass", "-File", $replayScript, "-ReportPath", $savedPath, "-GameDir", $GameDir, "-Speed", "$Speed")
    if ($TraceAroundDesync) { $rpArgs += "-TraceAroundDesync" }
    if ($AutoExit) { $rpArgs += "-AutoExit" }
    Write-Host ""
    Write-Host ">>> 正在联动 30 倍速黑匣子复现工具..." -ForegroundColor Green
    & powershell @rpArgs
    exit $LASTEXITCODE
}
exit 0
