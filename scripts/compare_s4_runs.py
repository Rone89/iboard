#!/usr/bin/env python3
"""对比 S4 盲测基线与候选结果：报告总计与分层 Wilson 95% CI、按来源分组自助法 CI、配对新赢/新输与 McNemar 检验。

对照完整性（P0 任务 C）：两侧 attestation 必须齐全且声明行数与实际行数、唯一 ID 数一致；
默认只接受同一评测程序、同一数据集、共享资源摘要一致的配对，且两侧都带注入的构建提交号。
跨配置研究（换程序/换数据集/换资源/旧 unknown 提交号）必须用对应 `--allow-*` 开关显式声明，
报告会标注这些对照变量。
"""

import json
import math
import random
import struct
import sys
from collections import defaultdict
from pathlib import Path

# 显式声明的跨配置开关；用到任何一个都会在报告头部标注对应对照变量。
CROSS_CONFIG_FLAGS = {
    "--allow-different-programs": "评测程序类型不同",
    "--allow-different-datasets": "数据集不同",
    "--allow-different-resources": "共享资源摘要不同",
    "--allow-unknown-commit": "构建提交号未知",
}


def wilson_95(k: int, n: int) -> tuple[float, float, float]:
    if n == 0:
        return (0.0, 0.0, 0.0)
    z = 1.959963984540054
    z2 = z * z
    p = k / n
    denom = 1.0 + z2 / n
    center = (p + z2 / (2.0 * n)) / denom
    half = (z * math.sqrt((p * (1.0 - p) + z2 / (4.0 * n)) / n)) / denom
    return (p, max(0.0, center - half), min(1.0, center + half))


def exact_mcnemar_p(n01: int, n10: int) -> float:
    n = n01 + n10
    if n == 0:
        return 1.0
    k = min(n01, n10)
    tail = sum(math.comb(n, i) for i in range(k + 1)) * (0.5 ** n)
    return min(1.0, 2.0 * tail)


def cluster_bootstrap_ci(pairs: list[tuple[dict, dict]], key_name: str, metric: str, n_boot: int = 2000) -> tuple[float, float]:
    groups = defaultdict(list)
    for b, c in pairs:
        groups[b[key_name]].append((1 if b[metric] else 0, 1 if c[metric] else 0))
    cluster_keys = sorted(groups.keys())
    if not cluster_keys:
        return (0.0, 0.0)
    rng = random.Random(20261217)
    diffs = []
    m = len(cluster_keys)
    for _ in range(n_boot):
        sum_b = 0
        sum_c = 0
        total = 0
        for _ in range(m):
            k = cluster_keys[rng.randrange(m)]
            for vb, vc in groups[k]:
                sum_b += vb
                sum_c += vc
                total += 1
        diffs.append((sum_c - sum_b) / total)
    diffs.sort()
    return (diffs[int(0.025 * n_boot)], diffs[int(0.975 * n_boot)])


