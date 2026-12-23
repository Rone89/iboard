# Agent Note: I7-B 超长轨迹 48 点高分辨率形状精评与最终生产定型

Status: implemented

## Problem

26 键全拼滑行在真机 4 字长词与超长多转折轨迹上暴露出三类几何与搜索瓶颈：

1. **24 点形状通道空间混叠**：超长轨迹（弧长 `>= 28.0` 键宽，如 `gugeyouxiang`）只重采样 24 个点，按 Nyquist 采样定理无法分辨 4 字词密集转折处的局部拐角与键间过渡，形状 DTW 与切向通道对真实长词和错字竞品的区分度下降。
2. **超长轨迹拐角压低时间中位速度导致共线误罚**：`key_min_fast_pass` 以整笔时间加权中位速度作基准，超长多转折轨迹的拐角会显著拉低中位速度，使正常直线过渡段被误判为高速掠过并施加罚分；同时长轨迹上逐样本嵌套投影时间速度也带来额外耗时。
3. **Beam 长假设重标定截断**：束搜索产出的 3–4 字长词（`>= 11` 字母）只在 Top-16 内补做 SHARK2 双通道同尺度重标定，Top-17–32 的真实长词可能因含音节先验的纯位置 DP 高代价被词典直评的次优词反超。

此前的 I7-B 探索引入了多组临时环境变量开关与被否决的实验分支，需要在定型时彻底清除，保持热路径零分支开销，并冻结既有参数与默认策略。

## Decision

保留最终单因素/组合消融选定的 3 项能力，全部移除 `MSIME_I7B_*` 临时开关、死代码与被否决分支；`SHAPE_DIR_SCALE = 10.0`、`SHAPE_MSE_SCALE`、`LOC_MSE_SCALE`、`LOC_PEAK_SCALE`、`smoothDecay`、H1 默认 `0.0`、I4 内存策略与 I5 默认关闭均不变，不新增 `unsafe`。提交的最终生产能力为：

1. **H2 两阶段 48 点高分辨率 Nyquist 抗混叠精评**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - 保留 `LONG_SHAPE_POINTS = 48`、`LONG_DTW_BAND = 3`、`LONG_SHAPE_ARC_THRESHOLD = 28.0`、`LongShapeData`、`GlideMatcher.long_shape`（仅 `stroke_arc_len >= 28.0` 构造一次，短/中轨迹为 `None` 零堆分配）、`has_long_shape()`、`score_pinyin_dual_hd48()`，以及 48 点 `banded_dtw_wide` / `eval_shape_template_hd48_bounded`。
   - `session/glide.rs` 的 `decode_quanpin_merged` 在 `matcher.has_long_shape()` 时，对初排截断后的候选池（最多 64 条）逐条调用 `score_pinyin_dual_hd48` 更新 `hyp.cost`，再按原排序与 `margin` 重新截断。
   - 词典直评与常规计分热路径仍走纯 24 点 `eval_shape_template_bounded`，以 `const` 泛型在编译期区分两阶段重排，消除每词热路径判断；仅 `score_pinyin_dual_hd48` 显式进入 48 点模板评估。
2. **B2B 超长多转折轨迹豁免 `key_min_fast_pass`**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - `new_with_incremental` 仅在 `has_speed_profile && samples.len() >= 7 && stroke_arc_len < LONG_SHAPE_ARC_THRESHOLD` 时计算 `time_rel_speeds` 与 `key_min_fast_pass`；`stroke_arc_len >= 28.0` 的超长轨迹保持全 `0.0`（`fast_pass_mask = 0`），既消除拐角压低中位速度造成的共线误罚，也省去长轨迹上的嵌套时间投影开销。
   - 同时还原被否决的 B2A 改动：`key_min_fast_pass` 恢复原全局最近点实现，不引入 0.75 键宽近邻半径分支。
3. **B3B Beam 超长假设重标定窗口扩容**（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - `decode_quanpin_merged` 中长假设重标定窗口由 `idx < 16` 扩为 `idx < 32`（`hyp.letters.len() >= 11` 不变），并保持 `lue`/`nue` 别名全量重标定与注释同步。
   - 同时否决并还原 B3A 的 `comp_skip` 上限分支，恢复原式 `7.0f32.max(matcher.stroke_arc_len * 0.40)`。

新增针对性单测（[lexicon_equivalence.rs](../../../../crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs)）：

