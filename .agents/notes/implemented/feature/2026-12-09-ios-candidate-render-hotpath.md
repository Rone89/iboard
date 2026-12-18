# Agent Note: iOS 候选栏与原生九键主线程渲染热路径降耗（压低 `render_ms`）

Status: implemented

## Problem

将七合一九键优化包（含四段耗时埋点）装机到真机 `RCe2027` 并采集 358 笔真实滑行轨迹后，四段延迟分布显示：

- 队列排队 `queue_wait_ms` 中位仅 `0.1 ms`，主线程切回 `main_hop_ms` 中位 `0.0 ms`，纯引擎解码 `engine_ms` 中位 `18.1 ms`；
- 而主线程 UIKit 渲染 `render_ms` 竟占 **`p50 = 9.2 ms`（首笔 `10.0 ms`、续笔 `7.25 ms`）、`p95 = 14.7 ms`、`max = 17.8 ms`**，独吃总感知延迟（`28.8 ms`）的约三分之一。

逐行审查 `KeyboardViewController.render(_:)` 调用链，定位到 6 处可无损消除的主线程重复渲染与布局开销：

1. **顶栏拼音条同帧被调用两次且缺少入参缓存**：[KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift) 的 `renderCandidateStrip()` 调用一次 `updateNineKeyStripSpellingBar()`，紧随其后的 `updateSpellingStrip()`（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）又无条件调用第二次；而 [NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift) 的 `update(...)` 既无整条入参短路、也无单颗按钮 diff，每次调用都把最多 10 颗按钮的 `UIButton.Configuration` 全量重建并连续执行 `stack.layoutIfNeeded()` 与 `scrollView.layoutIfNeeded()`。
2. **`renderCandidateStrip()` 每帧触发 8–9 次同步 `layoutIfNeeded()`**：词块更新前无条件执行 `compositionContainer.layoutIfNeeded()` + `candidateContent.layoutIfNeeded()`，词块更新后又无条件依次执行 `container`、`content`、`scrollView`、`stack`、`scrollView`、`stack` 六连同步布局，并在词块 `for` 循环内对每颗按钮嵌套两次独立 `UIView.performWithoutAnimation` 块。
3. **原生九键 `IOSNativeNineKeyView.updateState` 命中率恒为 0**：[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift) 给 `key1Button` 与 `kaomojiOrClearButton` 写的是 `attributedTitle`，判断条件却读 `configuration?.title != "分词"` / `!= "重输"`（恒为 `nil`），导致每次组字渲染都重复构造 `AttributedString` 并改写两颗键帽配置。
4. **原生九键激活时仍重建隐藏的经典侧栏按钮**：原生九键把拼音展示在顶栏 `nativeNineKeyTopSpellingBar`，左侧经典侧栏 `spellingScrollView` 已隐藏，但 `updateSpellingStrip()` 仍为隐藏侧栏更新最多 10 颗 `spellingButtons`。
5. **`updatePreeditButton()` 与 `updateNineKeySidebar()` 无条件写属性**：即便标题为空、图标为 `nil`、`isHidden` 未变，仍每帧重写 `preeditButton.configuration` 与约束激活状态。
6. **无过渡动画或首笔从工具栏切入时仍捕获词块快照**：`updateCandidateStrip()` 在 `!stripShowsCandidates` 或样式为 `.none`/开启减弱动态效果时仍调用 `captureStripSnapshot`，[CandidateStripTransitionAnimator.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripTransitionAnimator.swift) 在 `spec == nil` 早退前仍先执行 `captureWordSnapshots`。

## Decision

全部改动收敛在 iOS 键盘扩展主线程视图层，零 C ABI / Rust 引擎改动、零出厂默认值与视觉样式变更：

1. **[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)**：
   - 将 `SelectedVisualStyle` 设为 `Equatable`，新增整条入参记忆化（`items`、`validSelected`、`normalizedPrefix`、`style`、`separatorColor`、`regularTextColor`，并在 `showPreviewReading`、`clearPreviewReading`、`traitCollectionDidChange` 显式失效），同帧重复调用或续笔拼音未变时直接短路返回；
   - 新增单颗按钮级 `AppliedButtonState` 缓存（并在 `restoreStaticSelectedBackground` 失效对应槽位），列表部分变化或仅切换选中态时跳过未变按钮的 `UIButton.Configuration` 重建；仅当按钮、显隐、列表、选中态或前缀实际变化时才执行 `stack`/`scrollView.layoutIfNeeded()`。
