# Agent Note: 新增 iOS `iBoard` 光学键帽内置皮肤与工坊精选模板

Status: implemented

## Problem

在 [iBoard（iOS）Apple HIG 设计体系升级、原生蓝玻主题与五屏重构](2026-12-07-ios-apple-design-redesign.md) 将宿主 App 升级为蓝宝石光学键帽语言之后，iOS 端内建键盘皮肤仍仅剩 `native`（iOS 原生）。对现有 `SystemKeyboardTokens` 与键盘扩展渲染管线的 Apple HIG（Liquid Glass、Materials、Color、Dark Mode、Virtual Keyboards、Accessibility、Typography、Motion、Branding）审计发现 5 处关键短板：

1. **字符键与功能键零区分**：`SystemKeyboardTokens.functionKey == key`，浅/深色下字母键与 `Shift`、`⌫`、`123`、`中/英` 完全同色，高速盲打缺少功能区视觉边界。
2. **浅底宿主上键帽边缘融化**：`borderWidth = 0`、`shadow = 0`，在纯白/浅灰底色宿主 App 上，75% 白色键帽容易与 Liquid Glass 底板糊作一片。
3. **主动作键与次级提示未过 WCAG AA**：原生发送/回车键 `#FFFFFF` 压在 `#0088FF`（浅 `3.52:1`）/ `#0091FF`（深 `3.23:1`）上，次级提示字 `#8A8A8E`（`3.41:1`）/ `#8E8E93`（`3.03:1`）均低于 4.5:1。
4. **品牌一致性缺口与 26/9 键无布局专调**：缺少与 `iB` AppIcon 及蓝玻宿主 App 同源的旗舰皮肤，且内置皮肤未对 26 键与 9 键分别优化圆角、键距与两翼层级。
5. **纯自定义皮肤模板无法独立承载双模式系统自适应**：`CustomKeyboardSkin` 单实例仅保存一套固定 RGB 色值，且功能键与字符键共用 `keyBackground`，无法自动跟随系统深浅外观、增强对比度（Increase Contrast）与降低透明度（Reduce Transparency）。

## Decision

新增同名旗舰内置皮肤 **`iBoard`（Optical Keycap · 光学键帽）**，采用「一等内置自适应皮肤 + 工坊可微调模板」双轨落地，并严守仓库不静默变更默认值的约束：

1. **共享 Rust 主题契约扩展（[theme.rs](../../../../crates/client-core/src/theme.rs)、[skin/theme.rs](../../../../crates/client-services/src/skin/theme.rs)、[ios_settings.rs](../../../../crates/client-services/src/account/ios_settings.rs)、[mcp-server/preferences.rs](../../../../crates/mcp-server/src/preferences.rs)、[theme-catalog.json](../../../../packages/ui/src/theme/theme-catalog.json)）**：
   - 新增 `GlobalTheme::Iboard`（id `"iboard"`、标题 `"iBoard"`），与 `GlobalTheme::Native` 一样限定 `platforms() = Some(&[HostPlatform::Ios])`、`is_base() = false`、不带共享静态调色板，解析时原样带回 `"iboard"` 由 iOS 宿主绘制；云端同步跳过上传 `"iboard"` 以保护同账号下的旧版 iOS 设备。
2. **iOS 独立光学令牌与主题接线（[IBoardKeyboardTokens.swift](../../../../platforms/ios/SharedUI/keyboard/IBoardKeyboardTokens.swift)、[GlobalTheme.swift](../../../../platforms/ios/SharedUI/core/GlobalTheme.swift)、[KeyboardTheme.swift](../../../../platforms/ios/SharedUI/keyboard/KeyboardTheme.swift)）**：
   - 在 `GlobalThemeCatalog` 新增 `iboardId = "iboard"` 并列加入 `builtinIds`（`[nativeId, iboardId]`），**保持 `defaultId = nativeId` 不变**，由用户在皮肤页显式切换。
   - `IBoardKeyboardTokens` 集中定义浅色、深色、增强对比度（`accessibilityContrast == .high`）与降低透明度（`UIAccessibility.isReduceTransparencyEnabled`）四态动态 `UIColor`：
     - 保留 `drawsNativeBackground = true` 透出系统 Liquid Glass 底板；
     - 字符键采用光学瓷白/冷烟熏透玻（浅 `#FAFCFF@86%`、深 `#DCE8FF@17%`），功能键采用低一阶冷蓝灰光学玻（浅 `#D7E0EC@78%`、深 `#AEC2E0@9%`）；
     - 将蓝宝石品牌色精准聚焦于发送/确认动作键（浅 `#0A5DC8` `6.15:1`、深 `#1464D2` `5.55:1`）与候选首选/激活态；全量组合即使在最差彩色透底上也稳过 WCAG AA（主字符 AAA ≥ 7.0:1，次级提示与首选候选 ≥ 4.80:1）；
     - `KeyboardTheme.resolved(forNineKey:)` 按 26 键 `9.5 pt` / 9 键 `11.5 pt` 连续曲率圆角专调，描边在标准态为 `0.5 pt`、高对比度态加厚至 `1.0 pt`。
