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

RENDER_PHASE_KEYS = [
    "render_phase_state_update_ms",
    "render_phase_candidate_merge_ms",
    "render_phase_candidate_strip_ms",
    "render_phase_panel_annotations_ms",
    "render_phase_spelling_strip_ms",
    "render_phase_glosses_ms",
    "render_phase_online_candidates_ms",
    "render_phase_tail_ms",
    "render_phase_other_ms",
]
RENDER_PHASE_LABELS = {
    "render_phase_state_update_ms": "状态更新",
    "render_phase_candidate_merge_ms": "候选合并",
    "render_phase_candidate_strip_ms": "候选条",
    "render_phase_panel_annotations_ms": "面板注释",
    "render_phase_spelling_strip_ms": "拼音条",
    "render_phase_glosses_ms": "释义调度",
    "render_phase_online_candidates_ms": "在线候选",
    "render_phase_tail_ms": "收尾",
    "render_phase_other_ms": "其余",
}
STRIP_PHASE_KEYS = [
    "render_phase_strip_chrome_ms",
    "render_phase_strip_chips_ms",
    "render_phase_strip_layout_ms",
    "render_phase_strip_pill_ms",
    "render_phase_strip_transition_ms",
]
STRIP_PHASE_LABELS = {
    "render_phase_strip_chrome_ms": "控件",
    "render_phase_strip_chips_ms": "词块",
    "render_phase_strip_layout_ms": "布局",
    "render_phase_strip_pill_ms": "胶囊",
    "render_phase_strip_transition_ms": "过渡",
}
# chrome 控件阶段内部的四个子阶段；只用于候选条内部拆解表的细分列，不计入 STRIP_PHASE_KEYS 的子阶段之和。
CHROME_SUBPHASE_KEYS = [
    "render_phase_strip_chrome_snapshot_ms",
    "render_phase_strip_chrome_topbar_ms",
    "render_phase_strip_chrome_layout_ms",
    "render_phase_strip_chrome_decor_ms",
]
CHROME_SUBPHASE_LABELS = {
    "render_phase_strip_chrome_snapshot_ms": "控件·快照",
    "render_phase_strip_chrome_topbar_ms": "控件·顶栏",
    "render_phase_strip_chrome_layout_ms": "控件·布局",
    "render_phase_strip_chrome_decor_ms": "控件·装饰",
}
# 距上次 9/26 网格切换的笔数按四档归并，0/1/2 单独保留，其余并入 3+。
GRID_CHANGE_BUCKET_ORDER = ["0", "1", "2", "3+", "未知"]
ENGINE_PHASE_KEYS = [
    "engine_phase_ffi_ms",
    "engine_phase_decode_ms",
    "engine_phase_snapshot_ms",
]
ENGINE_PHASE_LABELS = {
    "engine_phase_ffi_ms": "FFI 调用",
    "engine_phase_decode_ms": "响应解码",
    "engine_phase_snapshot_ms": "快照映射",
}
# 引擎调用期间的缺页增量分档；旧行没有该键时落进「未知」，不按 0 计。
ENGINE_PAGE_FAULT_BUCKET_ORDER = ["0", "1-50", "51-200", "201-1000", "1000+", "未知"]


def engine_page_fault_bucket(raw: Any) -> str:
    if not isinstance(raw, int) or isinstance(raw, bool):
        return "未知"
    if raw <= 0:
        return "0"
    if raw <= 50:
        return "1-50"
    if raw <= 200:
        return "51-200"
    if raw <= 1000:
        return "201-1000"
    return "1000+"

DIAG_LINE_RE = re.compile(
    r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) \[p(?P<pid>\d+)\] (?P<msg>.+)$"
)
MEM_RE = re.compile(r"\bmem=(\d+)\s+avail=(-|\d+)\b")


# 分位数公式（复核「分位数需统一」）：本脚本全部用 `round((n - 1) * p)` 下标（索引下取整、
# 截到 [0, n-1]）。07:05 报告的渲染返回 P50 用另一公式 `ceil(n * p) - 1`（最近秩）会得 34.15 ms，
# 本脚本得 34.68 ms；两公式不同，跨版本比较必须用同一算法重算该组并写明所用公式。
PERCENTILE_FORMULA = "round((n - 1) * p)"


def percentile_nearest_rank(sorted_values: list[float], p: float) -> float | None:
    """按 `PERCENTILE_FORMULA` = `round((n - 1) * p)` 下标计算分位数。"""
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


ENGINE_STAGE_KEYS = [
    "engine_stage_matcher_ms",
    "engine_stage_beam_ms",
    "engine_stage_lex_regular_ms",
    "engine_stage_lex_long_ms",
    "engine_stage_compositional_ms",
    "engine_stage_sqlite_or_fallback_ms",
    "engine_stage_dict_rank_ms",
    "engine_stage_rerank_ms",
    "engine_stage_post_decode_ms",
]
# 任务 E1：候选处理互不重叠拆分（提交路径每段只归属一次，可直接相加）。
CANDIDATE_STAGE_KEYS = [
    "engine_stage_post_collect_batches_ms",
    "engine_stage_post_first_rerank_ms",
    "engine_stage_post_second_rerank_ms",
    "engine_stage_post_merge_ms",
]
# 任务 E2：Beam 搜索规模（计数，非毫秒）。
BEAM_SCALE_KEYS = [
    "engine_stage_beam_expansions",
    "engine_stage_beam_states_peak",
    "engine_stage_beam_pruned",
]
# 任务 F2：Beam 精确计数（单位：尝试/位置/前缀；旧字段保留）。
BEAM_PRECISE_KEYS = [
    "engine_stage_beam_expand_attempts",
    "engine_stage_beam_reach_filtered",
    "engine_stage_beam_trie_filtered",
    "engine_stage_beam_candidate_prefixes",
    "engine_stage_beam_positions_lower_filtered",
    "engine_stage_beam_positions_prior_filtered",
    "engine_stage_beam_prefixes_dropped_geometry",
    "engine_stage_beam_prefixes_dropped_prior",
    "engine_stage_beam_prefixes_dropped_prune",
    "engine_stage_beam_prefixes_dropped_ceiling",
    "engine_stage_beam_prefixes_kept",
]
# 任务 F1/G2：续滑路径计时与计数（按执行标志过滤；单笔为 nil/缺键）。
CONTINUATION_STAGE_KEYS = [
    "post_multi_lattice_ms",
    "post_multi_lattice_candidates",
    "post_backtrack_ms",
]


def _is_number(value: Any) -> bool:
    """整数/浮点都算数值；布尔值不算（避免 `True` 冒充 1）。null/字符串不算。"""
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _has_valid_number(row: dict[str, Any], key: str) -> bool:
    """G2：按值与类型判定该键是否有效（数值、非布尔、非 null/字符串）。"""
    return key in row and row[key] is not None and _is_number(row[key])


def _field_presence(rows: list[dict[str, Any]], keys: list[str]) -> dict[str, int]:
    """按行分组：missing（无任一有效键）/ partial（部分有效键）/ complete（全部有效键）。

    G2：只看 key 是否存在会被 null/字符串/布尔骗过，必须按值与类型判定，避免进入求和。
    """
    missing = partial = complete = 0
    for row in rows:
        present = sum(1 for key in keys if _has_valid_number(row, key))
        if present == 0:
            missing += 1
        elif present == len(keys):
            complete += 1
        else:
            partial += 1
    return {"missing": missing, "partial": partial, "complete": complete}
DOWN_SEGMENT_KEYS = ["down_to_feedback_ms", "feedback_to_lift_ms", "lift_to_request_ms"]


def _pair_identity(row: dict[str, Any]) -> tuple[str, int] | None:
    """一行的配对身份 `(session_id, stroke_id)`；缺会话号或缺笔号（旧格式）返回 None。"""
    stroke = row.get("stroke_id")
    session = row.get("session_id")
    if isinstance(stroke, int) and isinstance(session, str) and session:
        return (session, int(stroke))
    return None


