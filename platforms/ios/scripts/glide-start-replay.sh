#!/bin/bash
# 离线回放键盘「录制滑行起滑触摸」导出的 JSONL，按不同起滑曲线逐笔比较。
# 用法：bash platforms/ios/scripts/glide-start-replay.sh <touches.jsonl> [更多文件 …] [--curves smoothDecay,gatedDecay] [--csv <路径>]
#
# 只编起滑判定（GlideTyping.swift）和回放逻辑，不需要 Xcode 工程和模拟器；产物在 target/ios/glide-start-replay/。
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$scripts_dir/../../.." && pwd)
source_dir="$scripts_dir/glide-start-replay"
binary="$repo_root/target/ios/glide-start-replay/glide-start-replay"
mkdir -p "$(dirname "$binary")"

swiftc -O -o "$binary" \
  "$repo_root/platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift" \
  "$source_dir/GlideStartReplay.swift" \
  "$source_dir/HostStubs.swift" \
  "$source_dir/main.swift"
exec "$binary" "$@"
