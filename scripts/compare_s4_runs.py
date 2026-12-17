#!/usr/bin/env python3
"""对比 S4 盲测基线与候选结果：报告总计与分层 Wilson 95% CI、按来源分组自助法 CI、配对新赢/新输与 McNemar 检验。"""

import json
import math
import random
import sys
from collections import defaultdict
from pathlib import Path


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
    if len(sys.argv) != 3:
        print("用法: compare_s4_runs.py <baseline.jsonl> <candidate.jsonl>", file=sys.stderr)
        return 2
    base = {r["id"]: r for r in load_jsonl(Path(sys.argv[1]))}
    cand = {r["id"]: r for r in load_jsonl(Path(sys.argv[2]))}
    assert set(base.keys()) == set(cand.keys()), "两份结果的样例 ID 集合不一致"
    pairs = [(base[k], cand[k]) for k in sorted(base.keys())]
    summarize_slice("ALL", pairs)
    for cat in sorted({b["category"] for b, _ in pairs}):
        summarize_slice(cat, [(b, c) for b, c in pairs if b["category"] == cat])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
