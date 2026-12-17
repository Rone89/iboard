# 26 键滑行方向 1 优化与 S2 增量预览专项报告（2026-12-17）

- **对照基线**：方向 1 启动前 Release 基线（含 S0/S1/S3）。
- **测试环境**：macOS arm64，资源 `target/nk-reference/EngineResources`（585,495 条全拼 + 74,067 条英文 + bigram + word_trie 233,329 节点），外挂 ONNX `target/ios/rerank-model-small`，6 轮串行交替 AB/BA（1/3/5 轮 `A→B`，2/4/6 轮 `B→A`，无并行编译）。
- **原始每轮明细**：[dir1-beam-s2-ab-runs.csv](./dir1-beam-s2-ab-runs.csv)

---

## 1. 无损优化清单（Opt B1–B6，零权重/束宽/预算改动）

| 编号 | 模块 | 优化内容 | 数学无损依据 |
| :--- | :--- | :--- | :--- |
| **B1** | `crates/engine/src/pinyin/glide.rs` | `Decoder::line_slots` 改为 `near_count × near_count` 惰性内联 `OnceLock<[f32; MAX_SAMPLES]>` 池 + `near_slot` + 预计算 `base_step_pen` / `turn_damp_weight` | 仅按需计算实际访问到的字母对连线前缀，且 `score()` 保持 **0 堆分配** |
| **B2** | `crates/engine/src/pinyin/glide.rs` | `Prefix::seg_dp` 增量 `extend_segmentation_prior` + `reach_to.partition_point` + 按综合下界排序扩展顺序 | 增量 DP 与全量 `segmentation_prior` 逐位一致（新增 bit-exact 单测验证） |
| **B3** | `crates/engine/src/pinyin/glide.rs` | `PruneScratch::keep` 改用 `u128` 位图（消除内层 `Vec<bool>`）、`order: Vec<(f32, usize)>` 索引排序（避免搬运 ~300B `Prefix`）、`followers & near_mask` 位掩码迭代、`prune` 原地紧缩 | 遍历序、分数比较与剪枝位集合完全等价 |
| **B4** | `crates/engine/src/pinyin/glide/lexicon.rs` | 预计算 `26×26` 键心欧氏距离表 `key_dist` 消除锐角模板重复 `sqrt`；基于 Chaikin 弧长定理 `0.5 * L_sharp <= L_rounded <= L_sharp` 在停顿锚点前做无损早退 | 对任意 `T=0.25` Chaikin 折线，超出 2 倍上限或低于 `0.60` 下限必同时超界 |
| **B5** | `crates/engine/src/pinyin/glide/compositional.rs` | `score_prefix_to_interior` / `score_suffix_from_interior` 改用 `reach[from]`/`reach[to]` 稀疏推进（免 1KB `fill`）、内侧不可达预检、`word_template_arc` 查 `key_dist` | 仅遍历可达采样点，跨步/跳过前显式清 `0`/`last` 防脏槽复用 |
| **B6** | `crates/engine/src/dictionary/pinyin.rs` + `crates/engine/src/quanpin/dictionary.rs` | `AutocommitReadGuard` 批量查库读事务合批；`QuanpinDictionary::glide_weight_cache`（2048 键 `FifoCache`）双保险校验 `PRAGMA data_version` + `local_write_epoch` | 外部连接写与同连接 `insert_word` 均立即失效；命中返回与直查完全一致 |

---

## 2. 6 轮 AB/BA 配对实测结果（26 键 ONNX 全链路）