2. **[KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift)**：
   - `render()` 在 `updateCandidateStrip()` 之后调用 `updateSpellingStrip(skipTopSpellingBarIfLayoutUnchanged: (candidatePanel != nil) == panelWasOpen)`，消除同帧重复计算与刷新顶栏拼音条；
   - `updateCandidateStrip()` 仅在 `stripShowsCandidates` 且当前过渡样式非 `.none`（考虑减弱动态效果）时捕获旧词块快照；
   - `renderCandidateStrip()` 将词块前容器同步布局限定在顶栏高度/展开控件/提示标签/预编辑显隐或容器零宽时执行，把词块循环内的显隐、配置与 `CandidateStripSizing.apply` 合并进单个外层 `UIView.performWithoutAnimation`；词块后收敛在容器未变且视口有效时仅布局 `candidateScrollView` + `candidateStack`，并仅当首拍后 `contentSize` 未对齐或可见按钮水平序未按从左到右收敛时才补跑第二拍（完整保留防 `x = 0` 伪平移安全网）。
3. **[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift)**：
   - 新增 `appliedKey1Composing` / `appliedClearComposing` 状态缓存（在 `applyTypography()` 中失效以覆盖数字模式与主题字号切换），并用单次 `configuration` 赋值原子切换「重输」文字与颜文字图标。
4. **[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)**：
   - `updateKeyboardLayoutIfNeeded()` 返回本次是否实际重建布局；`SpellingStripInputs` 增加 `sideRailHidden` 字段，原生九键激活时跳过隐藏的经典侧栏 `fillSpellingButtons`，切回标准九键样式后自动按需恢复；
   - `updatePreeditButton()` 与 `updateNineKeySidebar()` 仅在标题/图标/约束/显隐实际变化时写入属性。
5. **[CandidateStripTransitionAnimator.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripTransitionAnimator.swift)**：
   - 将 `Self.spec(for:reduceMotion:)` 提前到 `Self.captureWordSnapshots` 之前，`.none` 或减弱动态效果下跳过无用的词块快照遍历。

## Verification

- iOS 模拟器（`iPhone Duo`，`xcodebuild test -scheme MSIMEClientTests`）：
  - `CandidateSelectionEffectTests`：**13/13 通过**，包含新增的 `testNineKeyStripSpellingBarMemoizesIdenticalUpdatesAndInvalidatesAcrossPreview` 与 `testIOSNativeNineKeyRenderHotPathSkipsClassicSideRailAndCachesKeyState`（同时覆盖原生九键跳过隐藏侧栏、数字模式往返后状态缓存失效以及切回 `.standard` 标准九键后侧栏正常恢复）。
  - `CandidateTransitionTests`：**20/20 通过**，全部入退场动效、双拍防伪平移（`testRiseStyleNeverDriftsHorizontallyFromIdleOrCollapsedPreLayoutFrames`）、残影与顶栏羽化断言零回归。
- `pnpm run verify-notes`：通过。

## Alternatives considered

1. **直接移除 `renderCandidateStrip()` 中的第二拍 `layoutIfNeeded()`，完全交给 Core Animation 下一帧统一布局**：
   - 最强理由：可进一步减少词块更新后的同步布局耗时。
   - 放弃原因：`CandidateStripTransitionAnimator` 与选中胶囊（`candidateSelectionPill`）依赖同帧拿到更新后候选按钮的真实水平坐标；若首拍 `contentLayoutGuide` 尚未把 `candidateStack` 推到最终总宽，直接取消兜底第二拍会复发 `x = 0` 挤缩与自左向右伪平移。因此改为条件化第二拍：首拍已收敛直接跳过，未收敛立即补拍。
2. **用轻量 `UILabel` 重写 `NineKeyStripSpellingBar` 按钮以彻底绕开 `UIButton.Configuration`**：
   - 最强理由：可省去每颗新建/改字按钮的 `UIButton.Configuration` 配置成本。
   - 放弃原因：顶栏拼音按钮承接按压不透明度反馈、选词底色/描边/投影、无障碍标签与多处 `UIButton` 测试选择器；先通过整条入参短路、单钮 diff 与消除同帧二次调用已把主要冗余清零，风险远低于重写控件体系。

## Consequences

- **收益**：稳态与续笔渲染不再同帧双刷顶栏拼音条、不再每笔重配 2 颗原生九键按键与 10 颗隐藏经典侧栏按钮，并将 `renderCandidateStrip()` 的同步 `layoutIfNeeded()` 次数由 8–9 次收敛至 1–2 次；所有过渡动效、深浅色切换与经典/原生九键切换保持语义不变。
- **验证边界**：模拟器全部候选样式与过渡单测已通过；真机 `render_ms` 实测下降幅度待合入最新真机验证包在 `RCe2027` 上复采对比。2026-12-19 起时间线已细分到 `render()` 内部九个阶段与候选条五个子阶段（见 [渲染时间线细分与顺序测量基准](2026-12-19-ios-glide-render-phase-timeline-and-benchmark.md)），真机复采将按子阶段定位剩余热点；Mac 基准对照显示本笔记优化的冗余清零后，Mac 端 `render()` 已无单一子阶段热点。
