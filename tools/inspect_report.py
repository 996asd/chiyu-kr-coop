#!/usr/bin/env python3
"""KR-MP Diagnostics 2.0 CLI Inspector & Dual-Peer Diff Tool.

Reads any kr-mp-report-v1 JSON file (both Diagnostics 2.0 and legacy reports)
and prints a structured Chinese diagnostic dashboard in under 1 second.

Usage:
    python tools/inspect_report.py <report.json> [--all-crumbs] [--logs 20]
    python tools/inspect_report.py --diff <p1.json> <p2.json>
"""

import argparse
import json
import os
import re
import sys

RTT_BUCKET_LABELS = ["<30ms", "30-60ms", "60-100ms", "100-180ms", "180-300ms", "300-600ms", ">600ms"]
SUB_ORDER = ["econ", "hero", "tower", "ally", "enemy", "proj"]


def setup_utf8_stdout():
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def as_list(val):
    """Lua proto.encode({}) emits '{}' which JSON parses as dict; normalize to list."""
    if isinstance(val, list):
        return val
    return []


def as_dict(val):
    if isinstance(val, dict):
        return val
    return {}


def extract_user_note(doc):
    """Read player note consistently across EdgeOne (ticket.note), local export (note),
    client upload wrapper (upload.note), and Go relay (user_note)."""
    if not isinstance(doc, dict):
        return ""
    ticket = as_dict(doc.get("ticket"))
    upload = as_dict(doc.get("upload"))
    for raw in (ticket.get("note"), doc.get("note"), upload.get("note"), doc.get("user_note")):
        if isinstance(raw, str):
            cleaned = raw.strip()
            if cleaned:
                return cleaned
    return ""