| 指标 | 基线中位数 (最差轮) | 优化后中位数 (最差轮) | 净变化 | 相对收益 |
| :--- | ---: | ---: | ---: | ---: |
| `daily_commit_p50` | 9.36 ms (9.49) | **8.16 ms** (8.22) | **-1.20 ms** | **-12.8%** |
| `daily_commit_p95` | 25.38 ms (25.86) | **22.98 ms** (23.18) | **-2.40 ms** | **-9.5%** |
| `daily_preview_p50` | 6.01 ms (6.05) | **5.19 ms** (5.24) | **-0.83 ms** | **-13.8%** |
| `daily_preview_p95` | 10.53 ms (11.89) | **8.63 ms** (8.74) | **-1.90 ms** | **-18.0%** |
| `context_commit_p50` | 7.43 ms (7.50) | **5.50 ms** (5.64) | **-1.93 ms** | **-26.0%** |
| `context_commit_p95` | 16.37 ms (16.63) | **14.05 ms** (14.19) | **-2.31 ms** | **-14.1%** |
| `context_preview_p50` | 5.60 ms (5.80) | **4.13 ms** (4.58) | **-1.46 ms** | **-26.2%** |
| `context_preview_p95` | 11.34 ms (11.51) | **9.71 ms** (9.93) | **-1.63 ms** | **-14.4%** |
| `multi_last_p50` | 7.26 ms (7.46) | **6.12 ms** (6.83) | **-1.14 ms** | **-15.8%** |
| `multi_last_p95` | 18.76 ms (19.00) | **16.80 ms** (17.16) | **-1.96 ms** | **-10.5%** |

### 准确率与零回归核验
- **26 键准确率（全部 6 轮 100% 恒定）**：`daily/center Top1 = 46/48 (95.8%)`, `Top3 = 48/48`, `context/24 Top1 = 23/24 (95.8%)`, `multi-stroke/16 Top1 = 16/16 (100.0%)`, `pop-undo = 16/16`, `shi'yong = 6/6`, `errors = 0 / unhandled = 0 / empty = 0`。
- **九键回归**：`daily 32/48 / 43/48 / 47/48`, `context 23/24`, `multi 12/16`, `pop-undo 16/16`；`undo` 回放零漂移。

---

## 3. S2 拖动实时预览流水线（S2.1–S2.4）

- **S2.1 调度与陈旧帧指标**：在 `GlideLivePreviewCoalescer` 新增 `Metrics`（`requestsReceived`、`decodesStarted`、`coalescedOverwrites`、`staleDrops`、`firstPreviewLatencyMs`、`primaryCandidateFlips`），在 `KeyboardViewController+Glide.swift` 接入记录，并在 `GlideLivePreviewAndUndoTests.swift` 补齐验证。
- **S2.2 `stream_cache.rs` 加固**：新增 `PreviewCacheStats`，补齐 7 类边界单测（回折、时间戳倒退、`;` 键、退格惩罚集合变化、方案切换、清空失效），`stream_cache` 3/3 通过。
- **S2.3 增量预览几何**：在 `Decoder::new_with_incremental_prefix` 与 `GlidePreviewCache::incremental` 实现仅在稳定前缀 `>= 4` 且键盘指纹/采样步长/共模平移/起点半径/非末点位级一致时复用 `align` 与 `seed_lines`；不匹配时无损回退全量构建。
- **S2.4 多截断点等价单测**：新增 `crates/engine/src/pinyin/glide/tests/preview_equivalence.rs`，覆盖 25%–100% 多截断点逐位一致与抬手提交清缓存。

---

## 4. 目标达成状态评估

- 当前目标为 `daily_commit_p95 ≤ 20.0 ms` 与 `daily_preview_p50 ≤ 4.0 ms`。
- 经本轮全套纯无损优化后，6 轮配对中位数已从 `25.38 ms / 6.01 ms` 降至 **`22.98 ms / 5.19 ms`**，距离目标仍有 **`+2.98 ms`**（commit p95）与 **`+1.19 ms`**（preview p50）的客观差距（主要受长词高密分桶直扫 `lex_regular`/`lex_long` 与无损 `beam` 宽度上限限制；在 `context_preview_p50` 已接近目标至 `4.13 ms`）。
- 后续若需继续压进 `20 ms / 4 ms`，需进入下一阶段针对 `beam` 中 `word_trie_phrase_bonus` 节点游标增量复用或 `lex_regular`/`lex_long` 桶扫描策略开展独立评估。
