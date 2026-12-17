# Agent Note: 26 键滑行延迟冲刺（无损界裁剪、长词上界预热与实时预览早停）

Status: implemented

## Problem

在完成 Stage 1 强切角候选质量修复（`holdout_26key = 591/617 = 95.79%`）后，26 键滑行日常基准耗时仍未达产品速度目标（`daily/center commit p95 <= 20.0 ms`、`preview p50 <= 4.0 ms`）：
- 6 轮 `glide26_onnx_eval` 中位数基线为 `daily/center commit p95 = 24.26 ms`、`preview p50 = 5.24 ms`；
- `diagnose` 分段剖析暴露出五处非必要热路径开销：
  1. **次选读音无效全句解码**：[session/glide.rs](../../../../crates/engine/src/session/glide.rs) 的 `collect_single_stroke_batches` 在 `idx == 0` 已命中精确词典整词时，仍对 `idx == 1` 的非词典读音回退 `query_raw_candidates` 整句格 + 语法模型（每次浪费 2.0–4.1 ms）；同时 `preview_glide_uncached` 仍传入 `use_neural_lm = true`。
  2. **`lex_long` 无上界全扫与 `score()` 无早退**：[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 中 `lex_long` 忽略 `lex_reg` 已拿到的 `best_reg_cost`，从 `long_cutoff = f32::INFINITY` 与 `long_max_len = 30` 起扫 8k–15.7k 词条（耗时 3.9–8.7 ms）；同时 `score_pinyin_dual_bounded` 内部的严格位置 DP 未利用 `max_cost` 做无损早退。
  3. **双段组合对干净词空转**：`decode_quanpin_merged` 向 `score_compositional_two_part` 传入 `f32::INFINITY`；[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs) 每词初始化 1 KB DP 栈数组且在 `anchor_rank == 0` 不受时间预算约束。
  4. **`Preview` 75% 截断深搜至 `hurry_ms` + `word_trie` 重复回溯**：[glide.rs](../../../../crates/engine/src/pinyin/glide.rs) 中 `Preview` 截断落在音节中间导致 `finals.len() < 20`，从不触发封顶剪枝而一路扩至 15–30 字母直到撞上 `hurry_ms = 7 ms`；且同一未完音节每步都重复回溯整条 `seg_dp` 链查 `word_trie`。
  5. **词典重排尾部冗余假设**：`Preview`（至多 40 条）与 `Final`（至多 96 条）将明显绝望的尾部几何假设全部送入 SQLite 查权与多切分展开。

## Decision

在不改动任何出厂默认值、零硬编码词条规则、且保持 100% 精度零回退的前提下实施五项优化：
1. **消除次选读音无效全句解码（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：`collect_single_stroke_batches` 仅在 `rows.is_empty() && batches.is_empty() && idx < 2` 时回退 `query_raw_candidates`；`preview_glide_uncached` 调用 `rerank_single_stroke_for_display` 时显式跳过神经推理（`use_neural_lm = false`），与多笔实时预览策略对齐。
2. **100% 数学无损有界位置 DP 与 `lex_long` 上界预热（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 新增内部三态 `BoundedTightScore`（`OutOfReach` / `AboveBound` / `Within`）与 `score_strict_bounded`，在初始化 1 KB DP 行之前执行 O(1) 严格端点下界预检，并在 DP 每步以 `row_min + remaining * LETTER_COST + last_align_end + extra_cost >= max_cost` 无损早退（对 `unique_len < 5` 守住 `t < unique_len * 1.45` 短路条件，确保与无界版本 100% 数学等价）；
   - `lex_long` 以 `best_reg_cost + 12.5` 预热 `long_cutoff` 并立即推导 `long_max_len`，`long_limit` 收敛至 `limit.min(12)`，外层加与常规通道同构的无损整桶端点剪枝。
3. **双段组合真实上界与干净词早退（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：`lexicon_hits` 已命中紧致实词（`best_lex_cost <= 7.0`）时跳过 `score_compositional_two_part`，否则传入真实 `best_lex_cost + 11.5` 上界；外层复用 `dp_rows` 消除每词 1 KB 栈初始化，并在 `left_evals / right_evals >= 1024` 后对 `anchor_rank == 0` 生效时间预算。
4. **`Prefix` 级 `word_trie` A* 缓存与确定性 `Preview` 裁剪（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
   - 在 `Prefix` 内置 `(astar_cursor, astar_complete, astar_bonus)`，延伸未完音节且 `(start_cursor, complete_wins)` 未变时 O(1) 复用 `astar_bonus`（已补充单测证明与全量 `segmentation_prior` 100% 位级一致）；
   - `Preview` 收紧确定性束宽（`PREVIEW_BEAM = 7.5`、`PREVIEW_TOKENS_PER_SAMPLE = 5`、`max_depth = 14`、`finals.len() >= 4` 早期封顶 `best + LONGER_WORD_MARGIN + 3.0`）及墙钟安全预算 `(3ms, 7ms)`，不动 `Final` 束宽。
5. **尾部假设与预览切分裁剪（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：`Preview` 保留至多 20 条（`cost <= best_geom + 12.0`，至少保底 10 条）且 `max_splits = 4`；`Final` 保留至多 96 条（`cost <= best_geom + 18.0`，至少保底 32 条）。

## Alternatives considered

1. **直接取消或缩短 `Preview` 的 `score_binary_lexicon` 扫描**：
   - 最强理由：进一步压低 `preview p95`。
   - 放弃原因：可能使拖动预览首字与抬手提交候选发生分歧，违背预览与提交同序一致约束；采用确定性束搜索裁剪 + 跳过无效全句回退已将 `preview p50` 降至 `2.25 ms`（远低于 `<= 4.0 ms` 目标）。
2. **彻底关闭长笔画 `lex_long` 独立长词通道**：
   - 最强理由：可省下全部 3.9–8.7 ms 长词扫描耗时。
   - 放弃原因：2 字词提前收紧 `cutoff` 后会掐死已收录 3–4 字词（如 `zhaoshangyinhang`）；改用 `best_reg_cost + 12.5` 预热上界与无损有界 DP 后既保留 100% 长词召回，又将 `daily/center commit p95` 稳定压到 `18.24 ms`。

## Consequences

- **6 轮 AB/BA 配对测速（对比 Stage 1 基线）**：
  - `daily/center commit p95`：`24.26 ms -> 18.24 ms`（`-6.02 ms / -24.8%`，达成 `<= 20.0 ms` 目标；p50 `8.36 -> 7.46 ms`）
  - `daily/center preview p50`：`5.24 ms -> 2.25 ms`（`-2.99 ms / -57.1%`，达成 `<= 4.0 ms` 目标；p95 `8.82 -> 4.73 ms`）
  - `context/24 commit p95`：`14.51 ms -> 9.25 ms`（`-36.3%`）；`context/24 preview p50`：`4.24 ms -> 1.31 ms`（`-69.1%`）
  - `multi-stroke/16 p95`：`17.19 ms -> 13.89 ms`（`-19.2%`）
- **零精度回退验证**：
  - `fixed_26key`：`daily=46/48`, `context=23/24`, `multi=16/16`, `shi'yong=6/6`（0 变化）；
  - `dev_26key`（n=217）：`205/217 (94.47%)`, `Top3=215`, `Top10=217`（0 变化）；
  - `holdout_26key`（n=617，终审）：`591/617 (95.79%)`, `Top3=610`, `Top10=614`（0 变化）；
  - 九键固定基准与撤销：`32/48, 43/48, 47/48, 23/24, 12/16, pop-undo 16/16`（0 变化）。
- **详表**：见 [2026-12-18-s4-stage2-latency-sprint.md](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-18-s4-stage2-latency-sprint.md)。
