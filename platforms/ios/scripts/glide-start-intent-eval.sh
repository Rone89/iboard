#!/bin/bash
# 运行 P0/P1 合成意图样本的起滑曲线对照评测，无需 Xcode 工程、模拟器或词库资源。
# 用法：bash platforms/ios/scripts/glide-start-intent-eval.sh [--curves smoothDecay,discrete,gatedDecay,gboardSpec] [--details] [--csv <路径>]
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$scripts_dir/../../.." && pwd)
source_dir="$scripts_dir/glide-start-replay"
fixture="$source_dir/fixtures/glide_start_intent_cases.json"
binary="$repo_root/target/ios/glide-start-replay/glide-start-intent-eval"
mkdir -p "$(dirname "$binary")"

swiftc -O -parse-as-library -o "$binary" \
  "$repo_root/platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift" \
  "$source_dir/GlideStartReplay.swift" \
  "$source_dir/HostStubs.swift" \
  "$source_dir/IntentEval.swift"
exec "$binary" --fixture "$fixture" "$@"