def load_jsonl(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def split_attestation(rows: list[dict], label: str) -> tuple[dict | None, list[dict]]:
    atts = [r for r in rows if r.get("kind") == "attestation"]
    results = [r for r in rows if r.get("kind") != "attestation"]
    if len(atts) > 1:
        raise SystemExit(f"{label}: attestation 行多于 1 条（{len(atts)}）")
    return (atts[0] if atts else None), results


def check_duplicate_ids(rows: list[dict], label: str) -> None:
    ids = [r["id"] for r in rows]
    dupes = sorted({i for i in ids if ids.count(i) > 1})
    if dupes:
        raise SystemExit(f"{label}: 存在重复样本 id（{dupes[:5]}），无法配对比较")


def check_row_counts(att: dict, rows: list[dict], label: str) -> None:
    """声明行数/唯一 ID 数必须与文件实际内容一致；截断或拼错的归档在这里被拒绝。"""
    ids = [r["id"] for r in rows]
    declared_rows = att.get("dataset_rows")
    declared_unique = att.get("dataset_unique_ids")
    if not isinstance(declared_rows, int) or not isinstance(declared_unique, int):
        raise SystemExit(
            f"{label}: attestation 缺少 dataset_rows/dataset_unique_ids，无法核对文件完整性"
        )
    if declared_rows != len(rows):
        raise SystemExit(
            f"{label}: 声明 {declared_rows} 条结果，实际只有 {len(rows)} 条——文件可能被截断或拼错"
        )
    if declared_unique != len(set(ids)):
        raise SystemExit(
            f"{label}: 声明 {declared_unique} 个唯一 ID，实际 {len(set(ids))} 个"
        )


def parse_turn_arc_discount(att: dict, label: str) -> float:
    """旧档缺键按 0 兼容；显式值必须是 [0, 1] 内的有限数值（拒绝 bool、字符串、NaN/Inf 与越界）。"""
    if "turn_arc_discount" not in att:
        return 0.0
    raw = att["turn_arc_discount"]
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        raise SystemExit(f"{label} attestation 的 turn_arc_discount 不是有效数值: {raw!r}")
    try:
        value = float(raw)
    except (OverflowError, ValueError):
        raise SystemExit(f"{label} attestation 的 turn_arc_discount 不是有效数值: {raw!r}")
    if not math.isfinite(value) or not (0.0 <= value <= 1.0):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_discount 必须是 [0, 1] 内的有限数值: {raw!r}"
        )
    return value


def parse_turn_arc_mode(att: dict, label: str) -> str:
    """旧档缺键按 raw 兼容；显式值必须是字符串 raw、runs 或 multi，不做静默回落。"""
    if "turn_arc_mode" not in att:
        return "raw"
    raw = att["turn_arc_mode"]
    if not isinstance(raw, str) or raw not in ("raw", "runs", "multi"):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_mode 必须是 raw、runs 或 multi: {raw!r}"
        )
    return raw


def parse_turn_arc_cap(att: dict, label: str) -> float | None:
    """旧档缺键与显式 null 均按无上限（None）兼容；显式值必须能表示为有限非负 f32，
    非零值不得下溢为 f32 零（拒绝 bool、字符串、NaN/Inf、负数、超 f32 上限与小到下溢为 0 的值）。"""
    if "turn_arc_cap" not in att:
        return None
    raw = att["turn_arc_cap"]
    if raw is None:
        return None
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 必须是可表示为有限非负 f32 的数值或 null: {raw!r}"
        )
    try:
        value = float(raw)
    except (OverflowError, ValueError):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 必须是可表示为有限非负 f32 的数值或 null: {raw!r}"
        )
    if not math.isfinite(value) or value < 0.0:
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 必须是可表示为有限非负 f32 的数值或 null: {raw!r}"
        )
    try:
        f32 = struct.unpack("<f", struct.pack("<f", value))[0]
    except (OverflowError, struct.error):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 超出有限 f32 范围: {raw!r}"
        )
    if not math.isfinite(f32):
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 超出有限 f32 范围: {raw!r}"
        )
    if value != 0.0 and f32 == 0.0:
        raise SystemExit(
            f"{label} attestation 的 turn_arc_cap 非零数值下溢为 f32 零: {raw!r}"
        )
    return 0.0 if f32 == 0.0 else f32


def format_turn_arc_cap(cap: float | None) -> str:
    return "null" if cap is None else f"{cap:g}"


def turn_arc_cap_differs(base: float | None, cand: float | None) -> bool:
    """cap 已归一为 f32 生效值，按生效值精确比较，避免容差吞掉 0→1e-10 之类的单独变化。"""
    if base is None or cand is None:
        return base is not cand
    return base != cand


