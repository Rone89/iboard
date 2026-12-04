# Agent Note: iOS 候选栏全链路动画对齐 Y 键盘 Build 25

Status: implemented

## Problem

尽管 iOS 候选栏已具备基础词语切换样式与下拉展开能力（见 [2026-11-22-ios-interactive-candidate-panel-expand.md](2026-11-22-ios-interactive-candidate-panel-expand.md) 与 [2026-12-02-ios-top-band-height-sync.md](2026-12-02-ios-top-band-height-sync.md)），但在连续打字、顶栏状态切换、滚动裁切与展开面板收起等高频路径上仍与 Y 键盘（Build 25）存在明显体感落差：

1. **连续输入中途断帧跳变**：`CandidateStripTransitionAnimator` 将透明度与空间位移绑在单一键名的 `CAAnimationGroup` 下；每当前序候选词变宽挤开未变后排词时，水平平移组会整组覆盖该词尚未结束的透明度淡入与纵向入场弹簧，造成半途瞬移闪亮。
2. **异步晚到候选二次弹跳**：同一组字期间云候选或 AI 候选晚到替换占位符时，走完整纵向/3D 入场弹簧，导致用户停手后候选栏再次弹跳。
3. **工具栏与候选栏硬切**：空闲常驻工具栏（`shortcutBar`）与组字候选区（`candidateContent`）切换时仅翻转 `isHidden`，缺少工具栏按钮按样式退场/级联弹簧入场与右侧展开箭头按压弹簧高亮。
4. **展开候选面板收起迟滞**：`closeCandidatePanel` 依赖主线程离屏 `snapshotView(afterScreenUpdates: false)` 截图并复用慢速 `0.36s` 展开弹簧淡出，既引入同步光栅化卡顿又拖慢视觉让位；下拉满行程后也缺少过拉橡皮筋阻尼与松手速度继承。
5. **横向滚动硬边裁切与选拼音胶囊跳变**：候选条、拼音条和九键侧边竖向拼音列缺少动态滚动边缘羽化遮罩；顶栏 `NineKeyStripSpellingBar` 切换选中音节时直接在按钮配置上硬切背景，缺少胶囊平滑滑动。
6. **垂直入场偶发混入自左向右漂移**：上屏无后续联想词回到空闲工具栏态后（`candidateScrollView.isHidden == true` 且 `bounds.width == 0`），再次输入首字母时 `renderCandidateStrip` 原先在未布局 `candidateContent` 且 `candidateStack.bounds.width == 0` 的状态下先对 `candidateStack` 布局并采样动画，把全部词块记录为堆叠在 `x = 0` 的旧帧；随后同帧 `viewDidLayoutSubviews` 因 `candidateColumnWidth()` 从零宽恢复重入 `renderCandidateStrip`，将同词从 `x = 0` 到真实水平落点的变化误判为邻词挤压并叠加 `"candidate.transform.translation.x"`，导致「上升」等纯纵向样式偶发出现候选词先堆在左侧再向右上散开的现象。

## Decision

在不改动 `CandidateTransitionPreference.defaultStyle` 出厂默认值、且不向 `KeyboardViewController.swift` 堆砌实现体积的前提下，按职责拆分为独立模块完成全链路对齐：

- **按属性拆分的 `"candidate.*"` 表现层弹簧与晚到柔和淡入（[CandidateStripTransitionAnimator.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateStripTransitionAnimator.swift)）**：
  - 将候选词与独立选中框的表现层动画拆分为 `"candidate.opacity"`、`"candidate.transform"`、`"candidate.transform.scale"`、`"candidate.transform.translation.x"`、`"candidate.transform.translation.y"` 独立 `CASpringAnimation`；未变词因前词宽变被横向挤压时仅更新 `"candidate.transform.translation.x"`，保留在途的透明度与纵向/缩放弹簧。
  - 仅在 `ProcessInfo.processInfo.isLowPowerModeEnabled` 开启时将帧率封顶至 `15–30fps`，常规状态跑满 ProMotion 高刷。
  - 同一组字下云候选/AI 候选异步写回（`isLateRefresh: true`）改走 `0.28s, damping: 0.86` 的柔和透明度淡入与水平避让平移，不重播纵向或 3D 翻牌弹跳。
  - 在 `KeyboardViewController.renderCandidateStrip` 中将右侧展开/关闭控件显隐拆分为布局前无动画同步（`syncExpandControlVisibility`）与布局后外观收尾（`finalizeExpandControlAppearance`），先按 `compositionContainer -> candidateContent` 结算真实滚动视口宽度，再在词块更新后做 `candidateScrollView <-> candidateStack` 双拍无动画几何收敛并同步更新 `appliedCandidateColumnWidth`；同时在 `CandidateStripTransitionAnimator` 中以 `areFramesHorizontallyOrdered` 拒绝未展开的 `x = 0` 折叠快照进入历史帧，并在词面未变、列表未缩短且无词块宽度变化时禁止附加水平位移，确保垂直入场样式首帧起严格从最终水平落点正下方垂直上升。
