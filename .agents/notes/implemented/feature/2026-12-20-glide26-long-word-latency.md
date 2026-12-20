# Agent Note: 26 键长词直评无损下界剪枝与双段组合自适应门禁

Status: implemented

## Problem

基于真机采集的 26 键滑行慢轨迹（`REAL16`）与基准评测回放，长词场景的耗时集中在长词直评（`lex_long` 均值 `4.52 ms`）与双段组合 DP（均值 `3.15 ms`），使得 `REAL16` 均值达到 `21.21 ms`、最大值达到 `35.11 ms`，`daily/center commit p95` 达到 `17.47 ms`：

1. [lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 中的 `score_strict_bounded` 在逐词评估时缺少 O(1) 单调可达剪枝与剩余字母对齐下界，且每词重复初始化 DP 行数组，同时 `score_pinyin_dual_bounded_with_buf` 与 `score_shape_channel_bounded` 重复计算了 `chinese_repeat_cost`；
2. `score_binary_lexicon` 的 `lex_long` 扫描范围覆盖最近 4 个长度桶且无每桶上限，`long_cutoff` 宽至 `best_reg_cost + 12.5`，在长轨迹下对大量低频词做了无益的严格评分；
3. [glide.rs](../../../../crates/engine/src/session/glide.rs) 中跳过双段组合 DP 的门禁写死为固定阈值 `7.0`，长弧长真机轨迹即使词库已命中高质量候选，仍被迫再跑 3–4 ms 的双段组合 DP。

前驱优化见 [2026-12-18-glide26-latency-sprint-stage2.md](./2026-12-18-glide26-latency-sprint-stage2.md)。

## Decision

1. **严格评分无损剪枝与行缓冲复用（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 在 `GlideMatcher::new_with_incremental` 中预计算 `key_min_align: [f32; 26]` 与 `key_last_reach: [u16; 26]`，并将 `stroke_arc_len` 开放为 `pub(crate)` 供会话层读取；
   - `score_strict_bounded` 首先利用 `key_last_reach` 做 O(1) 单调可达失败判断，并在内层字母循环中使用无损后缀对齐下界 `rem_align_lb`（附加 `+ 1e-4` 浮点余量防止误剪）；
   - DP 行缓冲改由调用方复用 `dp_rows: &mut [[f32; MAX_SAMPLES]; 2]`，每词写入第 0 行前仅清零 `decoder.reach[first]` 对应槽位再写入 `costs[0]`，避免跨词脏值泄露；
   - 通过 `precomputed_repeat: Option<f32>` 在 `score_pinyin_dual_bounded_with_buf` 与 `score_shape_channel_bounded` 之间复用 `chinese_repeat_cost`。
2. **收紧 `lex_long` 长词扫描边界（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 将扫描桶数从最近 `4` 桶收紧至 `2` 桶，按词频降序每桶上限设为 `600`（原为无上限），并将 `long_cutoff` 从 `best_reg_cost + 12.5` 收紧至 `best_reg_cost + 10.0`。
3. **双段组合 DP 改为弧长自适应跳过门禁（[glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
   - 将 `if !(best_lex_cost <= 7.0)` 改为 `let comp_skip = 7.0f32.max(matcher.stroke_arc_len * 0.40); if !(best_lex_cost <= comp_skip)`，让长轨迹在词库已取得紧密命中时跳过冗余双段组合 DP，同时保持未登录词组合的回退路径。

## Alternatives considered

1. **直接硬截断或按固定字长关闭双段组合 DP**：
   - 最强理由：实现最简，不依赖 `stroke_arc_len`。
   - 放弃原因：真机中不同词长的轨迹尺度差异较大，硬截断会误伤短弧长低命中率的长拼写或 OOV 双词组合；按 `stroke_arc_len * 0.40` 与 `7.0` 取最大值既放过长弧长高命中直出，也保留未登录词组合兜底。
2. **将全量长词表缓存或预建更复杂的倒排索引**：
   - 最强理由：理论上可进一步减少线性扫描。
   - 放弃原因：增加内存占用与词库构建/加载复杂度；通过 `key_last_reach` + `rem_align_lb` 无损剪枝结合每桶 600 上限，`avg_long` 已从 `4.52 ms` 降至 `0.60 ms (-86.7%)`，足以满足本轮真机延迟目标。

## Consequences

- **收益（Mac ARM64 Release，对比 `main` `324816b6df`）**：
  - `REAL16`（16 条最慢真机 26 键轨迹）：均值 `21.21 -> 14.58 ms (-31.3%)`，`avg_long 4.52 -> 0.60 ms (-86.7%)`，`avg_comp 3.15 -> 0.47 ms (-85.1%)`，最大 `35.11 -> 25.92 ms (-26.2%)`；其中 `shu'biao` 由 `是你说` 改善为 `鼠标`；
  - `glide26_onnx_eval`：`daily/center commit p95` `17.47 -> 12.13 ms (-30.6%)`，`context/24 commit p95` `8.74 -> 6.82 ms (-22.0%)`，准确率保持不变（`46/48`、`23/24`、`16/16`、`6/6`，`pop-undo=16/16`）；
  - `dev_26key`（n=217）：`204/217`（0 差异），`p95 14.27 -> 10.84 ms (-24.0%)`；
  - `holdout_26key` 盲测（n=617）：`590/617`（`wins=0, losses=0, rank_changes=0`），`p95 16.21 -> 12.27 ms (-24.3%)`。
- **代价**：位于长度桶词频 600 名之后的极低频长词不再参与 `lex_long` 严格直评，需依赖双段组合路径兜底。
