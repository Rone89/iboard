# S4 Round 2 滑行输入精度冲刺消融与帕累托边界报告

- **日期**：2026-12-18
- **基线提交**：`970e5c7fe5`（`main` 分支）
- **结论**：26 键与九键在现有启发式几何/词典通道上的权重调优已触及帕累托边界。所有 S4 Round 2 试验改动均已回滚，未对 `crates/engine` 引入生产代码变更，也未在未达门槛时消耗 `holdout_26key` 盲测保留集。

## 1. 基线数据（`970e5c7fe5`）

- **`dev_26key.jsonl`（`n = 217`）**：
  - `Top1 = 205/217`（`94.47%`，Wilson 95% CI = `[90.58%, 96.81%]`）
  - `Top3 = 215/217`（`99.08%`）
  - `Top10 = 217/217`（`100.00%`）
  - 失败层级分布：`{"ok": 205, "reading_miss": 9, "top3_rank_miss": 3}`
- **`dev_ninekey.jsonl`（`n = 153`）**：
  - `Top1 = 126/153`（`82.35%`），`Top3 = 146/153`（`95.42%`），`Top10 = 152/153`（`99.35%`）
- **固定集 `glide26_onnx_eval`**：
  - `daily/center Top1 = 46/48`，`context/24 primed Top1 = 23/24`，`multi-stroke/16 Top1 = 16/16`，`shi'yong Top1 = 6/6`
  - 延迟：`daily commit p95 = 17.29–18.21 ms`（上限 `<= 20.0 ms`），`preview p50 = 2.15–2.19 ms`（上限 `<= 4.0 ms`）

## 2. `dev_26key` 9 例 `reading_miss` 根因拆解

基线 12 例 Top1 失误中，有 3 例为 `top3_rank_miss`，9 例为 `reading_miss`（但全部已进入 Top10 召回）：

1. **Clean 轨迹静态词频压制（3 例）**：
   - `d26_0068`（`shui'wu` vs `shiwu`）：`merged_tgt = 3.32` vs `merged_win = 4.56`
   - `d26_0081`（`ku'nan` vs `kunnan`）：`merged_tgt = 2.80` vs `merged_win = 3.10`
   - `d26_0111`（`zi'han` vs `zidan`）：`merged_tgt = 2.78` vs `merged_win = 5.29`（beam 0；几何领先但静态词频落败）
2. **切角轨迹 `corner_cut` 失误（6 例）**：
   - `d26_0167`（`zuo'de` vs `zijide`，`cut_ratio = 0.36`）：`dual_tgt = 5.86` vs `dual_win = 7.09`（受 3 音节线性加成压制）
   - `d26_0161`（`wei'zhi` vs `wuzhi`，`0.36`）：`strict_tgt = None`，`dual_tgt = 8.34` vs `dual_win = 6.68`，`lex_tgt = 12`
   - `d26_0175`（`dui'fang` vs `difang`，`0.32`）：`strict_tgt = 9.72`，`dual_tgt = 7.32` vs `dual_win = 6.94`
   - `d26_0182`（`jin'nian` vs `jian`，`0.36`）：`strict_tgt = None`，`dual_tgt = 9.49` vs `dual_win = 7.10`，`lex_tgt = 14`
   - `d26_0185`（`yu'yan` vs `yuan`，`0.36`）：`strict_tgt = None`，`dual_tgt = 6.83` vs `dual_win = 6.08`，`lex_tgt = 1`
   - `d26_0187`（`shuo'de` vs `shige`，`0.32`）：`strict_tgt = 7.83`，`dual_tgt = 6.70` vs `dual_win = 5.83`

## 3. 消融实验汇总

### 3.1 26 键消融（`dev_26key` 与 `glide26_onnx_eval`）