def check_attestations(
    base_att: dict | None,
    cand_att: dict | None,
    overrides: set[str],
    allow_same_weights: bool,
) -> None:
    if base_att is None or cand_att is None:
        msg = "缺 attestation 行，无法证明两侧程序版本与权重"
        if "--trust-unattested" in overrides:
            print(f"[warn] {msg}（--trust-unattested 已跳过）")
            return
        raise SystemExit(f"{msg}；如确需比较未带自证的旧归档，加 --trust-unattested")
    for side, att in (("baseline", base_att), ("candidate", cand_att)):
        for key in ("program", "shape_dir_scale", "exe_sha256", "rerank_enabled", "dataset_sha256"):
            if key not in att:
                raise SystemExit(f"{side} attestation 缺少 {key} 字段")
    # H1 离线切角实验：同一可执行文件以环境变量切换局部急转弧长修正
    # （attestation 记录 turn_arc_discount、turn_arc_mode 与 turn_arc_cap），两侧唯一权重差异是该项。
    # 没有 turn_arc_discount 的旧档按 0.0、没有 turn_arc_mode 的旧档按 raw、没有 turn_arc_cap 的旧档按 null（无上限）处理。
    base_turn = parse_turn_arc_discount(base_att, "baseline")
    cand_turn = parse_turn_arc_discount(cand_att, "candidate")
    base_turn_mode = parse_turn_arc_mode(base_att, "baseline")
    cand_turn_mode = parse_turn_arc_mode(cand_att, "candidate")
    base_turn_cap = parse_turn_arc_cap(base_att, "baseline")
    cand_turn_cap = parse_turn_arc_cap(cand_att, "candidate")
    turn_discount_differs = abs(base_turn - cand_turn) > 1e-9
    turn_mode_differs = base_turn_mode != cand_turn_mode
    turn_cap_differs = turn_arc_cap_differs(base_turn_cap, cand_turn_cap)
    changed_switches = [
        name
        for name, differs in (
            ("turn_arc_discount", turn_discount_differs),
            ("turn_arc_mode", turn_mode_differs),
            ("turn_arc_cap", turn_cap_differs),
        )
        if differs
    ]
    discount_stays_zero = base_turn <= 1e-9 and cand_turn <= 1e-9
    both_cap_zero = base_turn_cap == 0.0 and cand_turn_cap == 0.0
    same_exe = base_att["exe_sha256"] == cand_att["exe_sha256"]
    if same_exe:
        if not changed_switches:
            raise SystemExit(
                f"两次运行的程序完全相同（exe_sha256 相同且 turn_arc_discount/turn_arc_mode/turn_arc_cap 相同），"
                f"不是两个版本的对照；请用不同权重/实验开关的程序重跑并为不同版本固定独立输出路径"
            )
        if len(changed_switches) > 1:
            raise SystemExit(
                f"两次运行程序相同且同时改变 {'、'.join(changed_switches)}，无法归因；一次只比较一个实验开关"
            )
    # 折减为 0 时 mode/cap 都不改变结果；cap 为 0 不允许任何降分，mode 也不改变结果。
    if not turn_discount_differs and discount_stays_zero and turn_mode_differs:
        raise SystemExit(
            "两侧 turn_arc_discount 均为 0 且仅 turn_arc_mode 不同：0 折减下 mode 不改变结果，不是有效对照"
        )
    if not turn_discount_differs and discount_stays_zero and turn_cap_differs:
        raise SystemExit(
            "两侧 turn_arc_discount 均为 0 且仅 turn_arc_cap 不同：0 折减下 cap 不改变结果，不是有效对照"
        )
    if not turn_discount_differs and not turn_cap_differs and both_cap_zero and turn_mode_differs:
        raise SystemExit(
            "两侧 turn_arc_cap 均为 0 且仅 turn_arc_mode 不同：0 上限不允许降分，mode 不改变结果，不是有效对照"
        )
    if (
        same_exe
        and turn_discount_differs
        and not turn_mode_differs
        and not turn_cap_differs
        and both_cap_zero
    ):
        raise SystemExit(
            "两侧 turn_arc_cap 均为 0 且仅 turn_arc_discount 不同：0 上限不允许任何降分，折减系数不改变结果，不是有效对照"
        )
    # 非零折减且上限非 0 时切换 mode、或非零折减下改变 cap，才是有意义的实验差异。
    turn_arc_active = lambda turn, cap: turn > 1e-9 and cap != 0.0
    mode_effective_differs = turn_mode_differs and (
        turn_arc_active(base_turn, base_turn_cap) or turn_arc_active(cand_turn, cand_turn_cap)
    )
    cap_effective_differs = turn_cap_differs and (
        turn_arc_active(base_turn, base_turn_cap) or turn_arc_active(cand_turn, cand_turn_cap)
    )
    if (
        base_att["shape_dir_scale"] == cand_att["shape_dir_scale"]
        and not turn_discount_differs
        and not mode_effective_differs
        and not cap_effective_differs
        and not allow_same_weights
    ):
        raise SystemExit(
            f"两侧权重相同（shape_dir_scale={cand_att['shape_dir_scale']}）：如确需比较同权重两次运行，"
            f"加 --allow-same-weights；否则请检查是否拿错了程序"
        )
    if base_att["program"] != cand_att["program"] and "--allow-different-programs" not in overrides:
        raise SystemExit(
            f"两侧评测程序不同（{base_att['program']} vs {cand_att['program']}）：内置与 ONNX、"
            f"不同布局或不同重排配置的结果不可直接配对；如确属跨配置研究，"
            f"加 --allow-different-programs 并在报告中标注对照变量"
        )
    if base_att["dataset_sha256"] != cand_att["dataset_sha256"]:
        if "--allow-different-datasets" not in overrides:
            raise SystemExit(
                f"两侧数据集摘要不同（{base_att['dataset_sha256'][:12]} vs {cand_att['dataset_sha256'][:12]}）："
                f"样本集合可能不一致，配对指标无意义；如确属跨数据集研究，加 --allow-different-datasets"
            )
        print(
            f"[cross-config] 两侧数据集摘要不同（已声明）：{base_att['dataset_sha256'][:12]} vs {cand_att['dataset_sha256'][:12]}"
        )
    base_resources = base_att.get("resources") or {}
    cand_resources = cand_att.get("resources") or {}
    shared = sorted(set(base_resources) & set(cand_resources))
    mismatched = [
        name for name in shared if str(base_resources[name]) != str(cand_resources[name])
    ]
    if mismatched:
        if "--allow-different-resources" not in overrides:
            raise SystemExit(
                f"两侧共享资源的摘要不一致（{mismatched}）：词库或模型可能被单侧替换；"
                f"如确属跨资源研究，加 --allow-different-resources"
            )
        print(f"[cross-config] 共享资源摘要不同（已声明）：{mismatched}")
    for side, att in (("baseline", base_att), ("candidate", cand_att)):
        commit = att.get("build_commit")
        if not commit or commit == "unknown":
            if "--allow-unknown-commit" not in overrides:
                raise SystemExit(
                    f"{side} 的 build_commit 为 unknown：请用 `scripts/run_glide_eval.sh` 运行评测"
                    f"（注入 IBOARD_BUILD_COMMIT）；核对旧归档可加 --allow-unknown-commit"
                )
            print(f"[cross-config] {side} 构建提交号 unknown（已声明跳过）")
    print(
        f"[attested] baseline {base_att['program']} scale={base_att['shape_dir_scale']} "
        f"turn={base_turn:g} mode={base_turn_mode} cap={format_turn_arc_cap(base_turn_cap)} "
        f"rerank={base_att['rerank_enabled']} exe={base_att['exe_sha256'][:12]} "
        f"commit={str(base_att.get('build_commit'))[:12]} "
        f"| candidate {cand_att['program']} scale={cand_att['shape_dir_scale']} "
        f"turn={cand_turn:g} mode={cand_turn_mode} cap={format_turn_arc_cap(cand_turn_cap)} "
        f"rerank={cand_att['rerank_enabled']} exe={cand_att['exe_sha256'][:12]} "
        f"commit={str(cand_att.get('build_commit'))[:12]}"
    )


