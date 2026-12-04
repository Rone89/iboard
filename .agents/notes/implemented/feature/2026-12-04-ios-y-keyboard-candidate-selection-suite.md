# Agent Note: iOS 候选栏选中效果完整复刻 Y 键盘 Build 25 套件

Status: implemented

## Problem

iOS 端在前期工作与动画对齐（[2026-12-04-ios-candidate-bar-animation-parity.md](2026-12-04-ios-candidate-bar-animation-parity.md)）中已经实现了「文字颜色 / 下划线 / 圆角底色 / 描边」四种基础选中样式，但对照 Y 键盘 Build 25 的完整候选栏视觉体系仍有五项缺口：

1. 缺少标志性的第五种选中样式「绞绳下划线」（`rope`），以及其在候选条、九键顶部候选拼音气泡、工具栏和设置页预览中的一致渲染。
2. 缺少候选词之间的视觉隔断（无 / 竖线 / 圆点），以及靠近胶囊/描边选中框时的自动避让逻辑。
3. 带译文/释义的多行候选只能固定把首选标识包住整格，无法切换「底色里面 / 底色外面」。
4. 工具栏打开面板时的激活图标样式固定为液态玻璃圆托，无法按需跟随首位候选标识同步（底色/描边在图标后方，下划线/绞绳在图标下方，文字颜色着图标色）。
5. 设置页仅有下拉菜单与零散滑块，缺少直观的可视化多选风格卡片供用户一键切换常见选中效果。

## Decision

在**保持全部出厂默认值不变**的前提下（默认仍为「圆角底色 · 按键颜色」、隔断 `none`、译文在底色里面 `glossInsideMarker = true`、工具栏同步 `syncToolbarSelection = false`），完整补齐 Y 键盘 Build 25 候选选中套件：

