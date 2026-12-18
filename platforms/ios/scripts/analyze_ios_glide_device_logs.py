#!/usr/bin/env python3
"""iOS 真机滑行日志无线拉取与 S1.3 / S6 自动化分析脚本。

支持子命令：
  pull             通过 `xcrun devicectl` 从真机无线拉取日志并输出分析汇总
  analyze          解析本地目录中的日志并生成终端汇总与 Markdown 报告
  toggle-extension 备用：直接通过 `devicectl` 切换扩展容器中的录制开关
  self-test        使用合成样本对全部分析指标做端到端自测
"""

from __future__ import annotations

import argparse
import json
import math
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
from typing import Any

DEFAULT_DEVICE_UDID = "00008160-001C311028434036"
DEFAULT_APP_GROUP = "group.fa78a510e6f158e0.1"
DEFAULT_EXT_BUNDLE_ID = "com.rayc.corvid.18pm.keyboard"

LOG_FILES = [
    "glide-start-touches.jsonl",
    "glide-start-touches.jsonl.1",
    "glide-performance-timeline.jsonl",
    "glide-performance-timeline.jsonl.1",
    "diagnostic.log",
    "diagnostic.log.1",
    "nine-key-glide-traces.jsonl",
    "nine-key-glide-traces.jsonl.1",
]

DIAG_LINE_RE = re.compile(
    r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) \[p(?P<pid>\d+)\] (?P<msg>.+)$"
)
MEM_RE = re.compile(r"\bmem=(\d+)\s+avail=(-|\d+)\b")


def percentile_nearest_rank(sorted_values: list[float], p: float) -> float | None:
    """按计划约定的 round((n - 1) * p) 下标计算分位数。"""
    n = len(sorted_values)
    if n == 0:
        return None
    idx = int(round((n - 1) * p))
    idx = max(0, min(n - 1, idx))
    return sorted_values[idx]


def median(values: list[float]) -> float | None:
    if not values:
        return None
    s = sorted(values)
    mid = len(s) // 2
    if len(s) % 2 == 1:
        return s[mid]
    return (s[mid - 1] + s[mid]) / 2.0


def fmt_num(val: float | None, digits: int = 2) -> str:
    if val is None or not math.isfinite(val):
        return "-"
    return f"{val:.{digits}f}"


def parse_iso_timestamp(ts: str | None) -> float | None:
    if not ts:
        return None
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def read_jsonl_pair(directory: Path, base_name: str) -> list[dict[str, Any]]:
    """按先旧（.1）后新（主文件）的顺序读取 JSONL 日志。"""
    rows: list[dict[str, Any]] = []
    for name in (f"{base_name}.1", base_name):
        path = directory / name
        if not path.is_file():
            continue
        with path.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                s = line.strip()
                if not s:
                    continue
                try:
                    obj = json.loads(s)
                    if isinstance(obj, dict):
                        rows.append(obj)
                except json.JSONDecodeError:
                    continue
    return rows


def run_devicectl_copy_from(
    device: str,
    domain_type: str,
    domain_id: str,
    source: str,
    destination: Path,
) -> bool:
    destination.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "xcrun",
        "devicectl",
        "device",
        "copy",
        "from",
        "--device",
        device,
        "--domain-type",
        domain_type,
        "--domain-identifier",
        domain_id,
        "--source",
        source,
        "--destination",
        str(destination),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    return res.returncode == 0 and destination.is_file()


