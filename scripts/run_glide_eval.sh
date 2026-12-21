#!/usr/bin/env bash
# 以当前提交号运行滑行离线评测：attestation 行的 build_commit 来自 IBOARD_BUILD_COMMIT，
# 直接 cargo run 会留成 unknown，compare_s4_runs.py 会拒绝归档。评测参数原样透传。
#
# 用法：
#   scripts/run_glide_eval.sh -p msime-engine --example glide26_p2_baseline -- <资源目录> <数据集> [参数…]
#   scripts/run_glide_eval.sh -p msime-onnx-rerank --example s4_blind_eval -- <参数…>
set -euo pipefail
cd "$(dirname "$0")/.."
export IBOARD_BUILD_COMMIT="${IBOARD_BUILD_COMMIT:-$(git rev-parse HEAD)}"
exec cargo run --release "$@"