def load_report(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return json.load(f)


def parse_kv_line(line):
    out = {}
    if not isinstance(line, str):
        return out
    for m in re.finditer(r"(\w+)=([^\s]+)", line):
        out[m.group(1)] = m.group(2)
    return out


def render_bar(count, total, width=18):
    if total <= 0 or count <= 0:
        return ""
    filled = max(1, int(round((count / total) * width)))
    return "#" * min(width, filled)


def print_header(title):
    print("=" * 68)
    print(f"  {title}")
    print("=" * 68)


def print_section(title):
    print(f"\n[{title}]")


def inspect_single(doc, path, show_all_crumbs=False, tail_logs=10):
    size_kb = os.path.getsize(path) / 1024.0 if os.path.exists(path) else 0.0
    print_header(f"KR-MP 报错诊断速览  ({os.path.basename(path)} · {size_kb:.1f} KB)")

    summary = as_dict(doc.get("_summary"))
    ticket = as_dict(doc.get("ticket"))
    env = as_dict(doc.get("env"))
    integ = as_dict(doc.get("integrity"))
    net = as_dict(doc.get("network"))
    match = as_dict(doc.get("match"))
    rs = as_dict(doc.get("runtime_snapshot"))
    bb = as_dict(doc.get("blackbox"))
    bb_cfg = as_dict(bb.get("cfg"))
    crash = as_dict(doc.get("crash"))

    # 1. Executive Summary
    print_section("1. 一秒归因结论")
    if ticket.get("code"):
        print(f"  反馈码    : #{ticket.get('code')}  (接收: {ticket.get('received_at', '?')})")
    if summary:
        tags = as_list(summary.get("tags"))
        tag_str = ", ".join(tags) if tags else "无自动异常标签"
        print(f"  指纹归类  : {summary.get('fingerprint', '?')}  (fp={summary.get('fp_hash', '?')} · 级别={summary.get('severity', 'info')})")
        print(f"  诊断标签  : {tag_str}")
        if summary.get("player_hint"):
            print(f"  自检建议  : {summary.get('player_hint')}")
        if summary.get("desync_first_sub"):
            subs = as_list(summary.get("desync_diff_subs"))
            print(f"  首分叉域  : {summary.get('desync_first_sub')}  (全部差异子系统: {', '.join(subs) if subs else summary.get('desync_first_sub')})")
        if summary.get("skill_mismatch"):
            print(f"  技能偏差  : {summary.get('skill_mismatch')}")
    else:
        print("  (旧版报告格式，未含 _summary，以下基于原始字段解析)")
    print(f"  触发原因  : {doc.get('reason', '?')}  | 创建时间: {doc.get('created_at', '?')}")
    user_note = extract_user_note(doc)
    if user_note:
        print(f"  玩家备注  : ★ {user_note}")

    # 2. Environment & Integrity
    print_section("2. 运行环境与文件完整性")
    peer_v = net.get("peer_mod_ver") or "?"
    peer_os = net.get("peer_os") or "?"
    ver_flag = " [版本不一致!]" if (peer_v != "?" and env.get("mod_version") and peer_v != env.get("mod_version")) else ""
    print(f"  本机环境  : v{env.get('mod_version', '?')} (proto={env.get('protocol_ver', '?')}) | FL {env.get('fl_version', '?')} | {env.get('os', '?')} | {env.get('screen_w', 0)}x{env.get('screen_h', 0)} | hash={env.get('script_hash', '?')}")
    print(f"  队友环境  : v{peer_v} ({peer_os}){ver_flag}")
    mods = as_list(integ.get("modified"))
    miss = as_list(integ.get("missing"))
    print(f"  文件校验  : {integ.get('status', '?')} (正常 {integ.get('ok_count', 0)} / 改动 {len(mods)} / 缺失 {len(miss)})")
    if mods:
        print(f"    改动文件: {', '.join(str(x) for x in mods)}")
    if miss:
        print(f"    缺失文件: {', '.join(str(x) for x in miss)}")

    # 3. Network Quality, Stalls & Disconnect Taxonomy
    print_section("3. 网络质量、卡顿与掉线归因")
    tt = net.get("turn_ticks") or rs.get("turn_ticks") or 3
    dt = net.get("delay_turns") or rs.get("delay_turns") or 2
    dms = net.get("delay_ms") or rs.get("delay_ms") or int(round(dt * tt * 1000.0 / 60.0))
    print(f"  连接模式  : {net.get('mode', '?')} | 输入缓冲: {dms}ms ({dt} 回合 × {tt} 帧/回合) | 热续传: {net.get('hot_resumes', 0)} | 追帧重连: {net.get('cold_reconnects', 0)}")
    rtt = as_dict(net.get("rtt_stats"))
    if rtt and (rtt.get("samples", 0) or 0) > 0:
        samples = int(rtt.get("samples", 0))
        print(f"  RTT 统计  : avg={rtt.get('avg', 0)}ms | p50={rtt.get('p50', 0)}ms | p95={rtt.get('p95', 0)}ms | min={rtt.get('min', 0)}ms | max={rtt.get('max', 0)}ms | 抖动={rtt.get('jitter_ms', 0)}ms (n={samples})")
        buckets = as_list(rtt.get("buckets"))
        if len(buckets) == len(RTT_BUCKET_LABELS):
            for lbl, cnt in zip(RTT_BUCKET_LABELS, buckets):
                cnt_i = int(cnt or 0)
                if cnt_i > 0:
                    pct = cnt_i * 100.0 / samples
                    print(f"    {lbl:>9s}: {cnt_i:4d} ({pct:5.1f}%) {render_bar(cnt_i, samples)}")
    else:
        print(f"  RTT 采样  : 瞬时 {net.get('rtt_ms', 0)}ms (无直方图样本)")

    stalls = as_dict(net.get("stalls"))
    nst = as_dict(stalls.get("net"))
    lst = as_dict(stalls.get("loc"))
    if nst or lst:
        print(f"  网络等帧  : {nst.get('count', 0)} 次 | 累计 {nst.get('total_ms', 0)}ms | 最长 {nst.get('max_ms', 0)}ms | >=500ms: {nst.get('over_500ms', 0)} 次 | >=2s: {nst.get('over_2000ms', 0)} 次")
        print(f"  本机掉帧  : {lst.get('count', 0)} 次 | 累计 {lst.get('total_ms', 0)}ms | 最长 {lst.get('max_ms', 0)}ms | >=250ms: {lst.get('over_250ms', 0)} 次")

    discs = as_list(net.get("disconnects"))
    if discs:
        print(f"  断线记录  : 共 {len(discs)} 条")
        for d in discs:
            print(f"    [{d.get('ts', '?')} T{d.get('t', 0)}] {d.get('code', '?')} ({d.get('raw', '')}) mode={d.get('mode', '?')} phase={d.get('phase', '?')}")

    # 4. Match & Postmortem Runtime Snapshot (incl. Hero Skill Diff!)
    if match or rs:
        print_section("4. 对局配置与实时运行快照")
        if match:
            hnames = as_list(match.get("hero_names"))
            h1 = hnames[0] if len(hnames) >= 1 else "?"
            h2 = hnames[1] if len(hnames) >= 2 else "?"
            bb_turns = as_list(bb.get("turns"))
            bb_note = ""
            if bb.get("omitted_reason"):
                bb_note = f" [注意: 黑匣子回合已省略({bb.get('omitted_reason')})]"
            elif bb.get("truncated_tail"):
                bb_note = f" [注意: 尾部截断，已完整保留开头前缀 {len(bb_turns)}/{bb.get('original_turn_count', '?')} 回合]"
            print(f"  对局概览  : {match.get('pid', '?')}P | 关卡 {match.get('level_name', '?')} (idx={match.get('level_idx', 0)}) | 难度 {match.get('difficulty', '?')} | 经济={match.get('econ_mode', '?')} 塔权={match.get('tower_mode', '?')}")
            print(f"  同步进度  : 帧 {match.get('last_tick', 0)} | 校验通过 √{match.get('sync_ok_count', 0)} | seed={match.get('seed', 0)} | 黑匣子有效回合={len(bb_turns)} (目标回合={bb.get('target_turn', 0)}){bb_note}")
            print(f"  英雄阵容  : 1P {h1}  &  2P {h2}")
        if rs:
            print(f"  运行时态  : phase={rs.get('phase', '?')} | tick={rs.get('tick', 0)} | speed={rs.get('game_speed', 1)}x | weak_net={rs.get('weak_net', False)} | Lua内存={rs.get('lua_mem_mb', '?')} MB | 语音={rs.get('voice_mode', '?')}(丢弃={rs.get('voice_dropped', 0)}) | 聊天={rs.get('chat_enabled', True)}")

        # Hero config vs runtime skills table
        hs_cfg = as_dict(bb_cfg.get("hero_skills"))
        live_heroes = as_list(rs.get("heroes"))
        if hs_cfg or live_heroes:
            print("  英雄技能核对 (配置 vs 实时实体):")
            live_by_pid = {int(h.get("pid", 0)): h for h in live_heroes if isinstance(h, dict)}
            for pid in (1, 2):
                skey = "p1" if pid == 1 else "p2"
                sc = as_dict(hs_cfg.get(skey))
                lh = live_by_pid.get(pid)
                cfg_desc = sc.get("mode", "auto")
                if cfg_desc == "custom":
                    if isinstance(sc.get("levels"), dict):
                        cfg_desc = "custom(" + ", ".join(f"{k}={v}" for k, v in sorted(sc["levels"].items())) + ")"
                    elif isinstance(sc.get("nodes"), dict):
                        off_nodes = [k for k, v in sorted(sc["nodes"].items()) if v is False]
                        cfg_desc = f"custom_kr6(off={','.join(off_nodes) if off_nodes else 'none'})"
                if lh:
                    live_sk = as_dict(lh.get("skills"))
                    sk_parts = []
                    for sk, sv in sorted(live_sk.items()):
                        if isinstance(sv, dict):
                            dis = "[关]" if sv.get("dis") else ""
                            sk_parts.append(f"{sk}={sv.get('lv', 0)}{dis}")
                    ov = as_dict(lh.get("overrides"))
                    ov_str = ",".join(f"{k}={v}" for k, v in sorted(ov.items())) if ov else "无"
                    print(f"    {pid}P #{lh.get('id', 0)} {lh.get('tpl', '?')} (Lv.{lh.get('level', 0)} HP={lh.get('hp', '?')} applied={lh.get('skills_applied')})")
                    print(f"       配置: {cfg_desc}  |  实体overrides: {ov_str}")
                    if sk_parts:
                        print(f"       实装: {', '.join(sk_parts)}")
                else:
                    print(f"    {pid}P 配置: {cfg_desc}  |  (无实时英雄实体快照)")

    # 5. DESYNC Deep Diff
    desync = as_dict(match.get("desync"))
    if desync:
        print_section("5. DESYNC 分叉精确定位")
        print(f"  分叉帧    : 第 {desync.get('tick', '?')} 帧 (检出方: {desync.get('detected_by', '?')}) | local={desync.get('local_hash', '?')} vs remote={desync.get('remote_hash', '?')}")
        lsub = as_dict(desync.get("local_sub"))
        rsub = as_dict(desync.get("remote_sub"))
        if lsub or rsub:
            print("  子系统哈希对比:")
            for k in SUB_ORDER:
                lv = lsub.get(k, "-")
                rv = rsub.get(k, "-")
                mark = "DIFF <<<" if (lv != "-" and rv != "-" and lv != rv) else ("OK" if lv == rv else "?")
                print(f"    {k:>6s}: local={lv:<8s}  remote={rv:<8s}  [{mark}]")
        sub_hist = as_list(desync.get("sub_history"))
        if sub_hist:
            print(f"  最近 {len(sub_hist)} 个检查点子系统轨迹:")
            for item in sub_hist:
                s = as_dict(item.get("sub"))
                brief = " ".join(f"{k}={s.get(k, '-')}" for k in SUB_ORDER)
                print(f"    [T{item.get('t', 0):>6}] {item.get('h', '?')} | {brief}")

        lsnap = parse_kv_line(desync.get("local_snap", ""))
        rsnap = parse_kv_line(desync.get("remote_snap", ""))
        if lsnap and rsnap:
            diffs = []
            for k in lsnap:
                if k in rsnap and lsnap[k] != rsnap[k]:
                    diffs.append(f"{k}: {lsnap[k]} vs {rsnap[k]}")
            if diffs:
                print("  快照差异字段: " + " | ".join(diffs))
        if desync.get("local_snap"):
            print(f"  LOCAL  SNAP: {desync.get('local_snap')}")
        if desync.get("remote_snap"):
            print(f"  REMOTE SNAP: {desync.get('remote_snap')}")
        if desync.get("local_ents"):
            print(f"  LOCAL  ENTS: {desync.get('local_ents')}")
        if desync.get("remote_ents"):
            print(f"  REMOTE ENTS: {desync.get('remote_ents')}")

    # 6. Structured Breadcrumbs
    crumbs = as_list(doc.get("breadcrumbs"))
    if crumbs:
        limit = len(crumbs) if show_all_crumbs else min(len(crumbs), 30)
        print_section(f"6. 关键事件面包屑 (显示后 {limit}/{len(crumbs)} 条)")
        for c in crumbs[-limit:]:
            print(f"  [{c.get('ts', '?')} T{c.get('t', 0):>6}] ({c.get('cat', '?'):<5s}) {c.get('msg', '')}")

    # 7. Crash Traceback
    if crash.get("traceback"):
        print_section("7. LUA CRASH 堆栈")
        print(crash.get("traceback"))

    # 8. Recent Commands & Tail Logs
    rcmds = as_list(match.get("recent_cmds"))
    if rcmds:
        show_c = rcmds[-10:]
        print_section(f"8. 最近操作指令 (末尾 {len(show_c)}/{len(rcmds)} 条)")
        for c in show_c:
            extras = []
            for k in ("id", "arg", "idx", "wx", "wy", "amt", "d"):
                if c.get(k) is not None:
                    extras.append(f"{k}={c[k]}")
            print(f"  [T{c.get('t', 0):>6}] P{c.get('p', 0)} {c.get('op', '?')} {' '.join(extras)}")

    logs = as_list(doc.get("logs"))
    if tail_logs > 0 and logs:
        show_l = logs[-tail_logs:]
        print_section(f"9. 末尾原始日志 (最后 {len(show_l)}/{len(logs)} 行)")
        for ln in show_l:
            print(f"  {ln}")

    print("=" * 68)


def diff_reports(doc1, path1, doc2, path2):
    print_header(f"KR-MP 双端报错对比  {os.path.basename(path1)}  VS  {os.path.basename(path2)}")

    e1, e2 = as_dict(doc1.get("env")), as_dict(doc2.get("env"))
    n1, n2 = as_dict(doc1.get("network")), as_dict(doc2.get("network"))
    m1, m2 = as_dict(doc1.get("match")), as_dict(doc2.get("match"))
    t1, t2 = as_dict(doc1.get("ticket")), as_dict(doc2.get("ticket"))
    note1, note2 = extract_user_note(doc1), extract_user_note(doc2)

    if note1 or note2 or t1.get("code") or t2.get("code"):
        print_section("0. 工单号与玩家备注")
        if t1.get("code") or t2.get("code"):
            print(f"  反馈码    : A=#{t1.get('code', '-')}  |  B=#{t2.get('code', '-')}")
        if note1:
            print(f"  ★ A 备注  : {note1}")
        if note2:
            print(f"  ★ B 备注  : {note2}")

    print_section("1. 双端环境对比")
    for label, v1, v2 in [
        ("Mod 版本", e1.get("mod_version"), e2.get("mod_version")),
        ("FL 版本", e1.get("fl_version"), e2.get("fl_version")),
        ("操作系统", e1.get("os"), e2.get("os")),
        ("核心脚本哈希", e1.get("script_hash"), e2.get("script_hash")),
        ("文件完整性", as_dict(doc1.get("integrity")).get("status"), as_dict(doc2.get("integrity")).get("status")),
        ("种子 seed", m1.get("seed"), m2.get("seed")),
        ("关卡 idx", m1.get("level_idx"), m2.get("level_idx")),
        ("最后帧 tick", m1.get("last_tick"), m2.get("last_tick")),
    ]:
        mark = "  <-- 差异!" if v1 != v2 else ""
        print(f"  {label:<12s}: A={v1!s:<20s} | B={v2!s:<20s}{mark}")

    print_section("2. 双端网络与卡顿对比")
    for tag, n in (("A", n1), ("B", n2)):
        rtt = as_dict(n.get("rtt_stats"))
        st = as_dict(n.get("stalls"))
        nst, lst = as_dict(st.get("net")), as_dict(st.get("loc"))
        discs = as_list(n.get("disconnects"))
        print(
            f"  {tag}: mode={n.get('mode', '?')} buf={n.get('delay_ms', '?')}ms "
            f"rtt(avg/p95/max)={rtt.get('avg', 0)}/{rtt.get('p95', 0)}/{rtt.get('max', 0)}ms "
            f"jit={rtt.get('jitter_ms', 0)}ms | nstall={nst.get('count', 0)}({nst.get('total_ms', 0)}ms) "
            f"lstall={lst.get('count', 0)}({lst.get('total_ms', 0)}ms) | disc={len(discs)}"
        )

    print_section("3. 检查点逐帧哈希比对")
    hmap1 = {parse_kv_line(l).get("tick"): parse_kv_line(l) for l in as_list(m1.get("recent_hashes")) if parse_kv_line(l).get("tick")}
    hmap2 = {parse_kv_line(l).get("tick"): parse_kv_line(l) for l in as_list(m2.get("recent_hashes")) if parse_kv_line(l).get("tick")}
    common = sorted(set(hmap1.keys()) & set(hmap2.keys()), key=lambda x: int(x))
    if not common:
        print("  (两份报告的 recent_hashes 无重叠帧)")
    else:
        first_diff = None
        for tk in common:
            if hmap1[tk].get("hash") != hmap2[tk].get("hash"):
                first_diff = tk
                break
        if first_diff is None:
            print(f"  重叠的 {len(common)} 个检查点 (T{common[0]} .. T{common[-1]}) 哈希 100% 一致 √")
        else:
            a, b = hmap1[first_diff], hmap2[first_diff]
            print(f"  首次分叉帧: T{first_diff}  (A={a.get('hash')} vs B={b.get('hash')})")
            diffs = [f"{k}: {a.get(k)} vs {b.get(k)}" for k in a if k in b and a[k] != b[k]]
            print("  差异字段  : " + " | ".join(diffs))

    d1, d2 = as_dict(m1.get("desync")), as_dict(m2.get("desync"))
    s1, s2 = as_dict(d1.get("local_sub")), as_dict(d2.get("local_sub"))
    if s1 and s2:
        print_section("4. 双端 DESYNC 子系统哈希直比")
        for k in SUB_ORDER:
            lv, rv = s1.get(k, "-"), s2.get(k, "-")
            mark = "DIFF <<<" if lv != rv else "OK"
            print(f"  {k:>6s}: A={lv:<8s}  B={rv:<8s}  [{mark}]")

    print("=" * 68)


def main():
    setup_utf8_stdout()
    parser = argparse.ArgumentParser(description="KR-MP Diagnostics 2.0 Report Inspector")
    parser.add_argument("reports", nargs="+", help="Path to 1 report JSON (or 2 with --diff)")
    parser.add_argument("--diff", action="store_true", help="Compare two peer reports side-by-side")
    parser.add_argument("--all-crumbs", action="store_true", help="Print all breadcrumbs (default tail 30)")
    parser.add_argument("--logs", type=int, default=10, help="Number of tail log lines to display (default 10)")
    args = parser.parse_args()

    if args.diff:
        if len(args.reports) != 2:
            print("Error: --diff requires exactly 2 report JSON files.", file=sys.stderr)
            return 2
        d1 = load_report(args.reports[0])
        d2 = load_report(args.reports[1])
        diff_reports(d1, args.reports[0], d2, args.reports[1])
        return 0

    for idx, p in enumerate(args.reports):
        if idx > 0:
            print()
        doc = load_report(p)
        inspect_single(doc, p, show_all_crumbs=args.all_crumbs, tail_logs=args.logs)
    return 0


if __name__ == "__main__":
    sys.exit(main())