3. **键盘扩展渲染、候选光学胶囊与宿主皮肤页（[CandidateSelectionRenderer.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateSelectionRenderer.swift)、[CandidateStripTransitionAnimator.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripTransitionAnimator.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)、[KeyboardViewController+PanelsAndTools.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+PanelsAndTools.swift)、[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift)、[KeyboardSkinPreview.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardSkinPreview.swift)、[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)）**：
   - `iBoard` 候选栏首选采用同源光学键帽胶囊（`candidateCapsuleBackground` + `0.5 pt` 蓝宝石折射边 + `candidateAccent` 首选字色 + 底部居中 `14×2 pt` 蓝宝石圆角聚焦短杠），提供形状+描边+色彩三重焦点提示。
   - 26 键 `Shift` 实现三态区分（小写冷蓝灰空心、单次大写亮键+蓝宝石实心+蓝边、大写锁定纯蓝底+白图标）；原生九键实现「中宫明、两翼静」光学分层（中央九宫格亮字符键、左右侧功能列冷蓝灰功能键）。
   - 宿主皮肤页 `SkinSettingsView` 在英雄舞台下方新增「内置皮肤」2 列网格并列展示「原生」与「iBoard」，顶部浅/深色预览切换同步联动两张卡片。
4. **皮肤工坊精选模板与自动化校验（[KeyboardSkinCollection.swift](../../../../platforms/ios/SharedUI/keyboard/KeyboardSkinCollection.swift)、[IBoardSkinTests.swift](../../../../platforms/ios/KeyboardTests/candidate/IBoardSkinTests.swift)）**：
   - 在 `CustomKeyboardSkin.curatedTemplates` 新增「iBoard 浅色」与「iBoard 深色」模板（带 `keyMaterial = .glass`、`usesSystemBackdrop = true` 与 26/9 键 `layoutOverrides`，均通过 `hasReadableText`）。
   - 新增 `IBoardSkinTests` 自动化校验目录注册、全模式与最差透底 WCAG 对比度、双布局几何、光学胶囊与真机控制器渲染。

## Alternatives considered

- **仅在皮肤工坊添加「iBoard 浅色 / 深色」静态模板，不新增全局主题 ID**：无需改动 Rust `GlobalTheme` 与静态库，改动最小；但现有 `CustomKeyboardSkin` 不支持单皮肤自动切换浅/深外观、不支持增强对比度/降低透明度联动，且 `functionKeyBackground` 强制等于 `keyBackground`，无法落地字符/功能键光学分层。因此选择将 `iBoard` 作为一等自适应内置皮肤，同时保留工坊模板满足用户二次定制。
- **把新装默认皮肤直接切换为 `iBoard`**：能让新用户第一时间体验旗舰视觉，但会改变老/新用户对「开箱即对齐系统原生键盘」的默认手感预期。经产品确认遵循仓库不静默改默认值原则，保持 `GlobalThemeCatalog.defaultId = nativeId`，在皮肤页提供一键切换。
- **候选栏首选采用极简纯字 + 细下划线而非光学胶囊**：视觉更轻，但与下方光学键帽材质缺少呼应且在彩色透底宿主上焦点锚定偏弱；最终默认采用与键帽同材质的光学胶囊 + 底部 `2 pt` 聚焦条，同时完整尊重用户在候选设置中手动切换为下划线或其他样式。

## Consequences

- **收益**：
  - iBoard 拥有了与 AppIcon 和蓝玻宿主 App 浑然一体的同名旗舰键盘皮肤，兼具 iOS 26/27 Liquid Glass 原生呼吸感、字符/功能键光学分层和全场景 WCAG AA/AAA 可读性。
  - 皮肤页内置双列网格自然填满原先单卡留白，「原生」与「iBoard」可在浅/深预览下直观对照、一键切换。
- **代价**：
  - `GlobalTheme` 枚举新增 iOS 专属变体，需同步更新 `packages/ui/src/theme/theme-catalog.json` 及 iOS 静态库 `libmsime_host_api.a`；非 iOS 平台与旧版云同步自动忽略该变体，不影响其他宿主。
- **关联笔记**：[iBoard（iOS）Apple HIG 设计体系升级、原生蓝玻主题与五屏重构](2026-12-07-ios-apple-design-redesign.md)、[iOS 原生默认精简与九键分词气泡修正](2026-12-04-ios-native-streamline-and-nine-key-separator.md)。