- `short_and_medium_strokes_skip_long_shape_and_hd48_match_dual_bits`：验证短/中轨迹（`stroke_arc_len < 28.0`）不构造 `long_shape`，且 `score_pinyin_dual_hd48` 与 `score_pinyin_dual` 在 `Preview`/`Final` 下逐位一致；既有 `fast_collinear_pass_through_rejects_niyao_nihao_and_pufa` 保持通过。
- `long_multi_turn_timed_stroke_skips_fast_pass_and_hd48_discriminates_bounded`：验证 4 字长词变速多转折轨迹满足 `has_long_shape() == true`、`fast_pass_mask == 0` 与 `key_min_fast_pass` 全零；验证 `gugeyouxiang` 相对 `gugepuxiang`/`guigepuxiang` 在 24 点与 48 点通道均有清晰几何区分；验证 `eval_shape_template_hd48_bounded` 有界早退与无界返回逐位一致，且 `max_cost` 低于或等于代价时正确返回 `None`。
- `hd48_resample_envelope_and_banded_dtw_wide_match_reference_bits_and_boundaries`：以独立全矩阵参考验证 48 点重采样、`±3` 包络、`banded_dtw_wide` 在无早退、`LB_Keogh` 后缀早退与融合峰值早退下的有限结果逐位一致，未超上界时不发生假剪枝，超界时正确早退。

## Alternatives considered

- **B1 放宽长词匹配阈值**：最强理由是无需引入 48 点通道即可提升长词命中率。但放宽阈值会同时放行错词竞品，真机盲测/消融中出现错词误召回，故否决。
- **B2A 同一字母多次经过时取 0.75 键近邻半径内最小罚分**：最强理由是能救回被长轨迹拐角压低速度误罚的近邻经过。但实测会改变短/中轨迹既有行为并误伤短词测试，覆盖原全局最近点的语义，故否决；仅保留作用域更清晰、对短词零影响的 B2B。
- **B3A 为组合跳过阈值增加弧长上限（`(stroke_arc_len * 0.24).min(cap)`）**：最强理由是能降低超长轨迹上双段组合合成的耗时。但在真机测试中引入 `明天下午→明天下雨` 的候选退化且增加耗时，故否决并恢复原 `0.40` 系数。
- **H1 在词典直评热路径按超长轨迹自动分派 48 点通道**：最强理由是一次性覆盖所有词条、无需两阶段重排。但每个词典候选都增加分派并放大热路径耗时，且召回效果不如仅对初排候选池重评的 H2，故否决；`eval_shape_template_bounded` 恢复纯 24 点热路径。
- **保留临时环境变量开关以便继续消融**：最强理由是后续调整无需重编。但验收定型要求零死代码和零热路径分支开销，环境变量读取会留在生产热路径上，故全部删除 `MSIME_I7B_*` 及相关函数导出。

## Consequences

- 超长轨迹仅构造一次 48 点高分辨率数据，词典直评与常规计分保持纯 24 点无额外分支；超长候选在初排后最多 64 条做两阶段 48 点重评，提升 4 字长词对错字竞品的几何区分。
- 超长多转折轨迹不再因时间中位速度被拐角拉低而误罚共线过渡字母，并省去长轨迹上的时间投影开销；短/中轨迹行为与原版一致。
- Beam Top-32 的长假设均纳入 SHARK2 双通道重标定，减少长词被次优词反超；B3A 候选退化已消除。
- 已完成的离线盲测与全量回归验证：
  - `cargo test --locked --offline -p msime-engine --lib glide`（279 通过，含 3 项新增单测与 `fast_collinear_pass_through_rejects_niyao_nihao_and_pufa`）、`nine_key`（428 通过）、`session`（732 通过）、`msime-host-api glide`（13 通过）
  - 冻结盲测 `VAL_LONG30`（120 笔）Top1 `89 → 91 (+2)`，`S4 holdout_26key`（617 笔）`588/617` 零退化，`S4 dev_26key`、`glide26_eval`、`ninekey_glide_eval` 均零退化
  - 283 笔离线 A/B 耗时全组微降（I6-15 `-1.65%`、I7A-15 `-1.39%`、I5-13 `-0.94%`、I4-240 `-1.78%`）；1,200 笔 Mac 内存长测 `44.0 → 45.0 MiB` 与 I7-A 持平
  - iOS Simulator 7 个 glide 套件 77/77 通过、`pnpm run verify-notes` 通过、`git diff --check` 干净
- 已完成的真机验收（`RCe2027` 单会话 45 笔 `1d5f8e9e3a1a0283`，45/45 有候选、零回归）：
  - 同源 45 笔对照：「谷歌邮箱」Top1 `1/6 → 5/6 (83.3%)`，未调参盲测新词「腾讯会议」Top1 `0/3 → 2/3 (66.7%)`、「苹果手机」3/3、「网易邮箱」4/4，其余 25 笔对照词零退化，Mac 45 笔 FFI 总耗时 `-0.13%`
  - 45 笔超长单会话内存锁平在 `92.8–94.1 MiB`（峰值 `95.19 MiB`）
  - 后续遗留观察：`post_collect_batches_ms` 在 14 笔长词上出现 `12.3–55.2 ms` 尖峰（伴随 1k–6.5k 次缺页），以及超长组合词「快递单号」真机 0/4 未召回，转入下一阶段 I8 独立处理。
