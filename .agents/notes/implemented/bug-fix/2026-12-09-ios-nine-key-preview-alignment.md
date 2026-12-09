# Agent Note: iOS 原生九键顶栏滑行实时预览与正式首位拼音几何对齐

Status: implemented

## Problem

在 iOS 原生九键顶栏（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）进行滑行输入时，滑行过程中展示 `previewLabel` 实时预览读音，抬手解码完成后切回 `scrollView` 内的正式首个拼音按钮。此前两者各自硬编码布局与排版参数：

- `previewLabel` 左侧约束固定为 `10 pt`、`14.5 pt medium`、半透明前景色（`0.78`）且无最小宽度居中；
- 正式首个拼音按钮实际文字位置为 `scrollLeading(8/0) + buttonHorizontalInset(12/11) = 20/11 pt`、`15/16 pt regular`、不透明前景色，并在单字母窄音节命中最小按钮宽度（`38/36 pt`）时水平居中。

这导致每次滑行抬手落定瞬间，顶栏首位拼音都会明显向右横跳约 `10 pt` 并伴随字号、字重与颜色闪烁（关联背景见 [尾键回勾与拼音边缘渐隐修复](./2026-12-07-nine-key-glide-end-bounce-and-spelling-edge-fade.md)）。

## Decision

全部改动收敛在 [NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift) 与 [GlideLivePreviewAndUndoTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideLivePreviewAndUndoTests.swift)（与 `hasAppliedUpdate` 记忆化缓存正交，零 C ABI 与默认偏好变更）：

1. **抽取共享几何与字号常量**：在 `NineKeyStripSpellingBar` 内部统一定义 `scrollLeadingInset`（`8 / 0`）、`buttonHorizontalInset`（`13 / 11`，随 [顶栏候选拼音热区优化](./2026-12-10-ios-nine-key-top-spelling-hit-target.md) 由 `12 / 11` 同步调整）、`buttonMinimumWidth`（`44 / 36`，同上由 `38 / 36` 同步调整）与 `itemFontSize`（`15 / 16`），供 `previewLabel` 与正式拼音按钮共用，避免后续调样式再次漂移。
2. **对齐 `previewLabel` 约束与外观**：
   - `previewLabel` 左侧改为 `scrollLeadingInset + buttonHorizontalInset`，文本设为 `.center`，并增加 `width >= max(0, buttonMinimumWidth - buttonHorizontalInset * 2)` 的 `defaultHigh` 约束，使常规音节左沿对齐、单字母窄音节中心对齐；
   - `previewLabel` 字体改为 `.systemFont(ofSize: itemFontSize, weight: .regular)`，前景色对齐正式未选中拼音（`palette?.text ?? skin.keyForeground` / `skin.keyForeground`），消除抬手切态闪烁。

## Alternatives considered

1. **滑行预览阶段直接复用 `scrollView` 的第 0 颗 `UIButton` 承载预览读音**：
   - 最强理由：天然保证坐标与正式按钮一致。
   - 放弃原因：滑行预览以 `~80 ms` 频率高频刷新，每帧走 `UIButton.Configuration` 与 `UIStackView` 布局会显著抬高主线程 `render_ms`；独立的 `UILabel` 轻量更新仅改 `.text`，通过共享 4 个几何常量即可零成本达到像素级对齐。

## Consequences

- **收益**：九键滑行抬手瞬间顶栏首位拼音在常规音节与单字母窄音节下均零横跳、零字号/颜色闪烁，同时保留 `UILabel` 实时预览的低渲染开销与既有的记忆化缓存短路。
- **验证**：由 `MSIMEKeyboardTests/GlideLivePreviewAndUndoTests`（含新增 `testNativeNineKeyTopBarPreviewAlignsWithFirstSpellingButton`）、`CandidateSelectionEffectTests`、`KeyLayoutStyleTests` 及模拟器改前/改后对比截图覆盖验证。
