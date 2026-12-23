# Agent Note: P3-A 九键物理停留半径对齐、负成本连字环消除与 28 槽多笔分层轮转选池

Status: implemented

## Problem

在 26 键滑行进入 I8-D 真机稳态收官后，对九键（T9）滑行全套评测（`ninekey_glide_eval`、`ninekey_glide_onnx_eval`、`dev_ninekey.jsonl`）做系统根因剖析，定位出三处明确的结构性缺陷：

1. **宽扁九键上的物理停留判定半径过大（`DWELL_RADIUS = 0.35`）**：
   - 九键键帽为 `80×49pt`（等效边长 `62.6pt`，约 26 键 `33×42pt` 的 `1.7×`），`0.35` 各向同性键格单位对应 `~22pt`。
   - 24% 圆角切弯的匀速短边在 `~22pt` 内耗时超过 `115ms` 时会误触 `s.dwell = true`，进而对未贴近假停顿点的真实词打上 `+1.60 SKIPPED_DWELL_COST`（导致切角 `鸡蛋` 跌出前十、`张婧仪` 掉至 `#2`）。
2. **`match_syllable` 边界与音节内中段驻留重键奖励叠加形成负成本连字环**：
   - 当某中段键存在 `key_mid_repeat_evidence[k] == 1.0` 时，单音节同时扣除 `boundary_repeat_bonus (0.28)` 与 `intra_mid_repeat_bonus (0.28)` 共 `-0.56`，超过 `SYLLABLE_COST (0.32)` 产生 `-0.24` 负增量代价，在触发停顿时催生 `544322226` 类重复爆炸路径。
3. **宿主共享 ONNX 28 槽多笔神经选池前排前缀贪心耗尽槽位**：
   - 在 `select_neural_pool`（`limit = MAX_SCORER_PATHS = 28`）中，Phase 2a 先将前 3 个静态高频短前缀一次性填至 5 槽，导致在纯静态格网中排第 8 位的多字主前缀（如 `找我们`，位于 4 字假前缀 `先问/小文/站稳/献吻/小雯` 及高频 `小我们/先我们` 之后）无法把第 3 尾词（`找我们老师`）送入 28 槽神经打分池，误吃 `+2.60 tail_bump` 在 6×256 与 8×448 两档模型上均跌至 `#14/#15`。

## Decision

严守 26 键零改动与既有全部冻结约束（零新增 `unsafe`，不增 ONNX 推理槽位上限），实施三项九键定向结构修复：

1. **分离物理停顿判定半径与投影半径**（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）：
   - `dwell_locations` 改用 `DWELL_DETECT_RADIUS = 0.20`（`~12.5pt`，与 26 键 `~11.5pt` 物理停留半径一致，在 `[0.18, 0.26]` 宽平台表现完全稳定），保留 `DWELL_RADIUS = 0.35` 用于已判定停顿点向最近内点采样的投影映射。
2. **消除 `match_syllable` 负成本重键环**（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）：
   - `boundary_mid_ev` 仅对多键续接音节且边界采样点确有 `dwell || slow` 时生效，并与 `intra_mid_repeat_bonus` 经 `.max()` 严格互斥（单音节总中段重键加成上限 `0.28 < SYLLABLE_COST 0.32`），同步收紧无损分支定界上界 `dp_ceiling`。
3. **28 槽大池多笔神经选池分层轮转（Round-Robin）**（[nine_key/glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)）：
   - 当 `limit >= 24`（宿主共享 ONNX 28 槽大池）时，Phase 1 保持前 8 前缀广度各 1 槽，Phase 2 按深度轮转先为前 8 主前缀依次补足第 2、第 3 尾词（`8 × 3 = 24 <= 28`），再以余槽为前 4 主前缀补第 4 尾词；`limit < 24` 保持原逻辑不变，零增加推理槽位与延迟。

新增单测：
- [nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)：`cut_corner_short_segment_does_not_trigger_false_dwell_and_repeat_bonus_never_turns_negative` 验证 24% 匀速切角短边不误触 `s.dwell`，真实 165ms 停顿仍正常触发证据且 `match_syllable` 增量代价严格 `> 0`。
- [nine_key/glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)：`multi_stroke_large_pool_protects_fourth_and_eighth_prefix_via_round_robin` 验证 28 槽大池下第 8 主前缀第 3 尾词与首主前缀第 4 尾词同时入选。

## Alternatives considered

- **在 `score_nine_key_v3_index` 中放宽长轨迹 `per_bucket_paths` 至 `4800`**：实测未能改变极端单点切角深桶召回，反而将 `holdout_ninekey` FFI p95 由 `8.46 ms` 抬高至 `9.38 ms`，已直接回退保持 `2400`。
- **仅将 28 槽大池 Phase 2a 从前 3 前缀×5 改为前 5 前缀×4**：实测 `找我们` 在静态格网中位列第 8 前缀（`p_rank = 7`），仍被前 5 前缀耗尽槽位；改用分层轮转（Round-Robin）后一举在 6×256 与 8×448 两档模型上均将 `找我们老师` 从 `#14/#15` 推升至 `#1`。

## Consequences

- **九键离线与 ONNX 实测**：
  - `ninekey_glide_eval`：`daily/cut 29 → 30/48`（Top3 `41→42`、Top10 `46→47`）、`daily/cut_offset 29 → 30/48`（Top3 `38→39`、Top10 `46→47`）、`long/cut 15 → 16/20`（救回切角 `鸡蛋` 与 `张婧仪`）；
  - `ninekey_glide_onnx_eval`（6×256 与 8×448 双模型）：`multi-stroke/16` **Top1 `13 → 14/16 (87.5%)`**、**Top3 `15 → 16/16 (100.0%)`**、**Top10 `15 → 16/16 (100.0%)`**（`找我们老师` `#14 → #1`），`context/24 primed 23/24 (95.8%)` 零回归；
  - `dev_ninekey.jsonl`（153 条）：`127/153 (83.01%)`、`Top3 146/153`、`Top10 152/153` 零退化；
  - **单次解封盲测 `holdout_ninekey.jsonl`（461 条，`rerank-model-small`）**：**Top1 `367/461 (79.61%)`、Top3 `430/461 (93.28%)`、Top10 `455/461 (98.70%)`，p50 `2.57 ms` / p95 `6.28 ms`**；同构 FFI 配对 I8-D vs P3-A 为 `367 → 367 (+0/-0)`，FFI p95 `8.77 → 8.46 ms`。
- **26 键零漂移与内存稳态**：
  - 26 键全量 8 批 283 笔真机 ONNX FFI 对照 **`0/283` Top1/Top3 零漂移**，`glide26_eval`、`S4 dev_26key (207/217)`、`S4 holdout_26key (593/617)` 与 `check_iboard_compat.sh`（`224/224`）全量零退化；
  - 九键 1,200 笔 ONNX 内存长测终点足迹 `135.0 MiB`（vs I8-D `136.0 MiB`，`-1.0 MiB`）。
- **工程门禁**：Rust 5 组单测全绿（`quanpin::dictionary 165`、`glide 286`、`nine_key 430`、`session 734`、`msime-host-api glide 13`）、`pnpm run verify-notes`、iOS 模拟器 7 组 `MSIMEKeyboardTests` 与 `RCe2027` 18pm 双端体检全绿。
