# Agent Note: 优化 iOS 原生九键顶栏候选拼音触控热区并消除首项误触成第二项

Status: implemented

## Problem

在 6.9 寸大屏真机（`iPhone 18 Pro Max` `440pt` 竖屏、iOS 27）上使用 iOS 原生九键顶栏（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）时，点击第 1 个候选拼音经常误选成第 2 个。逐点 `hitTest` 与链路排查确认按钮 `tag` 与引擎 `choose_spelling` 索引映射无误，实际诱因来自四处几何与交互边界叠加：

1. **短音节按钮过窄且与第 2 项零间距紧贴**：`showsSeparators == true` 下 `buttonMinimumWidth = 38pt`、`buttonHorizontalInset = 12pt`、`stack.spacing = 0`，相邻项间只有 `0.33pt`（1px）竖线。对常见 1–2 字母音节（如 `bi`、`ni`、`m`），文字右沿距第 2 项命中边界仅 `12.7pt`（约 `2mm`）；大屏左上角拇指斜向够点天然略偏右，稍跨边界即触发第 2 项，且按钮沿用键区 `releaseOutsideTolerance = 24pt`，按下偏进第 2 项后抬手往左微收仍会确认第 2 项。
2. **左侧 `17.7pt` 与上下各 `2pt` 不可点死区**：`root` 左外边距 `7.5pt` + 顶栏 `2pt` + `scrollLeadingInset = 8pt`（见 [尾键回勾与拼音边缘渐隐修复](./2026-12-07-nine-key-glide-end-bounce-and-spelling-edge-fade.md)）在屏幕最左形成 `17.7pt` 死区；同时 `stack.alignment = .center` 让 `22pt` 高的按钮在 `26pt` 行内上下各留 `2pt` 死区（打在 `UIStackView` 上无响应）。偏左/偏顶落空时，用户下意识往右补点反而更易点中第 2 项。
3. **多音节已锁前缀变化时动画与命中框错位**：`previousPrefix != normalizedPrefix` 时通过 `UIView.animate(withDuration: 0.22) { self.layoutIfNeeded() }` 移动 `scrollView`，动画期间 UIKit 按模型层终态坐标命中测试，前缀缩短向左回缩瞬间点视觉上的第 1 项会直接打进模型层的第 2 项。
4. **退出组字后未重置滚动偏移**：`clearPreviewReading()` 未清空 `appliedItems` 与 `scrollView.contentOffset`，若上次组字滚过拼音条且下次恰好生成相同列表，首项可能仍留在视口左侧之外。

## Decision

在保持 [滑行实时预览与正式首位拼音几何对齐](./2026-12-09-ios-nine-key-preview-alignment.md) 及 [左侧羽化遮罩防切边](./2026-12-07-nine-key-glide-end-bounce-and-spelling-edge-fade.md) 全部既有约束（`scrollLeadingInset = 8pt`、`contentInset.left = 0`、气泡与选中胶囊视觉高度 `22pt`）不变的前提下，落地下述四项修改：

1. **拓宽短音节按钮与分隔线留白（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
   - `showsSeparators == true` 下将共享常量 `buttonMinimumWidth` 由 `38pt` 提升至 `44pt`（对齐 Apple HIG 触控宽度）、`buttonHorizontalInset` 由 `12pt` 微调至 `13pt`（`previewLabel` 经共享常量自动保持 `0.0pt` 像素级对齐），并将 `stack.spacing` 由 `0` 调至 `2pt`（相邻项间净距 `4.33pt`），使 `iPhone 18 Pro Max` 上首项文字右沿到第 2 项分界线增至 `17.8pt`（`+40%`），仍可同屏容纳约 8 项拼音。
   - 顶栏拼音按钮 `releaseOutsideTolerance` 由 `24pt` 收紧至 `12pt`，降低误按邻项后滑回仍提交的概率。
