# Agent Note: I8-B 26 键超长组合词 Tier-1 深度召回与 48 点路径融合切向

Status: implemented

## Problem

I7-B / I8-A 真机 102 笔与离线长词评测暴露出 26 键超长词的两类结构性精度短板：

1. **60+ 键超长整词被 Tier-1 桶上限截断**：`score_binary_lexicon` 的 Tier-1 长词补扫（`syms >= 3 && len >= 9`）在每桶扫满 `600` 条即提前截断（实际仅耗 `0.34–0.60 ms`）。但超长轨迹横跨全键盘后 `near_mask` 几乎全开，常用 4 字长词在高密大桶中的顺位常超过 `600`（如 `k->o` 第 `708` 位的 `kuaididanhao`、`g->g` 第 `1,585` 位的 `gugeyouxiang`），导致 `I7B#18/#20` 真机「快递单号」与 `glide26_eval long/cut23` 唯一漏词全部因未扫到而落空。
2. **超长轨迹相对速度减速谷误罚**：I7-B 已在 `stroke_arc_len >= 28.0` 键上豁免了 `key_min_fast_pass`，但 `collect_pause_anchors` 仍对 `>= 28.0` 键的相对速度 `slow_valley` 施加全额 `1.15` 分强制覆盖罚分。在 53–54 键超长笔画上（如 `I7A#09`、`I7B#24/#25/#27`「明天下午」），跨音节或邻近拐角制动区经过 `y` 键时的自然减速会触发伪减速谷锚点，导致「明天下雨」反超「明天下午」。
3. **48 点高分辨率通道未对齐切向放大相位抖动**：`eval_shape_template_hd48_bounded` 在 48 点下步长减半，局部位置 DTW（`band = 3`）已吸收 2%–4% 的发卡弯相位偏移，但方向项仍按严格 `k`-to-`k` 计算，导致局部折返处切向反向暴涨。

## Decision

在严守不改动既有冻结权重（`SHAPE_DIR_SCALE = 10.0`、`smoothDecay`、H1 默认 `0.0`、I4、I5 默认关闭）、不新增 `unsafe`、不触碰 `< 28.0` 键短/中词及九键路径的前提下，实施三项正交通用改进：

1. **Tier-1 长词直扫分级桶深度**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 将 `score_binary_lexicon` 长词补扫上限从统一 `600` 调整为最近起止主桶 `LONG_BUCKET_PRIMARY_CAP = 2400`、次近锚点桶 `LONG_BUCKET_SECONDARY_CAP = 1000`（仍受 `long_cutoff`、`LB_Keogh` 早退与 `12 ms` 硬预算约束）。
   - 主桶直接命中真实整词后同步减少了后续高开销的双段组合触发次数，大幅抵消扩桶开销。
2. **超长轨迹 `slow_valley` 锚点半权衰减**（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 新增 `collect_pause_anchors_scaled(samples, slow_valley_scale)`：对 `stroke_arc_len >= LONG_SHAPE_ARC_THRESHOLD (28.0)` 传入 `LONG_SLOW_VALLEY_SCALE = 0.5`，仅将基于相对速度的 `slow_valley` 锚点半权衰减，**完整保留 1.0× 真实物理停顿（`dwell`）**；`< 28.0` 键短/中词保持 `1.0` 完全不变。
3. **48 点高分辨率通道 `loc` DTW 路径融合切向**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 新增零堆分配 `banded_dtw_wide_with_warp`（在现有 `48 × 7` 位置 DTW 滑窗内仅增 `336 B` 栈上 2-bit 回溯表），输出单调最优对齐路径 `warp_j[k]`，并与 `banded_dtw_wide` 保持总误差、峰值误差与早退边界逐位一致；
   - `eval_shape_template_hd48_bounded` 采用 `0.5 * (m_k + m_w)` 对称融合严格 `k`-to-`k` 与 DTW 对齐切向误差，既吸收 48 点局部相位偏移，又阻止少滑字母的短邻词靠大幅拉伸逃避方向惩罚。

新增单测：
- [geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)：`collect_pause_anchors_scaled_halves_slow_valley_while_preserving_dwell`；
- [lexicon_equivalence.rs](../../../../crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs)：`hd48_banded_dtw_wide_with_warp_matches_total_peak_and_monotonic_band_path`。

## Alternatives considered

