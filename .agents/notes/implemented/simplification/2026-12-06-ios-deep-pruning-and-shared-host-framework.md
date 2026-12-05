# Agent Note: iOS 共享 Rust 动态框架抽离与全功能深度精简

Status: implemented

## Problem

在完成 [2026-12-04-ios-native-streamline-and-nine-key-separator](../feature/2026-12-04-ios-native-streamline-and-nine-key-separator.md) 的首轮界面收口后，iOS 真机产物（`MSIMEApp.app` 解包 `290 MB`、IPA `159 MB`）仍存在显著的二进制重复链接、闲置引擎与非核心外围功能开销：

1. **双份静态链接与闲置滑行桥接库**：`MSIMEApp`（`39.26 MB`）与 `MSIMEKeyboardExtension`（`55.14 MB`）各自静态链接一份完整的 `libmsime_host_api.a`（含 SQLite、ONNX Runtime 与输入引擎），机器码重复占用超 `30 MB`；同时 `MSIMEKeyboardExtension` 仍链接 `libglide_ios_bridge.a`（`30 MB`）并打开 `GLIDE_ENGINE_LINKED`，而真机实际仅使用引擎内置的零拷贝 `msime-glide.bin`。
2. **第三方登录依赖与冗余包内资源**：主应用仍通过 CocoaPods 链接 `GoogleSignIn`（连带拉入 `AppAuth`、`GTMAppAuth`、`AppCheckCore`、`RecaptchaInterop` 等 6 个库），并携带大重排模型目录、水杉娘贴纸包（`1.90 MB`）及多套旋律音效包。
3. **输入方案表面过宽**：设置与底层方案开关仍暴露五笔（86/98/新世纪、混拼、查码）、14 键/18 键、笔画、注音、粤拼、日韩越藏及辅助码方案，而日常仅需全拼 26 键、全拼 9 键、手写（保留 `MLKitDigitalInkRecognition`）与英文 26 键。
4. **主应用多标签与联网外围负担**：主应用底栏保留「首页 / 社区 / 统计 / 我的」四栏，启动与前后台切换时触发匿名账号初始化、云同步、WebDAV 词库同步、词库自动轮询更新、使用遥测与打字统计上传；皮肤社区、词库社区、插件市场、背单词、候选词英文释义/读音/在线翻译亦散落在设置与键盘扩展运行时钩子中。

## Decision

围绕「保留手写与本地自定义皮肤/词库，其余非核心模块全面裁剪并共享底层动态库」执行四层精简：

- **抽离共享动态框架 `MSIMEHostAPI.framework` 并解绑闲置依赖（[project.yml](../../../../platforms/ios/project.yml)、[Podfile](../../../../platforms/ios/Podfile)、[HostAPIAnchor.c](../../../../platforms/ios/HostAPI/HostAPIAnchor.c)、[exported_symbols.txt](../../../../platforms/ios/HostAPI/exported_symbols.txt)）**：
  - 新增 `MSIMEHostAPI` 动态框架 target（`APPLICATION_EXTENSION_API_ONLY: YES`、`DEAD_CODE_STRIPPING: YES`），通过 `HostAPIAnchor.c` 与 `-Wl,-exported_symbols_list` 仅锚定并导出 iOS 实际引用的 144 个 `_msime_*` C ABI 符号，且保持 `-lmsime_host_api` 排在 `-lsqlite3` 之前，确保内部 `rusqlite` 零外部系统 SQLite 符号泄漏。
  - `MSIMEApp` 内嵌签名 `MSIMEHostAPI.framework`，`MSIMEKeyboardExtension` 通过 `@executable_path/../../Frameworks` 共享加载同一份动态库，消除双份 Rust 静态链接；同时从 `MSIMEKeyboardExtension` 移除 `-lglide_ios_bridge` 与 `GLIDE_ENGINE_LINKED`。
  - 从 `Podfile` 移除 `GoogleSignIn`（仅保留扩展端的 `MLKitDigitalInkRecognition` 用于手写），并清理麦克风、语音识别、本地网络、Face ID 权限键与冗余资源引用。
- **收敛输入方案白名单（[InputSchemePreference.swift](../../../../platforms/ios/SharedUI/preferences/InputSchemePreference.swift)、[OnboardingView.swift](../../../../platforms/ios/App/Sources/app/OnboardingView.swift)、[WelcomeFlowView.swift](../../../../platforms/ios/App/Sources/app/WelcomeFlowView.swift)）**：
  - `ChineseInputScheme.isOfferedByEdition` 仅对 `.quanpin`、`.nineKey`、`.handwriting` 返回 `true`，历史持久化方案自动回退至 `.quanpin`。
  - 输入设置页移除辅助码、候选翻译/释义/读音、五笔专有开关与极客快捷模式；首次引导收敛为「添加键盘 + 选择输入方案」两步离线流程；键盘内方案面板移除「添加语言」跳转卡。