def summarize_slice(name: str, pairs: list[tuple[dict, dict]]) -> None:
    n = len(pairs)
    b1 = sum(1 for b, _ in pairs if b["top1"])
    c1 = sum(1 for _, c in pairs if c["top1"])
    b3 = sum(1 for b, _ in pairs if b["top3"])
    c3 = sum(1 for _, c in pairs if c["top3"])
    wins = [(b, c) for b, c in pairs if not b["top1"] and c["top1"]]
    losses = [(b, c) for b, c in pairs if b["top1"] and not c["top1"]]
    _, lo_b, hi_b = wilson_95(b1, n)
    _, lo_c, hi_c = wilson_95(c1, n)
    boot_lo, boot_hi = cluster_bootstrap_ci(pairs, "source_group", "top1")
    p_val = exact_mcnemar_p(len(wins), len(losses))
    print(
        f"[{name:22}] n={n:3} | Top1: {b1}/{n} ({b1/n*100:5.2f}%, W=[{lo_b*100:5.2f},{hi_b*100:5.2f}])"
        f" -> {c1}/{n} ({c1/n*100:5.2f}%, W=[{lo_c*100:5.2f},{hi_c*100:5.2f}])"
        f" | Top3: {b3}->{c3} | +wins={len(wins)} -losses={len(losses)} net={len(wins)-len(losses):+d}"
        f" | group95=[{boot_lo*100:+.2f}%,{boot_hi*100:+.2f}%] McNemar p={p_val:.4f}"
    )
    for b, c in wins:
        print(f"    NEW WIN : {c['id']} ({c['category']}) expected={c['expected']} rank {b['rank']}->{c['rank']} top5={c['top5'][:3]}")
    for b, c in losses:
        print(f"    NEW LOSS: {c['id']} ({c['category']}) expected={c['expected']} rank {b['rank']}->{c['rank']} top5={c['top5'][:3]}")


