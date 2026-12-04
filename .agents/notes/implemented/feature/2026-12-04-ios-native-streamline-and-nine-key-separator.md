# Agent Note: iOS 原生默认精简与九键分词气泡修正

Status: implemented

## Problem

在 iOS 端连续打磨九键与候选栏体验的过程中，仍有五项体验与冗余负担待收口：

1. **九键已选拼音缺少分词符**：`NineKeySpellingCyclePolicy.lockedBubbleText` 用 `locked.joined()` 无分隔拼接已选音节，选完 `pin` 与 `yin` 后显示为 `pinyin` 而非 `pin'yin`，难以一眼分辨音节边界。
2. **应用内字体选择多余**：设置页提供中文字体、英文字体选择并在候选与预览中按自定义字体族回退，既增加设置复杂度又破坏与 iOS 原生界面的统一感。
3. **AI 相关入口冗余**：键盘工具栏、功能菜单、设置页、语音识别、候选翻译、在线候选与皮肤编辑器中分散存在 AI 润色、高情商回复、语音润色、AI 辅助翻译、AI 候选与 AI 设计皮肤入口。
4. **默认皮肤非原生且内置皮肤过多**：`GlobalThemePreference` 默认值仍为季节配色的 `system`，且目录与键盘皮肤面板列出所有内置主题及内置模板，未以 iOS 原生液态玻璃皮肤作为唯一内置默认项。
5. **上屏后按删除键误回退重组字**：`KeyboardViewController` 的 `chineseCommitUndo` 会在确认多字候选词上屏后的 6 秒内拦截退格键，删掉整词并重放按键回到候选重选，与用户期望直接删除输入框内容的直觉冲突。

## Decision

针对 iOS 宿主与键盘扩展完成五项一体化收口，同时不修改共享 Rust 文档协议字段以保持跨端兼容：

- **九键已选拼音音节分词（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
  - `NineKeySpellingCyclePolicy.lockedBubbleText` 改为 `phrasePrefix + locked.joined(separator: "'")`，多音节锁定在最左侧气泡内统一显示为 `pin'yin`、`w'x`，与 26 键拼写栏及主流中文九键保持一致。
- **全面固定为系统字体（[CandidateFontPreference.swift](../../../../platforms/ios/SharedUI/candidate/CandidateFontPreference.swift)、[CandidateOptionsSettingsView.swift](../../../../platforms/ios/App/Sources/settings/CandidateOptionsSettingsView.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 移除设置页「字体」分组中的「中文字体 / 英文字体」入口与 `CandidateFontFamilyList`，将「编码字号」并入「候选栏」分组并清理搜索关键词。
  - `CandidateFontPreference.families(in:installed:)` 固定返回 `[]`，`CandidateFontPreference.font(_:scale:families:)` 与 `KeyboardViewController.candidateChipFont` 统一输出系统字体。
- **全面移除应用内 AI 与语音输入入口（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)、[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)、[KeyboardLayoutSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardLayoutSettingsView.swift)、[KeyboardToolbarSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardToolbarSettingsView.swift)、[SettingsDesign.swift](../../../../platforms/ios/App/Sources/app/SettingsDesign.swift)、[OnboardingView.swift](../../../../platforms/ios/App/Sources/app/OnboardingView.swift)、[VoiceSessionService.swift](../../../../platforms/ios/App/Services/VoiceSessionService.swift)、[TranslationProviderPreference.swift](../../../../platforms/ios/SharedUI/candidate/TranslationProviderPreference.swift)、[AICandidatePreference.swift](../../../../platforms/ios/SharedUI/preferences/AICandidatePreference.swift)、[KeyboardLayoutPreference.swift](../../../../platforms/ios/SharedUI/preferences/KeyboardLayoutPreference.swift)、[KeyboardAppearancePreference.swift](../../../../platforms/ios/SharedUI/keyboard/KeyboardAppearancePreference.swift)、[CustomSkinEditorView.swift](../../../../platforms/ios/App/Sources/community/CustomSkinEditorView.swift)）**：
  - 移除键盘工具栏与功能菜单的「AI 润色」「高情商回复」「语音输入」「插入语音文字」，移除设置首页「语音输入」分组项与搜索结果、键盘页「AI 润色与回复」「长按空格语音输入」、皮肤页「AI 设计皮肤」与编辑器「AI 皮肤抽卡」、翻译页「AI 辅助」以及面板明暗中的「语音面板」。
  - 运行时强制停用 AI 候选（`AICandidatePreference.isEnabled` 返回 `false`、`synchronizeAICredential` 清空凭据）、停用 AI 翻译路由、跳过语音润色，并将 `KeyboardLayoutPreference.spaceVoice` 固定返回 `false` 使长按空格专注用于移动光标，同时保留云候选与非 AI 翻译服务。
- **原生作为默认皮肤与布局，删除其余内置皮肤（[GlobalTheme.swift](../../../../platforms/ios/SharedUI/core/GlobalTheme.swift)、[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)、[KeyboardSkinPickerView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardSkinPickerView.swift)）**：
  - `GlobalThemeCatalog.defaultId` 设为 `nativeId`（`"native"`），目录仅保留 `native` 与 `custom`（其中内置列表 `builtinIds` 仅保留 `native`）；任何已删除的旧内置主题（含 `system`、`paper`、`night` 等）在读取与镜像同步时自动回落至 `native`。
  - 键盘皮肤切换面板移除其余内置皮肤与 `curatedTemplates`，仅呈现「原生」与用户保存/社区获取的自定义皮肤；26 键与 9 键出厂默认布局维持 `iOS 原生`（`.lokey` / `.iosNative`）。
- **移除上屏后退格回退重组字（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 删除 `handleBackspace()` 中拦截退格重放 `chineseCommitUndo.rawKeys` 的分支，并在上屏时不再写入 `chineseCommitUndo`；确认候选词上屏后按删除键始终直接删除输入框末尾字符。

## Alternatives considered

- **用空格（`pin yin`）分隔九键已选定拼音**：空格在 26pt 窄顶栏中占用水平宽度较大，多音节易提前截断；撇号 `'` 紧凑且与 26 键读音栏（`shui'shan`）一致。
- **仅隐藏 UI 入口而保留底层 AI 路由/自定义字体族生效**：若旧共享文档从其他设备同步过 `candidate_font_family`、`translation_ai` 或 `ai_assistant.enabled`，仅藏 UI 仍会在键盘运行时静默触发旧逻辑；在偏好解析层一并收口可保证行为确定。
- **彻底删除「我的 / 社区」自定义皮肤页**：用户明确要求仅删除其他内置皮肤、保留自定义与社区皮肤，因此在目录中保留 `custom` 并在内置列表与面板只保留 `native` 即可兼顾清爽默认与扩展性。

## Consequences

- **收益**：九键多音节已选气泡清晰分词；界面全面统一系统字体与 iOS 原生 Liquid Glass 皮肤和布局；设置与键盘菜单摆脱全部冗余 AI 入口；确认上屏后按删除键直觉删字不再意外跳回组字。
- **代价**：保留了 `TouchToolbarPreference.ai` 等跨端共享文档结构字段与底层桥接测试，仅在 iOS UI 与运行时停用，避免破坏跨平台文档校验器。
- **验证**：由 `pnpm run verify-notes`、iOS 模拟器 `MSIMEKeyboardTests`（`KeyLayoutStyleTests`、`CandidateSelectionEffectTests`、`KeyboardKitParityEnhancementTests`、`CandidateTransitionTests`）以及真机 `RCe2027` 安装验证覆盖。
