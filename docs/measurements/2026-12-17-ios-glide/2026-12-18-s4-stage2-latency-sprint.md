# Stage 2（26 键滑行延迟冲刺）实测报告

日期：2026-12-18  
基线：Stage 1 产物（基于 `929bdf68f8` + Stage 1 切角修复）  
模型与资源：`target/ios/EngineResources` + `target/ios/rerank-model-small`（iOS 真机同款 ONNX，macOS ARM64 `release`）

## 1. 优化项摘要

1. **次选读音 OOV 无效全句回退消除 & 预览跳过神经推理**（`crates/engine/src/session/glide.rs`）：`collect_single_stroke_batches` 仅在前面尚无词典命中（`batches.is_empty() && idx < 2`）时回退 `query_raw_candidates`；`preview_glide_uncached` 调用 `rerank_single_stroke_for_display` 传入 `use_neural_lm = false`。
2. **100% 数学无损有界位置 DP & `lex_long` 预热上界**（`crates/engine/src/pinyin/glide/lexicon.rs`）：新增 `BoundedTightScore` + `score_strict_bounded`（O(1) 端点下界 + 逐层 `row_min` 早退，守住短词 `unique_len < 5` 短路等价性）；`lex_long` 使用 `best_reg_cost + 12.5` 预热 `long_cutoff`、即时收紧 `long_max_len`、`long_limit = limit.min(12)` 及整桶端点剪枝。
3. **双段组合真实上界与干净词早退**（`crates/engine/src/pinyin/glide/compositional.rs`、`crates/engine/src/session/glide.rs`）：`best_lex_cost <= 7.0` 时跳过 `score_compositional_two_part`，否则传入 `best_lex_cost + 11.5`；外层复用 `dp_rows` 消除每词 1 KB 栈初始化，并在 `evals >= 1024` 后对 `anchor_rank == 0` 生效时间预算。
4. **`Prefix` 级 `word_trie` A* 缓存与确定性 `Preview` 裁剪**（`crates/engine/src/pinyin/glide.rs`）：延伸未完音节复用父节点 `astar_bonus`（位级等价）；`Preview` 收紧 `PREVIEW_BEAM=7.5`、`PREVIEW_TOKENS_PER_SAMPLE=5`、`max_depth=14`、`finals.len() >= 4` 早期封顶与 `(3ms, 7ms)` 墙钟兜底，保持 `Final` 不变。
5. **尾部绝望假设与预览切分裁剪**（`crates/engine/src/session/glide.rs`、`crates/engine/src/pinyin/glide.rs`）：`Preview` 保留至多 20 条（`+12.0` 几何上界，至少 10 条）与 `max_splits = 4`；`Final` 保留至多 96 条（`+18.0` 几何上界，至少 32 条）。

## 2. 6 轮 AB/BA 交替配对测速（Stage 1 vs Stage 2）

| 轮次 | Stage 1 `daily p95` | Stage 2 `daily p95` | Stage 1 `prev p50` | Stage 2 `prev p50` | Stage 2 `daily p50` | Stage 2 `prev p95` |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 (A→B) | 23.89 ms | 18.13 ms | 5.23 ms | 2.27 ms | 7.67 ms | 4.84 ms |
| 2 (B→A) | 24.23 ms | 18.32 ms | 5.24 ms | 2.25 ms | 7.35 ms | 4.55 ms |
| 3 (A→B) | 27.75 ms | 18.27 ms | 5.31 ms | 2.24 ms | 7.43 ms | 4.67 ms |
| 4 (B→A) | 24.29 ms | 18.00 ms | 5.23 ms | 2.24 ms | 7.36 ms | 4.80 ms |
| 5 (A→B) | 24.36 ms | 18.22 ms | 5.28 ms | 2.23 ms | 7.70 ms | 4.59 ms |
| 6 (B→A) | 24.03 ms | 19.96 ms | 5.12 ms | 2.28 ms | 7.48 ms | 4.82 ms |
| **中位数** | **24.26 ms** | **18.24 ms (-24.8%)** | **5.24 ms** | **2.25 ms (-57.1%)** | **7.46 ms (-10.9%)** | **4.73 ms (-46.3%)** |

分场景中位数汇总：

| 指标 | Stage 1 中位数 | Stage 2 中位数 | 变化 | 产品目标 / 达标 |
| --- | ---: | ---: | ---: | --- |
| `daily/center commit p50` | 8.36 ms | **7.46 ms** | -0.91 ms (-10.9%) | — |
| `daily/center commit p95` | 24.26 ms | **18.24 ms** | **-6.02 ms (-24.8%)** | **<= 20.0 ms（达标）** |
| `daily/center preview p50` | 5.24 ms | **2.25 ms** | **-2.99 ms (-57.1%)** | **<= 4.0 ms（达标）** |
| `daily/center preview p95` | 8.82 ms | **4.73 ms** | -4.08 ms (-46.3%) | — |
| `context/24 commit p50` / `p95` | 5.62 / 14.51 ms | **5.05 / 9.25 ms** | -10.2% / -36.3% | — |
| `context/24 preview p50` / `p95` | 4.24 / 9.80 ms | **1.31 / 2.85 ms** | -69.1% / -70.9% | — |
| `multi-stroke/16 last p50` / `p95` | 6.51 / 17.19 ms | **6.55 / 13.89 ms** | +0.7% / -19.2% | — |

## 3. 零精度回退验收

- **固定基准**：`daily = 46/48 (95.8%)`、`context = 23/24 (95.8%)`、`multi = 16/16 (100%)`、`shi'yong = 6/6`（与 Stage 1 完全一致，0 回退）。
- **`dev_26key`（n = 217）**：`Top1 = 205/217 (94.47%, Wilson [90.58%, 96.81%])`、`Top3 = 215/217`、`Top10 = 217/217`、`p50 = 5.64 ms, p95 = 15.15 ms`（与 Stage 1 逐例一致，0 回退）。
- **`holdout_26key`（n = 617，终审）**：`Top1 = 591/617 (95.79%, Wilson [93.90%, 97.11%])`、`Top3 = 610/617`、`Top10 = 614/617`、`p50 = 5.54 ms, p95 = 17.37 ms`（与 Stage 1 逐例一致，0 回退）。
- **九键基准与撤销**：`daily = 32/48, 43/48, 47/48`、`context = 23/24`、`multi = 12/16, pop-undo = 16/16`（零改动零波动）。