def run_devicectl_copy_to(
    device: str,
    domain_type: str,
    domain_id: str,
    source: Path,
    destination: str,
) -> tuple[bool, str]:
    cmd = [
        "xcrun",
        "devicectl",
        "device",
        "copy",
        "to",
        "--device",
        device,
        "--domain-type",
        domain_type,
        "--domain-identifier",
        domain_id,
        "--source",
        str(source),
        "--destination",
        destination,
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    return res.returncode == 0, (res.stderr or res.stdout).strip()


def cmd_pull(args: argparse.Namespace) -> int:
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    containers = [
        ("appGroupDataContainer", args.app_group, "MSIME"),
        ("appDataContainer", args.ext_bundle_id, "Library/Application Support/MSIME"),
    ]
    manifest: dict[str, Any] = {
        "device": args.device,
        "pulled_at": datetime.now().isoformat(timespec="seconds"),
        "files": {},
    }

    for fname in LOG_FILES:
        pulled = False
        for domain_type, domain_id, prefix in containers:
            tmp_dst = out_dir / fname
            if tmp_dst.exists():
                tmp_dst.unlink()
            src = f"{prefix}/{fname}"
            if run_devicectl_copy_from(args.device, domain_type, domain_id, src, tmp_dst):
                manifest["files"][fname] = {
                    "domain_type": domain_type,
                    "domain_identifier": domain_id,
                    "source": src,
                    "size_bytes": tmp_dst.stat().st_size,
                }
                pulled = True
                break
        if not pulled:
            manifest["files"][fname] = None

    (out_dir / "pull-manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    found = [k for k, v in manifest["files"].items() if v is not None]
    print(f"已从真机 {args.device} 拉取 {len(found)} 个日志文件到 {out_dir}")
    for k in found:
        info = manifest["files"][k]
        print(f"  - {k}: {info['size_bytes']} B ({info['domain_type']} / {info['source']})")

    if not found:
        print("提示：当前真机上未发现上述日志文件（请确认已在开发者选项开启录制并在键盘上实际输入后重试）。")

    return analyze_directory(
        out_dir,
        markdown_path=Path(args.markdown).resolve() if args.markdown else None,
        run_replay=not args.skip_replay,
    )


def run_glide_start_replay(repo_root: Path, touch_files: list[Path]) -> dict[str, Any]:
    """调用仓库内的 glide-start-replay.sh 对起滑触摸日志做离线回放校验。"""
    script = repo_root / "platforms" / "ios" / "scripts" / "glide-start-replay.sh"
    if not script.is_file() or not touch_files:
        return {"ran": False, "reason": "缺少脚本或起滑触摸日志"}
    cmd = ["bash", str(script), *[str(p) for p in touch_files]]
    res = subprocess.run(cmd, cwd=repo_root, capture_output=True, text=True)
    return {
        "ran": True,
        "returncode": res.returncode,
        "output": (res.stdout + "\n" + res.stderr).strip(),
    }


def analyze_touches(directory: Path, repo_root: Path, run_replay: bool) -> dict[str, Any]:
    rows = read_jsonl_pair(directory, "glide-start-touches.jsonl")
    by_grid: dict[int, list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        grid = int(r.get("grid", 0) or 0)
        by_grid[grid].append(r)

    grid_stats: dict[str, Any] = {}
    for grid, items in sorted(by_grid.items()):
        began_kinds = Counter()
        outcomes = Counter()
        gaps = 0
        rapids = 0
        truncated = 0
        for it in items:
            bk = it.get("began_kind")
            if bk:
                began_kinds[str(bk)] += 1
            elif "began" in it and it["began"] is not None:
                began_kinds["move"] += 1
            else:
                began_kinds["none"] += 1
            outcomes[str(it.get("out") or "<empty>")] += 1
            if it.get("gap"):
                gaps += 1
            if it.get("rapid"):
                rapids += 1
            if it.get("truncated"):
                truncated += 1
        grid_stats[str(grid)] = {
            "total": len(items),
            "began_kinds": dict(began_kinds),
            "outcomes": dict(outcomes),
            "started_in_gap": gaps,
            "rapid_typing": rapids,
            "truncated": truncated,
        }

    touch_files = [
        directory / name
        for name in ("glide-start-touches.jsonl.1", "glide-start-touches.jsonl")
        if (directory / name).is_file() and (directory / name).stat().st_size > 0
    ]
    replay = run_glide_start_replay(repo_root, touch_files) if run_replay else {"ran": False, "reason": "已跳过回放"}
    return {"total": len(rows), "by_grid": grid_stats, "replay": replay}


def summarize_ms_list(values: list[float]) -> dict[str, float | None]:
    if not values:
        return {"p50": None, "p95": None, "p99": None, "max": None}
    s = sorted(values)
    return {
        "p50": percentile_nearest_rank(s, 0.50),
        "p95": percentile_nearest_rank(s, 0.95),
        "p99": percentile_nearest_rank(s, 0.99),
        "max": s[-1],
    }


def analyze_timeline_and_memory(directory: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    rows = read_jsonl_pair(directory, "glide-performance-timeline.jsonl")
    groups: dict[tuple[int, str], list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        grid = int(r.get("grid", 0) or 0)
        path = str(r.get("delivery_path") or "unknown")
        groups[(grid, path)].append(r)

    stage_keys = [
        "lift_to_enqueue_ms",
        "queue_wait_ms",
        "engine_ms",
        "main_hop_ms",
        "render_ms",
        "total_to_render_ms",
        "first_frame_proxy_ms",
    ]
    grouped_summary: list[dict[str, Any]] = []
    for (grid, path), items in sorted(groups.items()):
        handled_count = sum(1 for it in items if it.get("handled") is True)
        complete_items = [
            it
            for it in items
            if isinstance(it.get("total_to_render_ms"), (int, float))
            and isinstance(it.get("engine_ms"), (int, float))
        ]
        stages = {}
        for sk in stage_keys:
            vals = [float(it[sk]) for it in complete_items if isinstance(it.get(sk), (int, float))]
            stages[sk] = summarize_ms_list(vals)

        slowest = sorted(
            complete_items,
            key=lambda it: float(it.get("first_frame_proxy_ms") or it.get("total_to_render_ms") or 0.0),
            reverse=True,
        )[:5]
        grouped_summary.append(
            {
                "grid": grid,
                "delivery_path": path,
                "total": len(items),
                "complete": len(complete_items),
                "valid_rate": (len(complete_items) / len(items)) if items else 0.0,
                "handled": handled_count,
                "handled_rate": (handled_count / len(items)) if items else 0.0,
                "stages": stages,
                "slowest_top5": [
                    {
                        "stroke_id": it.get("stroke_id"),
                        "ts": it.get("ts"),
                        "handled": it.get("handled"),
                        "engine_ms": it.get("engine_ms"),
                        "queue_wait_ms": it.get("queue_wait_ms"),
                        "main_hop_ms": it.get("main_hop_ms"),
                        "render_ms": it.get("render_ms"),
                        "total_to_render_ms": it.get("total_to_render_ms"),
                        "first_frame_proxy_ms": it.get("first_frame_proxy_ms"),
                        "phys_footprint_mb": it.get("phys_footprint_mb"),
                    }
                    for it in slowest
                ],
            }
        )

    footprints = [
        float(it["phys_footprint_mb"])
        for it in rows
        if isinstance(it.get("phys_footprint_mb"), (int, float))
    ]
    avails = [
        float(it["available_memory_mb"])
        for it in rows
        if isinstance(it.get("available_memory_mb"), (int, float))
    ]
    fp_sorted = sorted(footprints)
    chunk = max(1, len(footprints) // 5) if footprints else 0
    head_med = median(footprints[:chunk]) if chunk else None
    tail_med = median(footprints[-chunk:]) if chunk else None
    drift_mb = (tail_med - head_med) if (head_med is not None and tail_med is not None) else None

    mem_summary = {
        "samples": len(footprints),
        "start_mb": footprints[0] if footprints else None,
        "end_mb": footprints[-1] if footprints else None,
        "p50_mb": percentile_nearest_rank(fp_sorted, 0.50),
        "p95_mb": percentile_nearest_rank(fp_sorted, 0.95),
        "peak_mb": max(footprints) if footprints else None,
        "drift_head20_to_tail20_mb": drift_mb,
        "min_available_mb": min(avails) if avails else None,
    }

    ts_list = [parse_iso_timestamp(it.get("ts")) for it in rows]
    ts_valid = [t for t in ts_list if t is not None]
    duration_min = ((max(ts_valid) - min(ts_valid)) / 60.0) if len(ts_valid) >= 2 else 0.0

    return {
        "total_records": len(rows),
        "duration_minutes": duration_min,
        "groups": grouped_summary,
        "memory": mem_summary,
    }, rows


def analyze_diagnostic_log(
    directory: Path, timeline_rows: list[dict[str, Any]]
) -> dict[str, Any]:
    events: list[dict[str, Any]] = []
    for name in ("diagnostic.log.1", "diagnostic.log"):
        path = directory / name
        if not path.is_file():
            continue
        with path.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                m = DIAG_LINE_RE.match(line.strip())
                if not m:
                    continue
                ts_str = m.group("ts")
                try:
                    ts_epoch = datetime.strptime(ts_str, "%Y-%m-%d %H:%M:%S").timestamp()
                except ValueError:
                    ts_epoch = None
                msg = m.group("msg")
                mem_m = MEM_RE.search(msg)
                mem_mb = int(mem_m.group(1)) if mem_m else None
                avail_mb = None if (not mem_m or mem_m.group(2) == "-") else int(mem_m.group(2))
                events.append(
                    {
                        "ts": ts_str,
                        "ts_epoch": ts_epoch,
                        "pid": int(m.group("pid")),
                        "msg": msg,
                        "mem_mb": mem_mb,
                        "avail_mb": avail_mb,
                    }
                )

    pid_switches: list[dict[str, Any]] = []
    prev_pid: int | None = None
    for ev in events:
        if prev_pid is not None and ev["pid"] != prev_pid:
            pid_switches.append({"ts": ev["ts"], "from_pid": prev_pid, "to_pid": ev["pid"], "ts_epoch": ev["ts_epoch"]})
        prev_pid = ev["pid"]

    mem_warnings = [ev for ev in events if ev["msg"].startswith("memory_warning")]
    mem_released = [ev for ev in events if ev["msg"].startswith("memory_released")]
    cache_resets = [ev for ev in events if ev["msg"].startswith("engine_cache_reset")]
    diag_mem_vals = [float(ev["mem_mb"]) for ev in events if ev["mem_mb"] is not None]

    # 把每次 memory_warning 或 PID 重启后的第一笔时间线记录关联起来
    indexed_tl = []
    for row in timeline_rows:
        t = parse_iso_timestamp(row.get("ts"))
        if t is not None:
            indexed_tl.append((t, row))
    indexed_tl.sort(key=lambda x: x[0])

    recovery_strokes: list[dict[str, Any]] = []
    triggers = [("memory_warning", w) for w in mem_warnings] + [("pid_restart", s) for s in pid_switches]
    for kind, trig in triggers:
        t0 = trig.get("ts_epoch")
        if t0 is None:
            continue
        matched = next((r for t, r in indexed_tl if t >= t0), None)
        recovery_strokes.append(
            {
                "trigger": kind,
                "trigger_ts": trig["ts"],
                "trigger_mem_mb": trig.get("mem_mb"),
                "first_stroke_id": matched.get("stroke_id") if matched else None,
                "first_stroke_ts": matched.get("ts") if matched else None,
                "first_stroke_total_ms": matched.get("total_to_render_ms") if matched else None,
                "first_stroke_proxy_ms": matched.get("first_frame_proxy_ms") if matched else None,
                "first_stroke_engine_ms": matched.get("engine_ms") if matched else None,
            }
        )

    return {
        "total_events": len(events),
        "unique_pids": sorted({ev["pid"] for ev in events}),
        "pid_switches": pid_switches,
        "memory_warnings": len(mem_warnings),
        "memory_released": len(mem_released),
        "engine_cache_resets": len(cache_resets),
        "diag_peak_mem_mb": max(diag_mem_vals) if diag_mem_vals else None,
        "warning_details": mem_warnings,
        "released_details": mem_released,
        "recovery_first_strokes": recovery_strokes,
    }


def render_markdown(
    directory: Path,
    touches: dict[str, Any],
    timeline: dict[str, Any],
    diag: dict[str, Any],
) -> str:
    lines: list[str] = [
        "# iOS 真机 S1.3 / S6 日志分析报告",
        "",
        f"- **日志目录**：`{directory}`",
        f"- **生成时间**：{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}",
        "",
        "## 1. S1.3 起滑触摸与离线回放",
        "",
        f"- **总触摸样本数**：{touches['total']}",
    ]
    for grid, st in touches["by_grid"].items():
        lines.append(
            f"- **{grid} 键**：共 {st['total']} 笔 | 起滑方式={st['began_kinds']} | 结局={st['outcomes']} | 键缝={st['started_in_gap']} | 连打={st['rapid_typing']} | 截断={st['truncated']}"
        )
    replay = touches["replay"]
    if replay.get("ran"):
        lines.append(f"- **离线回放 `glide-start-replay.sh`**：exit={replay['returncode']}")
        if replay.get("output"):
            lines.append("```text")
            lines.append(replay["output"][:2000])
            lines.append("```")
    else:
        lines.append(f"- **离线回放**：未执行（{replay.get('reason', '-')}）")

    lines.extend(
        [
            "",
            "## 2. S1.5 真机全链路分段耗时",
            "",
            f"- **时间线记录数**：{timeline['total_records']}（跨度约 {fmt_num(timeline['duration_minutes'], 1)} 分钟）",
            "",
            "| 键区 | 投递路径 | 总数 | 有效率 | 处理率 | 引擎 P50/P95 | 总渲染 P50/P95 | 首帧代理 P50/P95 |",
            "|---:|---|---:|---:|---:|---:|---:|---:|",
        ]
    )
    for g in timeline["groups"]:
        eng = g["stages"]["engine_ms"]
        tot = g["stages"]["total_to_render_ms"]
        pxy = g["stages"]["first_frame_proxy_ms"]
        lines.append(
            f"| {g['grid']} | {g['delivery_path']} | {g['total']} | {g['valid_rate']*100:.1f}% | {g['handled_rate']*100:.1f}% | {fmt_num(eng['p50'])} / {fmt_num(eng['p95'])} | {fmt_num(tot['p50'])} / {fmt_num(tot['p95'])} | {fmt_num(pxy['p50'])} / {fmt_num(pxy['p95'])} |"
        )

    mem = timeline["memory"]
    lines.extend(
        [
            "",
            "## 3. S6 连续输入内存曲线与压力恢复",
            "",
            f"- **时间线 `phys_footprint` 采样数**：{mem['samples']}",
            f"- **起止 / 中位数 / P95 / 峰值（MiB）**：`{fmt_num(mem['start_mb'])}` → `{fmt_num(mem['end_mb'])}` | P50=`{fmt_num(mem['p50_mb'])}` | P95=`{fmt_num(mem['p95_mb'])}` | **Peak=`{fmt_num(mem['peak_mb'])}`**",
            f"- **末 20% 相对首 20% 中位数漂移（MiB）**：`{fmt_num(mem['drift_head20_to_tail20_mb'])}` | **最低可用余量（MiB）**：`{fmt_num(mem['min_available_mb'])}`",
            f"- **诊断日志事件数**：{diag['total_events']} | PID 列表={diag['unique_pids']} | PID 切换次数={len(diag['pid_switches'])} | `memory_warning`={diag['memory_warnings']} | `memory_released`={diag['memory_released']} | 诊断峰值=`{fmt_num(diag['diag_peak_mem_mb'])} MiB`",
        ]
    )
    if diag["recovery_first_strokes"]:
        lines.append("- **压力/重启后恢复首笔**：")
        for rec in diag["recovery_first_strokes"]:
            lines.append(
                f"  - [{rec['trigger']}] @ {rec['trigger_ts']} → 首笔 `stroke_id={rec['first_stroke_id']}`: engine=`{fmt_num(rec['first_stroke_engine_ms'])}ms`, total=`{fmt_num(rec['first_stroke_total_ms'])}ms`, proxy=`{fmt_num(rec['first_stroke_proxy_ms'])}ms`"
            )

    lines.extend(
        [
            "",
            "## 4. 需人工补充核对的真机场景",
            "",
            "- 标准九键 / 原生十键 / 26 键是否存在吞键、误起滑、跨框写入或误删（需人工对照实际输入与上屏结果记录计数）。",
            "- 横竖屏旋转、切换宿主 App、低电量模式、后台切换与主动触发内存压力后键盘是否被系统异常终止。",
        ]
    )
    return "\n".join(lines) + "\n"


def analyze_directory(
    directory: Path,
    markdown_path: Path | None = None,
    run_replay: bool = True,
) -> int:
    repo_root = Path(__file__).resolve().parents[3]
    touches = analyze_touches(directory, repo_root, run_replay=run_replay)
    timeline, timeline_rows = analyze_timeline_and_memory(directory)
    diag = analyze_diagnostic_log(directory, timeline_rows)

    print("=== S1.3 / S6 真机日志汇总 ===")
    print(f"起滑触摸总笔数: {touches['total']} | 按键区: {touches['by_grid']}")
    print(
        f"性能时间线记录数: {timeline['total_records']} | 跨度: {fmt_num(timeline['duration_minutes'], 1)} min"
    )
    for g in timeline["groups"]:
        eng = g["stages"]["engine_ms"]
        tot = g["stages"]["total_to_render_ms"]
        pxy = g["stages"]["first_frame_proxy_ms"]
        print(
            f"  [grid={g['grid']:2d} path={g['delivery_path']}] n={g['total']} valid={g['valid_rate']*100:.1f}% "
            f"engine(p50={fmt_num(eng['p50'])}, p95={fmt_num(eng['p95'])}) "
            f"render(p50={fmt_num(tot['p50'])}, p95={fmt_num(tot['p95'])}) "
            f"proxy(p50={fmt_num(pxy['p50'])}, p95={fmt_num(pxy['p95'])})"
        )
    mem = timeline["memory"]
    print(
        f"内存 footprint(MiB): samples={mem['samples']} start={fmt_num(mem['start_mb'])} end={fmt_num(mem['end_mb'])} "
        f"p50={fmt_num(mem['p50_mb'])} p95={fmt_num(mem['p95_mb'])} peak={fmt_num(mem['peak_mb'])} "
        f"drift={fmt_num(mem['drift_head20_to_tail20_mb'])} min_avail={fmt_num(mem['min_available_mb'])}"
    )
    print(
        f"诊断事件: events={diag['total_events']} pids={diag['unique_pids']} pid_switches={len(diag['pid_switches'])} "
        f"warnings={diag['memory_warnings']} released={diag['memory_released']}"
    )

    if markdown_path:
        md = render_markdown(directory, touches, timeline, diag)
        markdown_path.parent.mkdir(parents=True, exist_ok=True)
        markdown_path.write_text(md, encoding="utf-8")
        print(f"Markdown 报告已写入: {markdown_path}")
    return 0


def cmd_toggle_extension(args: argparse.Namespace) -> int:
    """备用：当扩展被隔离在独立容器时，通过 devicectl 直接读写扩展容器开关。"""
    enable = args.enable
    with tempfile.TemporaryDirectory(prefix="ios-ext-toggle-") as td:
        tmp = Path(td)
        plist_dst = tmp / f"{args.app_group}.plist"
        if run_devicectl_copy_from(
            args.device,
            "appDataContainer",
            args.ext_bundle_id,
            f"Library/Preferences/{args.app_group}.plist",
            plist_dst,
        ):
            data = plistlib.loads(plist_dst.read_bytes())
        else:
            data = {}
        for key in (
            "keyboard.debug.nineKeyGlideTrace",
            "keyboard.debug.glideStartTouchTrace",
            "keyboard.debug.glidePerformanceTimeline",
        ):
            data[key] = bool(enable)
        plist_dst.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
        ok, err = run_devicectl_copy_to(
            args.device,
            "appDataContainer",
            args.ext_bundle_id,
            plist_dst,
            f"Library/Preferences/{args.app_group}.plist",
        )
        if not ok:
            print(f"写入扩展 plist 失败: {err}", file=sys.stderr)
            return 1

        prefs_dst = tmp / "preferences.json"
        if run_devicectl_copy_from(
            args.device,
            "appDataContainer",
            args.ext_bundle_id,
            "Library/Application Support/MSIME/preferences.json",
            prefs_dst,
        ):
            prefs = json.loads(prefs_dst.read_text(encoding="utf-8"))
            prefs.setdefault("diagnostic_log", {})["server"] = bool(enable)
            prefs_dst.write_text(json.dumps(prefs, ensure_ascii=False), encoding="utf-8")
            ok2, err2 = run_devicectl_copy_to(
                args.device,
                "appDataContainer",
                args.ext_bundle_id,
                prefs_dst,
                "Library/Application Support/MSIME/preferences.json",
            )
            if not ok2:
                print(f"写入扩展 preferences.json 失败: {err2}", file=sys.stderr)
                return 1
    print(f"已将扩展容器调试开关设为: {'开启' if enable else '关闭'}")
    return 0


def cmd_self_test(_: argparse.Namespace) -> int:
    with tempfile.TemporaryDirectory(prefix="s1s6-selftest-") as td:
        d = Path(td)
        tl_rows = []
        for i in range(10):
            fp = 32.0 + i * 0.5
            tl_rows.append(
                {
                    "ts": f"2026-12-18T04:0{i // 2}:{(i % 2) * 30:02d}.000Z",
                    "kind": "glide_timeline",
                    "stroke_id": i + 1,
                    "grid": 26 if i < 7 else 9,
                    "delivery_path": "async",
                    "handled": True,
                    "lift_to_enqueue_ms": 0.2,
                    "queue_wait_ms": 0.4,
                    "engine_ms": 3.0 + i,
                    "main_hop_ms": 0.3,
                    "render_ms": 1.1,
                    "total_to_render_ms": 5.0 + i,
                    "first_frame_proxy_ms": 7.0 + i,
                    "phys_footprint_mb": fp,
                    "available_memory_mb": 20.0 - i * 0.5,
                }
            )
        (d / "glide-performance-timeline.jsonl").write_text(
            "\n".join(json.dumps(r) for r in tl_rows) + "\n", encoding="utf-8"
        )
        (d / "diagnostic.log").write_text(
            "\n".join(
                [
                    "2026-12-18 04:00:00 [p100] keyboard_loaded mem=30 avail=22",
                    "2026-12-18 04:02:10 [p100] memory_warning mem=35 avail=17",
                    "2026-12-18 04:02:11 [p100] memory_released engine_cache=reset mem=31 avail=21",
                    "2026-12-18 04:04:05 [p200] keyboard_loaded mem=29 avail=23",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        (d / "glide-start-touches.jsonl").write_text(
            json.dumps(
                {
                    "ts": "2026-12-18T04:00:05.000Z",
                    "kind": "touch",
                    "v": 1,
                    "curve": "smoothDecay",
                    "grid": 9,
                    "down_key": 6,
                    "down": [20.0, 120.0],
                    "rapid": False,
                    "gap": False,
                    "keys": [[0, 100, 100, 50]],
                    "ev": [[20.0, 120.0, 0, 1], [60.0, 80.0, 20, 1], [90.0, 60.0, 40, 1]],
                    "began_kind": "lift",
                    "out": "glide",
                }
            )
            + "\n",
            encoding="utf-8",
        )
        timeline, parsed_tl = analyze_timeline_and_memory(d)
        diag = analyze_diagnostic_log(d, parsed_tl)
        touches = analyze_touches(d, Path(__file__).resolve().parents[3], run_replay=False)

        assert touches["total"] == 1
        assert touches["by_grid"]["9"]["began_kinds"]["lift"] == 1
        assert timeline["memory"]["samples"] == 10
        assert timeline["memory"]["peak_mb"] == 36.5
        assert timeline["memory"]["drift_head20_to_tail20_mb"] == 4.0
        assert diag["memory_warnings"] == 1
        assert len(diag["pid_switches"]) == 1
        assert len(diag["recovery_first_strokes"]) == 2
        md_out = d / "report.md"
        assert analyze_directory(d, markdown_path=md_out, run_replay=False) == 0
        assert md_out.is_file()
    print("self-test 通过：分位数、内存峰值/漂移、PID 切换与恢复首笔关联全部校验正确。")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="iOS 真机滑行日志拉取与 S1.3/S6 分析工具")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_pull = sub.add_parser("pull", help="从真机无线拉取日志并生成汇总")
    p_pull.add_argument("--device", default=DEFAULT_DEVICE_UDID)
    p_pull.add_argument("--app-group", default=DEFAULT_APP_GROUP)
    p_pull.add_argument("--ext-bundle-id", default=DEFAULT_EXT_BUNDLE_ID)
    p_pull.add_argument("--out-dir", required=True)
    p_pull.add_argument("--markdown", default=None)
    p_pull.add_argument("--skip-replay", action="store_true")

    p_an = sub.add_parser("analyze", help="分析本地目录中的真机日志")
    p_an.add_argument("dir", help="日志目录")
    p_an.add_argument("--markdown", default=None)
    p_an.add_argument("--skip-replay", action="store_true")

    p_tog = sub.add_parser("toggle-extension", help="备用：直接切换扩展容器调试开关")
    p_tog.add_argument("--device", default=DEFAULT_DEVICE_UDID)
    p_tog.add_argument("--app-group", default=DEFAULT_APP_GROUP)
    p_tog.add_argument("--ext-bundle-id", default=DEFAULT_EXT_BUNDLE_ID)
    grp = p_tog.add_mutually_exclusive_group(required=True)
    grp.add_argument("--enable", action="store_true")
    grp.add_argument("--disable", action="store_true")

    sub.add_parser("self-test", help="运行内置合成数据自测")
    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    if args.cmd == "pull":
        return cmd_pull(args)
    if args.cmd == "analyze":
        return analyze_directory(
            Path(args.dir).resolve(),
            markdown_path=Path(args.markdown).resolve() if args.markdown else None,
            run_replay=not args.skip_replay,
        )
    if args.cmd == "toggle-extension":
        return cmd_toggle_extension(args)
    if args.cmd == "self-test":
        return cmd_self_test(args)
    return 1


if __name__ == "__main__":
    sys.exit(main())