def stratified_paired_summary(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """主表分层：按布局、引擎路径、起滑曲线、手势是否达到 1 秒分组统计已配对且已处理的请求。

    手势时长取 `down_to_feedback_ms + feedback_to_lift_ms`，两侧齐备才参与 ≥1 s 判定，否则记「未知」。
    """
    groups: dict[tuple[Any, ...], list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        down = r.get("down_to_feedback_ms")
        feedback = r.get("feedback_to_lift_ms")
        if isinstance(down, (int, float)) and isinstance(feedback, (int, float)):
            gesture = "≥1s" if (float(down) + float(feedback)) >= 1000.0 else "<1s"
        else:
            gesture = "未知"
        key = (
            int(r.get("grid", 0) or 0),
            str(r.get("engine_path") or "unknown"),
            str(r.get("curve") or "unknown"),
            gesture,
        )
        groups[key].append(r)
    summary: list[dict[str, Any]] = []
    for key, items in sorted(groups.items(), key=lambda kv: tuple(str(part) for part in kv[0])):
        metrics = {
            name: summarize_ms_list(
                [float(it[name]) for it in items if isinstance(it.get(name), (int, float))]
            )
            for name in ("engine_ms", "total_to_render_ms", "first_frame_proxy_ms")
        }
        summary.append(
            {
                "grid": key[0],
                "engine_path": key[1],
                "curve": key[2],
                "gesture": key[3],
                "samples": len(items),
                "metrics": metrics,
            }
        )
    return summary


def pair_by_stroke_id(directory: Path) -> dict[str, Any]:
    """按 `(session_id, stroke_id)` 一对一配对两份日志（本轮之后的新日志）。

    分类计数：已配对且已处理（主表样本）、已配对但被拒绝、点按/取消等非滑行触摸行（不当滑行配对）、
    仅性能、仅触摸、缺会话号或笔号（旧格式，报歧义不合并）、两侧重复键、配对行构建号或键区不一致。
    只统计匿名计数与毫秒，不读任何输入内容。
    """
    touch_rows = read_jsonl_pair(directory, "glide-start-touches.jsonl")
    perf_rows = read_jsonl_pair(directory, "glide-performance-timeline.jsonl")

    touch_by_key: dict[tuple[str, int], list[dict[str, Any]]] = defaultdict(list)
    perf_by_key: dict[tuple[str, int], list[dict[str, Any]]] = defaultdict(list)
    touch_missing: list[dict[str, Any]] = []
    perf_missing: list[dict[str, Any]] = []
    for row in touch_rows:
        identity = _pair_identity(row)
        if identity is None:
            touch_missing.append(row)
        else:
            touch_by_key[identity].append(row)
    for row in perf_rows:
        identity = _pair_identity(row)
        if identity is None:
            perf_missing.append(row)
        else:
            perf_by_key[identity].append(row)

    # 一对一：同一键在两侧都恰好一行才配；任一侧重复即单列，不参与配对。
    unique_touch_keys = {k for k, rows_ in touch_by_key.items() if len(rows_) == 1}
    unique_perf_keys = {k for k, rows_ in perf_by_key.items() if len(rows_) == 1}
    duplicate_touch_keys = {k: len(rows_) for k, rows_ in touch_by_key.items() if len(rows_) > 1}
    duplicate_perf_keys = {k: len(rows_) for k, rows_ in perf_by_key.items() if len(rows_) > 1}

    paired_handled_rows: list[dict[str, Any]] = []
    paired_rejected_rows: list[dict[str, Any]] = []
    non_glide_pairs = 0
    meta_mismatch_pairs = 0
    for key in unique_touch_keys & unique_perf_keys:
        touch_row = touch_by_key[key][0]
        perf_row = perf_by_key[key][0]
        # 禁止把点按、取消、丢弃的触摸行当滑行配对。
        if str(touch_row.get("out") or "") != "glide":
            non_glide_pairs += 1
            continue
        touch_grid = touch_row.get("grid")
        perf_grid = perf_row.get("grid")
        meta_consistent = (
            str(touch_row.get("build") or "") == str(perf_row.get("build") or "")
            and isinstance(touch_grid, int)
            and touch_grid == perf_grid
        )
        if not meta_consistent:
            meta_mismatch_pairs += 1
            continue
        if perf_row.get("handled") is True and not perf_row.get("reject_reason"):
            paired_handled_rows.append(perf_row)
        else:
            paired_rejected_rows.append(perf_row)

    reject_reasons: Counter[str] = Counter()
    for r in perf_rows:
        if r.get("reject_reason"):
            reject_reasons[str(r["reject_reason"])] += 1
    paired_reject_reasons: Counter[str] = Counter(
        str(r["reject_reason"]) for r in paired_rejected_rows if r.get("reject_reason")
    )
    builds = Counter(str(r["build"]) for r in touch_rows if r.get("build"))
    # 主表分位数只看已配对且已处理的行；全量性能另有附表。
    segments = {
        key: summarize_ms_list(
            [float(r[key]) for r in paired_handled_rows if isinstance(r.get(key), (int, float))]
        )
        for key in DOWN_SEGMENT_KEYS
    }
    stages = {
        key: summarize_ms_list(
            [float(r[key]) for r in paired_handled_rows if _is_number(r.get(key))]
        )
        for key in ENGINE_STAGE_KEYS
    }
    stage_samples = sum(1 for r in paired_handled_rows if any(key in r for key in ENGINE_STAGE_KEYS))

    # 任务 G2：按 post_path 区分首笔/续滑词网格/续滑回溯/其他续滑/未知（旧数据缺路径）。
    def _path_key(row: dict[str, Any]) -> str:
        raw = row.get("engine_stage_post_path")
        if isinstance(raw, str) and raw:
            return raw
        return "unknown"

    path_groups = Counter(_path_key(r) for r in paired_handled_rows)

    # 任务 F1：按 E1 字段完整性分组（missing / partial / complete），分位数只在完整行上算，
    # 避免旧引擎缺键被当成 0 参与；「部分字段」单列不混入分位数。
    e1_fields = _field_presence(paired_handled_rows, CANDIDATE_STAGE_KEYS)
    e1_complete_rows = [
        r for r in paired_handled_rows if all(_has_valid_number(r, key) for key in CANDIDATE_STAGE_KEYS)
    ]
    e1_executed = {
        "collect": sum(1 for r in e1_complete_rows if r.get("engine_stage_post_collect_executed") is True),
        "first_rerank": sum(1 for r in e1_complete_rows if r.get("engine_stage_post_first_rerank_executed") is True),
        "second_rerank": sum(1 for r in e1_complete_rows if r.get("engine_stage_post_second_rerank_executed") is True),
        "merge": sum(1 for r in e1_complete_rows if r.get("engine_stage_post_merge_executed") is True),
    }

    # 单笔四段只在**单笔适用行**上统计：路径必须为 single_stroke（或旧数据缺路径），且执行标记未标 false。
    # 续滑行四段为 0 且未执行；若混入会拉低单笔 P50（G2：不能仅看字段是否存在）。
    def _is_single_stroke(row: dict[str, Any]) -> bool:
        path = _path_key(row)
        if path not in ("single_stroke", "unknown"):
            return False
        return (
            row.get("engine_stage_post_collect_executed") is not False
            and row.get("engine_stage_post_first_rerank_executed") is not False
        )

    e1_applicable_rows = [r for r in e1_complete_rows if _is_single_stroke(r)]
    e1_non_applicable = len(e1_complete_rows) - len(e1_applicable_rows)
    # H2：各段按“是否执行”独立过滤，不再共用单笔分母——未执行的段写 0 会把 P50 拉成 0。
    # 每个阶段字段对应一个执行标记（没有标记的旧数据视为已执行）。
    def _stage_executed(row: dict[str, Any], key: str) -> bool:
        flag_key = {
            "engine_stage_post_collect_batches_ms": "engine_stage_post_collect_executed",
            "engine_stage_post_first_rerank_ms": "engine_stage_post_first_rerank_executed",
            "engine_stage_post_second_rerank_ms": "engine_stage_post_second_rerank_executed",
            "engine_stage_post_merge_ms": "engine_stage_post_merge_executed",
        }[key]
        flag = row.get(flag_key)
        return flag is not False

    candidate_stages = {
        key: summarize_ms_list(
            [float(r[key]) for r in e1_applicable_rows
             if _is_number(r.get(key)) and _stage_executed(r, key)]
        )
        for key in CANDIDATE_STAGE_KEYS
    }
    candidate_stage_samples = len(e1_applicable_rows)
    # 触发率与可评估样本用同一分母：单笔适用行里 post_second_rerank 为 true 的比例。
    second_rerank_count = sum(1 for r in e1_applicable_rows if r.get("engine_stage_post_second_rerank") is True)
    second_rerank_rate = (
        round(second_rerank_count / candidate_stage_samples, 4) if candidate_stage_samples else None
    )
    # H2：每段执行时的样本数与每笔平均摊销（执行段求和 ÷ 全部单笔适用行，未执行计 0）。
    stage_executed_counts = {
        key: sum(1 for r in e1_applicable_rows
                 if _is_number(r.get(key)) and _stage_executed(r, key))
        for key in CANDIDATE_STAGE_KEYS
    }
    stage_amortized_mean = {
        key: (
            round(sum(float(r[key]) for r in e1_applicable_rows
                      if _is_number(r.get(key)) and _stage_executed(r, key)) / candidate_stage_samples, 4)
            if candidate_stage_samples else None
        )
        for key in CANDIDATE_STAGE_KEYS
    }
    # 逐笔求和后再取分位数（四段互不重叠；只对单笔适用行求和，未执行段计零）。
    e1_sums = [
        sum(float(r[key]) for key in CANDIDATE_STAGE_KEYS) for r in e1_applicable_rows
    ]
    e1_sum_summary = summarize_ms_list(e1_sums)

    beam_scale = {
        key: summarize_ms_list(
            [float(r[key]) for r in paired_handled_rows if _is_number(r.get(key))]
        )
        for key in BEAM_SCALE_KEYS
    }
    beam_scale_samples = sum(1 for r in paired_handled_rows if any(key in r for key in BEAM_SCALE_KEYS))
    # 任务 F2：Beam 精确计数，按同单位分母；用完整行（全部精确键）算，部分行单列。
    beam_fields = _field_presence(paired_handled_rows, BEAM_PRECISE_KEYS)
    beam_complete_rows = [
        r for r in paired_handled_rows if all(_has_valid_number(r, key) for key in BEAM_PRECISE_KEYS)
    ]
    beam_precise = {
        key: summarize_ms_list(
            [float(r[key]) for r in beam_complete_rows if _is_number(r.get(key))]
        )
        for key in BEAM_PRECISE_KEYS
    }
    beam_precise_samples = len(beam_complete_rows)
    # 同单位分母（完整行里各值之和）：剪枝率 = (reach+trie+geometry+prior+prune+ceiling 淘汰前缀) / 尝试扩展
    beam_totals = {
        key: int(sum(float(r[key]) for r in beam_complete_rows if _is_number(r.get(key))))
        for key in BEAM_PRECISE_KEYS
    }
    beam_rate = None
    if beam_totals.get("engine_stage_beam_expand_attempts", 0) > 0:
        dropped = sum(
            beam_totals.get(k, 0)
            for k in (
                "engine_stage_beam_reach_filtered",
                "engine_stage_beam_trie_filtered",
                "engine_stage_beam_prefixes_dropped_geometry",
                "engine_stage_beam_prefixes_dropped_prior",
                "engine_stage_beam_prefixes_dropped_prune",
                "engine_stage_beam_prefixes_dropped_ceiling",
            )
        )
        beam_rate = round(dropped / beam_totals["engine_stage_beam_expand_attempts"], 4)
    # 任务 F1 / G2 续滑路径：按 post_path 分组（首笔单列、词网格/回溯/其他续滑），
    # 阶段统计按执行标志过滤（词网格可能先跑空再回溯，两段可同笔触发，故按执行标志而非路径互斥）。
    continuation_rows = [r for r in paired_handled_rows if _path_key(r).startswith("continuation")]
    lattice_rows = [
        r for r in paired_handled_rows
        if r.get("engine_stage_post_multi_lattice_executed") is True
        or _path_key(r) == "continuation_lattice"
    ]
    backtrack_rows = [
        r for r in paired_handled_rows
        if r.get("engine_stage_post_backtrack_executed") is True
        or _path_key(r) == "continuation_backtrack"
    ]
    continuation = {
        "post_multi_lattice_ms": summarize_ms_list(
            [float(r["engine_stage_post_multi_lattice_ms"]) for r in lattice_rows
             if _is_number(r.get("engine_stage_post_multi_lattice_ms"))]
        ),
        "post_multi_lattice_candidates": summarize_ms_list(
            [float(r["engine_stage_post_multi_lattice_candidates"]) for r in lattice_rows
             if _is_number(r.get("engine_stage_post_multi_lattice_candidates"))]
        ),
        "post_backtrack_ms": summarize_ms_list(
            [float(r["engine_stage_post_backtrack_ms"]) for r in backtrack_rows
             if _is_number(r.get("engine_stage_post_backtrack_ms"))]
        ),
    }
    continuation_samples = len(continuation_rows)
    lattice_executed_samples = len(lattice_rows)
    backtrack_executed_samples = len(backtrack_rows)
    sessions = {k[0] for k in touch_by_key} | {k[0] for k in perf_by_key}
    return {
        "touch_rows": len(touch_rows),
        "perf_rows": len(perf_rows),
        "touch_missing_id": len(touch_missing),
        "perf_missing_id": len(perf_missing),
        "sessions": len(sessions),
        "paired_handled": len(paired_handled_rows),
        "paired_rejected": len(paired_rejected_rows),
        "paired_reject_reasons": dict(paired_reject_reasons),
        "paired_non_glide": non_glide_pairs,
        "paired_meta_mismatch": meta_mismatch_pairs,
        "perf_only": len(unique_perf_keys - unique_touch_keys),
        "touch_only": len(unique_touch_keys - unique_perf_keys),
        "duplicate_touch_keys": duplicate_touch_keys,
        "duplicate_perf_keys": duplicate_perf_keys,
        "reject_reasons": dict(reject_reasons),
        "builds": dict(builds),
        "segments": segments,
        "stages": stages,
        "stage_samples": stage_samples,
        "e1_field_presence": e1_fields,
        "candidate_stages": candidate_stages,
        "candidate_stage_samples": candidate_stage_samples,
        "stage_executed_counts": stage_executed_counts,
        "stage_amortized_mean": stage_amortized_mean,
        "e1_executed": e1_executed,
        "e1_non_applicable": e1_non_applicable,
        "e1_applicable_samples": len(e1_applicable_rows),
        "second_rerank_count": second_rerank_count,
        "second_rerank_rate": second_rerank_rate,
        "e1_sum_summary": e1_sum_summary,
        "beam_scale": beam_scale,
        "beam_scale_samples": beam_scale_samples,
        "beam_field_presence": beam_fields,
        "beam_precise": beam_precise,
        "beam_precise_samples": beam_precise_samples,
        "beam_totals": beam_totals,
        "beam_rate": beam_rate,
        "continuation": continuation,
        "continuation_samples": continuation_samples,
        "lattice_executed_samples": lattice_executed_samples,
        "backtrack_executed_samples": backtrack_executed_samples,
        "path_groups": dict(path_groups),
        "stratified": stratified_paired_summary(paired_handled_rows),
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

        # 只统计带任一阶段键的新版行，旧格式行缺少键不按 0 参与分位数。
        phase_items = [
            it
            for it in complete_items
            if any(isinstance(it.get(k), (int, float)) for k in RENDER_PHASE_KEYS)
        ]
        render_phases = {
            k: summarize_ms_list(
                [float(it[k]) for it in phase_items if isinstance(it.get(k), (int, float))]
            )
            for k in RENDER_PHASE_KEYS
        }
        strip_items = [
            it for it in complete_items if any(isinstance(it.get(k), (int, float)) for k in STRIP_PHASE_KEYS)
        ]
        strip_phases = {
            k: summarize_ms_list(
                [float(it[k]) for it in strip_items if isinstance(it.get(k), (int, float))]
            )
            for k in STRIP_PHASE_KEYS
        }
        strip_sums = [
            sum(float(it[k]) for k in STRIP_PHASE_KEYS)
            for it in strip_items
            if all(isinstance(it.get(k), (int, float)) for k in STRIP_PHASE_KEYS)
        ]
        render_strip_sum = summarize_ms_list(strip_sums)
        chrome_subphase_items = [
            it for it in complete_items if any(isinstance(it.get(k), (int, float)) for k in CHROME_SUBPHASE_KEYS)
        ]
        chrome_subphases = {
            k: summarize_ms_list(
                [float(it[k]) for it in chrome_subphase_items if isinstance(it.get(k), (int, float))]
            )
            for k in CHROME_SUBPHASE_KEYS
        }

        # 引擎三段只在带任一引擎阶段键的新版行里统计；旧行缺少键不按 0 参与分位数。
        engine_phase_items = [
            it
            for it in complete_items
            if any(isinstance(it.get(k), (int, float)) for k in ENGINE_PHASE_KEYS)
        ]
        engine_phases = {
            k: summarize_ms_list(
                [float(it[k]) for it in engine_phase_items if isinstance(it.get(k), (int, float))]
            )
            for k in ENGINE_PHASE_KEYS
        }

        # 轨迹长度档位、距网格切换笔数与引擎缺页档分组；旧行缺少键时落进「未知」。
        sample_bucket_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
        grid_change_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
        page_fault_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
        for it in complete_items:
            raw_bucket = it.get("sample_count_bucket")
            bucket = str(raw_bucket) if isinstance(raw_bucket, str) and raw_bucket else "未知"
            sample_bucket_groups[bucket].append(it)
            raw_since = it.get("strokes_since_grid_change")
            if isinstance(raw_since, int) and not isinstance(raw_since, bool):
                since = "3+" if raw_since >= 3 else str(max(0, raw_since))
            else:
                since = "未知"
            grid_change_groups[since].append(it)
            page_fault_groups[engine_page_fault_bucket(it.get("engine_page_faults"))].append(it)

        def _extra_group(groups_map: dict[str, list[dict[str, Any]]], order: list[str]) -> list[dict[str, Any]]:
            keys = [k for k in order if k in groups_map] + sorted(
                k for k in groups_map if k not in order
            )
            out = []
            for key in keys:
                rows = groups_map[key]
                out.append(
                    {
                        "bucket": key,
                        "samples": len(rows),
                        "metrics": {
                            mk: summarize_ms_list(
                                [float(r[mk]) for r in rows if isinstance(r.get(mk), (int, float))]
                            )
                            for mk in ("engine_ms", "render_ms", "total_to_render_ms")
                        },
                    }
                )
            return out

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
                "render_phases": render_phases,
                "render_phase_samples": len(phase_items),
                "render_strip_phases": strip_phases,
                "render_strip_samples": len(strip_items),
                "render_strip_sum": render_strip_sum,
                "render_chrome_subphases": chrome_subphases,
                "render_chrome_subphase_samples": len(chrome_subphase_items),
                "engine_phases": engine_phases,
                "engine_phase_samples": len(engine_phase_items),
                "sample_count_buckets": _extra_group(sample_bucket_groups, ["1-8", "9-16", "17-24", "25-32", "33-48", "49-64", "65+"]),
                "strokes_since_grid_change_groups": _extra_group(grid_change_groups, GRID_CHANGE_BUCKET_ORDER),
                "engine_page_fault_groups": _extra_group(page_fault_groups, ENGINE_PAGE_FAULT_BUCKET_ORDER),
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
                        "sample_count_bucket": it.get("sample_count_bucket"),
                        "stroke_index": it.get("stroke_index"),
                        "strokes_since_grid_change": it.get("strokes_since_grid_change"),
                        "render_phases": {
                            k: it.get(k)
                            for k in RENDER_PHASE_KEYS + STRIP_PHASE_KEYS + CHROME_SUBPHASE_KEYS
                            if isinstance(it.get(k), (int, float))
                        },
                        "engine_phases": {
                            k: it.get(k)
                            for k in ENGINE_PHASE_KEYS
                            if isinstance(it.get(k), (int, float))
                        },
                        "engine_page_faults": it.get("engine_page_faults"),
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
    pairing: dict[str, Any],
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
            "### 2.0 笔号配对与配对口径主表（已配对且已处理）",
            "",
            f"- **配对身份**：`(session_id, stroke_id)` 一对一；触摸行 {pairing['touch_rows']} | 性能行 {pairing['perf_rows']} | 会话数 {pairing['sessions']}",
            f"- **分位数公式**：`{PERCENTILE_FORMULA}`（全脚本统一；与 07:05 报告的 `ceil(n*p)-1` 不同，跨版本比较须用同一算法重算并写明）。",
            f"- **已配对且已处理（主表样本）**：{pairing['paired_handled']}"
            f" | **已配对但拒绝**：{pairing['paired_rejected']}"
            f" | **非滑行触摸行（点按/取消不当滑行）**：{pairing['paired_non_glide']}"
            f" | **仅性能**：{pairing['perf_only']}"
            f" | **仅触摸**：{pairing['touch_only']}",
        ]
    )
    anomaly_lines = []
    if pairing["touch_missing_id"] or pairing["perf_missing_id"]:
        anomaly_lines.append(
            f"- **缺会话号/笔号（旧格式，报歧义不合并）**：触摸 {pairing['touch_missing_id']} / 性能 {pairing['perf_missing_id']}"
        )
    if pairing["duplicate_touch_keys"]:
        anomaly_lines.append(f"- **触摸重复键**：{len(pairing['duplicate_touch_keys'])} 个")
    if pairing["duplicate_perf_keys"]:
        anomaly_lines.append(f"- **性能重复键**：{len(pairing['duplicate_perf_keys'])} 个")
    if pairing["paired_meta_mismatch"]:
        anomaly_lines.append(f"- **配对行构建号/键区不一致**：{pairing['paired_meta_mismatch']}")
    if pairing["paired_reject_reasons"]:
        anomaly_lines.append(f"- **已配对拒绝原因**：{pairing['paired_reject_reasons']}")
    lines.extend(anomaly_lines if anomaly_lines else ["- **配对异常**：无"])
    lines.extend(
        [
            "",
            "主表按布局、引擎路径、起滑曲线、手势是否达到 1 秒分层（手势时长 = `down_to_feedback_ms + feedback_to_lift_ms`）：",
            "",
            "| 键区 | 引擎路径 | 曲线 | 手势时长 | 样本 | 引擎 P50/P95 | 总渲染 P50/P95 | 首帧代理 P50/P95 |",
            "|---:|---|---|---|---:|---:|---:|---:|",
        ]
    )
    if pairing["stratified"]:
        for group in pairing["stratified"]:
            metrics = group["metrics"]
            lines.append(
                f"| {group['grid']} | {group['engine_path']} | {group['curve']} | {group['gesture']} | {group['samples']}"
                f" | {fmt_num(metrics['engine_ms']['p50'])} / {fmt_num(metrics['engine_ms']['p95'])}"
                f" | {fmt_num(metrics['total_to_render_ms']['p50'])} / {fmt_num(metrics['total_to_render_ms']['p95'])}"
                f" | {fmt_num(metrics['first_frame_proxy_ms']['p50'])} / {fmt_num(metrics['first_frame_proxy_ms']['p95'])} |"
            )
    else:
        lines.append("| - | - | - | - | 0 | - / - | - / - | - / - |")

    if pairing["candidate_stage_samples"]:
        presence = pairing["e1_field_presence"]
        rate = pairing["second_rerank_rate"]
        lines.extend(
            [
                "",
                "### 2.0.0 候选处理互不重叠拆分（任务 E1：收集/首轮重排/二次重排/候选合并，可直接相加）",
                "",
                f"- 完整行 {pairing['candidate_stage_samples']} 笔（缺失 {presence['missing']} / 部分 {presence['partial']} / 完整 {presence['complete']}；仅完整行参与分位数）。",
                f"- 触发二次重排 `head_changed` {pairing['second_rerank_count']} 笔，触发率 {fmt_num((rate or 0) * 100, 1)}%（同一分母 = 完整行）。",
                f"- 非适用行（续滑路径，四段标记为 false）{pairing['e1_non_applicable']} 笔。执行计数：{pairing['e1_executed']}",
                f"- 四段逐笔和 P50/P95/max = {fmt_num(pairing['e1_sum_summary']['p50'])} / {fmt_num(pairing['e1_sum_summary']['p95'])} / {fmt_num(pairing['e1_sum_summary']['max'])} ms。",
                "- 各段分母互不共用：执行耗时按**执行该段的样本**统计（未执行写 0 不拉低 P50），每笔平均摊销 = 执行段之和 ÷ 全部单笔适用行。",
                "",
                "| 段 | 执行样本 | 执行 P50 (ms) | 执行 P95 (ms) | 执行最大 (ms) | 每笔平均摊销 (ms) |",
                "|---|---:|---:|---:|---:|---:|",
            ]
        )
        for key in CANDIDATE_STAGE_KEYS:
            stat = pairing["candidate_stages"][key]
            label = key.removeprefix("engine_stage_")
            lines.append(
                f"| {label} | {pairing['stage_executed_counts'][key]} | {fmt_num(stat['p50'])} | "
                f"{fmt_num(stat['p95'])} | {fmt_num(stat['max'])} | {fmt_num(pairing['stage_amortized_mean'][key])} |"
            )

    if pairing["continuation_samples"]:
        lines.extend(
            [
                "",
                "### 2.0.0.2 续滑路径（非单笔：词网格 / 回溯；按执行标志过滤，两段可同笔触发）",
                "",
                f"- 续滑笔数 {pairing['continuation_samples']}；词网格执行 {pairing['lattice_executed_samples']} 笔，回溯执行 {pairing['backtrack_executed_samples']} 笔；路径分组：{pairing['path_groups']}",
                "",
                "| 指标 | P50 | P95 | 最大 |",
                "|---|---:|---:|---:|",
            ]
        )
        for key in CONTINUATION_STAGE_KEYS:
            stat = pairing["continuation"][key]
            lines.append(
                f"| {key} | {fmt_num(stat['p50'])} | {fmt_num(stat['p95'])} | {fmt_num(stat['max'])} |"
            )

    if pairing["beam_scale_samples"]:
        lines.extend(
            [
                "",
                "### 2.0.0.1 Beam 搜索规模（任务 E2：扩展次数 / 活跃状态峰值 / 剪枝丢弃数，计数非毫秒）",
                "",
                f"- 样本 {pairing['beam_scale_samples']} 笔。",
                "",
                "| 指标 | P50 | P95 | 最大 |",
                "|---|---:|---:|---:|",
            ]
        )
        for key in BEAM_SCALE_KEYS:
            stat = pairing["beam_scale"][key]
            label = key.removeprefix("engine_stage_")
            lines.append(
                f"| {label} | {fmt_num(stat['p50'])} | {fmt_num(stat['p95'])} | {fmt_num(stat['max'])} |"
            )

    if pairing["beam_precise_samples"]:
        totals = pairing["beam_totals"]
        lines.extend(
            [
                "",
                "### 2.0.0.3 Beam 精确计数（任务 F2：试探/过滤/位置/整条前缀分单位，同单位分母）",
                "",
                f"- 完整行 {pairing['beam_precise_samples']} 笔（缺失 {pairing['beam_field_presence']['missing']} / 部分 {pairing['beam_field_presence']['partial']} / 完整 {pairing['beam_field_presence']['complete']}）。",
                f"- 全量合计：尝试 {totals['engine_stage_beam_expand_attempts']}；可达滤 {totals['engine_stage_beam_reach_filtered']}；字典滤 {totals['engine_stage_beam_trie_filtered']}；进入几何前缀 {totals['engine_stage_beam_candidate_prefixes']}。",
                f"- 位置过滤：下界 {totals['engine_stage_beam_positions_lower_filtered']} / 先验 {totals['engine_stage_beam_positions_prior_filtered']}；整条前缀淘汰：几何 {totals['engine_stage_beam_prefixes_dropped_geometry']} / 先验 {totals['engine_stage_beam_prefixes_dropped_prior']} / 剪枝 {totals['engine_stage_beam_prefixes_dropped_prune']} / 上界 {totals['engine_stage_beam_prefixes_dropped_ceiling']}；保留 {totals['engine_stage_beam_prefixes_kept']}。",
                f"- 淘汰率（同单位分母：被过滤/淘汰之和 ÷ 尝试扩展）= {fmt_num((pairing['beam_rate'] or 0) * 100, 1)}%（旧 `beam_pruned / beam_expansions` 不可相除）。",
                "",
                "| 指标 | P50 | P95 | 最大 |",
                "|---|---:|---:|---:|",
            ]
        )
        for key in BEAM_PRECISE_KEYS:
            stat = pairing["beam_precise"][key]
            label = key.removeprefix("engine_stage_")
            lines.append(
                f"| {label} | {fmt_num(stat['p50'])} | {fmt_num(stat['p95'])} | {fmt_num(stat['max'])} |"
            )

    lines.extend(
        [
            "",
            "### 2.0.1 全量性能附表（含拒绝与未配对行，分母与主表不同）",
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

    lines.extend(
        [
            "",
            "### 2.1 `render()` 内部阶段拆解（仅统计带阶段字段的新版记录）",
            "",
            "| 键区 | 投递路径 | 阶段样本 | "
            + " | ".join(f"{RENDER_PHASE_LABELS[k]} P50/P95" for k in RENDER_PHASE_KEYS)
            + " | render_ms P50/P95 |",
            "|---:|---|---:|" + "---:|" * (len(RENDER_PHASE_KEYS) + 1),
        ]
    )
    for g in timeline["groups"]:
        phases = g.get("render_phases") or {}
        cells = []
        for key in RENDER_PHASE_KEYS:
            stat = phases.get(key) or {}
            cells.append(f"{fmt_num(stat.get('p50'))} / {fmt_num(stat.get('p95'))}")
        render_stat = g["stages"]["render_ms"]
        lines.append(
            f"| {g['grid']} | {g['delivery_path']} | {g.get('render_phase_samples', 0)} | "
            + " | ".join(cells)
            + f" | {fmt_num(render_stat['p50'])} / {fmt_num(render_stat['p95'])} |"
        )

    lines.extend(
        [
            "",
            "### 2.1.1 候选条内部拆解（`candidateStrip` 的五个子阶段及控件四个子阶段）",
            "",
            "| 键区 | 投递路径 | 子阶段样本 | "
            + " | ".join(
                (f"{STRIP_PHASE_LABELS[k]} P50/P95" + (
                    " | " + " | ".join(f"{CHROME_SUBPHASE_LABELS[c]} P50/P95" for c in CHROME_SUBPHASE_KEYS)
                    if k == "render_phase_strip_chrome_ms" else ""
                ))
                for k in STRIP_PHASE_KEYS
            )
            + " | 子阶段之和 P50 | 候选条 P50/P95 |",
            "|---:|---|---:|" + "---:|" * (len(STRIP_PHASE_KEYS) + len(CHROME_SUBPHASE_KEYS) + 2),
        ]
    )
    for g in timeline["groups"]:
        strip = g.get("render_strip_phases") or {}
        chrome_sub = g.get("render_chrome_subphases") or {}
        cells = []
        for key in STRIP_PHASE_KEYS:
            stat = strip.get(key) or {}
            cells.append(f"{fmt_num(stat.get('p50'))} / {fmt_num(stat.get('p95'))}")
            if key == "render_phase_strip_chrome_ms":
                for ckey in CHROME_SUBPHASE_KEYS:
                    cstat = chrome_sub.get(ckey) or {}
                    cells.append(f"{fmt_num(cstat.get('p50'))} / {fmt_num(cstat.get('p95'))}")
        strip_sum = g.get("render_strip_sum") or {}
        strip_parent = (g.get("render_phases") or {}).get("render_phase_candidate_strip_ms") or {}
        lines.append(
            f"| {g['grid']} | {g['delivery_path']} | {g.get('render_strip_samples', 0)} | "
            + " | ".join(cells)
            + f" | {fmt_num(strip_sum.get('p50'))} | "
            + f"{fmt_num(strip_parent.get('p50'))} / {fmt_num(strip_parent.get('p95'))} |"
        )

    lines.extend(
        [
            "",
            "### 2.2 按轨迹长度档位分组（engine_ms / render_ms / total_to_render_ms 的 P50、P95、样本数）",
            "",
            "| 键区 | 投递路径 | 轨迹采样点档 | 样本数 | engine_ms P50/P95 | render_ms P50/P95 | total_to_render_ms P50/P95 |",
            "|---:|---|---|---:|---:|---:|---:|",
        ]
    )
    for g in timeline["groups"]:
        for row in g.get("sample_count_buckets", []):
            m = row["metrics"]
            lines.append(
                f"| {g['grid']} | {g['delivery_path']} | {row['bucket']} | {row['samples']} | "
                f"{fmt_num(m['engine_ms']['p50'])} / {fmt_num(m['engine_ms']['p95'])} | "
                f"{fmt_num(m['render_ms']['p50'])} / {fmt_num(m['render_ms']['p95'])} | "
                f"{fmt_num(m['total_to_render_ms']['p50'])} / {fmt_num(m['total_to_render_ms']['p95'])} |"
            )

    lines.extend(
        [
            "",
            "### 2.3 按距切换 9/26 网格的笔数分组（engine_ms / render_ms / total_to_render_ms 的 P50、P95、样本数）",
            "",
            "| 键区 | 投递路径 | 距切换网格笔数 | 样本数 | engine_ms P50/P95 | render_ms P50/P95 | total_to_render_ms P50/P95 |",
            "|---:|---|---|---:|---:|---:|---:|",
        ]
    )
    for g in timeline["groups"]:
        for row in g.get("strokes_since_grid_change_groups", []):
            m = row["metrics"]
            lines.append(
                f"| {g['grid']} | {g['delivery_path']} | {row['bucket']} | {row['samples']} | "
                f"{fmt_num(m['engine_ms']['p50'])} / {fmt_num(m['engine_ms']['p95'])} | "
                f"{fmt_num(m['render_ms']['p50'])} / {fmt_num(m['render_ms']['p95'])} | "
                f"{fmt_num(m['total_to_render_ms']['p50'])} / {fmt_num(m['total_to_render_ms']['p95'])} |"
            )

    lines.extend(
        [
            "",
            "### 2.4 引擎调用三段拆解（FFI / 解码 / 快照，仅统计带引擎阶段字段的新版记录）",
            "",
            "| 键区 | 投递路径 | 阶段样本 | "
            + " | ".join(f"{ENGINE_PHASE_LABELS[k]} P50/P95" for k in ENGINE_PHASE_KEYS)
            + " | engine_ms P50/P95 |",
            "|---:|---|---:|" + "---:|" * (len(ENGINE_PHASE_KEYS) + 1),
        ]
    )
    for g in timeline["groups"]:
        phases = g.get("engine_phases") or {}
        cells = []
        for key in ENGINE_PHASE_KEYS:
            stat = phases.get(key) or {}
            cells.append(f"{fmt_num(stat.get('p50'))} / {fmt_num(stat.get('p95'))}")
        eng = g["stages"]["engine_ms"]
        lines.append(
            f"| {g['grid']} | {g['delivery_path']} | {g.get('engine_phase_samples', 0)} | "
            + " | ".join(cells)
            + f" | {fmt_num(eng['p50'])} / {fmt_num(eng['p95'])} |"
        )

    lines.extend(
        [
            "",
            "### 2.5 `engine_ms` 按引擎期间缺页数分档（P50、P95、样本数；旧行无该键时归入「未知」）",
            "",
            "| 键区 | 投递路径 | 缺页档 | 样本数 | engine_ms P50/P95 | render_ms P50/P95 | total_to_render_ms P50/P95 |",
            "|---:|---|---|---:|---:|---:|---:|",
        ]
    )
    for g in timeline["groups"]:
        for row in g.get("engine_page_fault_groups", []):
            m = row["metrics"]
            lines.append(
                f"| {g['grid']} | {g['delivery_path']} | {row['bucket']} | {row['samples']} | "
                f"{fmt_num(m['engine_ms']['p50'])} / {fmt_num(m['engine_ms']['p95'])} | "
                f"{fmt_num(m['render_ms']['p50'])} / {fmt_num(m['render_ms']['p95'])} | "
                f"{fmt_num(m['total_to_render_ms']['p50'])} / {fmt_num(m['total_to_render_ms']['p95'])} |"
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
    print("--- 全量性能附表（含拒绝与未配对行，主表见下方笔号配对） ---")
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
        if g.get("render_phase_samples"):
            phase_parts = []
            for key in RENDER_PHASE_KEYS:
                stat = g["render_phases"][key]
                phase_parts.append(f"{RENDER_PHASE_LABELS[key]}(p50={fmt_num(stat['p50'])}, p95={fmt_num(stat['p95'])})")
            print(f"    render 阶段 [grid={g['grid']}] samples={g['render_phase_samples']} " + " ".join(phase_parts))
        if g.get("render_strip_samples"):
            strip_parts = []
            strip = g.get("render_strip_phases") or {}
            for key in STRIP_PHASE_KEYS:
                stat = strip.get(key) or {}
                strip_parts.append(
                    f"{STRIP_PHASE_LABELS[key]}(p50={fmt_num(stat.get('p50'))}, p95={fmt_num(stat.get('p95'))})"
                )
            strip_sum = g.get("render_strip_sum") or {}
            strip_parent = (g.get("render_phases") or {}).get("render_phase_candidate_strip_ms") or {}
            print(
                f"    render 候选条内部 [grid={g['grid']}] samples={g['render_strip_samples']} "
                + " ".join(strip_parts)
                + f" 子阶段之和p50={fmt_num(strip_sum.get('p50'))} 候选条p50={fmt_num(strip_parent.get('p50'))}"
            )
        if g.get("engine_phase_samples"):
            engine_parts = []
            for key in ENGINE_PHASE_KEYS:
                stat = (g.get("engine_phases") or {}).get(key) or {}
                engine_parts.append(
                    f"{ENGINE_PHASE_LABELS[key]}(p50={fmt_num(stat.get('p50'))}, p95={fmt_num(stat.get('p95'))})"
                )
            print(
                f"    引擎三段 [grid={g['grid']}] samples={g['engine_phase_samples']} "
                + " ".join(engine_parts)
            )
        for row in g.get("engine_page_fault_groups", []):
            if row["bucket"] == "未知" or row["samples"] == 0:
                continue
            m = row["metrics"]
            print(
                f"    引擎缺页档 [grid={g['grid']}] bucket={row['bucket']} samples={row['samples']} "
                f"engine(p50={fmt_num(m['engine_ms']['p50'])}, p95={fmt_num(m['engine_ms']['p95'])})"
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

    stroke_pairing = pair_by_stroke_id(directory)
    print("=== 笔号配对（session_id + stroke_id 一对一） ===")
    print(
        f"触摸行 {stroke_pairing['touch_rows']} | 性能行 {stroke_pairing['perf_rows']}"
        f" | 会话数 {stroke_pairing['sessions']}"
        f" | 已配对且已处理（主表） {stroke_pairing['paired_handled']}"
        f" | 已配对但拒绝 {stroke_pairing['paired_rejected']}"
        f" | 非滑行触摸行（点按/取消不当滑行） {stroke_pairing['paired_non_glide']}"
        f" | 仅性能 {stroke_pairing['perf_only']}"
        f" | 仅触摸 {stroke_pairing['touch_only']}"
    )
    anomaly_parts = []
    if stroke_pairing["touch_missing_id"] or stroke_pairing["perf_missing_id"]:
        anomaly_parts.append(
            f"缺会话号/笔号（旧格式，报歧义不合并）: 触摸 {stroke_pairing['touch_missing_id']} / 性能 {stroke_pairing['perf_missing_id']}"
        )
    if stroke_pairing["duplicate_touch_keys"]:
        anomaly_parts.append(f"触摸重复键 {len(stroke_pairing['duplicate_touch_keys'])}")
    if stroke_pairing["duplicate_perf_keys"]:
        anomaly_parts.append(f"性能重复键 {len(stroke_pairing['duplicate_perf_keys'])}")
    if stroke_pairing["paired_meta_mismatch"]:
        anomaly_parts.append(f"配对行构建号/键区不一致 {stroke_pairing['paired_meta_mismatch']}")
    for part in anomaly_parts:
        print(f"  异常: {part}")
    if stroke_pairing["paired_reject_reasons"]:
        print(f"已配对拒绝原因: {stroke_pairing['paired_reject_reasons']}")
    if stroke_pairing["reject_reasons"]:
        print(f"全量拒绝原因（含未配对行）: {stroke_pairing['reject_reasons']}")
    if stroke_pairing["builds"]:
        print(f"构建号: {stroke_pairing['builds']}")
    print("--- 主表（已配对且已处理；按布局/引擎/曲线/手势是否达到 1 秒分层） ---")
    if stroke_pairing["stratified"]:
        print(
            "| 布局 | 引擎 | 曲线 | 手势 | 样本 | 引擎 P50/P95 | 总渲染 P50/P95 | 首帧代理 P50/P95 |"
        )
        for group in stroke_pairing["stratified"]:
            metrics = group["metrics"]
            print(
                f"| {group['grid']} | {group['engine_path']} | {group['curve']} | {group['gesture']}"
                f" | {group['samples']}"
                f" | {fmt_num(metrics['engine_ms']['p50'])} / {fmt_num(metrics['engine_ms']['p95'])}"
                f" | {fmt_num(metrics['total_to_render_ms']['p50'])} / {fmt_num(metrics['total_to_render_ms']['p95'])}"
                f" | {fmt_num(metrics['first_frame_proxy_ms']['p50'])} / {fmt_num(metrics['first_frame_proxy_ms']['p95'])} |"
            )
    else:
        print("（无已配对且已处理的样本）")
    for key in DOWN_SEGMENT_KEYS:
        stat = stroke_pairing["segments"][key]
        if stat["p50"] is not None:
            print(f"  主表分段 {key}: p50={fmt_num(stat['p50'])} p95={fmt_num(stat['p95'])} max={fmt_num(stat['max'])}")
    if stroke_pairing["stage_samples"]:
        parts = []
        for key in ENGINE_STAGE_KEYS:
            stat = stroke_pairing["stages"][key]
            if stat["p50"] is not None:
                parts.append(f"{key.removeprefix('engine_stage_')}(p50={fmt_num(stat['p50'])}, p95={fmt_num(stat['p95'])})")
        print(f"  主表引擎逐笔阶段 samples={stroke_pairing['stage_samples']} " + " ".join(parts))
    if stroke_pairing["candidate_stage_samples"]:
        parts = []
        for key in CANDIDATE_STAGE_KEYS:
            stat = stroke_pairing["candidate_stages"][key]
            if stat["p50"] is not None:
                n = stroke_pairing["stage_executed_counts"][key]
                amort = stroke_pairing["stage_amortized_mean"][key]
                parts.append(
                    f"{key.removeprefix('engine_stage_')}(n={n}, p50={fmt_num(stat['p50'])}, p95={fmt_num(stat['p95'])}, 摊销={fmt_num(amort)})"
                )
        presence = stroke_pairing["e1_field_presence"]
        print(
            f"  主表候选处理拆分（互不重叠） samples={stroke_pairing['candidate_stage_samples']}"
            f"（缺失 {presence['missing']} / 部分 {presence['partial']} / 完整 {presence['complete']}）"
            f" 二次重排={stroke_pairing['second_rerank_count']}"
            f"（率 {fmt_num((stroke_pairing['second_rerank_rate'] or 0) * 100, 1)}%）"
            f" 非适用(续滑)={stroke_pairing['e1_non_applicable']} " + " ".join(parts)
        )
        print(
            f"  四段逐笔和 P50/P95/max = {fmt_num(stroke_pairing['e1_sum_summary']['p50'])} / "
            f"{fmt_num(stroke_pairing['e1_sum_summary']['p95'])} / {fmt_num(stroke_pairing['e1_sum_summary']['max'])} ms"
        )
    if stroke_pairing["continuation_samples"]:
        parts = []
        for key in CONTINUATION_STAGE_KEYS:
            stat = stroke_pairing["continuation"][key]
            if stat["p50"] is not None:
                parts.append(f"{key}(p50={fmt_num(stat['p50'])}, p95={fmt_num(stat['p95'])})")
        print(
            f"  主表续滑路径 samples={stroke_pairing['continuation_samples']} 路径分组={stroke_pairing['path_groups']}"
            f" 词网格执行={stroke_pairing['lattice_executed_samples']} 回溯执行={stroke_pairing['backtrack_executed_samples']} "
            + " ".join(parts)
        )
    if stroke_pairing["beam_scale_samples"]:
        parts = []
        for key in BEAM_SCALE_KEYS:
            stat = stroke_pairing["beam_scale"][key]
            if stat["p50"] is not None:
                parts.append(f"{key.removeprefix('engine_stage_')}(p50={fmt_num(stat['p50'])}, max={fmt_num(stat['max'])})")
        print(f"  主表 Beam 搜索规模 samples={stroke_pairing['beam_scale_samples']} " + " ".join(parts))
    if stroke_pairing["beam_precise_samples"]:
        totals = stroke_pairing["beam_totals"]
        print(
            f"  主表 Beam 精确计数（同单位） samples={stroke_pairing['beam_precise_samples']}"
            f"（缺失 {stroke_pairing['beam_field_presence']['missing']} / 部分 {stroke_pairing['beam_field_presence']['partial']} / 完整 {stroke_pairing['beam_field_presence']['complete']}）"
            f" 尝试={totals['engine_stage_beam_expand_attempts']}"
            f" 可达滤={totals['engine_stage_beam_reach_filtered']} 字典滤={totals['engine_stage_beam_trie_filtered']}"
            f" 进入几何前缀={totals['engine_stage_beam_candidate_prefixes']}"
            f" 位置滤(下界/先验)={totals['engine_stage_beam_positions_lower_filtered']}/{totals['engine_stage_beam_positions_prior_filtered']}"
            f" 整条淘汰(几何/先验/剪枝/上界)={totals['engine_stage_beam_prefixes_dropped_geometry']}/{totals['engine_stage_beam_prefixes_dropped_prior']}/{totals['engine_stage_beam_prefixes_dropped_prune']}/{totals['engine_stage_beam_prefixes_dropped_ceiling']}"
            f" 保留={totals['engine_stage_beam_prefixes_kept']}"
            f" 淘汰率={fmt_num((stroke_pairing['beam_rate'] or 0) * 100, 1)}%"
        )

    if markdown_path:
        md = render_markdown(directory, touches, timeline, diag, stroke_pairing)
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
        # 追加带阶段字段、轨迹档位与笔序的新格式行（混在同一 grid=26 组里），以及一条无这些键的旧格式行。
        new_rows = [
            {
                "ts": "2026-12-18T04:05:00.000Z",
                "kind": "glide_timeline",
                "stroke_id": 11,
                "grid": 26,
                "delivery_path": "async",
                "handled": True,
                "lift_to_enqueue_ms": 0.2,
                "queue_wait_ms": 0.4,
                "engine_ms": 9.0,
                "main_hop_ms": 0.3,
                "render_ms": 2.5,
                "total_to_render_ms": 12.4,
                "first_frame_proxy_ms": 14.0,
                "render_phase_state_update_ms": 0.5,
                "render_phase_candidate_merge_ms": 0.4,
                "render_phase_candidate_strip_ms": 0.6,
                "render_phase_panel_annotations_ms": 0.1,
                "render_phase_spelling_strip_ms": 0.3,
                "render_phase_glosses_ms": 0.05,
                "render_phase_online_candidates_ms": 0.1,
                "render_phase_tail_ms": 0.05,
                "render_phase_other_ms": 0.4,
                "render_phase_strip_chrome_ms": 0.1,
                "render_phase_strip_chips_ms": 0.2,
                "render_phase_strip_layout_ms": 0.15,
                "render_phase_strip_pill_ms": 0.1,
                "render_phase_strip_transition_ms": 0.05,
                "render_phase_strip_chrome_snapshot_ms": 0.03,
                "render_phase_strip_chrome_topbar_ms": 0.04,
                "render_phase_strip_chrome_layout_ms": 0.02,
                "render_phase_strip_chrome_decor_ms": 0.01,
                "sample_count_bucket": "9-16",
                "stroke_index": 0,
                "strokes_since_grid_change": 0,
                "engine_phase_ffi_ms": 3.5,
                "engine_phase_decode_ms": 2.5,
                "engine_phase_snapshot_ms": 1.5,
                "engine_page_faults": 0,
            },
            {
                "ts": "2026-12-18T04:05:02.000Z",
                "kind": "glide_timeline",
                "stroke_id": 12,
                "grid": 26,
                "delivery_path": "async",
                "handled": True,
                "lift_to_enqueue_ms": 0.2,
                "queue_wait_ms": 0.4,
                "engine_ms": 4.0,
                "main_hop_ms": 0.3,
                "render_ms": 1.5,
                "total_to_render_ms": 6.4,
                "first_frame_proxy_ms": 7.0,
                "render_phase_state_update_ms": 0.3,
                "render_phase_candidate_merge_ms": 0.2,
                "render_phase_candidate_strip_ms": 0.4,
                "render_phase_panel_annotations_ms": 0.05,
                "render_phase_spelling_strip_ms": 0.2,
                "render_phase_glosses_ms": 0.05,
                "render_phase_online_candidates_ms": 0.05,
                "render_phase_tail_ms": 0.1,
                "render_phase_other_ms": 0.15,
                "render_phase_strip_chrome_ms": 0.05,
                "render_phase_strip_chips_ms": 0.1,
                "render_phase_strip_layout_ms": 0.1,
                "render_phase_strip_pill_ms": 0.1,
                "render_phase_strip_transition_ms": 0.05,
                "render_phase_strip_chrome_snapshot_ms": 0.02,
                "render_phase_strip_chrome_topbar_ms": 0.01,
                "render_phase_strip_chrome_layout_ms": 0.01,
                "render_phase_strip_chrome_decor_ms": 0.01,
                "sample_count_bucket": "25-32",
                "stroke_index": 3,
                "strokes_since_grid_change": 3,
                "engine_phase_ffi_ms": 1.5,
                "engine_phase_decode_ms": 1.0,
                "engine_phase_snapshot_ms": 0.5,
                "engine_page_faults": 120,
            },
            {
                "ts": "2026-12-18T04:05:04.000Z",
                "kind": "glide_timeline",
                "stroke_id": 13,
                "grid": 9,
                "delivery_path": "async",
                "handled": True,
                "lift_to_enqueue_ms": 0.2,
                "queue_wait_ms": 0.4,
                "engine_ms": 5.0,
                "main_hop_ms": 0.3,
                "render_ms": 2.0,
                "total_to_render_ms": 7.9,
                "first_frame_proxy_ms": 9.0,
            },
        ]
        tl_rows.extend(new_rows)
        (d / "glide-performance-timeline.jsonl").write_text(
            "\n".join(json.dumps(r) for r in tl_rows) + "\n", encoding="utf-8"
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
        groups_by_key = {(g["grid"], g["delivery_path"]): g for g in timeline["groups"]}

        # 旧格式组（原 3 行 + 追加的 1 行旧行）：无阶段字段，分组落「未知」。
        g9 = groups_by_key[(9, "async")]
        assert g9["render_phase_samples"] == 0
        assert all(stat["p50"] is None and stat["p95"] is None for stat in g9["render_phases"].values())
        bucket9 = {row["bucket"]: row for row in g9["sample_count_buckets"]}
        assert list(bucket9.keys()) == ["未知"]
        assert bucket9["未知"]["samples"] == 4
        since9 = {row["bucket"]: row for row in g9["strokes_since_grid_change_groups"]}
        assert list(since9.keys()) == ["未知"]

        # 混合组：grid=26 原有 7 条旧行 + 2 条新行 = 9 条；阶段样本只数新行。
        g26 = groups_by_key[(26, "async")]
        assert g26["total"] == 9
        assert g26["complete"] == 9
        assert g26["render_phase_samples"] == 2
        expected_merge = sorted([0.4, 0.2])
        assert g26["render_phases"]["render_phase_candidate_merge_ms"]["p50"] == percentile_nearest_rank(expected_merge, 0.50)
        assert g26["render_phases"]["render_phase_candidate_merge_ms"]["p95"] == percentile_nearest_rank(expected_merge, 0.95)
        expected_state = sorted([0.5, 0.3])
        assert g26["render_phases"]["render_phase_state_update_ms"]["p50"] == percentile_nearest_rank(expected_state, 0.50)
        buckets26 = {row["bucket"]: row for row in g26["sample_count_buckets"]}
        assert buckets26["9-16"]["samples"] == 1
        assert buckets26["25-32"]["samples"] == 1
        assert buckets26["未知"]["samples"] == 7
        assert buckets26["9-16"]["metrics"]["engine_ms"]["p50"] == 9.0
        since26 = {row["bucket"]: row for row in g26["strokes_since_grid_change_groups"]}
        assert since26["0"]["samples"] == 1
        assert since26["3+"]["samples"] == 1
        assert since26["未知"]["samples"] == 7

        # 阶段键与诊断键必须只是数字或档位字符串，不能带文本；旧格式行保持原样。
        for row in new_rows[:2]:
            for key in RENDER_PHASE_KEYS:
                assert isinstance(row[key], (int, float))
            for key in ENGINE_PHASE_KEYS:
                assert isinstance(row[key], (int, float))
            assert isinstance(row["engine_page_faults"], int)
            assert isinstance(row["stroke_index"], int)
            assert isinstance(row["strokes_since_grid_change"], int)
            assert isinstance(row["sample_count_bucket"], str)
        assert g26["render_strip_samples"] == 2
        assert g26["render_strip_phases"]["render_phase_strip_chips_ms"]["p50"] == percentile_nearest_rank(
            sorted([0.2, 0.1]), 0.50
        )
        assert g26["render_strip_sum"]["p50"] == 0.4
        assert g26["render_chrome_subphase_samples"] == 2
        assert g26["render_chrome_subphases"]["render_phase_strip_chrome_snapshot_ms"]["p50"] == percentile_nearest_rank(
            sorted([0.03, 0.02]), 0.50
        )
        assert g26["render_chrome_subphases"]["render_phase_strip_chrome_topbar_ms"]["p50"] == percentile_nearest_rank(
            sorted([0.04, 0.01]), 0.50
        )
        assert g26["render_chrome_subphases"]["render_phase_strip_chrome_layout_ms"]["p50"] == percentile_nearest_rank(
            sorted([0.02, 0.01]), 0.50
        )
        assert g26["render_chrome_subphases"]["render_phase_strip_chrome_decor_ms"]["p50"] == percentile_nearest_rank(
            sorted([0.01, 0.01]), 0.50
        )
        # 引擎三段与缺页档：旧格式 grid=9 组全部落「未知」，grid=26 组只统计带键的新行。
        assert g9["engine_phase_samples"] == 0
        assert all(stat["p50"] is None and stat["p95"] is None for stat in g9["engine_phases"].values())
        faults9 = {row["bucket"]: row for row in g9["engine_page_fault_groups"]}
        assert list(faults9.keys()) == ["未知"]
        assert faults9["未知"]["samples"] == 4
        assert g26["engine_phase_samples"] == 2
        assert g26["engine_phases"]["engine_phase_ffi_ms"]["p50"] == percentile_nearest_rank(
            sorted([3.5, 1.5]), 0.50
        )
        assert g26["engine_phases"]["engine_phase_ffi_ms"]["p95"] == percentile_nearest_rank(
            sorted([3.5, 1.5]), 0.95
        )
        assert g26["engine_phases"]["engine_phase_decode_ms"]["p50"] == percentile_nearest_rank(
            sorted([2.5, 1.0]), 0.50
        )
        assert g26["engine_phases"]["engine_phase_snapshot_ms"]["p50"] == percentile_nearest_rank(
            sorted([1.5, 0.5]), 0.50
        )
        faults26 = {row["bucket"]: row for row in g26["engine_page_fault_groups"]}
        assert faults26["0"]["samples"] == 1
        assert faults26["51-200"]["samples"] == 1
        assert faults26["未知"]["samples"] == 7
        assert faults26["0"]["metrics"]["engine_ms"]["p50"] == 9.0
        assert faults26["51-200"]["metrics"]["engine_ms"]["p50"] == 4.0
        for key in (
            *RENDER_PHASE_KEYS,
            *STRIP_PHASE_KEYS,
            *CHROME_SUBPHASE_KEYS,
            *ENGINE_PHASE_KEYS,
            "engine_page_faults",
            "sample_count_bucket",
            "stroke_index",
            "strokes_since_grid_change",
        ):
            assert key not in new_rows[2]

        md_out = d / "report.md"
        assert analyze_directory(d, markdown_path=md_out, run_replay=False) == 0
        assert md_out.is_file()
        md_text = md_out.read_text(encoding="utf-8")
        assert "### 2.1 `render()` 内部阶段拆解" in md_text
        assert "### 2.1.1 候选条内部拆解" in md_text
        assert "控件·快照 P50/P95" in md_text
        assert "控件·顶栏 P50/P95" in md_text
        assert "控件·布局 P50/P95" in md_text
        assert "控件·装饰 P50/P95" in md_text
        assert "| 26 | async | 2 | 0.05 / 0.10 | 0.02 / 0.03 | 0.01 / 0.04 | 0.01 / 0.02 | 0.01 / 0.01 |" in md_text
        assert "### 2.2 按轨迹长度档位分组" in md_text
        assert "### 2.3 按距切换 9/26 网格的笔数分组" in md_text
        assert "| 9 | async | 0 | - / - |" in md_text
        assert "| 26 | async | 9-16 | 1 |" in md_text
        assert "| 26 | async | 25-32 | 1 |" in md_text
        assert "| 26 | async | 0 | 1 |" in md_text
        assert "| 26 | async | 3+ | 1 |" in md_text
        assert "| 26 | async | 未知 | 7 |" in md_text
        assert "| 9 | async | 未知 | 4 |" in md_text
        assert "### 2.4 引擎调用三段拆解" in md_text
        assert "### 2.5 `engine_ms` 按引擎期间缺页数分档" in md_text
        assert "| 26 | async | 2 | 1.50 / 3.50 |" in md_text
        assert "| 26 | async | 0 | 1 | 9.00 / 9.00 |" in md_text
        assert "| 26 | async | 51-200 | 1 | 4.00 / 4.00 |" in md_text
        assert "| 26 | async | 未知 | 7 |" in md_text
        assert "| 9 | async | 未知 | 4 |" in md_text
        assert "### 2.0 笔号配对与配对口径主表" in md_text
        assert "### 2.0.1 全量性能附表" in md_text

    # 任务 E1：候选处理互不重叠拆分（引擎阶段新增字段）在配对主表输出并保留旧字段。
    with tempfile.TemporaryDirectory(prefix="s1s6-candidate-stage-selftest-") as td:
        c = Path(td)
        sid = "cccccccccccccccc"
        base = {
            "kind": "glide_timeline", "session_id": sid, "grid": 26, "delivery_path": "async",
            "handled": True, "engine_ms": 30.0, "total_to_render_ms": 40.0, "first_frame_proxy_ms": 45.0,
            "build": "0.54.0(1)", "engine_path": "builtin", "curve": "smoothDecay",
            "down_to_feedback_ms": 60.0, "feedback_to_lift_ms": 400.0,
            "engine_stage_matcher_ms": 0.2, "engine_stage_beam_ms": 6.0,
            "engine_stage_lex_regular_ms": 3.0, "engine_stage_lex_long_ms": 1.0,
            "engine_stage_compositional_ms": 2.0, "engine_stage_compositional_hits": 4,
            "engine_stage_sqlite_or_fallback_ms": 0.0, "engine_stage_dict_rank_ms": 2.0,
            "engine_stage_rerank_ms": 5.0, "engine_stage_post_decode_ms": 8.0,
            "engine_stage_post_collect_batches_ms": 1.5, "engine_stage_post_first_rerank_ms": 4.0,
            "engine_stage_post_second_rerank_ms": 2.5, "engine_stage_post_merge_ms": 0.5,
            "engine_stage_post_collect_readings": 2, "engine_stage_post_collect_rows": 40,
            "engine_stage_post_first_rerank_candidates": 40, "engine_stage_post_second_rerank_candidates": 36,
            "engine_stage_post_merge_candidates": 44,
            "engine_stage_beam_expansions": 120, "engine_stage_beam_states_peak": 48,
            "engine_stage_beam_pruned": 900,
        }
        touch = {
            "kind": "touch", "v": 1, "session_id": sid, "stroke_id": 1, "grid": 26,
            "curve": "smoothDecay", "out": "glide", "build": "0.54.0(1)",
        }
        perf_second = {**base, "stroke_id": 1, "engine_stage_post_second_rerank": True}
        perf_first = {**base, "stroke_id": 2}
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 2}) + "\n", encoding="utf-8"
        )
        (c / "glide-performance-timeline.jsonl").write_text(
            json.dumps(perf_second) + "\n" + json.dumps(perf_first) + "\n", encoding="utf-8"
        )
        pairing = pair_by_stroke_id(c)
        assert pairing["paired_handled"] == 2 and pairing["second_rerank_count"] == 1
        assert pairing["candidate_stage_samples"] == 2
        assert pairing["candidate_stages"]["engine_stage_post_collect_batches_ms"]["p50"] == 1.5
        assert pairing["candidate_stages"]["engine_stage_post_first_rerank_ms"]["p50"] == 4.0
        assert pairing["candidate_stages"]["engine_stage_post_second_rerank_ms"]["p50"] == 2.5
        assert pairing["candidate_stages"]["engine_stage_post_merge_ms"]["p50"] == 0.5
        assert pairing["beam_scale_samples"] == 2
        assert pairing["beam_scale"]["engine_stage_beam_expansions"]["p50"] == 120
        assert pairing["beam_scale"]["engine_stage_beam_states_peak"]["p50"] == 48
        assert pairing["beam_scale"]["engine_stage_beam_pruned"]["p50"] == 900
        md_c = c / "candidate-stage.md"
        assert analyze_directory(c, markdown_path=md_c, run_replay=False) == 0
        md_c_text = md_c.read_text(encoding="utf-8")
        assert "### 2.0.0 候选处理互不重叠拆分" in md_c_text
        # H2：新表含「执行样本 / 执行 P50 / 每笔平均摊销」三列。
        for label, p50 in (
            ("post_collect_batches_ms", "1.50"),
            ("post_first_rerank_ms", "4.00"),
            ("post_second_rerank_ms", "2.50"),
            ("post_merge_ms", "0.50"),
        ):
            assert f"| {label} |" in md_c_text, label
            assert f"| {p50} |" in md_c_text, (label, p50)

        # 任务 F1：用同一目录改造成「1 条完整行 + 1 条仅有二次重排标志的行」——
        # 样本数必须只数完整行（1 笔），触发次数也只能来自同一分母（≤ 1），
        # 对齐复核反例（曾被算成 E1 样本 1 笔、二次重排 2 笔）。
        complete_row = {**perf_second, "stroke_id": 3}
        only_flag_row = {
            "kind": "glide_timeline", "session_id": sid, "grid": 26, "delivery_path": "async",
            "handled": True, "engine_ms": 30.0, "total_to_render_ms": 40.0,
            "first_frame_proxy_ms": 45.0, "build": "0.54.0(1)", "engine_path": "builtin",
            "curve": "smoothDecay", "down_to_feedback_ms": 60.0, "feedback_to_lift_ms": 400.0,
            "stroke_id": 4, "engine_stage_post_second_rerank": True,
        }
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 2}) + "\n"
            + json.dumps({**touch, "stroke_id": 3}) + "\n" + json.dumps({**touch, "stroke_id": 4}) + "\n",
            encoding="utf-8",
        )
        (c / "glide-performance-timeline.jsonl").write_text(
            json.dumps(perf_first) + "\n" + json.dumps(complete_row) + "\n" + json.dumps(only_flag_row) + "\n",
            encoding="utf-8",
        )
        mixed = pair_by_stroke_id(c)
        assert mixed["paired_handled"] == 3
        # 组成：perf_first / complete_row 为完整行，only_flag 为缺失行。
        assert mixed["e1_field_presence"] == {"missing": 1, "partial": 0, "complete": 2}, mixed["e1_field_presence"]
        assert mixed["candidate_stage_samples"] == 2
        assert mixed["second_rerank_count"] == 1
        assert mixed["second_rerank_rate"] == 0.5
        # 部分字段行：只给 CANDIDATE_STAGE_KEYS 其中两个，其余缺 → 应落 partial，不进分位数。
        partial_row = {
            **{k: v for k, v in base.items()},
            "stroke_id": 5,
            "engine_stage_post_collect_batches_ms": 1.0,
            "engine_stage_post_first_rerank_ms": 2.0,
        }
        for k in CANDIDATE_STAGE_KEYS:
            if k not in ("engine_stage_post_collect_batches_ms", "engine_stage_post_first_rerank_ms"):
                partial_row.pop(k, None)
        partial_row["handled"] = True
        (c / "glide-performance-timeline.jsonl").write_text(
            json.dumps(perf_first) + "\n" + json.dumps(complete_row) + "\n"
            + json.dumps(only_flag_row) + "\n" + json.dumps(partial_row) + "\n",
            encoding="utf-8",
        )
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 2}) + "\n"
            + json.dumps({**touch, "stroke_id": 3}) + "\n" + json.dumps({**touch, "stroke_id": 4}) + "\n"
            + json.dumps({**touch, "stroke_id": 5}) + "\n",
            encoding="utf-8",
        )
        with_partial = pair_by_stroke_id(c)
        assert with_partial["e1_field_presence"] == {"missing": 1, "partial": 1, "complete": 2}
        assert with_partial["candidate_stage_samples"] == 2, "部分字段行不得进入 E1 分位数"

        # 非适用（续滑）行：四段标记 False、耗时为 0，路径续滑；不得被算作 E1 完整样本的“零耗时”。
        cont_row = {
            **{k: v for k, v in base.items()},
            "stroke_id": 6,
            "engine_stage_post_path": "continuation_lattice",
            "engine_stage_post_collect_executed": False,
            "engine_stage_post_first_rerank_executed": False,
            "engine_stage_post_second_rerank_executed": False,
            "engine_stage_post_merge_executed": False,
            "engine_stage_post_collect_batches_ms": 0.0,
            "engine_stage_post_first_rerank_ms": 0.0,
            "engine_stage_post_second_rerank_ms": 0.0,
            "engine_stage_post_merge_ms": 0.0,
            "engine_stage_post_multi_lattice_executed": True,
            "engine_stage_post_multi_lattice_ms": 0.7,
            "engine_stage_post_multi_lattice_candidates": 9,
            "engine_stage_post_backtrack_executed": False,
            "engine_stage_post_backtrack_ms": 0.3,
        }
        (c / "glide-performance-timeline.jsonl").write_text(
            json.dumps(perf_first) + "\n" + json.dumps(complete_row) + "\n" + json.dumps(cont_row) + "\n",
            encoding="utf-8",
        )
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 2}) + "\n"
            + json.dumps({**touch, "stroke_id": 3}) + "\n" + json.dumps({**touch, "stroke_id": 6}) + "\n",
            encoding="utf-8",
        )
        cont = pair_by_stroke_id(c)
        assert cont["e1_non_applicable"] == 1
        assert cont["continuation_samples"] == 1
        assert cont["continuation"]["post_multi_lattice_ms"]["p50"] == 0.7
        assert cont["continuation"]["post_multi_lattice_candidates"]["p50"] == 9
        # 未执行回溯（flag=false）：回溯分位数不得用该行凑数，应为 None。
        assert cont["continuation"]["post_backtrack_ms"]["p50"] is None
        assert cont["path_groups"].get("continuation_lattice") == 1
        assert cont["lattice_executed_samples"] == 1 and cont["backtrack_executed_samples"] == 0

        # 布尔值不能冒充数值参与分位数（F1 / 复核“排除布尔型冒充数值”）。
        bool_row = {**only_flag_row, "stroke_id": 7, "engine_stage_post_first_rerank_ms": True}
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 7}) + "\n", encoding="utf-8"
        )
        (c / "glide-performance-timeline.jsonl").write_text(
            json.dumps(bool_row) + "\n", encoding="utf-8"
        )
        bool_pairing = pair_by_stroke_id(c)
        assert bool_pairing["candidate_stages"]["engine_stage_post_first_rerank_ms"]["p50"] is None

        # F2：Beam 精确计数同单位率（避免旧字段混单位相除）。构造 10 次尝试、3 次过滤 → rate 0.3。
        beam_row = {
            **base, "stroke_id": 8,
            "engine_stage_beam_expand_attempts": 10,
            "engine_stage_beam_reach_filtered": 1,
            "engine_stage_beam_trie_filtered": 1,
            "engine_stage_beam_candidate_prefixes": 8,
            "engine_stage_beam_positions_lower_filtered": 0,
            "engine_stage_beam_positions_prior_filtered": 0,
            "engine_stage_beam_prefixes_dropped_geometry": 1,
            "engine_stage_beam_prefixes_dropped_prior": 0,
            "engine_stage_beam_prefixes_dropped_prune": 0,
            "engine_stage_beam_prefixes_dropped_ceiling": 0,
            "engine_stage_beam_prefixes_kept": 7,
        }
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 8}) + "\n", encoding="utf-8"
        )
        (c / "glide-performance-timeline.jsonl").write_text(json.dumps(beam_row) + "\n", encoding="utf-8")
        beam_pairing = pair_by_stroke_id(c)
        assert beam_pairing["beam_precise_samples"] == 1
        assert beam_pairing["beam_totals"]["engine_stage_beam_expand_attempts"] == 10
        assert beam_pairing["beam_rate"] == 0.3, beam_pairing["beam_rate"]

        # G2：null / 字符串字段不算有效数值（不能凭“存在”进入完整行或求和）。
        null_str_row = {
            **base, "stroke_id": 9,
            "engine_stage_post_collect_batches_ms": None,
            "engine_stage_post_first_rerank_ms": "1.5",
        }
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 9}) + "\n", encoding="utf-8"
        )
        (c / "glide-performance-timeline.jsonl").write_text(json.dumps(null_str_row) + "\n", encoding="utf-8")
        null_pair = pair_by_stroke_id(c)
        # 其余两个键仍是有效数值，但 2 个被 null/字符串顶掉 → 只能算部分，不能进完整行。
        assert null_pair["e1_field_presence"] == {"missing": 0, "partial": 1, "complete": 0}, null_pair["e1_field_presence"]
        assert null_pair["candidate_stage_samples"] == 0

        # G2：词网格先跑空再回溯（双执行标记同笔为真）→ 路径归 continuation_other，
        # 两段按执行标记各自计入，不能互相排斥或重复计笔。
        dual_row = {
            **{k: v for k, v in base.items()},
            "stroke_id": 10,
            "engine_stage_post_path": "continuation_other",
            "engine_stage_post_collect_executed": False,
            "engine_stage_post_first_rerank_executed": False,
            "engine_stage_post_second_rerank_executed": False,
            "engine_stage_post_merge_executed": False,
            "engine_stage_post_multi_lattice_executed": True,
            "engine_stage_post_multi_lattice_ms": 0.6,
            "engine_stage_post_multi_lattice_candidates": 0,
            "engine_stage_post_backtrack_executed": True,
            "engine_stage_post_backtrack_ms": 0.2,
        }
        (c / "glide-start-touches.jsonl").write_text(
            json.dumps(touch) + "\n" + json.dumps({**touch, "stroke_id": 10}) + "\n", encoding="utf-8"
        )
        (c / "glide-performance-timeline.jsonl").write_text(json.dumps(dual_row) + "\n", encoding="utf-8")
        dual = pair_by_stroke_id(c)
        assert dual["lattice_executed_samples"] == 1
        assert dual["backtrack_executed_samples"] == 1
        assert dual["continuation_samples"] == 1, "同笔双执行不得计两笔"
        assert dual["path_groups"].get("continuation_other") == 1
        assert dual["continuation"]["post_multi_lattice_ms"]["p50"] == 0.6
        assert dual["continuation"]["post_backtrack_ms"]["p50"] == 0.2
        assert dual["candidate_stage_samples"] == 0, "续滑不得进入单笔分母"

    # H2：各段必须用独立分母——5 笔首笔中 1 笔二次重排 8 ms、4 笔未执行写 0。
    # 期望：触发率 1/5、二次重排执行耗时 P50 = 8 ms（不得被 4 个 0 拉成 0）、每笔平均摊销 1.6 ms。
    with tempfile.TemporaryDirectory(prefix="s1s6-h2-stage-selftest-") as td:
        h = Path(td)
        sid = "dddddddddddddddd"
        touch = {
            "kind": "touch", "v": 1, "session_id": sid, "grid": 26, "curve": "smoothDecay",
            "out": "glide", "build": "0.54.0(1)",
        }
        rows = []
        for i in range(5):
            executed = i == 0
            rows.append({
                "kind": "glide_timeline", "session_id": sid, "stroke_id": i + 1, "grid": 26,
                "delivery_path": "async", "handled": True, "engine_ms": 20.0,
                "total_to_render_ms": 30.0, "first_frame_proxy_ms": 33.0, "build": "0.54.0(1)",
                "engine_path": "builtin", "curve": "smoothDecay",
                "down_to_feedback_ms": 60.0, "feedback_to_lift_ms": 300.0,
                "engine_stage_post_path": "single_stroke",
                "engine_stage_post_collect_executed": True,
                "engine_stage_post_first_rerank_executed": True,
                "engine_stage_post_second_rerank_executed": executed,
                "engine_stage_post_merge_executed": True,
                "engine_stage_post_collect_batches_ms": 0.5,
                "engine_stage_post_first_rerank_ms": 1.0,
                "engine_stage_post_second_rerank_ms": 8.0 if executed else 0.0,
                "engine_stage_post_merge_ms": 0.2,
                "engine_stage_post_second_rerank": executed,
            })
        (h / "glide-start-touches.jsonl").write_text(
            "\n".join(json.dumps({**touch, "stroke_id": i + 1}) for i in range(5)) + "\n", encoding="utf-8"
        )
        (h / "glide-performance-timeline.jsonl").write_text(
            "\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8"
        )
        h2 = pair_by_stroke_id(h)
        assert h2["candidate_stage_samples"] == 5
        assert h2["second_rerank_count"] == 1
        assert h2["second_rerank_rate"] == 0.2, h2["second_rerank_rate"]
        assert h2["stage_executed_counts"]["engine_stage_post_second_rerank_ms"] == 1
        # 执行耗时 P50 仍是 8 ms（不被未执行的 0 拉低）。
        assert h2["candidate_stages"]["engine_stage_post_second_rerank_ms"]["p50"] == 8.0, (
            h2["candidate_stages"]["engine_stage_post_second_rerank_ms"]
        )
        # 每笔平均摊销 = 8 / 5 = 1.6 ms。
        assert h2["stage_amortized_mean"]["engine_stage_post_second_rerank_ms"] == 1.6
        # 首轮重排 5 笔都执行：P50 = 1.0，摊销 = 1.0。
        assert h2["stage_executed_counts"]["engine_stage_post_first_rerank_ms"] == 5
        assert h2["candidate_stages"]["engine_stage_post_first_rerank_ms"]["p50"] == 1.0
        # 逐笔四段总和保留未执行段零值：4 笔未执行二次重排(0)=1.7，1 笔执行=9.7 → P50 1.7、P95 9.7。
        assert h2["e1_sum_summary"]["p50"] == 1.7, h2["e1_sum_summary"]
        assert h2["e1_sum_summary"]["p95"] == 9.7, h2["e1_sum_summary"]

    with tempfile.TemporaryDirectory(prefix="s1s6-pairing-selftest-") as td:
        p = Path(td)
        sid_a = "aaaaaaaaaaaaaaaa"
        sid_b = "bbbbbbbbbbbbbbbb"
        base_row = {
            "kind": "glide_timeline",
            "delivery_path": "async",
            "handled": True,
            "lift_to_enqueue_ms": 0.2,
            "queue_wait_ms": 0.4,
            "main_hop_ms": 0.3,
            "render_ms": 1.1,
            "engine_path": "builtin",
            "curve": "smoothDecay",
            "down_to_feedback_ms": 60.0,
            "feedback_to_lift_ms": 120.0,
        }
        base_touch = {
            "kind": "touch",
            "v": 1,
            "curve": "smoothDecay",
            "grid": 26,
            "down_key": 6,
            "down": [20.0, 120.0],
            "rapid": False,
            "gap": False,
            "keys": [[0, 100, 100, 50]],
            "ev": [[20.0, 120.0, 0, 1], [60.0, 80.0, 20, 1]],
            "out": "glide",
            "build": "1.0(1)",
        }

        def touch(sid: str | None, stroke: int, out: str = "glide", grid: int = 26) -> dict[str, Any]:
            row = {**base_touch, "stroke_id": stroke, "out": out, "grid": grid}
            if sid is None:
                row.pop("session_id", None)
            else:
                row["session_id"] = sid
            return row

        def perf(
            sid: str | None,
            stroke: int,
            engine_ms: float,
            handled: bool = True,
            reject: str | None = None,
            grid: int = 26,
            build: str = "1.0(1)",
        ) -> dict[str, Any]:
            row = {
                **base_row,
                "stroke_id": stroke,
                "session_id": sid,
                "grid": grid,
                "engine_ms": engine_ms,
                "total_to_render_ms": engine_ms + 2.0,
                "handled": handled,
                "build": build,
            }
            if reject:
                row["reject_reason"] = reject
            return row

        # 会话 A：1 号配对且已处理（20 ms）；2 号取消笔只有触摸行；3 号配对但被拒绝；
        # 4 号性能重复键；5 号触摸是点按（不当滑行配对）；6 号构建号+键区不一致。
        # 会话 B：两次启动都从 1 号起算，但只有性能行（单侧开关）→ 未配对。
        # 旧格式行没有会话号 → 报歧义不合并；部分行放进 `.1` 轮转文件验证轮转读取；写入顺序故意乱序。
        rows_main_perf = [
            perf(sid_b, 1, 1.0),  # 会话 B 的 1 号：仅性能行
            perf(sid_a, 1, 20.0, grid=26),  # 唯一的配对已处理样本
            perf(sid_a, 3, 5.0, handled=False, reject="engine_unhandled"),
            perf(sid_a, 4, 2.0),  # 重复键的第一行
            perf(sid_a, 5, 3.0),
            perf(sid_a, 6, 4.0, grid=9, build="2.0(9)"),  # 与触摸行 grid/build 不一致
        ]
        rows_rotated_perf = [
            perf(sid_a, 4, 2.5),  # 重复键的第二行（轮转文件里）
            perf(None, 1, 1.0, grid=26),  # 旧格式：无会话号，报歧义不合并
        ]
        rows_touch = [
            touch(sid_a, 2, out="cancelled"),  # 取消笔：只有触摸行
            touch(sid_a, 1),
            touch(sid_a, 3),
            touch(sid_a, 4),
            touch(sid_a, 5, out="tap"),
            touch(sid_a, 6),
            touch(None, 1),  # 旧格式触摸行
        ]
        # 触摸与性能的行序各自打乱，验证配对不依赖文件顺序。
        (p / "glide-start-touches.jsonl").write_text(
            "\n".join(json.dumps(r) for r in reversed(rows_touch)) + "\n", encoding="utf-8"
        )
        (p / "glide-performance-timeline.jsonl.1").write_text(
            "\n".join(json.dumps(r) for r in rows_rotated_perf) + "\n", encoding="utf-8"
        )
        (p / "glide-performance-timeline.jsonl").write_text(
            "\n".join(json.dumps(r) for r in rows_main_perf) + "\n", encoding="utf-8"
        )
        pairing = pair_by_stroke_id(p)
        assert pairing["touch_rows"] == 7 and pairing["perf_rows"] == 8
        assert pairing["sessions"] == 2, f"两个启动会话: {pairing}"
        assert pairing["paired_handled"] == 1, f"只有会话 A 的 1 号配对且已处理: {pairing}"
        assert pairing["paired_rejected"] == 1 and pairing["paired_reject_reasons"] == {
            "engine_unhandled": 1
        }
        assert pairing["paired_non_glide"] == 1, "点按触摸行不得当滑行配对"
        assert pairing["paired_meta_mismatch"] == 1, "构建号/键区不一致单列"
        assert pairing["perf_only"] == 1, "会话 B 的 1 号无触摸行，仅性能"
        assert pairing["touch_only"] == 2, "取消笔与重复键笔都只有触摸行有配对资格"
        assert pairing["touch_missing_id"] == 1 and pairing["perf_missing_id"] == 1, "旧格式报歧义"
        assert pairing["duplicate_perf_keys"] == {(sid_a, 4): 2}, "重复键单列且不配对"
        assert pairing["duplicate_touch_keys"] == {}
        stratified = pairing["stratified"]
        assert len(stratified) == 1 and stratified[0]["samples"] == 1
        assert stratified[0]["gesture"] == "<1s"
        assert stratified[0]["metrics"]["engine_ms"]["p50"] == 20.0, (
            "配对统计必须只含已配对且已处理：1 笔、P50 20 ms，未配对的 1 ms 行不得混入"
        )
        assert pairing["segments"]["down_to_feedback_ms"]["p50"] == 60.0
        md_p = p / "pairing-report.md"
        assert analyze_directory(p, markdown_path=md_p, run_replay=False) == 0
        pairing_md = md_p.read_text(encoding="utf-8")
        assert "| 26 | builtin | smoothDecay | <1s | 1 | 20.00 / 20.00 |" in pairing_md
        assert "旧格式，报歧义不合并" in pairing_md
    print("self-test 通过：分位数、内存峰值/漂移、PID 切换与恢复首笔关联、阶段拆解与分组表、会话配对分类与主表分母全部校验正确。")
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
