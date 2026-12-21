# Agent Note: iOS 模拟器依赖重建、工程重生成与测试验收

Status: implemented

## Problem

在完成 `4b60d8091c` 后，本机尚缺 `target/ios/EngineResources`、`target/ios/simulator/libmsime_host_api.a` 以及 `GlideEngine.xcframework` / `glide.wmdict`，且已跟踪的 [project.pbxproj](../../../../platforms/ios/MSIMEClient.xcodeproj/project.pbxproj) 未包含 `GlideStartSpecTests.swift`，导致无法在真实 iOS 模拟器上运行 `MSIMEClientTests` 与 `MSIMEApp`。

## Decision

1. **完整版词库与模型暂存（`profile=full`）**：因 `GlideTypingTests.swift` 第 835 行显式校验 `msime-wubi.db`，补齐锁定词库缺失的 `msime-wubi.db`、`msime-japanese.dat` 与 Mozc 许可文件并复用已校验的 8 个文件与 `8x448` `rerank-model`，通过 `platforms/ios/stage-resources.sh` 完成 `target/ios/` 暂存（`msime-glide.bin` SHA-256：`569180719b53b27bb044775c03cba1c139efbf4b5e80f1ce7226319dc4529430`）。
2. **模拟器宿主库构建**：执行 `platforms/ios/build-native.sh simulator` 产出 `target/ios/simulator/libmsime_host_api.a`（含 `onnx-rerank` 与 `aarch64-apple-ios-sim` 精简 ONNX Runtime）。
3. **GlideBeam 制品重建（保持 `stage-glide-engine.sh` 锁值不变）**：在相邻 `GlideKeyboard`（固定提交 `14cd7f3`，`upstream/wmkeyboard` 固定 `4ff85504c5ce9d55210d4d0574e5fcd40f0bbe10`）执行 `compile-chinese-data.sh` 与 `build-rust.sh`：
   - `glide.wmdict` SHA-256 与锁定值**完全一致**：`9b1a39c1cba35f0b19aeedfa89667fd9eed21ce2515a1d29d7b57b695e87cf6a`。
   - 两切片 `libglide_ios_bridge.a` 因本机工具链重编（`rustc 1.99.1` / `Xcode 27.1`）摘要不同：`ios-arm64` 为 `a8f81809ee5a6115109783a69bdcc6159dd0e6b4685978c99b523c441d420344`，`ios-arm64_x86_64-simulator` 为 `3454fe84ee38b625208512c836a8b3dc4ba88a15d36bfa78713c7aded45f0487`（已暂存至 `target/ios/` 供 `MSIMEKeyboardTests` 链接，暂未修改 `stage-glide-engine.sh` 中的旧锁值 `fd34db7f...` / `bdce1010...`）。
4. **重新生成 Xcode 工程**：在 `platforms/ios/` 运行 `xcodegen generate -s project.yml -p .`，仅变更 `project.pbxproj`（`+13 / -9` 行），将 `GlideStartSpecTests.swift` 加入 `MSIMEKeyboardTests`。
5. **模拟器测试使用 ad-hoc 签名**：`CODE_SIGNING_ALLOWED=NO` 会导致 `container_create_or_lookup_app_group_path_by_app_group_identifier: client is not entitled`；改用 `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY="-" PROVISIONING_PROFILE_SPECIFIER=""` 后，`__TEXT,__entitlements` 正确写入 `group.773JTTH9DK.app.msime.ios`，`client is not entitled` 归零。

## Verification

目标模拟器：`iPhone Duo`（`04780036-FD65-4893-BEC1-1401DD821C06`，`iOS 27.1` / `Xcode 27.1`）。

