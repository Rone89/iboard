#!/bin/sh
# 把 GlideKeyboard（MIT）的滑行引擎静态库与中文预编译拼音滑行 trie（`glide.wmdict`）
# 暂存进 iBoard 的构建树。iBoard 仅通过 `gk_load_pinyin_trie_only` 解码拼音读音、
# 汉字转换与重排由水杉引擎承担，因此不再打包 14.94 MiB 的 `pinyin.wmcd` 与 `ngrams.wmcn`。
# 来源：
#   GlideKeyboard @ 14cd7f3（~/Desktop/GlideKeyboard，MIT，见其 NOTICE.md）
# 词典数据许可（CC BY-SA 4.0 等）随 App 资源分发，见 App/Resources 下的
# GlideEngine-LICENSE.txt 与 GlideEngine-NOTICE.txt。
set -eu
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
source_root=${GLIDE_KEYBOARD_ROOT:-"$repo_root/../GlideKeyboard"}

device_dest="$repo_root/target/ios/device"
simulator_dest="$repo_root/target/ios/simulator"
dictionary_dest="$repo_root/target/ios/glide-engine"

xcframework="$source_root/build/GlideEngine.xcframework"
compiled="$source_root/build/compiled"

check() {
  echo "$2  $1" | shasum -a 256 -c - >&2
}

# 静态库：真机与模拟器切片各自进已有的 LIBRARY_SEARCH_PATHS 目录。
check "$xcframework/ios-arm64/libglide_ios_bridge.a" \
  fd34db7fedc680b119a6aea607fec01d0d6383403528b449ea74aab6fcc5b609
check "$xcframework/ios-arm64_x86_64-simulator/libglide_ios_bridge.a" \
  bdce10103d903095847d4517ca77a50d71ab6cf375c6ad03684bd22518765ab2

# 仅需预编译滑行 trie（`glide.wmdict`，与 GlideKeyboard Scripts/compile-chinese-data.sh 同一把锁）；
# 若上游 `build/compiled` 未保留，则校验复用已暂存的同哈希 `glide.wmdict`。
glide_dict_src="$compiled/glide.wmdict"
if [ ! -f "$glide_dict_src" ] && [ -f "$dictionary_dest/glide.wmdict" ]; then
  glide_dict_src="$dictionary_dest/glide.wmdict"
fi
check "$glide_dict_src" \
  9b1a39c1cba35f0b19aeedfa89667fd9eed21ce2515a1d29d7b57b695e87cf6a

mkdir -p "$device_dest" "$simulator_dest"
cp "$xcframework/ios-arm64/libglide_ios_bridge.a" "$device_dest/libglide_ios_bridge.a"
cp "$xcframework/ios-arm64_x86_64-simulator/libglide_ios_bridge.a" "$simulator_dest/libglide_ios_bridge.a"

stage_dir=$(mktemp -d "$repo_root/target/ios/glide-engine.stage.XXXXXX")
trap 'rm -rf "$stage_dir"' EXIT
chmod 755 "$stage_dir"
cp "$glide_dict_src" "$stage_dir/glide.wmdict"
cp "$source_root/LICENSE" "$stage_dir/LICENSE-GlideEngine.txt"
cp "$source_root/NOTICE.md" "$stage_dir/NOTICE-GlideEngine.md"
rm -rf "$dictionary_dest"
mv "$stage_dir" "$dictionary_dest"

echo "GlideEngine staged: $device_dest, $simulator_dest, $dictionary_dest"
