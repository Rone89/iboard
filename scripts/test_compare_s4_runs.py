#!/usr/bin/env python3
"""compare_s4_runs.py 的合成验收（P0 任务 C）。

用真实 S4 开发集样本 ID 与真实评测资源摘要构造两份带自证的归档，验证：
- 正确配对通过并报告 204 → 206；
- 误混内置与 ONNX、两侧同时截断、缺自证/缺声明字段、单侧替换词库摘要、
  两侧数据集摘要不同、构建提交号 unknown 均非零退出；
- 对应 `--allow-*` 开关显式声明后放行并在报告标注。
"""

import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
COMPARE = REPO / "scripts" / "compare_s4_runs.py"
DATASET = REPO / "docs" / "measurements" / "2026-12-17-ios-glide" / "s4-dataset-v1" / "dev_26key.jsonl"
RESOURCES = REPO / "target" / "p2-eval-resources"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def make_attestation(program: str, scale: float, exe: str, dataset_sha: str, rows: int, unique: int, commit: str, resources: dict) -> dict:
    return {
        "kind": "attestation",
        "program": program,
        "shape_dir_scale": scale,
        "build_commit": commit,
        "package_version": "0.0.0-test",
        "rerank_enabled": program.endswith("s4_blind_eval"),
        "exe_sha256": exe,
        "resources": resources,
        "dataset_path": str(DATASET),
        "dataset_sha256": dataset_sha,
        "dataset_rows": rows,
        "dataset_unique_ids": unique,
    }


def make_result(sample_id: str, top1: bool, rank: int = 1) -> dict:
    return {
        "id": sample_id,
        "category": "26key",
        "source_group": "dev",
        "expected": "你好",
        "rank": rank,
        "top1": top1,
        "top3": top1 or rank <= 3,
        "top5": ["你好"] if top1 else ["别的一词", "别的二词", "别的三词", "别的四词", "别的五词"],
    }


def write_run(path: Path, attestation: dict, rows: list[dict]) -> None:
    lines = [json.dumps(attestation, ensure_ascii=False)] + [json.dumps(r, ensure_ascii=False) for r in rows]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def run_compare(left: Path, right: Path, *flags: str) -> tuple[int, str]:
    proc = subprocess.run(
        [sys.executable, str(COMPARE), str(left), str(right), *flags],
        capture_output=True,
        text=True,
    )
    return proc.returncode, proc.stdout + proc.stderr


