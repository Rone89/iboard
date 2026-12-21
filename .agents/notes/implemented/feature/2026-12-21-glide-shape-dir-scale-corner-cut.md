# Agent Note: 26 键滑行形状通道切向方向权重调优（`SHAPE_DIR_SCALE`）

Status: implemented

## Problem

在 [P2/P3 滑行 Rust 基线与 Gboard 锚点 DP 消融](../testing/2026-12-21-p2-p3-glide-baseline-and-anchor-dp-ablation.md) 中，内置 `decode_quanpin_merged` 对单笔目标读音的 Top-16 覆盖率已达 `100%`，但开发集（`dev_26key.jsonl`, `n=217`）仍有 `13` 条 Top-1 失误（其中 `7` 条集中于 `corner_cut` `0.32–0.36` 强切角样本），`glide26_eval` 的 `context/24` 为 `14/24`、`long/cut23` 为 `17/20`。

对 `dev_26key.jsonl` 与 `glide26_eval` 做逐项打分分解后确认两类根因：

1. **强切角下形状通道切向权重偏弱**：在 `d26_0161 weizhi`、`d26_0167 zuode`、`d26_0175 duifang`、`d26_0185 yuyan`、`d26_0187 shuode` 上，真词的归一化形状均方误差（`smse`）、绝对位置误差（`lmse`）以及切向夹角误差（`dir_mean`）普遍优于少拐角近邻假词（如 `duifang 0.15 vs difang 0.69`、`zuode 0.03 vs zijide 0.60`、`weizhi 0.25 vs wuzhi 0.66`），但原 `SHAPE_DIR_SCALE = 4.0` 使切向信号完全被 `unique_len * 0.55` 与 `arc_penalty` 淹没。
2. **`context/24` 失误主因在内置 4.5MB 键盘模型上限**：`收集/手机` 与 `公式/公司` 确有先验双计倾向，但 `实用/使用`、`极致/机制`、`实施/试试`、`事实/实施`、`事件/时间` 多因小模型在低置信区判分偏弱；此外 `PMI_UNCOND_BETA` 提至 `0.60` 虽使 26 键 `context/24` 从 `14/24` 升至 `16/24`，却导致 26 键 `Top-3` 由 `23/24` 降至 `22/24`（`事实` 跌出前三）且九键 `context/24` 回退 1 条（`18/24 → 17/24`，`招商` 输给 `小强`）。

## Decision

严格遵守“仅在开发集与 `glide26_eval` 诊断选参、冻结后仅盲测一次 `holdout_26key.jsonl`”原则：

