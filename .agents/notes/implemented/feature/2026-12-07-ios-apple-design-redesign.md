# Agent Note: iBoard（iOS）Apple HIG 设计体系升级、原生蓝玻主题与五屏重构

Status: implemented

## Problem

在 [iOS 原生默认精简与九键分词气泡修正](2026-12-04-ios-native-streamline-and-nine-key-separator.md) 之后，`fork/iboard` 已聚焦为纯净离线 iOS 键盘与本地设置应用，图标（`AppIcon`）与键盘默认皮肤均已切换为 iOS 26/27 液态蓝玻原生风格，但宿主 App 界面仍沿用上游水杉四季的设计遗产，在 Apple Human Interface Guidelines（2026）五维审计中暴露出以下系统性问题：

1. **无障碍阻断项（Critical）**：
   - 宿主源码存在约 360 处固定字号 `.font(.system(size:))`，阻断系统 Dynamic Type；`DesignPillLabel.Size.micro` 为 `10 pt`（低于 iOS 11 pt 最小字号）。
   - `MetasequoiaTheme.sub` 硬编码为浅色 `#8A8A8E`，在冬雪画布 `#E6EEF4` 上对比度仅 `2.93:1`、在白卡上 `3.44:1`，春芽强调色 `#4E9A3A` 在浅卡与软底上仅 `3.40:1 / 2.96:1`，右箭头仅 `1.84:1`；全仓缺失「增强对比度（Increase Contrast）」与「降低透明度（Reduce Transparency）」适配。
   - `DesignInfoTip`（「?」说明按钮）仅 `26×26 pt`、键盘高度拖柄仅 `26 pt`、首页「去开启」按钮未扩充 `44 pt` 热区，低于 iOS 28×28 pt 最小触控下限；且键盘/词库/表达页残留 5 处对整行调用 `.disabled(...)` 导致行内「?」不可点。
2. **平台规范与多端适配偏差（High）**：
   - 首页在 `ScrollView` 内容层手绘带 `.glassEffect` 的 `SettingsSearchPill`，违背 Liquid Glass 仅属于浮动功能层的分层规范。
   - `MetasequoiaImeApp` 通过 `UIDevice.current.userInterfaceIdiom == .pad && widthClass == .regular` 决定分栏布局，导致 iPhone Duo 展开内屏被误锁死为手机单列。
   - `DesignOptionSheetView` 使用自定义 `.fullScreenCover` + 固定 `56 pt` 行高模拟 ActionSheet，阻断动态字体且无法随系统自动避让折叠铰链区。
   - `SkinAppearanceSettingsView` 暴露宿主 App 级明暗覆写开关（`颜色模式`、`设置界面`），与系统深色模式规范冲突。
3. **品牌割裂与精简后布局空洞（High / Medium）**：
   - 点开蓝玻键帽 `iB` 图标后进入默认水杉四季（春绿/秋黄/冬灰蓝）宿主界面，视觉割裂。
   - 皮肤页精简后内置仅剩「原生」1 张卡片，原有「内置 / 我的」双分段与 2 列网格出现半屏留白。
   - 首页大标题下重复展示 `AppMark` 且永久置顶 2 步系统配置免责卡片；首次启动强行插入 2.8 秒人为开屏动画与假进度条；离线沙盒页暴露 `.numberPad` 代码术语。

## Decision

围绕「**光学精密输入仪（Optical Input Instrument）**」设计语言，在 iOS 端分四条主线完成升级，同时保持跨端共享 Rust 偏好文档格式不变：

