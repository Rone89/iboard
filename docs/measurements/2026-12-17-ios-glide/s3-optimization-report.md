# S3 26 键慢笔画无损提速与词树缓存优化报告

**日期**：2026-12-17  
**执行条件**：Mac ARM64 Release，内置 Rust 引擎 + `msime-glide.bin` + `rerank-model-small`（6×256），学习关闭（`learning=false`）。  
**约束遵守**：全程未改动任何解码排序权重、beam 宽度、时间预算常数（`16ms`/`12ms`/`5ms`/`650`/`180`）、候选上限或产品默认设置。

---

## 1. 单变量优化切片与单步剖析收益

| 步骤 | 优化内容 | `daily_commit_p50 / p95` | `daily_preview_p50` | `context_commit_p95` | `multi_p95` | 命中数 (`daily / ctx / multi`) |
|---|---|---:|---:|---:|---:|---|
| Baseline | 未改代码对照（单次 `diagnose`） | 9.08 / 29.44 ms | 5.35 ms | 19.59 ms | 21.91 ms | `46/48 · 23/24 · 16/16` |
| S3.3a | 桶遍历零拷贝 `&'a str` + `score_binary_lexicon` 延迟 `String` 构造 + `lex_reg→lex_long` 精确分安全复用 | —（`diagnose` 核对无回退） | — | — | — | `46/48 · 23/24 · 16/16` |
| S3.3b | `eval_shape_template_bounded` 预计算 `LB_Keogh` 二维包络早退 + 单趟段长消除重复 `sqrt` + 延迟 `word_dirs` 切向开方 + `score()` 单调可达预检 | 8.67 / 25.68 ms | 5.31 ms | 17.61 ms | 18.56 ms | `46/48 · 23/24 · 16/16` |
| S3.3c | `compositional.rs` 外层端点过滤 + 可证明子段弧长门控 + 零拷贝 `HalfMatch<'a>` + 双缓冲 DP 行 | 8.60 / 24.99 ms | 5.22 ms | 16.35 ms | 18.83 ms | `46/48 · 23/24 · 16/16` |

> **典型慢笔画降幅（`diagnose`）**：`dian'ying` `lex_long` 由 9.65 ms 降至 3.88–7.23 ms，`xiang'jiao` `lex_long` 由 7.78 ms 降至 4.17 ms，`chao'shi` `lex_long` 由 7.46 ms 降至 4.29 ms，`cao'mei` 总耗时由 21.60 ms 降至 17.21 ms。

---

## 2. 同资源 6 轮 AB/BA 交替配对基准

6 轮按 `AB / BA / AB / BA / AB / BA` 串行交替运行（不并发编译），逐轮原始数据见 [s3-ab-runs.csv](s3-ab-runs.csv)：

| 指标 | Baseline 中位数（最差轮） | Candidate 中位数（最差轮） | 变化 |
|---|---:|---:|---:|
| `daily_commit_p50` | 8.83 ms (9.04) | **8.39 ms** (8.72) | **-5.0%** |
| `daily_commit_p95` | 28.50 ms (29.28) | **24.48 ms** (24.87) | **-14.1% (-4.02 ms)** |
| `daily_preview_p50` | 5.18 ms (5.50) | **5.04 ms** (5.20) | **-2.7%** |
| `daily_preview_p95` | 10.89 ms (11.32) | **10.37 ms** (10.50) | **-4.8%** |
| `context_commit_p95` | 19.73 ms (21.57) | **16.57 ms** (19.92) | **-16.0% (-3.16 ms)** |
| `multi_p95` | 21.98 ms (23.85) | **18.84 ms** (21.42) | **-14.3% (-3.14 ms)** |
| 命中与撤销 | `46/48 · 23/24 · 16/16 · undo 16/16` | **`46/48 · 23/24 · 16/16 · undo 16/16`** | **零损失** |

**九键回归核验**：`daily 32/48 (Top3 43/48, Top10 47/48)`、`context 23/24 (Top3 24/24)`、`multi 12/16 (pop-undo 16/16)`、`undo` 四轮 192 次 0 漂移，均与基线完全持平。

---

## 3. S3.4 词树缓存专项测试
- `crates/engine/src/pinyin/glide/binary/phrase_cache.rs`：`concurrent_readers_and_writers_always_observe_exact_bits`（8 线程并发读写 1–3 音节完整/前缀/碰撞键，逐次核对 `f32::to_bits()`）。
- `crates/engine/src/pinyin/glide/binary.rs`：`phrase_cache_matches_unbounded_trie_and_isolates_reloads_and_lexicons`（验证整词/前缀隔离、命中与绕过缓存位级一致、切换两份词库实例不串缓存、释放重建干净恢复）。

---

## 4. 距计划目标的差距与下一步判断
- `context_commit_p95`（16.57 ms）与 `multi_p95`（18.84 ms）已压至 **20 ms 以内**；
- `daily_commit_p95`（24.48 ms vs 目标 ≤ 20 ms）与 `daily_preview_p50`（5.04 ms vs 目标 ≤ 4 ms）尚未完全达标，剩余耗时主要来自 `beam`（4–11 ms，例如 `shao'deng` 10.73 ms、`zhao'shang` 7.73 ms）与 `lex_long` 对超 10k 词条的逐条位置 DP 扫描；
- 下一步可推进 **S2 增量几何预览**（将 `preview P50` 压至 ≤ 4 ms）或对 `beam` 搜索内部热路径做进一步剖析。
