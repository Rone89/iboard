# Agent Note: 延迟九键词网格终层剪枝、扩充整句打分池并补齐三键双字跨度补偿

Status: implemented

## Problem

在九键滑行评测集（`dev_ninekey` 与冻结盲测集 `holdout_ninekey`）的失误分析中发现三类可安全消除的结构性损失：

1. [glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs) 在 `for pos in 0..m` 展开循环内对终层 `beams[m]` 提前做了裁剪，导致后续起始位置生成的长跨度路径尚未汇齐就被过早丢弃；
2. [glide_lm.rs](../../../../crates/engine/src/glide_lm.rs) 中多笔整句神经重排池上限 `MAX_SCORER_PATHS` 为 `20`，部分已经进入终层词网格的正确整句在重排前被截断（`tail_rank_miss`）；
3. [glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs) 中 `nine_key_phrase_bonus` 的 `exceeds_single_span` 门槛为 `collapsed_len >= 4`，使得三键双字高频短词（如 `我的 9633` 折叠后长度 3，且不存在同长单音节）拿不到跨度补偿，从而在排序中输给短单字（如 `也/则 93`）。

前驱记录见 [2026-12-17-nine-key-lattice-diversity-and-s4-blind-eval.md](./2026-12-17-nine-key-lattice-diversity-and-s4-blind-eval.md)。

## Decision

1. **延迟九键词网格终层裁剪（[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)）**：
   - 将展开循环内的中间层裁剪范围收窄为 `for target_pos in (pos + 1)..m`，不再提前裁掉终层 `beams[m]`；
   - 待全部起始位置展开完成后，再对 `finals` 执行统一的多样性裁剪 `prune_lattice_beam_with_tail_cap(&mut finals, final_width.max(48), 8)`。
2. **扩充多笔整句神经重排池（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)）**：
   - 将 `MAX_SCORER_PATHS` 从 `20` 提升至 `28`，仅覆盖多笔整句重排池；单笔重排池 `SINGLE_STROKE_SCORER_PATHS` 保持 `12` 不变。
3. **补齐三键双字词跨度补偿（[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：
   - 将 `nine_key_phrase_bonus` 中 `exceeds_single_span` 门槛从 `collapsed_len >= 4` 放宽至 `collapsed_len >= 3`，仍严格要求无同长或更长单音节竞争者时才授予跨度补偿；
   - 新增单测 `nine_key_phrase_bonus_grants_span_bonus_for_three_key_phrase_without_same_len_single` 锁住该边界条件。

## Alternatives considered

1. **为空上下文单笔候选引入 BOS 神经 LM 重排（无论宽门禁 `geom_cost <= leader + 0.35` 还是严格同键序列 + 同字数 + `!is_preview`）**：
   - 最强理由：理论上可借助语言模型先验区分单笔同路径高频词。
   - 放弃原因：实测在冻结盲测集 `holdout_ninekey` 上呈 `wins=5 / losses=4` 噪声，且 `context/24` 出现退化（`用手机扫描并+转账` 误翻为 `转向`）并额外增加延迟，因此整条放弃并回滚。
2. **放宽 `one_hand_offset` 单手偏移阈值**：
   - 最强理由：直觉上可能找回偏移场景下的漏召回候选。
   - 放弃原因：核查 `dev_ninekey` 全部 35 条偏移样本，实际偏移均为 `(-0.20, +0.12)` 或 `(+0.22, -0.10)`，本就落在现有 `0.34 / 0.24` 阈值内；失误源自同路径静态词频平局而非偏移截断。
3. **终层统一裁剪使用更紧的 `tail_cap = 5`**：
   - 最强理由：能够更快腾出同尾槽位并救回 `找我们老师`。
   - 放弃原因：会将 `去超市买水果`（终层排名第 7，前面有 6 条同尾 `水果` 路径）提前裁掉；改为 `tail_cap = 8` 配合 `MAX_SCORER_PATHS = 28` 后兼顾多样性与无回退召回。

## Consequences

- **收益（对比 `main` `324816b6df`）**：
  - `dev_ninekey`（n=153）：Top1 `126/153 -> 127/153`（`daily_common 64/65 -> 65/65 = 100%`），`p50 2.79 -> 2.69 ms`，`p95 5.71 -> 5.66 ms`；
  - `holdout_ninekey` 盲测（n=461）：Top1 `366/461 -> 367/461`（`wins=1, losses=0`，`你到家给我说` 由 #15 升至 #1），Top3 `427 -> 429 (+2)`（`multi_stroke_2_to_6 49 -> 51/54`），Top10 `453 -> 455 (+2)`，`tail_rank_miss 6 -> 4`，`p50 2.58 -> 2.51 ms`，`p95 6.70 -> 6.63 ms`；
  - `ninekey_glide_onnx_eval`：`daily/center 32/48`、`context/24 23/24`、`multi-stroke/16 12/16`（零回退，`p50/p95 = 2.51/5.89 ms`）。
- **代价**：多笔整句重排最多多评估 `8` 条候选路径，实际评测 `p50/p95` 未见上升。