1. **原生蓝玻光学令牌与全量无障碍底线（[AppThemePalette.swift](../../../../platforms/ios/SharedUI/core/AppThemePalette.swift)、[MetasequoiaTheme.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaTheme.swift)、[DesignKit.swift](../../../../platforms/ios/App/Sources/app/DesignKit.swift)、[AccentColor.colorset/Contents.json](../../../../platforms/ios/App/Resources/Assets.xcassets/AccentColor.colorset/Contents.json)）**：
   - 新增默认应用主题 `optical`（「原生蓝玻」），画布与卡片直接读取系统动态 `systemGroupedBackground` / `secondarySystemGroupedBackground`（原生支持深色模式 base/elevated 抬升），品牌强调色对齐键盘原生蓝 `#0A5DC8`（浅，`6.15:1`）/ `#6EB5FF`（深，`7.87:1`），并在 `accessibilityContrast == .high` 时自动切换至 `#00449E`（`9.05:1`）/ `#99CCFF`（`10.08:1`）。原有水杉四季主题（`siji` / `chunya` / `xiayin` / `qiushan` / `dongxue`）保留在「关于 → 应用主题」中供自选。
   - 次要文字 `sub` 与 `groupTitle` 升级至浅 `#5E5E66`（白卡 `6.42:1`、灰底 `5.76:1`）/ 深 `#A1A1A8`（`6.63:1`），`danger` 升级至 `#D70015` / `#FF6961`，新增离线标识色 `signal`（`#147A4B` / `#4CD98A`）、键帽图标井 `keyWell` 与高对比卡片描边 `cardStroke`，卡片圆角统一为 `16 pt`。
   - `DesignKit` 全面迁移至系统 Dynamic Type 语义样式（`.body` / `.callout` / `.subheadline` / `.footnote` / `.caption` / `.caption2`），`DesignRowLayout` 在辅助特大字号（`isAccessibilitySize`）自动切换为垂直堆叠；`DesignInfoTip` 与行内操作按钮热区扩至 `44×44 pt`；`DesignInfoBubble` 通过 `@ScaledMetric` 响应动态字体并保持默认字号下既有单测尺寸契约；`DesignOptionSheetModifier` 在紧凑宽度改为原生 `.sheet` + `.presentationDetents([.medium, .large])` + 系统拖柄；`DesignSegmentedControl` 与搜索背景补齐 `accessibilityReduceTransparency` 与 `accessibilityReduceMotion` 降级。
   - 修复 [KeyboardLayoutSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardLayoutSettingsView.swift)、[DictionarySettingsView.swift](../../../../platforms/ios/App/Sources/settings/DictionarySettingsView.swift) 与 [ExpressionSettingsView.swift](../../../../platforms/ios/App/Sources/settings/ExpressionSettingsView.swift) 中所有 `.disabled` 阻断「?」气泡的问题，为 `DesignSliderRow` 补上 `enabled:` 参数，并将键盘高度拖柄扩至 `44 pt`。

2. **首页实时键帽舞台、原生搜索与 Size Class 多端自适应（[LiveKeycapStageCard.swift](../../../../platforms/ios/App/Sources/keyboard/LiveKeycapStageCard.swift)、[KeyboardHomeView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardHomeView.swift)、[TabletSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/TabletSettingsView.swift)、[SettingsDesign.swift](../../../../platforms/ios/App/Sources/app/SettingsDesign.swift)、[MetasequoiaImeApp.swift](../../../../platforms/ios/App/Sources/MetasequoiaImeApp.swift)）**：
   - `MetasequoiaImeApp` 改以纯 `horizontalSizeClass == .regular` 驱动 `NavigationSplitView` 与模态引导，使 iPad 分屏与 iPhone Duo 展开内屏自动适配；移除首次启动的 2.8 秒 `SplashView` 阻塞；宿主窗口固定 `.unspecified` 跟随系统深浅外观。
   - 首页迁移为原生 `List(.insetGrouped)` + 原生 `.searchable(text: $query)`（iOS 26/27 自动呈现底部悬浮液态玻璃搜索栏，消除内容层玻璃误用），导航栏尾端展示 `OfflineStatusBadge`（「全程离线」）。
   - 顶部以 `LiveKeycapStageCard`（实时键帽舞台：支持 26 键 / 9 键实时预览切换 + 单枚主色胶囊「立即试用键盘」）和可折叠 `KeyboardSetupGuideCard` 取代原重复 Logo 与永久展开的配置免责卡片；设置行统一采用克制的单色「键帽图标井（Keycap Icon Well）」。

