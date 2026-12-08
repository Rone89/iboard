#!/bin/bash
# 滑行起滑 A/B 的真机采集：把当前分支装到连着的 iPhone 上，打完字后把触摸记录取回本机。
#
#   bash platforms/ios/scripts/glide-start-ab.sh install <设备>          真机签名构建并安装
#   bash platforms/ios/scripts/glide-start-ab.sh pull <设备> [目录]       取回触摸记录（连同轮转的 .1），默认放到 target/ios/glide-start-data/
#
# <设备> 是 `xcrun devicectl list devices` 里的 UDID 或名字。装好后在 iBoard App 的「设置 → 开发者选项」里打开
# 「录制滑行起滑触摸」（键盘需要「完全访问」才写得了），照常打字；取回的文件交给 glide-start-replay.sh 回放。
# 构建步骤同 platforms/ios/README.md 的「真机签名构建」；首次签名要求 Xcode 的 Accounts 里登录着团队。
set -euo pipefail

app_group=${MSIME_APP_GROUP:-group.773JTTH9DK.app.msime.ios}
file_name=glide-start-touches.jsonl
repo_root=$(cd "$(dirname "$0")/../../.." && pwd)
command_name=${1:-}
device=${2:-}

case "$command_name" in
  install)
    [ -n "$device" ] || { echo "用法：$0 install <设备>（见 `xcrun devicectl list devices`）" >&2; exit 2; }
    # 已有的真机构建产物、语音运行库和 Pods 从另一个检出克隆过来（APFS 克隆，不占额外空间），只做增量构建。
    cache_from=${MSIME_IOS_DEVICE_CACHE_FROM:-$HOME/Desktop/iboard}
    for relative in target/ios-cargo/device target/ios/device target/voice-runtime/ios target/ios/derived-device; do
      if [ ! -e "$repo_root/$relative" ] && [ -e "$cache_from/$relative" ]; then
        mkdir -p "$(dirname "$repo_root/$relative")"
        cp -Rc "$cache_from/$relative" "$repo_root/$relative"
      fi
    done
    if [ ! -d "$repo_root/platforms/ios/Pods" ] && [ -d "$cache_from/platforms/ios/Pods" ]; then
      cp -Rc "$cache_from/platforms/ios/Pods" "$repo_root/platforms/ios/Pods"
    fi
    if [ ! -f "$repo_root/target/ios/EngineResources/msime-dictionary-manifest.json" ]; then
      echo "先按 platforms/ios/README.md 暂存资源（stage-resources.sh）。" >&2
      exit 1
    fi
    if [ ! -d "$repo_root/target/voice-runtime/ios" ] || [ ! -d "$repo_root/platforms/ios/Pods" ]; then
      echo "缺语音运行库（scripts/fetch_voice_runtime.py --platform ios）或 Pods（pod install --deployment），见 README 的「真机签名构建」。" >&2
      exit 1
    fi
    "$repo_root/platforms/ios/build-native.sh" device
    (cd "$repo_root/platforms/ios" && xcodegen generate -s project.yml -p . && pod install --deployment)
    # 用位置参数拼命令：bash 3.2 在 `set -u` 下展开空数组会报 unbound variable。
    set -- xcodebuild -workspace "$repo_root/platforms/ios/MSIMEClient.xcworkspace" -scheme MSIMEApp \
      -sdk iphoneos -configuration Release -destination 'generic/platform=iOS' \
      -derivedDataPath "$repo_root/target/ios/derived-device" -allowProvisioningUpdates \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES
    [ -n "${MSIME_DEVELOPMENT_TEAM:-}" ] && set -- "$@" "DEVELOPMENT_TEAM=$MSIME_DEVELOPMENT_TEAM"
    "$@" build
    xcrun devicectl device install app --device "$device" \
      "$repo_root/target/ios/derived-device/Build/Products/Release-iphoneos/MSIMEApp.app"
    ;;
  pull)
    [ -n "$device" ] || { echo "用法：$0 pull <设备> [目录]" >&2; exit 2; }
    destination=${3:-$repo_root/target/ios/glide-start-data}
    mkdir -p "$destination"
    stamp=$(date +%Y%m%d-%H%M%S)
    taken=0
    for name in "$file_name" "$file_name.1"; do
      target="$destination/$stamp-$name"
      if xcrun devicectl device copy from --device "$device" \
           --domain-type appGroupDataContainer --domain-identifier "$app_group" \
           --source "MSIME/$name" --destination "$target" > /dev/null 2>&1; then
        echo "取回 $target（$(wc -l < "$target" | tr -d ' ') 行）"
        taken=$((taken + 1))
      fi
    done
    if [ "$taken" = 0 ]; then
      echo "手机上没有找到记录。确认「录制滑行起滑触摸」已打开、键盘有「完全访问」并且打过字；App Group 不是 $app_group 时用 MSIME_APP_GROUP 指定。" >&2
      exit 1
    fi
    ;;
  *)
    sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