2. **整行高度与左缘死区命中路由（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)、[CandidateCanvasView.swift](../../../../platforms/ios/SharedUI/candidate/CandidateCanvasView.swift)、[KeyGapRouting.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyGapRouting.swift)、[KeyboardViewController+PanelsAndTools.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+PanelsAndTools.swift)）**：
   - `CandidateCanvasHostView` 增加 `outerHitInsets`（默认 `.zero`，仅向左外扩透传给子视图，未命中子视图时在 `bounds` 外返回 `nil` 不吞点），`applyKeyboardMetrics()` 将 `padding.leading` 透传给顶栏并为 `nativeNineKeyTopSpellingBar.leadingEdgeHitExpansion` 赋值 `padding.leading + 2`；`KeyAreaStackView.hitTest` 对已被排除子树显式接住的 `UIControl` 直接放行，避免被键区 `bounds` 裁掉。
   - `NineKeyStripSpellingBar` 覆写 `point(inside:with:)` 与 `hitTest(_:with:)`：
     - 无已锁前缀且停在起点（`contentOffset.x <= -adjustedContentInset.left + 1.0`）时，屏幕左缘到 `scrollView.minX` 的全部留白均路由给第 1 个可见按钮；已出现已锁前缀或已向右滚动时关闭外扩路由，绝不误触发。
     - 滚动视口内全行高度（含上下 `2pt` 边带）与按钮间 `4.33pt` 分隔线间隙按横向最近距离归属可见按钮（中点平手优先靠前项），超出末项右侧 `maxGapReach` 的尾段留白仍透传给滚动视图不误触末项。
3. **前缀变化同步落位与退出重置滚动偏移（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
   - `readingPrefix` 出现、变更或清空时均在 `UIView.performWithoutAnimation` 内同步执行 `self.layoutIfNeeded()`，彻底消除 `scrollView` 视觉帧与模型命中框错位（首次出现气泡仍保留纯视觉 `alpha`/`transform` 淡入）。
   - `clearPreviewReading()` 清空 `appliedItems` 并将 `scrollView.contentOffset` 复位至起点。

## Alternatives considered

1. **直接把 `scrollLeadingInset` 改回 `0pt` 并把按钮高度拉伸到 `26pt`**：
   - 最强理由：无需覆写 `hitTest`，也能缩小左缘死区并消除上下 `2pt` 死区。
   - 放弃原因：退回 `scrollLeadingInset = 0pt` 会重新触发 `74263e8128` 修复过的左上角液态玻璃圆角切边与对齐偏移问题；将视觉按钮拉伸至 `26pt` 会破坏与 `22pt` 已选前缀气泡的高度一致，并压缩气泡到下方候选胶囊之间 `>= 10pt` 的视觉净距。通过保持视觉几何不变、在 `hitTest` 层补全整行高度与左缘路由，可同时保住视觉规范与大热区。
2. **给第 1 项与第 2 项之间做不对称偏向切割（把第 2 项左侧一部分视觉区域划给第 1 项）**：
   - 最强理由：可进一步扩大第 1 项右侧容错。
   - 放弃原因：如果视觉文字明明在分隔线右侧、点击却选成左侧项，会让刻意想点第 2 项的用户感到指哪不打哪。拓宽按钮自身最小宽度至 `44pt` + 竖线两侧 `2pt` 留白并沿分隔线中点对称切割（平手偏向首项），视觉边界与真实触控边界完全一致。

## Consequences

- **收益**：在 `iPhone 18 Pro Max`（`440pt` 宽）上，第 1 个短音节候选拼音的有效触控区由 `38.0 × 22.0pt`（`x = 17.7..55.7, y = 2..24`）提升至无死区的 `63.8 × 26.0pt`（`x = 0.0..63.8, y = 0..26`），左侧与上下死区归零，相邻项间分界留白清晰，前缀回缩瞬间零错位。
- **代价**：单屏不滚动可见的短音节数在 `440pt` 宽下由约 10 项微调为约 8.5 项，仍完整覆盖常规九键高频候选拼音且保留流畅横滑。
- **验证**：由 `MSIMEKeyboardTests` 中的 `CandidateSelectionEffectTests`（含新增 `testNativeNineKeyTopSpellingBarHitTargetCoversLeadingEdgeFullHeightAndSeparatorGap`）、`CandidateTransitionTests`、`GlideLivePreviewAndUndoTests`、`KeyLayoutStyleTests`、`SpaceCandidateSwipeTests`、`pnpm run verify-notes` 以及改前/改后对比图覆盖验证。

## 异步换候选时的按压一致性（后续）

九键输入 `6` 后按住顶栏首项、在抬手前输入 `4` 刷新列表，旧版会把同一个复用按钮的新拼音 `ni` 锁定。原有的抬手排空检查只能处理刷新尚未发生的情况。两条横向拼音栏现在都按同一规则：按下记录输入框、输入代次和按钮对应项；抬手只在仍匹配时选拼音，不匹配则保留当前数字。滑出或取消后清理按压状态；读屏可直接激活当前可见项。未改触控热区、布局或字词排序。
