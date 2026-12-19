# Agent Note: 26 键滑行束搜索指针化与九键拼音条增量刷新（A/B 位级等价验证）

Status: implemented

## Problem

2026-12-19 真机时间线（[A/B 报告](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-19-glide-perf-ab.md) 的前置[真机对比](../../../../target/ios/device-logs/analysis-f02_m4hw/真机滑行延迟对比.md)）定位出两个热点：九键候选条里 `strip_chrome`（词块前控件更新）占九键对 26 键渲染差额的 71.4%；26 键引擎 FFI 占 99.7% 且缺页多的笔耗时翻倍。束搜索热路径上，`level`/`next`/`recycled` 三个容器按值搬运约 330 字节的 `Prefix`（`prune` 还逐个构造占位对象替换淘汰者），每个采样点的候选令牌是 24 字节三元组；拼音条侧，连笔换字时每颗按钮即使只有标题变化也会整套重建 `UIButton.Configuration`（字体 transformer、背景、描边、阴影、选中态）。

## Decision

- **束搜索容器指针化**（`crates/engine/src/pinyin/glide.rs`）：`level`/`next`/`recycled` 存 `Box<Prefix>`（显式放行 `clippy::vec_box`），复用只发生在同一次解码内部，无跨笔缓存；`PruneToken` 压成 `{ cost: f32, prefix: u16, entry: u8 }` 8 字节，编译期断言 `MAX_SAMPLES × TOKENS_PER_SAMPLE × 26 ≤ u16::MAX` 保证下界不溢出，入口两处 `debug_assert`、热循环裸转型；淘汰者用 `drain(write..)` 一次性回收。选择语义零改动：令牌仍按 `cost.total_cmp` 选择，保留位图逻辑不变。
- **拼音条增量刷新**（`platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift`）：新增 `AppliedButtonState.matchesAppearance`，四个视觉字段未变时只按需写标题（连带无障碍标识）、`raw`（无障碍标签）与引擎下标（`tag`），跳过整套配置重建；预览切换、样式变化、`restoreStaticSelectedBackground`、`traitCollectionDidChange` 等失效路径全部保留。`setReadingPrefixVisible` 的约束改为仅在目标态变化时置活跃。

## Alternatives considered

1. **把前缀下标与项下标按位打包进一个 `u32`** — 最强理由：字段更少。放弃原因：第一版实现引入 `MAX_PREFIX_INDEX` 断言、掩码与移位辅助方法，复杂度换不来可观测收益；改成 `u16 + u8` 后编译期常量断言足够守住上界，代码只有字段访问。
2. **进入预览态时清空按钮状态缓存（第一版实现）** — 最强理由：预览会切走 `scrollView`，退出后强制全量同步最保险。放弃原因：审查发现预览只隐藏滚动区，不改动任何按钮的视觉状态，清缓存会让抬手后的第一帧白白重建全部配置，恰好打在热点上；改为保留缓存，依赖既有 `hasAppliedUpdate` 快退。
3. **给冷路径做词典页预载（针对缺页）** — 最强理由：真机缺页多的笔引擎耗时翻倍。放弃原因：Mac 探针显示缺页只出现在轨迹首遇（第 0 轮 ~64 次，之后 0），改堆分配不改变映射页行为（实测缺页两版相同）；真机驻留是独立问题，先按冷热对照实验确认根因再动，不在这次顺手做。
4. **把 `line_slots` 的内联 `[f32; 128]` 槽位改成惰性 `Box` 负载（2026-12-19 试过并回退）** — 最强理由：每笔构造 `Decoder` 会分配 `near_count²`（至多 676）个槽位约 350 KB，大多数字母对从未用到，惰性装箱能把分配降到约 11 KB 加实际用到的对。放弃原因：三组交替 A/B 全是噪声（进程 CPU ±0.8%、缺页 ±0.6%、延迟正负混杂），热轮缺页本来为 0——`malloc` 跨笔复用同一块内存，新鲜页只发生在首笔；真机的缺页源是文件映射的词典页而非这块堆。且惰性装箱打破了 `GlideMatcher::score()` 零堆分配的既有不变量（有回归测试守着），为噪声放弃该保证不成立；内联设计维持原状。

## Verification

- **位级等价**：`s4_blind_eval` 对 dev 217 + holdout 617 共 4 轮逐条对比 `rank/top5/preedit/handled/error` 全部 0 差异；Top1/3/10 与 12-18 Stage-2 基准逐项相同（591/610/614）。
- **固定集**：`glide26_onnx_eval` 3 轮交替，`46/48`、`23/24`、`16/16`、同音 `6/6`、pop-undo 16/16 全部不变。
- **延迟**：引擎 dev/holdout p50 −5.2%/−5.9%、p95 双 −5%，进程 CPU −3.3~−5%；冷热探针热轮墙钟与 CPU −9.6%；拼音条合成基准 −8~−10%（该基准全量换标题，低估真实收益）。
- **回归**：引擎滑行单测 69/69（66 旧 + 3 新 `prune` 行为测试，第 127 位与回收池复用覆盖）；iOS 候选相关 10 套件 87/87（新增按钮复用行为测试覆盖换标题、换下标、点击回调、预览往返）。两个环境脆弱用例（新模拟器剪贴板守护卡死）改前改后对称跳过。
- 详见 [A/B 实测报告](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-19-glide-perf-ab.md)。

## Consequences

- **收益**：引擎侧 Mac 上 −5~−10% 热路径耗时与堆搬运；拼音条连笔换字跳过配置重建，真实连笔（前缀保留）命中完全快路径。真机绝对收益待下轮采样包复测。
- **代价**：`Box<Prefix>` 增加一层间接与冷启动各一次分配（`recycled` 耗尽时）；`u16` 下标引入理论上界，靠编译期断言与入口 `debug_assert` 守护——若未来调大 `BEAM`/`TOKENS_PER_SAMPLE`/`MAX_SAMPLES` 使乘积超 65535，编译直接失败，不会静默错剪。
- **边界**：无跨笔缓存，单笔内复用；`prune` 的选择与 `beam` 阈值逻辑逐字未动，候选顺序由盲测位级一致背书。