- **主应用去底栏化与离线沙盒替换（[MetasequoiaImeApp.swift](../../../../platforms/ios/App/Sources/MetasequoiaImeApp.swift)、[SettingsDesign.swift](../../../../platforms/ios/App/Sources/app/SettingsDesign.swift)、[KeyboardSandboxView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardSandboxView.swift)、[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)、[DictionarySettingsView.swift](../../../../platforms/ios/App/Sources/settings/DictionarySettingsView.swift)、[KeyboardLayoutSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardLayoutSettingsView.swift)）**：
  - 移除主应用四栏 `TabView`（社区、统计、我的）及启动/前台的匿名账号、云同步、WebDAV 同步、词库轮询与遥测上传任务，改为纯净单栈设置首页，并将应用主题与图标入口收入「关于」页。
  - 新增纯本地 `KeyboardSandboxView`（含常规多行输入框与 `.numberPad` 纯数字输入框）替代原 AI 对话式试用页。
  - 皮肤页仅保留「内置」与「我的」（含基于原生定制新皮肤与自由设计器）；词库页移除网盘同步、在线更新、社区发现与背单词；键盘页移除旋律音效包选择器（固定使用清脆默认按键音并保留音量/音调调节）与 GlideBeam 引擎切换器。
- **键盘扩展运行时减负（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 强制关闭 `spaceVoiceEnabled`（长按空格始终移动光标）、在线候选、候选释义 `0.12s` 定时器、在线翻译、离线读音表后台探测、生词本与朗读长按菜单、使用遥测及 `30s` 按键统计落盘定时器。
  - 键盘剪贴板面板固定传入 `cloud: nil` 仅展示本机历史；扩展工具面板移除「反馈」「本地输入」「宣传」磁贴。

## Alternatives considered

- **在 `MSIMEHostAPI` 中使用 `-Wl,-all_load` 或 `-force_load` 全量导出 `libmsime_host_api.a`**：全量加载会把 iOS 从未调用的 154 个桌面/Android/语音/世界时钟 FFI 入口及其闭包依赖一并打入动态库，且容易暴露内部 C++/SQLite 符号；采用 `HostAPIAnchor.c` 显式引用所需符号配合 `-dead_strip` 与 `-exported_symbols_list` 可按需剥离死代码并严格隔离符号表。
- **剔除 `EngineResources/sentence-model.safetensors`（`4.28 MB`）**：虽然 `msime-dictionary-manifest.json` 未列出该文件，但 `crates/client-core/src/resources.rs` 编译进 `libmsime_host_api.a` 的 `ResourceSet` 锁对其执行长度与 SHA-256 强制校验（`on_demand_artifacts("ios")` 仅豁免日文词典与五笔码表），且九键滑行整句神经重排（`glide_lm.rs`）直接加载它；剔除会导致 `msime_client_prepare_host` 报错「运行资源准备失败」，因此必须保留。
- **连同 `MLKitDigitalInkRecognition` 手写模块一并移除**：手写包虽占约 `13–15 MB` 二进制体积，但属于用户明确指定保留的核心输入方式，因此完整保留手写识别、设置页与键盘内切换入口。
- **物理删除所有未展示页面的 Swift 源文件**：`MSIMEKeyboardTests`、`MSIMEServiceTests` 与 `MSIMESharedTests` 单测 target 仍直接编译部分策略与模型文件；保持源文件留存而在产品入口、配置与运行时层彻底断链，既达成完整瘦身与零运行时开销，又不破坏现有单测工程结构。

## Consequences

- **收益**：主应用二进制从 `39.26 MB` 降至约 `11 MB`（`-72%`），键盘扩展二进制从 `55.14 MB` 降至约 `26 MB`（`-53%`），共享 `MSIMEHostAPI.framework` 仅 `33 MB` 且零外部 SQLite 冲突；卸载 6 个第三方登录相关 CocoaPods 库，消除扩展端全部统计/释义/联网定时器与后台 I/O，保留全拼 26 键、全拼 9 键、手写、英文与原生皮肤定制的纯粹体验。
- **代价**：新增需要在新增跨层 FFI 调用时同步更新 `HostAPI/exported_symbols.txt` 与 `HostAPIAnchor.c`（未列入的符号在编译期即由链接器直接报错，不会静默漏检）。
- **验证**：由 `pnpm run verify-notes`、`ProjectConfigurationTests.py`（35 项工程与链接顺序校验）、模拟器 `InputLanguageTests` / `NativeSkinStudioTests` / `KeyLayoutStyleTests` 以及真机 `RCe2027` 签名安装验证覆盖。