- **顶栏工具栏 ↔ 候选栏双向过渡与展开键高亮（[TopStripModeTransitionController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/TopStripModeTransitionController.swift)）**：
  - 模型层 `isHidden` 保持同步立即切换，杜绝顶栏高度抖动与触摸竞争；在屏且未关闭动画时，进入组字为可见工具栏图标生成轻量非交互退场替身（`.morph` `0.12s`、其余样式 `0.16s` `easeOut`），退出组字为旧候选词与选中框生成顶栏退场残影并以 `min(i, 6) * stagger` 驱动工具栏按钮级联弹簧入场。
  - 右侧展开按钮挂载圆角底衬 `CAShapeLayer`，按下与松手以 `"candidateToggle"` 弹簧平滑过渡透明度，展开控件首次随候选显现时附带轻弹簧淡入缩放。
- **实景面板 `0.162s` 快收、过界橡皮筋阻尼与九键侧栏浮现（[CandidatePanelTransitionController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidatePanelTransitionController.swift)）**：
  - 移除 `snapshotView(afterScreenUpdates: false)` 截图包裹层；收起时锁定实景 `KeyboardCandidatePanelView` 当前帧几何、关闭交互并将无障碍标识切换为 `"closingCandidatePanel"`，以 `UIViewPropertyAnimator(duration: 0.162, curve: .easeOut)` 快速收拢淡出，配 `closeGeneration` 代际守卫随时可被新一轮展开安全打断，底层键区同时以 `0.36s, damping: 0.9` 弹簧复位。
  - 下拉超过满进度行程后按 `20 * d / (20 + 0.55 * d)`（`d <= 19.8`）施加橡皮筋阻尼；松手展开使用 `0.36s, damping: 0.80` 并继承手指纵向归一化速度，未达阈值取消使用 `0.20s, damping: 1.0` 快速回弹。
  - 标准九键左侧竖向拼音列切入组字时，挂载 `+0.6 * height -> 0`、`0.50s, damping: 0.86, velocity: 0.2` 的上浮弹簧。
- **动态滚动边缘柔化遮罩与顶栏选拼音浮层胶囊（[CandidateScrollEdgeFadeMask.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateScrollEdgeFadeMask.swift)、[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
  - `CandidateScrollEdgeFadeMask` 按滚动偏移按需为候选条、九键竖向拼音列（标准 `20pt`）以及紧凑横向拼音条（`min(0.25 * width, 12pt)`）挂载四阶 `CAGradientLayer` 遮罩，展开候选网格保持与 Y 键盘 `CandidateGridView` 一致的无遮罩原生滚动；内容未溢出视口时立即设 `layer.mask = nil`，保持常规短列表零离屏渲染成本。
  - `NineKeyStripSpellingBar` 在滚动栈下层内置独立 `selectionCapsuleView`，在屏切换选中音节时以 `0.26s, damping: 0.86` 弹簧平滑滑动并在落稳后归还按钮静态背景。

## Alternatives considered

- **继续使用单个 `CAAnimationGroup` 并在每次水平挤移前采样 `presentationLayer` 手动拼接剩余纵向位移**：不仅需要反推进行中弹簧的瞬时速度，还会因重置动画时钟破坏级联波次相位；按属性拆分为独立 `"candidate.*"` 键直接复用 Core Animation 原生多通道叠加，代码更简且零速度折损。
- **保留离屏 `snapshotView` 收起候选面板，仅把时长缩短到 `0.162s`**：`snapshotView(afterScreenUpdates: false)` 在富含富文本和圆角阴影的数百格候选面板上仍会触发主线程同步捕获开销，偶尔还会因图层尚未提交出现空快照；直接让实景面板脱离约束并关闭交互做 `0.162s` 退场，零拷贝且字迹保持原生清晰度。
- **为工具栏退场延迟设置 `shortcutBar.isHidden = true`**：延迟隐藏会让工具栏在 `0.16s` 退场窗口内继续参与无障碍遍历和同步状态检查，易引发快速输入首键竞争；采用同步隐藏模型层加非交互图标替身退场，兼顾视觉丝滑与状态确定性。

## Consequences

- **收益**：高速连打时未变候选词横向避让不再打断入场弹簧，云/AI 晚到候选平滑融入不重跳，空闲工具栏与候选栏双向柔和衔接，展开面板收起响应速度提升逾一倍且无截图卡顿，长候选与拼音条滚动边缘自然羽化。
- **代价**：新增三个独立控制器/遮罩源文件并维护代际守卫，界面销毁（`viewWillDisappear`）和面板重开时必须统一调用 `reset` / `cancelActiveClose` 回收瞬态视图与动画器。
- **验证**：由 `pnpm run verify-notes` 与 iOS 模拟器 `MSIMEKeyboardTests`（含 `CandidateTransitionTests`、`CandidateSelectionEffectTests`、`GlideLivePreviewAndUndoTests`、`CandidatePanelSelectionTests`、`KeyLayoutStyleTests`）覆盖验证。