- **纯 DTW 对齐切向（`1.0 * warp1`）或限幅 `±1` 对齐**：在 `谷歌邮箱` 上会让漏滑 `o-u` 的短邻词 `谷歌一项` 借切向弹性反超，故采用 `0.5 * k_to_k + 0.5 * warp1` 对称融合。
- **把 `comp_skip` 封顶到 `13.5`**：单因子消融证实对 `DEV_LONG30` 与 `快递单号` 零增益，反而在真机 132 笔上多触发 50 次双段合成（耗时 `+90 ms`）并引入 `明天下图` 误召回，故舍弃。
- **将 48 点触发阈值提高到 `38.0` 键**：虽提升 `DEV_LONG30`，但导致 `I7B#15/#16` 真机 `腾讯会议` 退回 24 点失分，故维持 `28.0` 键不变。
- **在 `>= 28.0` 键彻底清零 `slow_valley`（`0.0`）**：与 `C_blend` 叠加时使 `腾讯会议` 缺失减速消歧信号（`6/11 → 3/11`），而 `0.35–0.50` 形成稳定平台，取对称中值 `0.50`。

## Consequences

- **开发集与未调参盲测集全面跃升**：
  - `DEV_LONG30`（120 笔）：Top1 `102 → 106/120`（`+4`）、Top3 `104 → 108/120`、Top5 `106 → 110/120`；
  - `glide26_eval`：`long/cut23` 从 `19/20 (95.0%)` 升至 **`20/20 (100.0%)`**，`long/center` `20/20 (100.0%)`；
  - **严格封存盲测 `VAL_LONG30`（120 笔）**：单次解锁从 `91/120 (75.8%)` 跃升至 **`98/120 (81.7%)`（`+7 / +5.8 pp`）**；
  - `S4 dev_26key`（`206/217`）、`S4 holdout_26key`（`588/617`，Top10 `100.0%`）与 `ninekey_glide_eval` 全量零退化。
- **历史真机 132 笔（非折返 121 笔）与真机同构 ONNX 385 笔 A/B**：
  - 121 笔 Top1 `93 → 96/121 (79.3%, +3)`、Top3 `103 → 106/121 (87.6%, +3)`：`快递单号` `0/4 → 2/4`（`I7B#18/#20` 翻正）、`谷歌邮箱` `16/19 → 17/19`（`I7A#12`/`I8A#03` 翻正），其余全部词组 0 退化；
  - ONNX 同构时延（`sentence_pool = 32`）：`I8A-57` `+2.41%`（`+0.21 ms/笔`，`comp` 降 `64.81 → 41.51 ms`）、`I7B-45` `+2.23%`（`+0.20 ms/笔`，`comp` 降 `-53.9%`）、`I7A-15` `+0.93%`（P95 反降 `13.08 → 11.81 ms`）、`I5-13` / `I4-240` `0` 漂移；
  - 1,200 笔 ONNX 内存长测：`142.0 → 147.0 MiB` 与 I8-A 完全持平（`0.00 MiB` 增量）。
- **已完成的真机验收（`RCe2027` 单会话 57 笔 `768b21c8cb39be20`，57/57 有候选）**：
  - 同源 57 笔 Mac+ONNX 对照（53 笔有效目标词）：Top1 从 `30/53 (56.6%)` 跃升至 **`38/53 (71.7%)`（`+8 / +15.1 pp`）**——「快递单号」**`0/6 → 6/6 (100%)`**、未调参盲测新词「高德导航」**`3/7 → 7/7 (100%)`**、「支付密码」`3/5 → 4/5`、「明天下午」`1/2 → 2/2`；
  - 真机性能与内存：`engine_ms` 全量 `< 43 ms`（P50/P95/Max `25.32 / 38.33 / 42.71 ms`），`total_to_render_ms` P50/P95 `34.33 / 45.26 ms`，`compositional_ms` 中位数 `0.00 ms`，`post_collect_batches_ms` P95 `2.18 ms`（0 笔 `>10 ms`），`page_faults` 中位数 `8`，内存峰值 `75.16 MiB`（末笔 `74.47`，后 15 笔 `+0.34 MiB`）；
  - 同步发现下阶段精化点（I8-C）：`lex_long` 扩容后在 4 笔（#15/#17「微信消息」、#19/#20「中秋快乐」）上因次优词落入宽松 `comp_skip` 导致误跳过双段组合（`comp = 0 ms`）。