- **程序化绞绳下划线渲染与全端同步（[CandidateSelectionPreference.swift](../../../../platforms/ios/SharedUI/candidate/CandidateSelectionPreference.swift)、[CandidateSelectionRenderer.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateSelectionRenderer.swift)、[CandidateStripTransitionAnimator.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripTransitionAnimator.swift)、[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
  - `CandidateSelectionStyle` 新增 `.rope`（「绞绳下划线」），线型高度按 Y 键盘实测公式取 `max(lineWidth * 2.0, 3.0)`，保留 `1.0...8.0pt` 线宽和 `0.2...1.0` 长度调节。
  - `CandidateRopeRenderer` 使用 `UIGraphicsImageRenderer` 程序化绘制双股正弦交织立体高光绞绳（相位 `0` / `π`、`alpha` `0.95` / `0.62`，配偏移 `-0.2 * strandWidth` 的白色 `0.32` 高光脊线），作为共享组件供键盘扩展候选条（`CandidateSelectionPillView`）、九键顶部已选/选中拼音条（`NineKeyStripSpellingBar`）、工具栏激活态（`KeyboardToolbarButton` / `KeyboardBrandMarkButton`）以及宿主 App 设置页实时预览共同调用。
  - 切换到非绞绳样式时，各承载视图必须显式清空 `layer.contents = nil`，防止旧绞绳位图残留在胶囊或描边背景上。
- **独立覆盖层候选词隔断（[CandidateStripRow.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripRow.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - `CandidateDividerStyle` 提供 `.none`（无）、`.line`（`1/scale` 物理像素细竖线，高 `10–16pt`，透明度 `0.22`）与 `.dot`（`3×3pt` 圆点，透明度 `0.34`）。
  - 隔断视图池挂载在 `candidateScrollView` 中位于 `stack` 下层，**永不插入 `stack.arrangedSubviews`**，以守住 `CandidateStripRow.setHidden(_:at:)` 与按钮数组的 `1:1` 索引不变量。
  - 当选态为 `.capsule` 或 `.outline` 时，紧邻选中候选词两侧的隔断自动隐藏；`.underline`、`.rope` 与 `.text` 保留相邻隔断。
- **多行译文内外置几何（[CandidateSelectionPreference.swift](../../../../platforms/ios/SharedUI/candidate/CandidateSelectionPreference.swift)）**：
  - `CandidateSelectionConfiguration.glossInsideMarker` 为 `false`（「底色外面」）且 `glossLines > 0` 时，标识框收敛到顶部主词区域，普通下划线与绞绳贴于主词底部而非整格底边，让译文留在标识外侧。
- **工具栏选中态按需同步（[KeyboardToolbarButton.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardToolbarButton.swift)、[KeyboardBrandMarkButton.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardBrandMarkButton.swift)）**：
  - `apply(skin:selectionConfig:)` 的 `selectionConfig` 参数默认 `nil`，`syncToolbarSelection == false` 时保持原有液态玻璃圆托（`nativeGlassPadSide / 2` 圆角与 `0.5pt` 描边）与 `skin.accent` 图标着色，确保既有回归契约零改动；开启后，`.capsule` / `.outline` 在图标后方同步底板圆角与描边，`.underline` / `.rope` 在图标下方绘制细线或绞绳，`.text` 直接将激活图标着为标识色。
- **设置页可视化多选预设卡片、候选拼音独立设置与双行实时预览（[CandidateSelectionSettingsSection.swift](../../../../platforms/ios/App/Sources/settings/CandidateSelectionSettingsSection.swift)、[CandidateOptionsSettingsView.swift](../../../../platforms/ios/App/Sources/settings/CandidateOptionsSettingsView.swift)、[CandidateSelectionPreference.swift](../../../../platforms/ios/SharedUI/candidate/CandidateSelectionPreference.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - `CandidateSelectionPreset` 提供 6 款一键可视化卡片（按键胶囊、柔色胶囊、绞绳下划线、经典下划线、精致描边、纯文字高亮），点选时仅切换核心样式与经典比例，保留用户自定义的标识色、隔断、译文位置和工具栏同步偏好；同页预览条同步渲染绞绳图像与候选词隔断，所有说明文本按仓库规范收进标题旁「?」。
  - `SpellingSelectionConfiguration` 与 `SpellingSelectionPreference` 支持候选拼音与候选词分开设置：出厂默认 `followsCandidate = true`（自动沿用首位候选标识）；开启「独立设置候选拼音样式」后，若尚未写过拼音独立参数则自动从当前候选词配置继承初始值，展开 6 款可视化风格卡片与实际生效于 `NineKeyStripSpellingBar` 的样式/颜色/圆角/线宽/长度调节项，统一驱动九键顶部左侧已选定拼音气泡与右侧当前选中拼音，并在顶部预览条与独立区内部提供「拼音行 + 候选词行」双行实时对比预览。
- **App Group 持久化键（[CandidateSelectionPreference.swift](../../../../platforms/ios/SharedUI/candidate/CandidateSelectionPreference.swift)）**：
  - 候选词侧新增 `candidateSelection.dividerStyle`、`candidateSelection.glossInsideMarker`、`candidateSelection.syncToolbarSelection` 并纳入 `CandidateSelectionPreference.allLocalKeys`；候选拼音侧新增 `spellingSelection.followsCandidate`、`spellingSelection.style`、`spellingSelection.colorHex`、`spellingSelection.capsuleColorMode`、`spellingSelection.cornerRadius`、`spellingSelection.lineWidth`、`spellingSelection.underlineLength` 并纳入 `SpellingSelectionPreference.allLocalKeys`，保证「恢复默认」与单测清理完整。

## Alternatives considered

- **预烘焙静态 PNG/PDF 绞绳素材再按长度拉伸**：静态位图在横向缩放时会把绞绳波节拉变形，且不同 `lineWidth` 下难以同时保持正弦波长与高光比例清晰；使用 `UIGraphicsImageRenderer` 按实际物理尺寸与 `displayScale` 程序化绘制并在图层侧按 `(size, rgba, scale)` 缓存，任意字宽与线宽都能保持锐利等比波节。
- **把候选隔断作为 `arrangedSubviews` 插入 `CandidateStripRow.stack`**：虽然可省去一次坐标换算，但会打破 `stack.arrangedSubviews[index]` 与 `buttons[index]` 的 `1:1` 索引约定，且切换隔断显隐会触发整条栈重新排布造成候选词抖动；独立托管在 `candidateScrollView` 下层则完全零布局扰动。
- **将默认值改为 Y 键盘的某款新风格（如绞绳或默认开启工具栏同步）**：修改现有出厂默认值会静默改变老用户手感且违背既有工具栏外观测试；保持全部原出厂默认值、通过可视化卡片让用户一键切换既满足能力可达又零破坏。

## Consequences

- **收益**：iOS 候选栏拥有与 Y 键盘 Build 25 一致的五种选中效果（含立体高光绞绳下划线）、三种候选隔断与智能避让、多行译文内外置及工具栏选中态同步，且设置页可通过 6 款实时可视化卡片一键切换并细调参数。
- **代价**：App Group 新增三个本机偏好键；`CandidateSelectionPillView`、`NineKeyStripSpellingBar` 与 `KeyboardToolbarButton` 均需维护绞绳位图绘制与非绞绳态 `layer.contents` 清理。
- **验证**：由 `pnpm run verify-notes`、iOS 模拟器 `MSIMEKeyboardTests`（`CandidateSelectionEffectTests`、`KeyboardKitParityEnhancementTests`、`CandidateTransitionTests`、`KeyLayoutStyleTests`）以及真机 `RCe2027` 安装验证覆盖。
