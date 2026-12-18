# Agent Note: iOS 原生九键展开候选面板时保持拼音和候选词原位

Status: implemented

## Problem

iOS 原生九键组字时已有常驻拼音行和候选词行。此前打开候选面板统一按顶栏换行处理，清空顶栏并改用另一条拼音栏，压缩行高与行距，全部候选自第 1 条起进网格。用户切换键区时却看到拼音与候选词换位、横滑过的候选重新左对齐，取消或收起再跳一次。

## Decision

以 `usesNativeNineKeyTopSpellingRow` 为边界，区分拼音已在顶部与需借用候选词行显示拼音。原生九键只满足前者，标准九键两者都满足，沿用现有两行视图。

原生九键展开时复用原有拼音行与候选滚动视图，不新增拼音，不折叠行高与分隔线，只切换下方键区与网格。打开、换代与收起共用分配规则，网格按候选身份和全局索引排除顶栏完整可见项，接续展示其余候选，边缘候选仍可选。为保住可见词布局与横向滚动视口，需隐藏的项只隐藏内容并禁用交互，保留布局宽度，避免挤移或视口归零。系统自定义短语保持可达，不按文本去重，其他能力与默认设置不变。标准九键仍把拼音放进候选词行，全部候选自第 1 条起进网格。

## 与既有决定的关系

- [iOS 原生九键布局](../feature/2026-11-23-ios-native-nine-key-layout.md) 的展开布局约定在原生九键上由本文部分取代，其余布局与标准九键旧行为保留。
- [候选栏动画对齐](../feature/2026-12-04-ios-candidate-bar-animation-parity.md) 的弹簧、淡入与边缘遮罩保留，本文只调整展开时的归属与保留内容。
- [顶部 17 pt 系统带与首帧同步](../feature/2026-12-02-ios-top-band-height-sync.md) 的探测、锁定与留白保留，展开时常驻拼音行也不折叠。

## Alternatives considered

- 只调整展开与收起动画。改动最小，但动画结束仍切到旧布局，拼音与候选词在终帧换位，取消或横滑后展开仍会复现原位丢失。
- 展开期间叠加一套独立顶部拼音条。视觉最接近原位，但会出现两条拼音视图，需同步选中、滚动与触控状态，还会丢失已横滑的状态。

## Consequences

原生九键展开与收起只切换下方键区与网格，上排拼音和候选词保持位置、字号、间距与滚动视口，网格按索引接续显示，无重复无遗漏。标准九键行为不变。

网格不再重复顶栏已完整可见的候选，旧断言需按实际归属改写，保留布局宽度也增加了显隐路径的维护约束。

候选留在候选行后，从候选行选词沿用它的编辑器归属检查，没有文档身份的宿主会被当作换了编辑器并丢弃组字。逐字选词的回归改由带文档身份的 `testNativeNineKeyExpandedStripCommitsWithCurrentEditor` 覆盖。旧的 `testNineKeyExpandedPanelStaysOpenAcrossPartialSelections` 没有挂文档身份，在新布局下点第一个候选就收起面板，要等它的前置条件补上文档身份才会通过。

位置断言在 `KeyLayoutStyleTests/testNativeNineKeyPanelKeepsScrolledCandidatesInPlace`，覆盖 320 pt 和 440 pt 宽、横滑后点箭头展开与收起、下拉到一半和取消下拉。系统键盘里的点箭头、收起和下拉由 `KeyboardExtensionEditorUITests/testStandaloneNineKeyPanelKeepsTopRowsInPlace` 覆盖，没启用键盘时跳过。笔画筛选的用例在没暂存笔画词库时跳过。