3. **统一皮肤画廊、离线打字试验台与动态字体引导（[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)、[SkinAppearanceSettingsView.swift](../../../../platforms/ios/App/Sources/settings/SkinAppearanceSettingsView.swift)、[KeyboardSandboxView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardSandboxView.swift)、[WelcomeFlowView.swift](../../../../platforms/ios/App/Sources/app/WelcomeFlowView.swift)、[AboutAndDownloadViews.swift](../../../../platforms/ios/App/Sources/settings/AboutAndDownloadViews.swift)）**：
   - 皮肤页取消「内置 / 我的」双分段与单卡半屏空洞，升级为顶部通栏「当前生效皮肤」英雄舞台（就地切换浅色/深色预览 + 「微调原生皮肤」/「自由创作」或「用回原生」），下方展示「我的皮肤」2 列网格与外观入口。
   - `SkinAppearanceSettingsView` 移除宿主 App 级「颜色模式 / 设置界面」覆写选择器，聚焦「键盘外观（跟随系统 / 浅色 / 深色）」与候选栏配色。
   - `KeyboardSandboxView` 升级为「日常混排 / 验证码与数字」分段打字试验台，去除 `.numberPad` 工程术语，提供一键填充测试语料与当前方案/皮肤状态栏。
   - `WelcomeFlowView` 全面动态字号化，第一步展示 iBoard 图标与离线隐私说明，第二步升级为带 `26键 / 3×3 / 手写` 几何徽章的触感方案卡。

## Alternatives considered

- **保留「水杉四季」为默认主题，仅调暗浅色文字修对比度**：这样做能避免改变上游老用户的季节色彩认知，但 `fork/iboard` 已经将图标、键盘默认皮肤与产品身份全面转向蓝玻液态玻璃 `iBoard`，继续默认渲染绿/黄底色会维持视觉割裂并干扰 Liquid Glass 层次。最终选择以「原生蓝玻」作默认，同时在「关于 → 应用主题」完整保留水杉四季五项供自选。
- **在设置首页列表采用 iOS 系统设置式七彩图标方块**：多色方块辨识度接近系统设置，但会稀释主强调色「一色一义」的信号力，让页面显得花哨且平庸。最终采用统一中性的「键帽图标井（Keycap Icon Well）」与主文字色 SF Symbols，把唯一色彩预算留给实时键帽舞台与主行动按钮。
- **连同「键盘外观」一起删除，强制键盘完全跟随系统外观**：虽然完全符合极简原则，但重度输入法用户在浅色应用下使用深色高对比键盘或深色自定义皮肤属于真实高频需求，因此保留单层「键盘外观（跟随系统 / 浅色 / 深色）」，仅移除冗余的宿主 App 明暗覆写。

## Consequences

- **收益**：
  - 图标、宿主 App、原生液态玻璃键盘实现视觉合一；浅/深色及高对比度下全部色彩令牌通过 WCAG AA/AAA，核心控件触控热区 ≥ 44 pt，Dynamic Type 完整贯通。
  - 原生 `List(.insetGrouped)` + `.searchable` + `.sheet` + `horizontalSizeClass` 使应用自动享受 iOS 26/27 液态玻璃功能层、深色弹层抬升与 iPhone Duo 双屏自适应。
  - 皮肤页消除半屏空白，首次启动消除 2.8 秒人为等待，首页不再被静态配置说明永久霸屏。
- **代价**：
  - 原先针对旧 `SplashView`、`SettingsSearchPill` 与 `skinTab-*` 分段的旧版 UI 测试用例若后续重新启用需同步更新标识符。
  - 为保持 `DesignInfoBubbleTests`、`DesignOptionSheetMetricsTests` 与 `KeyboardAppearancePreferenceTests` 既有契约，保留了 `DesignOptionSheetMetrics`、`SettingsSearchPill` 兼容封装与 `AppAppearancePreference` 底层读取逻辑。
- **关联笔记**：[iOS 键盘左上角 `timelapse` 图标与 Liquid Glass 候选胶囊及弹簧动效精修](2026-11-22-ios-ib-brand-mark-and-liquid-glass-polish.md)、[iOS 原生默认精简与九键分词气泡修正](2026-12-04-ios-native-streamline-and-nine-key-separator.md)、[设置项说明收进「?」](2026-11-01-settings-descriptions-behind-info-tip.md)。
