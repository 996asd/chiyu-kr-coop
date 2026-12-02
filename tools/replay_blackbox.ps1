param(
    [string]$ReportPath = "",
    [string]$ReportPath2 = "",
    [string]$GameDir = "D:\FL8.2.0",
    [int]$PlayerPid = 0,
    [int]$Speed = 30,
    [int]$StopTick = 0,
    [switch]$TraceAroundDesync,
    [string]$BisectWindow = "",
    [string]$BatchDir = "",
    [switch]$AutoExit,
    [int]$TimeoutSec = 180
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

function Read-BlackboxMeta {
    param([string]$Path)
    $metaJson = $null
    try {
        $pyCode = @'
import json, sys
doc = json.load(open(sys.argv[1], encoding='utf-8'))
bb = doc.get('blackbox') or {}
cfg = bb.get('cfg') or {}
m = doc.get('match') or {}
ds = m.get('desync') or {}
env = doc.get('env') or {}
print(json.dumps({
    'has_cfg': bool(cfg),
    'level_idx': cfg.get('level_idx', 0) or 0,
    'seed': cfg.get('seed', 0) or 0,
    'turn_count': len(bb.get('turns') or []),
    'desync_tick': ds.get('tick', 0) or 0,
    'local_hash': ds.get('local_hash', '') or '',
    'remote_hash': ds.get('remote_hash', '') or '',
    'pid': m.get('pid', 0) or 0,
    'last_tick': m.get('last_tick', 0) or 0,
    'mod_version': env.get('mod_version', '?') or '?',
}))
'@
        $metaJson = & python -c $pyCode $Path 2>$null
    } catch {}

    if ($metaJson) {
        return ($metaJson | ConvertFrom-Json)
    }
    $rawJson = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $doc = $rawJson | ConvertFrom-Json
    $hasCfg = ($null -ne $doc.blackbox -and $null -ne $doc.blackbox.cfg)
    return [pscustomobject]@{
        has_cfg     = $hasCfg
        level_idx   = if ($hasCfg) { [int]$doc.blackbox.cfg.level_idx } else { 0 }
        seed        = if ($hasCfg) { $doc.blackbox.cfg.seed } else { 0 }
        turn_count  = if ($hasCfg -and $doc.blackbox.turns) { $doc.blackbox.turns.Count } else { 0 }
        desync_tick = if ($doc.match -and $doc.match.desync -and $doc.match.desync.tick) { [int]$doc.match.desync.tick } else { 0 }
        local_hash  = if ($doc.match -and $doc.match.desync) { "$($doc.match.desync.local_hash)" } else { "" }
        remote_hash = if ($doc.match -and $doc.match.desync) { "$($doc.match.desync.remote_hash)" } else { "" }
        pid         = if ($doc.match -and $doc.match.pid) { [int]$doc.match.pid } else { 0 }
        last_tick   = if ($doc.match -and $doc.match.last_tick) { [int]$doc.match.last_tick } else { 0 }
        mod_version = if ($doc.env -and $doc.env.mod_version) { "$($doc.env.mod_version)" } else { "?" }
    }
}

function Resolve-BisectSpec {
    param([string]$RawSpec, [int]$DesyncTick)
    if (-not $RawSpec) { return $null }
    $trim = $RawSpec.Trim()
    if ($trim -ieq "auto") {
        if ($DesyncTick -le 0) { return $null }
        $s = [Math]::Max(1, $DesyncTick - 30)
        return [pscustomobject]@{ Spec = "${s}:${DesyncTick}"; Start = $s; End = $DesyncTick }
    }
    if ($trim -match "^(\d+)\s*:\s*(\d+)$") {
        $s = [int]$Matches[1]
        $e = [int]$Matches[2]
        if ($s -gt 0 -and $e -ge $s) {
            return [pscustomobject]@{ Spec = "${s}:${e}"; Start = $s; End = $e }
        }
    }
    Write-Host "[错误] 无效的 -BisectWindow 参数 '$RawSpec'，请使用 'start:end'（如 '8760:8790'）或 'auto'！" -ForegroundColor Red
    exit 1
}

function Invoke-BlackboxProcess {
    param(
        [string]$ExePath,
        [string]$WorkDir,
        [string]$ReportFile,
        [int]$TargetPid,
        [int]$ReplaySpeed,
        [int]$MaxTick,
        [string]$LogFile,
        [string]$HashLogFile,
        [bool]$WaitAutoExit,
        [int]$MaxWaitSec,
        [int]$TraceFrom = 0,
        [int]$TraceTo = 0,
        [string]$BisectSpec = ""
    )
    Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $HashLogFile -Force -ErrorAction SilentlyContinue

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.WorkingDirectory = $WorkDir
    $psi.UseShellExecute = $false
    $psi.Arguments = "-windowed -width 920 -height 540 -fps 60 -screen slots"
    $psi.EnvironmentVariables["KR_MP_BLACKBOX_FILE"] = $ReportFile
    $psi.EnvironmentVariables["KR_MP_BLACKBOX_PID"] = "$TargetPid"
    $psi.EnvironmentVariables["KR_MP_BLACKBOX_SPEED"] = "$ReplaySpeed"
    $psi.EnvironmentVariables["KR_MP_LOG_FILE"] = $LogFile
    $psi.EnvironmentVariables["KR_MP_HASH_LOG_FILE"] = $HashLogFile
    if ($MaxTick -gt 0) {
        $psi.EnvironmentVariables["KR_MP_BLACKBOX_STOP_TICK"] = "$MaxTick"
    }
    if ($WaitAutoExit) {
        $psi.EnvironmentVariables["KR_MP_BLACKBOX_AUTO_EXIT"] = "1"
    }
    if ($TraceFrom -gt 0 -and $TraceTo -ge $TraceFrom) {
        $psi.EnvironmentVariables["KR_MP_TRACE_TICK_FROM"] = "$TraceFrom"
        $psi.EnvironmentVariables["KR_MP_TRACE_TICK_TO"] = "$TraceTo"
        $psi.EnvironmentVariables["KR_MP_TRACE_ENTITIES"] = "1"
    }
    if ($BisectSpec) {
        $psi.EnvironmentVariables["KR_MP_BISECT_WINDOW"] = $BisectSpec
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $WaitAutoExit) {
        return [pscustomobject]@{ Launched = $true; Passed = $true; Reason = "interactive"; ElapsedSec = 0 }
    }

    $finished = $proc.WaitForExit($MaxWaitSec * 1000)
    $sw.Stop()
    if (-not $finished) {
        try { $proc.Kill() } catch {}
        return [pscustomobject]@{
            Launched = $true; Passed = $false; TimedOut = $true; Reason = "timeout (${MaxWaitSec}s)"
            DoneLine = ""; DiffCount = 0; MatchedCount = 0; Tick = 0; ElapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
        }
    }

    $doneLine = ""
    $diffLines = @()
    $crashLine = ""
    $matched = 0
    $diffs = 0
    $endTick = 0
    if (Test-Path -LiteralPath $LogFile) {
        $lines = Get-Content -LiteralPath $LogFile -Encoding UTF8
        $doneLine = ($lines | Where-Object { $_ -match "BLACKBOX_REPLAY_COMPLETE" } | Select-Object -Last 1)
        $diffLines = @($lines | Where-Object { $_ -match "BLACKBOX HASH DIFF" })
        $crashLine = ($lines | Where-Object { $_ -match "LUA CRASH|BLACKBOX.*FAILED" } | Select-Object -First 1)
        if ($doneLine -match "tick=(\d+).*matched=(\d+).*diffs=(\d+)") {
            $endTick = [int]$Matches[1]
            $matched = [int]$Matches[2]
            $diffs = [int]$Matches[3]
        }
    }
    $ok = ($null -ne $doneLine -and $doneLine -ne "" -and $diffs -eq 0 -and $diffLines.Count -eq 0 -and -not $crashLine)
    $reason = if ($ok) { "OK" }
        elseif ($crashLine) { "crash: $crashLine" }
        elseif (-not $doneLine) { "missing BLACKBOX_REPLAY_COMPLETE" }
        else { "hash diffs=$diffs" }

    return [pscustomobject]@{
        Launched = $true; Passed = $ok; TimedOut = $false; Reason = $reason
        DoneLine = "$doneLine"; DiffLines = $diffLines; DiffCount = $diffs
        MatchedCount = $matched; Tick = $endTick; ElapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

function Compare-BisectLogs {
    param([string]$LogA, [string]$LogB, [string]$LabelA = "P1", [string]$LabelB = "P2")
    $pyCmp = @'
import re, sys

RE_BISECT = re.compile(
    r'\[BISECT\]\s+tick=(\d+)\s+step=(\d+)\s+sys=(\S+)\s+hash=([0-9A-Fa-f]+)\s+'
    r'econ=([0-9A-Fa-f-]+)\s+hero=([0-9A-Fa-f-]+)\s+tower=([0-9A-Fa-f-]+)\s+'
    r'ally=([0-9A-Fa-f-]+)\s+enemy=([0-9A-Fa-f-]+)\s+proj=([0-9A-Fa-f-]+)\s+'
    r'rng=(\d+)\s+rng_s=([0-9A-Fa-f]+)\s+ents=(\d+)\s+gold=(-?\d+)\s+hp=(-?\d+)'
)
RE_ENTS = re.compile(r'\[BISECT_ENTS\]\s+tick=(\d+)\s+(.*)$')
RE_TOK = re.compile(r'#\d+:[^,\[\]\(\)]+(?:\([^)]*\))?')

def parse_log(path):
    steps = []
    ents = {}
    with open(path, encoding='utf-8', errors='replace') as fh:
        for line in fh:
            m = RE_BISECT.search(line)
            if m:
                steps.append({
                    'tick': int(m.group(1)), 'step': int(m.group(2)), 'sys': m.group(3),
                    'hash': m.group(4),
                    'sub': {
                        'econ': m.group(5), 'hero': m.group(6), 'tower': m.group(7),
                        'ally': m.group(8), 'enemy': m.group(9), 'proj': m.group(10),
                    },
                    'rng': int(m.group(11)), 'rng_s': m.group(12),
                    'ents': int(m.group(13)), 'gold': int(m.group(14)), 'hp': int(m.group(15)),
                })
                continue
            me = RE_ENTS.search(line)
            if me:
                ents[int(me.group(1))] = me.group(2).strip()
    return steps, ents

a_steps, a_ents = parse_log(sys.argv[1])
b_steps, b_ents = parse_log(sys.argv[2])
la, lb = sys.argv[3], sys.argv[4]

if not a_steps or not b_steps:
    print(f'[BISECT WARN] Missing [BISECT] samples ({la}={len(a_steps)}, {lb}={len(b_steps)}).')
    sys.exit(4)

map_a = {(x['tick'], x['step']): x for x in a_steps}
map_b = {(x['tick'], x['step']): x for x in b_steps}
keys = sorted(set(map_a.keys()) & set(map_b.keys()))
if not keys:
    print(f'[BISECT WARN] No overlapping (tick, step) samples between {la} and {lb}.')
    sys.exit(4)

first_diff = None
for k in keys:
    xa, xb = map_a[k], map_b[k]
    fields = []
    for f in ('hash', 'rng', 'rng_s', 'ents', 'gold', 'hp'):
        if xa[f] != xb[f]:
            fields.append(f'{f}({xa[f]}!={xb[f]})')
    diff_subs = [sk for sk in ('econ', 'hero', 'tower', 'ally', 'enemy', 'proj') if xa['sub'][sk] != xb['sub'][sk]]
    if fields or diff_subs:
        first_diff = (xa, xb, fields, diff_subs)
        break

if not first_diff:
    print(f'[BISECT PASS] Checked {len(keys)} (tick, sys) steps across {la} vs {lb}: 100% IDENTICAL!')
    sys.exit(0)

xa, xb, fields, diff_subs = first_diff
t = xa['tick']
print('============================================================')
print(f'[BISECT RESULT] FIRST DIVERGENCE FOUND!')
print(f'  Exact Tick : {t}')
print(f'  Exact Step : step={xa["step"]} sys={xa["sys"]}')
print(f'  Diff Fields: {", ".join(fields) if fields else "(sub-only)"}')
print(f'  Diff Subs  : {", ".join(diff_subs) if diff_subs else "(none)"}')
print(f'  {la} : hash={xa["hash"]} rng={xa["rng"]}({xa["rng_s"]}) ents={xa["ents"]} gold={xa["gold"]} hp={xa["hp"]}')
print(f'  {lb} : hash={xb["hash"]} rng={xb["rng"]}({xb["rng_s"]}) ents={xb["ents"]} gold={xb["gold"]} hp={xb["hp"]}')
ea, eb = a_ents.get(t, ''), b_ents.get(t, '')
if ea and eb and ea != eb:
    ta = set(RE_TOK.findall(ea))
    tb = set(RE_TOK.findall(eb))
    only_a = sorted(ta - tb)[:6]
    only_b = sorted(tb - ta)[:6]
    if only_a or only_b:
        print(f'  Entity Diff @ tick {t}:')
        if only_a: print(f'    Only in {la}: ' + ', '.join(only_a))
        if only_b: print(f'    Only in {lb}: ' + ', '.join(only_b))
print('============================================================')
sys.exit(0)
'@
    & python -c $pyCmp $LogA $LogB $LabelA $LabelB
    return $LASTEXITCODE
}

$exe = Get-ChildItem -LiteralPath $GameDir -Filter "Kingdom Rush FL_Alliance*.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $exe) {
    Write-Host "[错误] 未在 $GameDir 中找到 FL 8.2.0 主程序！" -ForegroundColor Red
    exit 1
}

$logDir = Join-Path $RepoRoot "logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

# =========================================================================
# MODE 1: -BatchDir <dir> — Batch Black-Box Regression Suite (P2-5)
# =========================================================================
if ($BatchDir) {
    if (-not (Test-Path -LiteralPath $BatchDir)) {
        Write-Host "[错误] 批量回归目录不存在: $BatchDir" -ForegroundColor Red
        exit 1
    }
    $resolvedBatch = (Resolve-Path -LiteralPath $BatchDir).Path
    $files = @(Get-ChildItem -LiteralPath $resolvedBatch -Filter "*.json" -File |
        Where-Object { $_.Name -ne "_index.json" -and -not $_.Name.EndsWith(".summary.json") } |
        Sort-Object Name)
    if ($files.Count -eq 0) {
        Write-Host "[错误] 批量回归目录 $resolvedBatch 中未找到任何 .json 黑匣子文件！" -ForegroundColor Red
        exit 1
    }

    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  KR-MP 黑匣子批量确定性回归 (-BatchDir)" -ForegroundColor Yellow
    Write-Host "  目录: $resolvedBatch | 样本数: $($files.Count) | 倍速: ${Speed}x" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Cyan

    $results = @()
    $passCnt = 0
    $failCnt = 0
    foreach ($f in $files) {
        $meta = Read-BlackboxMeta -Path $f.FullName
        if (-not $meta.has_cfg) {
            Write-Host "  [SKIP] $($f.Name) (缺少 blackbox.cfg)" -ForegroundColor Yellow
            continue
        }
        $pidUse = if ($PlayerPid -eq 1 -or $PlayerPid -eq 2) { $PlayerPid } elseif ($meta.pid -eq 1 -or $meta.pid -eq 2) { [int]$meta.pid } else { 1 }
        $safeBase = [System.IO.Path]::GetFileNameWithoutExtension($f.Name) -replace '[^A-Za-z0-9_.-]', '_'
        $bLog = Join-Path $logDir "batch_${safeBase}.log"
        $bHash = Join-Path $logDir "batch_${safeBase}_hashes.log"
        Write-Host ("  [RUN ] {0} (L{1}, seed={2}, P{3}, turns={4})..." -f $f.Name, $meta.level_idx, $meta.seed, $pidUse, $meta.turn_count) -ForegroundColor Cyan
        $res = Invoke-BlackboxProcess -ExePath $exe.FullName -WorkDir $GameDir -ReportFile $f.FullName `
            -TargetPid $pidUse -ReplaySpeed $Speed -MaxTick $StopTick -LogFile $bLog -HashLogFile $bHash `
            -WaitAutoExit $true -MaxWaitSec $TimeoutSec
        if ($res.Passed) {
            $passCnt++
            Write-Host ("  [PASS] {0} | tick={1} matched={2} diffs=0 ({3}s) √" -f $f.Name, $res.Tick, $res.MatchedCount, $res.ElapsedSec) -ForegroundColor Green
        } else {
            $failCnt++
            Write-Host ("  [FAIL] {0} | {1} ({2}s) | log={3}" -f $f.Name, $res.Reason, $res.ElapsedSec, $bLog) -ForegroundColor Red
        }
        $results += [pscustomobject]@{ File = $f.Name; Level = $meta.level_idx; Passed = $res.Passed; Tick = $res.Tick; Reason = $res.Reason }
    }

    $totalRan = $passCnt + $failCnt
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ("  BATCH BLACKBOX REGRESSION: {0}/{1} PASSED ({2} FAILED)" -f $passCnt, $totalRan, $failCnt) -ForegroundColor $(if ($failCnt -eq 0 -and $totalRan -gt 0) { "Green" } else { "Red" })
    Write-Host "============================================================" -ForegroundColor Cyan
    if ($totalRan -eq 0 -or $failCnt -gt 0) { exit 1 }
    exit 0
}

# =========================================================================
# Resolve primary report path (auto-pick newest if omitted)
# =========================================================================
if (-not $ReportPath) {
    $reportsDir = Join-Path $GameDir "kr_mp_reports"
    if (Test-Path -LiteralPath $reportsDir) {
        $newest = Get-ChildItem -LiteralPath $reportsDir -Filter "*.json" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne "_index.json" } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($newest) { $ReportPath = $newest.FullName }
    }
}

if (-not $ReportPath -or -not (Test-Path -LiteralPath $ReportPath)) {
    Write-Host "[错误] 未找到黑匣子报告文件，请通过 -ReportPath 指定玩家发来的 .json 报错报告！" -ForegroundColor Red
    exit 1
}

$ReportPath = (Resolve-Path -LiteralPath $ReportPath).Path
$meta = Read-BlackboxMeta -Path $ReportPath
if (-not $meta.has_cfg) {
    Write-Host "[错误] 该报告中不包含可回放的黑匣子对局数据 (blackbox.cfg 缺失)。" -ForegroundColor Red
    exit 1
}

$lvl = $meta.level_idx
$seed = $meta.seed
$turnCount = [int]$meta.turn_count
$desyncTick = [int]$meta.desync_tick
$localHash = $meta.local_hash
$remoteHash = $meta.remote_hash
$modVer = $meta.mod_version
$reportPid = [int]$meta.pid
$targetPid = if ($PlayerPid -eq 1 -or $PlayerPid -eq 2) { $PlayerPid } elseif ($reportPid -eq 1 -or $reportPid -eq 2) { $reportPid } else { 1 }

# =========================================================================
# MODE 2: Dual-Report Single-Frame x Per-System Auto-Bisect (-ReportPath2)
# =========================================================================
if ($ReportPath2) {
    if (-not (Test-Path -LiteralPath $ReportPath2)) {
        Write-Host "[错误] 第二份黑匣子报告文件不存在: $ReportPath2" -ForegroundColor Red
        exit 1
    }
    $ReportPath2 = (Resolve-Path -LiteralPath $ReportPath2).Path
    $meta2 = Read-BlackboxMeta -Path $ReportPath2
    if (-not $meta2.has_cfg) {
        Write-Host "[错误] 第二份报告缺少 blackbox.cfg！" -ForegroundColor Red
        exit 1
    }
    $effDesync = if ($desyncTick -gt 0) { $desyncTick } else { [int]$meta2.desync_tick }
    $rawWin = if ($BisectWindow) { $BisectWindow } else { "auto" }
    $bisectObj = Resolve-BisectSpec -RawSpec $rawWin -DesyncTick $effDesync
    if (-not $bisectObj) {
        Write-Host "[错误] 无法自动推断二分窗口（报告无 desync_tick），请显式指定 -BisectWindow 'start:end'！" -ForegroundColor Red
        exit 1
    }
    $effStop = if ($StopTick -gt 0) { $StopTick } else { $bisectObj.End }
    $pid1 = if ($reportPid -eq 1 -or $reportPid -eq 2) { $reportPid } else { 1 }
    $pid2 = if ([int]$meta2.pid -eq 1 -or [int]$meta2.pid -eq 2) { [int]$meta2.pid } else { 2 }
    $logA = Join-Path $logDir "bisect_report1.log"
    $hashA = Join-Path $logDir "bisect_report1_hashes.log"
    $logB = Join-Path $logDir "bisect_report2.log"
    $hashB = Join-Path $logDir "bisect_report2_hashes.log"

    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  KR-MP 离线黑匣子【单帧 x 逐系统】自动二分定位" -ForegroundColor Yellow
    Write-Host "  报告 A (P$pid1): $ReportPath" -ForegroundColor White
    Write-Host "  报告 B (P$pid2): $ReportPath2" -ForegroundColor White
    Write-Host "  二分窗口 : $($bisectObj.Spec) (StopTick=$effStop, Speed=${Speed}x)" -ForegroundColor Magenta
    Write-Host "============================================================" -ForegroundColor Cyan

    Write-Host "  [1/2] 正在采集报告 A 逐系统快照..." -ForegroundColor Cyan
    $rA = Invoke-BlackboxProcess -ExePath $exe.FullName -WorkDir $GameDir -ReportFile $ReportPath `
        -TargetPid $pid1 -ReplaySpeed $Speed -MaxTick $effStop -LogFile $logA -HashLogFile $hashA `
        -WaitAutoExit $true -MaxWaitSec $TimeoutSec -BisectSpec $bisectObj.Spec
    if ($rA.TimedOut) { Write-Host "[超时] 报告 A 二分采集超时！" -ForegroundColor Red; exit 2 }

    Write-Host "  [2/2] 正在采集报告 B 逐系统快照..." -ForegroundColor Cyan
    $rB = Invoke-BlackboxProcess -ExePath $exe.FullName -WorkDir $GameDir -ReportFile $ReportPath2 `
        -TargetPid $pid2 -ReplaySpeed $Speed -MaxTick $effStop -LogFile $logB -HashLogFile $hashB `
        -WaitAutoExit $true -MaxWaitSec $TimeoutSec -BisectSpec $bisectObj.Spec
    if ($rB.TimedOut) { Write-Host "[超时] 报告 B 二分采集超时！" -ForegroundColor Red; exit 2 }

    $cmpRc = Compare-BisectLogs -LogA $logA -LogB $logB -LabelA "ReportA(P$pid1)" -LabelB "ReportB(P$pid2)"
    Write-Host "  日志 A: $logA" -ForegroundColor Gray
    Write-Host "  日志 B: $logB" -ForegroundColor Gray
    exit $cmpRc
}

# =========================================================================
# MODE 3: Classic Single-Report Replay (with optional -BisectWindow)
# =========================================================================
$bisectSpec = ""
$effStopSingle = $StopTick
if ($BisectWindow) {
    $bisectObj = Resolve-BisectSpec -RawSpec $BisectWindow -DesyncTick $desyncTick
    if ($bisectObj) {
        $bisectSpec = $bisectObj.Spec
        if ($effStopSingle -le 0) { $effStopSingle = $bisectObj.End }
    }
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  KR-MP 开发者黑匣子高速复现工具" -ForegroundColor Yellow
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  报告文件 : $ReportPath" -ForegroundColor White
Write-Host "  报告版本 : $modVer | 关卡: $lvl | 种子: $seed | 视角: ${targetPid}P | 指令回合数: $turnCount" -ForegroundColor Green
if ($desyncTick -gt 0) {
    Write-Host "  分叉帧号 : 第 $desyncTick 帧 (local=$localHash vs remote=$remoteHash)" -ForegroundColor Magenta
}
if ($bisectSpec) {
    Write-Host "  逐系统二分 : 已开启 KR_MP_BISECT_WINDOW=$bisectSpec" -ForegroundColor Yellow
}

$replayLog = Join-Path $logDir "blackbox_replay.log"
$replayHashLog = Join-Path $logDir "blackbox_replay_hashes.log"
$traceFrom = 0
$traceTo = 0
if ($TraceAroundDesync -and $desyncTick -gt 0) {
    $traceFrom = [Math]::Max(1, $desyncTick - 45)
    $traceTo = $desyncTick + 5
    Write-Host "  深度追踪 : 已自动开启第 $traceFrom ~ $traceTo 帧 RNG 与实体追踪" -ForegroundColor Yellow
}

Write-Host "  正在启动 FL 8.2.0（${Speed}x 极速复现中）..." -ForegroundColor Cyan
$resSingle = Invoke-BlackboxProcess -ExePath $exe.FullName -WorkDir $GameDir -ReportFile $ReportPath `
    -TargetPid $targetPid -ReplaySpeed $Speed -MaxTick $effStopSingle -LogFile $replayLog -HashLogFile $replayHashLog `
    -WaitAutoExit ([bool]$AutoExit) -MaxWaitSec $TimeoutSec -TraceFrom $traceFrom -TraceTo $traceTo -BisectSpec $bisectSpec

if ($AutoExit) {
    if ($resSingle.TimedOut) {
        Write-Host "[超时] 黑匣子复现超过 ${TimeoutSec}s 未完成！" -ForegroundColor Red
        exit 2
    }
    Write-Host ""
    if ($resSingle.DoneLine) {
        Write-Host "  结果: $($resSingle.DoneLine)" -ForegroundColor Green
    } else {
        Write-Host "  [警告] 未检测到 BLACKBOX_REPLAY_COMPLETE，请查看日志: $replayLog" -ForegroundColor Yellow
        exit 3
    }
    if ($resSingle.DiffLines -and $resSingle.DiffLines.Count -gt 0) {
        Write-Host "  检测到哈希差异 ($($resSingle.DiffLines.Count) 处):" -ForegroundColor Magenta
        $resSingle.DiffLines | Select-Object -First 5 | ForEach-Object { Write-Host "    $_" -ForegroundColor Magenta }
    }
    Write-Host "  回放日志: $replayLog" -ForegroundColor Gray
    Write-Host "  哈希日志: $replayHashLog" -ForegroundColor Gray
} else {
    Write-Host "  游戏窗口已启动，复现完成后会自动停在目标帧，日志见: $replayLog" -ForegroundColor Green
}
exit 0
