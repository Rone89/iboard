# Agent Note: 26 键强切角急转拐点制动解耦与外法向掩码扩域

Status: implemented

## Problem

在 `s4-dataset-v1` 的 `dev_26key`（n=217）盲测开发集诊断中，`corner_cut` 分组（29/40 = 72.50%）的全部 11 条失配均为 `reading_miss`，且集中在两类物理几何退化：
1. **急转拐点减速被误标为蓄意停顿/减速锚点**：人手在急转/折返拐点处（`turn >= 0.45`）自然入弯制动并圆角切弯，速度极小值落在内缩弧线中点（如 `wei'lai` 的 `o`/`d`、`you'le` 的 `i`/`k`、`mian'shi` 的 `v`/`d`）。既有 [geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs) 与 [glide.rs](../../../../crates/engine/src/pinyin/glide.rs) 未区分「共线蓄意停留/减速」与「急转拐点制动」，误为弯道生成 `dwell`/`slow_valley` 停顿锚点并反罚正词（最多 +7.45 罚分）。
2. **宽跨度强切角把外侧边缘顶点键切出 `2.45` 键平坦掩码**：如 `jin'nian`（`a` 键偏离 `2.59` 键）、`biao'xian`（`a` 键偏离 `2.80` 键）在 [lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 中直接被 `lex_near_mask` 硬过滤；同时 `SHAPE_OUT_OF_REACH_PENALTY = 1.50` 过重，使走 SHARK2 圆角形状通道的切角正词（如 `未来`）仍输给误入严格位置 DP 的竞争词（如 `我对`）。

## Decision

1. **急转拐点制动区解耦（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
   - 新增 `in_corner_braking_zone(samples, idx)`：在 `idx ± 3` 采样窗（约 ±0.75 键宽）内存在 `turn >= CORNER_BRAKING_TURN_THRESHOLD (0.45)` 时，判定处于急转制动区；
   - `resample()` 先计算 `populate_turn_and_corners`，再过滤制动区内的 `dwell`/`slow` 投影；`populate_speed_profile` 仅在 `!in_corner_braking_zone` 时写入 `slow_valley`，保留直线/平缓弧段共线停顿识别（`sui`、`z->h->u` 等 100% 不受影响）。
2. **急转拐点外法向窄锥扩域与形状通道罚分校准（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 对 `turn >= LEXICON_CORNER_OUTWARD_TURN (0.50)` 的拐点采样，沿入/出弦外角平分线 `±49°` 窄扇区（`cos >= 0.65`, `LEXICON_CORNER_OUTWARD_COS_SQ = 0.4225`）将 `lex_near_mask` 半径由 `2.45` 外扩至 `2.45 + 0.50 * turn`（折返时最高 `2.95` 键），直线笔画与弯道内侧零扩域；
   - 将 `SHAPE_OUT_OF_REACH_PENALTY` 由 `1.50` 校准为 `0.75`（保持 `> 0` 严格单调与九键 `0.85` 同量纲），并同步修复 `score_binary_lexicon` 整桶剪枝处硬编码的 `1.5` 常数。

## Alternatives considered

1. **在 `Decoder::limit_at` 中全局放大所有拐点位置 DP 邻域半径**：
   - 最强理由：同时救回严格位置 DP 和束搜索。
   - 放弃原因：放大 `Decoder::reach` 会令弯道内侧与侧方大量无关字母进入稀疏 DP 和束搜索前缀，直接拉高常规笔画延迟且易在日常短词上引入串音误触。外法向窄锥扩域仅作用于整词位掩码且限制在弯道外侧 `±49°`，直线段零开销。
2. **宽锥扩域（`turn >= 0.45, +0.70, cos >= 0.40`）**：
   - 最强理由：召回扇区更宽。
   - 放弃原因：实测会在 `zhao'shang`、`zhuan'zhang` 等日常长词带入侧面邻键，收紧为 `0.50 / +0.50 / cos >= 0.65` 后仍完整覆盖 `jin'nian`/`biao'xian` 的 `a` 键且 6 轮耗时守住基线。
3. **九键多笔终层 `per_tail_cap` / `MAX_SCORER_PATHS` 参数调优**：
   - 最强理由：尝试在 [glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs) 放大 `final_width=80, per_tail_cap=8` 及 `MAX_SCORER_PATHS=26` 同步救回固定集 `去超市买水果` 与 `找我们老师`。
   - 放弃原因：实测 `48/5` 与 `80/8` 存在跷跷板（`80/8` 救回 `去超市买水果` 却挤掉 `找我们老师`），且在 `dev_ninekey` 与固定集均无净增益（维持 `12/16` 与 `126/153`），故回退九键三文件调参、保持仓内干净，留待后续词网格结构改版处理。

## Consequences

- **盲测与回归收益（零 `holdout` 调参，一次性验证）**：
  - `dev_26key`（n=217）：Top1 `200/217 (92.17%) -> 205/217 (94.47%)`（`+5 wins / 0 losses`, `Top3: 209 -> 215`），其中 `corner_cut` `29/40 (72.50%) -> 34/40 (85.00%)`、`Top3: 33/40 -> 39/40`。
  - `holdout_26key`（n=617，一次性净增益验收）：Top1 `576/617 (93.35%, W=[91.11%, 95.06%]) -> 591/617 (95.79%, W=[93.90%, 97.11%])`（`+15 wins / 0 losses`, `Top3: 601 -> 610`, `McNemar p = 0.0001`），其中 `corner_cut` `59/80 (73.75%) -> 74/80 (92.50%)`（`+18.75%`, `Top3: 70 -> 79`），其余全部 6 个分组均 `0 losses`。
  - 6 轮 `glide26_onnx_eval` 中位数：`daily=46/48`, `context=23/24`, `multi=16/16`, `shi'yong=6/6`；`daily commit p50 = 8.28 ms, p95 = 24.08 ms`，`preview p50 = 5.29 ms, p95 = 8.70 ms`。
- **详表**：见 [2026-12-18-s4-stage1-corner-cut-tuning.md](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-18-s4-stage1-corner-cut-tuning.md)。