1. **仅将 [lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 中的 `SHAPE_DIR_SCALE` 从 `4.0` 提升至 `10.0`**（位于 `6.0–20.0` 宽平台区中央，`8.0–12.0` 区间全面优于基线）：
   - `dir_mean` 为尺度无关、偏移无关的单位切向误差均值，不改动分支定界结构，不引入额外分配或词条特判，不影响九键滑行。
   - 在 `dev_26key.jsonl` 上救回 `d26_0167 zuo'de`（击败 3 音节 `zi'ji'de`）与 `d26_0175 dui'fang`（击败 `di'fang`），`d26_0185 yu'yan` 由 `#3` 升至 `#2`。
2. **保留 `PMI_UNCOND_BETA = 0.42`、`SHAPE_ARC_RATIO_SCALE = 5.0`、`SHAPE_OUT_OF_REACH_PENALTY = 0.75`、`SHAPE_LETTER_SCALE = 0.55`、`DICTIONARY_WEIGHT = 0.70`、`WORD_SYLLABLE_BONUS = 1.5` 与 Chaikin `t = 0.25` 不变**，同时在 [tests.rs](../../../../crates/engine/src/pinyin/glide/tests.rs) 增加切向权重回归单测，并保留 [glide26_p2_baseline.rs](../../../../crates/engine/examples/glide26_p2_baseline.rs) 的只读 `VERBOSE=1` 诊断输出。

### 冻结参数前后对照（无 ONNX、关闭学习、`msime-glide.bin` 已映射）

| 数据集 / 指标 | 基线（`4.0`） | 改进后（`10.0`） | 变化 |
| --- | ---: | ---: | ---: |
| `dev_26key` Top-1（`n=217`） | 204/217 (94.01%) | 206/217 (94.93%) | +2（`corner_cut` 33→35/40） |
| `dev_26key` 纯几何 Top-1（`n=208`） | 175/208 | 182/208 | +7（Top-5 202→203） |
| `dev_26key` 延迟 P50 / P95 | 6.48 / 15.07 ms | 6.66 / 14.41 ms | 持平 |
| `glide26_eval` `daily/cut_offset` | 42/48 (87.5%) | 43/48 (89.6%) | +1 |
| `glide26_eval` `long/cut23` | 17/20 (85.0%) | 18/20 (90.0%) | +1 |
| `glide26_eval` 其余 9 项 Top-1 | 46/46/43/43/20/14/15/16 | 46/46/43/43/20/14/15/16 | 全部持平 |
| **`holdout_26key`（盲测）Top-1**（`n=617`） | 586/617 (94.98%) | **588/617 (95.30%)** | **+2（`corner_cut` 73→75/80）** |
| **`holdout_26key` Top-3 / Top-5 / Top-10** | 609 / 614 / 616 | 608 / **615** / **617** | -1 / +1 / +1（Top-10 达 100%） |
| **`holdout_26key` 纯几何 Top-1**（`n=563`） | 451/563 (80.11%) | **462/563 (82.06%)** | **+11（+1.95 pp）** |
| **`holdout_26key` 词典排序 Top-1 / Top-5** | 548 / 562 | **550 / 563** | +2 / +1（Top-5 达 100%） |
| **`holdout_26key` `reading_rank_miss`** | 16 | **14** | -2 |
| `holdout_26key` 延迟 P50 / P95 | 6.17 / 16.41 ms | 6.29 / 17.60 ms | 基本持平 |

> 保留集其余 5 个分项 Top-1（`daily_common 194/195`、`one_hand_offset 95/95`、`low_freq 118/121`、`multi_stroke_2_to_6 49/54`、`context_disambig 23/27`、`person_name 34/45`）均零回归，且 `person_name` Top-5 由 `44/45` 升至 `45/45`。

## Alternatives considered

在 `dev_26key.jsonl` + `glide26_eval` 上跑完 22 组单因素消融并全部证伪丢弃：

- **降低 `r > 1.0` 的 `arc_penalty` 斜率（`5.0 → 1.5 / 0.8`）**：`dev` 虽升至 `205–206`，但 `daily/cut15` 从 `43/48` 跌至 `41 / 39`。
- **降低 `SHAPE_OUT_OF_REACH_PENALTY`（`0.75 → 0.25 / 0.0`）**：`dev` 零提升且 `daily/cut15` 跌至 `42/48`。
- **降低 `SHAPE_LETTER_SCALE`（`0.55 → 0.40 / 0.30`）**：`dev` 跌至 `203 / 202`，`daily/cut15` 暴跌至 `40 / 36`。
- **替换 Chaikin 圆角参数 `t = 0.25 → 0.30 / 0.34`**：`daily/cut15/cut23/cut_offset` 与 `long/cut23` 大幅回归（`43→37`、`17→14`）。
- **降低 `DICTIONARY_WEIGHT`（`0.70 → 0.60 / 0.55 / 0.50`）或三音节及以上 `WORD_SYLLABLE_BONUS`（`1.5 → 0.8 / 0.5 / 0.2`）**：前者使 `dev corner_cut` 由 `33→30`，后者使 `long/cut23` 由 `17→16`。
- **提高 `PMI_UNCOND_BETA`（`0.42 → 0.60`）**：虽将 26 键 `context/24` 提至 `16/24`，但 26 键 `Top-3` 回退（`23→22/24`）且九键 `context/24` 回退（`18→17/24`）。

## Consequences

- **收益**：以单行常量调整在开发集、合成评测集与未见保留集三处取得一致、正交且低风险的切角识别提升（纯几何 Top-1 在开发集 `+7`、保留集 `+11`，端到端 Top-1 分别 `+2`、Top-10 均达 `100%`），零词条 hack。
- **未解限制**：
  - 零语境下的人名/词频平局（如 `胡斌/湖滨`、`曾毅/增益`、`大连/打脸`、`苦难/困难`、`吃晚饭/吃完饭`）以及 4.5MB 内置键盘模型在长书面语境上的分辨力上限，需依赖 ONNX 共享语境重排器（`ORT_LIB_LOCATION` + `rerank-model`）与个人学习进一步提升。
  - `holdout_26key` Top-3 轻微波动（`609 → 608/617`，`-1`），未回头针对保留集调参。