def main() -> int:
    args = sys.argv[1:]
    overrides = {a for a in args if a.startswith("--")}
    allow_same_weights = "--allow-same-weights" in args
    positional = [a for a in args if not a.startswith("--")]
    if len(positional) != 2:
        print(
            "用法: compare_s4_runs.py <baseline.jsonl> <candidate.jsonl> [--allow-same-weights] "
            "[--trust-unattested] [--allow-different-programs] [--allow-different-datasets] "
            "[--allow-different-resources] [--allow-unknown-commit]",
            file=sys.stderr,
        )
        return 2
    declared_overrides = [label for flag, label in CROSS_CONFIG_FLAGS.items() if flag in args]
    if declared_overrides:
        print(f"[cross-config] 本次比较显式声明：{'；'.join(declared_overrides)}")
    base_att, base_rows = split_attestation(load_jsonl(Path(positional[0])), "baseline")
    cand_att, cand_rows = split_attestation(load_jsonl(Path(positional[1])), "candidate")
    check_duplicate_ids(base_rows, "baseline")
    check_duplicate_ids(cand_rows, "candidate")
    check_attestations(base_att, cand_att, overrides, allow_same_weights)
    if base_att is not None:
        check_row_counts(base_att, base_rows, "baseline")
    if cand_att is not None:
        check_row_counts(cand_att, cand_rows, "candidate")
    base = {r["id"]: r for r in base_rows}
    cand = {r["id"]: r for r in cand_rows}
    if set(base.keys()) != set(cand.keys()):
        only_base = sorted(set(base.keys()) - set(cand.keys()))[:5]
        only_cand = sorted(set(cand.keys()) - set(base.keys()))[:5]
        raise SystemExit(
            f"两份结果的样例 ID 集合不一致：仅 baseline 有 {only_base}，仅 candidate 有 {only_cand}"
        )
    pairs = [(base[k], cand[k]) for k in sorted(base.keys())]
    summarize_slice("ALL", pairs)
    for cat in sorted({b["category"] for b, _ in pairs}):
        summarize_slice(cat, [(b, c) for b, c in pairs if b["category"] == cat])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