| 范围 | 结果 | 说明 |
| --- | --- | --- |
| `MSIMEClientTests` 构建（`build-for-testing`） | 通过 | 无签名与 ad-hoc 签名构建均成功 |
| `MSIMEKeyboardTests/GlideEngineTests` | **10 通过 / 1 跳过 / 0 失败** | 跳过 `testS5GlideBeamSimulatorBenchmarkIfRequested`（需显式环境变量）；`GlideBeam` 真库与 `glide.wmdict` 可用，含异步解码跨框拦截与单次回退 |
| `MSIMEKeyboardTests/GlideLivePreviewAndUndoTests` | **19 通过 / 0 失败** | 覆盖实时预览、取消、九键逐笔撤销与跨框保护 |
| `MSIMEKeyboardTests/GlideStartReplayTests` | **10 通过 / 0 失败** | 真实 iOS 模拟器验证 `gboardSpec` 参照原点修正 |
| `MSIMEKeyboardTests/GlideStartSpecTests` | **7 通过 / 0 失败** | 确认已通过 `project.yml` 编入真实测试目标并跑通 |
| `MSIMEKeyboardTests/GlideStartTouchRecorderTests` | **3 通过 / 0 失败** | 全过 |
| `MSIMEKeyboardTests/GlideTypingTests` | **44 通过 / 4 用例失败（12 断言）** | 失败项：`testGlideIsArmedOnlyOnTheQuanpinLettersWithTheSettingOn`（第 913–914 行 `.korean`/`.wubi`）与 3 项 `testBilingualEnglish*`（`accessibilityLabel` 缺少 `释义`） |
| `MSIMEKeyboardTests/CandidatePaletteTests` | 1 通过 / 21 失败 | 如 `CandidateSkinSlot(base: "paper")` 返回 `.both` 而非 `.light`，属本分支未触碰的既有漂移 |
| `MSIMEServiceTests` | **125 通过 / 0 失败** | 耗时 `4.28s` |
| `MSIMESharedTests`（跳过 3 个手写识别用例） | **134 通过 / 4 用例失败（5 断言）** | `11.95s` 完成：`InputSchemeRestoreTests`（×2）、`JapaneseNineKeyTests`（×1）、`TypingStatisticsTests`（×1）；另 `xcodebuild` 在 `IDESchemeActionDeviceRecord` 收尾时挂住（`Xcode 27.1` / `iOS 27.1`） |
| `MSIMEApp` 模拟器 Release 构建 | **通过** | `MSIMEApp` 18 MB、`MSIMEKeyboardExtension.appex` 8.4 MB |
| `keyboard_resources.py verify`（`profile=full`） | **通过** | 词典、滑行索引、语法与两档重排模型校验一致 |
| `MSIMEApp` 模拟器安装与启动 | **通过** | `simctl install` / `simctl launch com.rayc.corvid` 均退出 0，进程存活（PID `99505`） |

## Alternatives considered

- **使用 `MSIME_IOS_OMIT_ON_DEMAND=1`（`slim` 配置）暂存资源**：会跳过 `msime-wubi.db`，不符合 `GlideTypingTests.swift` 第 835 行的校验要求，因此采用 `full` 配置。
- **直接放宽 `stage-glide-engine.sh` 的 `.a` SHA-256 锁值**：本机工具链重编后的静态库哈希变化未经上游确认，保留原锁值不变，仅记录新哈希并待确认。
- **直接从 `Build204` IPA 提取 `glide.wmdict`**：其体积为 `2,746,220 B`，与 `stage-glide-engine.sh` 锁定的 `2,498,096 B`（`9b1a39c1...`）不符，因此从锁定源码与数据重新编译并通过校验。

## Consequences

- **已打通**：真实 iOS 模拟器构建、资源校验、主应用启动以及全部 5 组纯滑行/预览/起滑/`GlideBeam` 测试套（49/49 通过，1 基准跳过）和 `MSIMEServiceTests`（125/125 通过）。
- **已确认的既有失败根因**：[InputSchemePreference.swift](../../../../platforms/ios/SharedUI/preferences/InputSchemePreference.swift) 第 93–100 行将本精简版的 `isOfferedByEdition` 收口为仅保留 `.quanpin` 与 `.nineKey`，导致所有写入 `.korean` / `.wubi` 的上游测试用例（`GlideTypingTests` 第 913–914 行、`InputSchemeRestoreTests` 等）静默回落为 `.quanpin`。
- **遗留待办**：
  1. 排查 `GlideTypingTests` 中 3 项 `testBilingualEnglish*` 用例为何未渲染 `释义`（检查 `CandidateGlossPreference.enabled` 在 `viewWillAppear` 中与共享文档 `candidate_english_gloss` 的同步时序）。
  2. 决定是否更新 `stage-glide-engine.sh` 中两切片 `libglide_ios_bridge.a` 的 SHA-256 锁值（或改为按源码重建）。
  3. 对 `MSIMEApp` 的真实 UI 交互（开发者选项切换、切框、异步预览迟到、单次提交）与授权真机 `RCe2027` AB 采集继续验收。
