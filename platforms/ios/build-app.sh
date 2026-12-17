#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/../.." && pwd)
resource_dir=${1:?usage: build-app.sh <verified-resource-directory> [device|simulator|testflight]}
variant=${2:-simulator}
# testflight 的准备步骤与 device 相同，最后一步改为签名归档并上传 App Store Connect（upload-testflight.sh）。
native_variant=$variant
case "$variant" in
  device | simulator) ;;
  testflight) native_variant=device ;;
  *) echo "Unsupported iOS variant: $variant" >&2; exit 2 ;;
esac

bash "$repo_root/platforms/ios/stage-resources.sh" "$resource_dir"
bash "$repo_root/platforms/ios/build-native.sh" "$native_variant"

# iOS 的产品本体是 platforms/ios 下的原生宿主 MSIMEApp：装机、启动、被系统识别为输入法的都是它，这个脚本只构建它。MSIMEApp 的设置是原生 SwiftUI，App 和键盘扩展里没有 WebView，不承载 Tauri/React。
sdk=$([ "$native_variant" = device ] && echo iphoneos || echo iphonesimulator)
# MSIMEApp 嵌入的 sherpa-onnx 运行时（本地语音识别）：按 resources/voice-runtime.lock.json 下载并校验到 target/voice-runtime/ios，已有时直接复用。
python3 "$repo_root/scripts/fetch_voice_runtime.py" --platform ios
(cd "$repo_root/platforms/ios" && xcodegen generate -s project.yml -p .)
build_container=(-project "$repo_root/platforms/ios/MSIMEClient.xcodeproj")
if [ "$native_variant" = device ]; then
  command -v pod >/dev/null || { echo "CocoaPods is required for the device handwriting build" >&2; exit 1; }
  (cd "$repo_root/platforms/ios" && pod install --deployment)
  build_container=(-workspace "$repo_root/platforms/ios/MSIMEClient.xcworkspace")
fi
if [ "$variant" = testflight ]; then
  exec bash "$repo_root/platforms/ios/upload-testflight.sh"
fi
xcodebuild "${build_container[@]}" \
  -scheme MSIMEApp -sdk "$sdk" -configuration Release \
  -derivedDataPath "$repo_root/target/ios/derived-$variant" \
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build

keyboard_bundle="$repo_root/target/ios/derived-$variant/Build/Products/Release-$sdk/MSIMEApp.app/PlugIns/MSIMEKeyboardExtension.appex"
python3 "$repo_root/platforms/ios/scripts/keyboard_resources.py" verify "$keyboard_bundle"