| 试验编号 | 改动机制 | `dev_26key` Top1 | `dev_26key` Top3 | 固定集 / 延迟表现 | 结论 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 基线 | `970e5c7fe5` | `205/217 (94.47%)` | `215/217 (99.08%)` | `daily=46/48`, `ctx=23/24`, `p95=17.29–18.21ms` | — |
| **B1** | `glide.rs` 连续转角惩罚 `0.45..0.95` | `205/217`（+0） | — | — | 已回滚（无净增益） |
| **B2** | `lexicon.rs` 放宽形状偏置 (`1.55/0.10/0.28`) | `205/217`（+0） | — | `ctx=22/24`（回归：`点此->第三次`），`p95=21.14ms`（超时） | 已回滚（回归且超延迟上限） |
| **B3** | `glide.rs` 全局降低 `DICTIONARY_WEIGHT=0.60` | `205/217`（+0） | — | `low_freq 37->38` 与 `corner_cut 34->33` 互抵 | 已回滚（无净增益） |
| **D1** | `glide.rs` 非外部打分低频词尾压缩 (`ln_w < 10.5`) + 3+ 音节边际递减 (`0.60`) | `206/217 (94.93%)`（+1） | `216/217 (99.54%)`（+1） | `daily=46/48`, `ctx=23/24`, `multi=16/16`, `shi'yong=6/6`, `commit p95=18.04ms`, `preview p50=2.14ms` | 仅 +1，未达 `+3`（`>=208/217`）盲测门槛 |
| **D1+D2** | 在 D1 上叠加 `lexicon.rs` `SHAPE_OUT_OF_REACH_PENALTY=0.25` | `206/217 (94.93%)`（+1） | `217/217 (100.00%)`（+2，`corner_cut` Top3 40/40） | `daily=46/48`, `ctx=23/24`, `multi=16/16`, `shi'yong=6/6`, `commit p95=18.50ms`, `preview p50=2.22ms` | Top1 仍为 `206/217`，未达盲测门槛；D1/D2 已全部回滚 |

### 3.2 九键消融（`dev_ninekey` 与 `holdout_ninekey`）

| 试验编号 | 改动机制 | `dev_ninekey` | 固定集 / 盲测表现 | 结论 |
| :--- | :--- | :--- | :--- | :--- |
| 基线 | `970e5c7fe5` | `126/153 (82.35%)` | `holdout_ninekey = 366/461`（`multi_stroke = 44/54`） | — |
| **Track C** | `glide_lexicon.rs` 3 键无单音节词加成 `0.75` | `126/153`（+0） | 无净增益 | 已回滚 |
| **Track A** | `glide_lattice.rs` 跳过 `beams[m]` 32-beam 剪枝 | `126/153`（+0） | 固定集修通 `找我们老师` 但回归 `去超市买水果`；`holdout_ninekey = 365/461`（`multi_stroke = 43/54`） | 触发回归熔断，已回滚 |

## 4. 帕累托边界与下一代演进建议

1. **为什么启发式权重调优已触顶**：
   - 在 `dev_26key` 上，D1+D2 已将 Top3 推至 `217/217 (100.00%)`、Top10 保持 `217/217 (100.00%)`，说明候选召回本身并非瓶颈；剩余 11 例 Top1 失误主要源于「高静态词频竞争者（`shiwu`/`kunnan`/`zidan`）与轻度切角几何代价之间的线性权衡」。
   - 任何单一全局降权（B3）或放宽形状容忍度（B2）都会在救回部分低频词/切角词的同时，把原本靠词频或形状约束压住的短词/误触词放上 Top1，并推高候选生成与重排延迟。
   - 因此，在不损伤 `daily/center`、`context/24` 和 `20 ms` p95 延迟约束的前提下，纯静态系数调整已稳定停留在 `~94.5%–95.0%` 的帕累托前沿。
2. **盲测纪律执行**：
   - 因为 D1 与 D1+D2 在 `dev_26key` 上均未达到 `>= 208/217`（至少 `+3` 净胜）门槛，本轮严格遵守盲测纪律，**未**运行 `holdout_26key.jsonl`，保留其后续作为下一代模型对比的干净盲测基线。
3. **下一阶段方向（神经几何/端到端轨迹打分）**：
   - 建议将后续精度突破（冲刺 26 键 `>= 98%` 与九键多笔提升）转向 **S5/S6 神经键盘编码器（`builtin_neural_keyboard`）与轨迹-拼音联合打分模型**：使用包含真实手指偏移与 `corner_cut` 切角样本的数据分布直接学习几何条件概率，替代 `SHAPE_*` 与 `DICTIONARY_WEIGHT` 的手工线性叠加。