def main() -> int:
    dataset_ids = [
        json.loads(line)["id"]
        for line in DATASET.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    # 历史基线数字：217 条、首选 204 → 206。
    assert len(dataset_ids) == 217, f"S4 开发集应 217 条: {len(dataset_ids)}"
    baseline_miss = set(dataset_ids[:13])
    candidate_miss = set(dataset_ids[:11])
    dataset_sha = sha256_file(DATASET)
    resources = {
        name: sha256_file(RESOURCES / name)
        for name in ("msime-glide.bin", "msime-pinyin.db", "sentence-model.safetensors")
        if (RESOURCES / name).is_file()
    }
    assert "msime-glide.bin" in resources, f"评测资源缺席: {sorted(resources)}"

    with tempfile.TemporaryDirectory(prefix="compare-s4-selftest-") as td:
        root = Path(td)

        def correct_pair(commit: str = "f44ccf99b6aaaa") -> tuple[Path, Path]:
            base_rows = [make_result(i, i not in baseline_miss) for i in dataset_ids]
            cand_rows = [make_result(i, i not in candidate_miss) for i in dataset_ids]
            left = root / f"base-{commit[:6]}.jsonl"
            right = root / f"cand-{commit[:6]}.jsonl"
            write_run(
                left,
                make_attestation("glide26_p2_baseline", 4.0, "a" * 64, dataset_sha, 217, 217, commit, resources),
                base_rows,
            )
            write_run(
                right,
                make_attestation("glide26_p2_baseline", 10.0, "b" * 64, dataset_sha, 217, 217, commit, resources),
                cand_rows,
            )
            return left, right

        # ① 正确配对：通过并报告 204 → 206。
        left, right = correct_pair()
        code, out = run_compare(left, right)
        assert code == 0, f"正确配对应通过: {out}"
        assert "Top1: 204/217" in out and "-> 206/217" in out, f"历史首选数字应复现: {out[:400]}"

        # ①b 同一可执行文件、仅切角实验开关不同（H1）：通过并标明两侧 turn 值。
        h1_left = root / "h1-base.jsonl"
        h1_right = root / "h1-cand.jsonl"
        h1_base_att = make_attestation("glide26_p2_baseline", 10.0, "e" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", resources)
        h1_cand_att = dict(h1_base_att)
        h1_base_att["turn_arc_discount"] = 0.0
        h1_cand_att["turn_arc_discount"] = 0.35
        write_run(h1_left, h1_base_att, [make_result(i, i not in baseline_miss) for i in dataset_ids])
        write_run(h1_right, h1_cand_att, [make_result(i, i not in candidate_miss) for i in dataset_ids])
        code, out = run_compare(h1_left, h1_right)
        assert code == 0, f"切角实验开关对照应通过: {out}"
        assert "turn=0" in out and "turn=0.35" in out, f"应报告两侧折减系数: {out[:400]}"

        # ①c 同一可执行文件且两侧都未切实验开关（同 turn_arc_discount）：仍拒绝。
        same_left = root / "same-base.jsonl"
        same_right = root / "same-cand.jsonl"
        same_att_l = make_attestation("glide26_p2_baseline", 10.0, "e" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", resources)
        same_att_r = dict(same_att_l)
        same_att_l["turn_arc_discount"] = 0.0
        same_att_r["turn_arc_discount"] = 0.0
        write_run(same_left, same_att_l, [make_result(i, i not in baseline_miss) for i in dataset_ids])
        write_run(same_right, same_att_r, [make_result(i, i not in candidate_miss) for i in dataset_ids])
        code, out = run_compare(same_left, same_right)
        assert code != 0 and "两次运行的程序完全相同" in out, f"相同程序同开关应拒绝: {out}"

        # ② 误混内置与 ONNX：程序类型不同，默认拒绝。
        mixed = root / "mixed-onnx.jsonl"
        write_run(
            mixed,
            make_attestation("s4_blind_eval", 10.0, "b" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", resources),
            [make_result(i, i not in candidate_miss) for i in dataset_ids],
        )
        code, out = run_compare(left, mixed)
        assert code != 0 and "评测程序不同" in out, f"内置与 ONNX 误混应拒绝: {out}"
        code, out = run_compare(left, mixed, "--allow-different-programs")
        assert code == 0 and "评测程序类型不同" in out, f"显式声明后放行: {out[:300]}"

        # ③ 两侧同时截断但首行仍声明 217：拒绝。
        truncated_base, truncated_cand = root / "trunc-base.jsonl", root / "trunc-cand.jsonl"
        write_run(
            truncated_base,
            make_attestation("glide26_p2_baseline", 4.0, "a" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", resources),
            [make_result(dataset_ids[0], False)],
        )
        write_run(
            truncated_cand,
            make_attestation("glide26_p2_baseline", 10.0, "b" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", resources),
            [make_result(dataset_ids[0], True)],
        )
        code, out = run_compare(truncated_base, truncated_cand)
        assert code != 0 and "实际只有 1 条" in out, f"同时截断应拒绝: {out}"

        # ④ 缺自证行：拒绝；--trust-unattested 放行。
        bare = root / "bare.jsonl"
        bare.write_text(
            "\n".join(json.dumps(make_result(i, True)) for i in dataset_ids) + "\n", encoding="utf-8"
        )
        code, out = run_compare(left, bare)
        assert code != 0 and "缺 attestation" in out, f"缺自证应拒绝: {out}"
        code, out = run_compare(left, bare, "--trust-unattested")
        assert code == 0, f"显式豁免旧归档应通过: {out[:300]}"

        # ⑤ 单侧替换词库摘要：共享资源摘要不一致，拒绝。
        swapped_resources = dict(resources)
        swapped_resources["msime-glide.bin"] = "c" * 64
        swapped = root / "swapped.jsonl"
        write_run(
            swapped,
            make_attestation("glide26_p2_baseline", 10.0, "b" * 64, dataset_sha, 217, 217, "f44ccf99b6aaaa", swapped_resources),
            [make_result(i, i not in candidate_miss) for i in dataset_ids],
        )
        code, out = run_compare(left, swapped)
        assert code != 0 and "msime-glide.bin" in out, f"单侧替换词库应拒绝: {out}"

        # ⑥ 两侧数据集摘要不同：默认拒绝，显式声明放行。
        other_sha = hashlib.sha256((dataset_sha + "x").encode()).hexdigest()
        other_dataset = root / "other-dataset.jsonl"
        write_run(
            other_dataset,
            make_attestation("glide26_p2_baseline", 10.0, "b" * 64, other_sha, 217, 217, "f44ccf99b6aaaa", resources),
            [make_result(i, i not in candidate_miss) for i in dataset_ids],
        )
        code, out = run_compare(left, other_dataset)
        assert code != 0 and "数据集摘要不同" in out, f"数据集不同应拒绝: {out}"
        code, out = run_compare(left, other_dataset, "--allow-different-datasets")
        assert code == 0 and "数据集不同" in out, f"显式声明跨数据集应放行: {out[:300]}"

        # ⑦ 构建提交号 unknown：拒绝；--allow-unknown-commit 放行。
        legacy_left, legacy_right = root / "legacy-base.jsonl", root / "legacy-cand.jsonl"
        write_run(
            legacy_left,
            make_attestation("glide26_p2_baseline", 4.0, "a" * 64, dataset_sha, 217, 217, "unknown", resources),
            [make_result(i, i not in baseline_miss) for i in dataset_ids],
        )
        write_run(
            legacy_right,
            make_attestation("glide26_p2_baseline", 10.0, "b" * 64, dataset_sha, 217, 217, "unknown", resources),
            [make_result(i, i not in candidate_miss) for i in dataset_ids],
        )
        code, out = run_compare(legacy_left, legacy_right)
        assert code != 0 and "unknown" in out, f"unknown 提交号应拒绝: {out}"
        code, out = run_compare(legacy_left, legacy_right, "--allow-unknown-commit")
        assert code == 0 and "构建提交号未知" in out, f"显式声明旧归档应放行: {out[:300]}"

    print("compare_s4_runs.py 合成验收通过：正确配对 204 → 206 复现，六类不完整对照全部拒绝，显式声明后放行并标注。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
