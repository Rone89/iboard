# S4.4 独立盲测集冻结与 S4.2 九键多笔多样性截断修复报告（2026-12-17）

- **数据集版本**：`s4-dataset-v1`（[manifest.json](./s4-dataset-v1/manifest.json) · [manifest.sha256](./s4-dataset-v1/manifest.sha256)），由 [freeze_s4_blind_dataset.py](../../../scripts/freeze_s4_blind_dataset.py) 从 `target/nk-reference/EngineResources/msime-pinyin.db` 只读生成并固化 SHA-256。
- **零泄漏校验**：`dev` 与 `holdout` 按 `source_group` 确定性切分；已硬排除既有 `DAILY_WORDS`（48）、`CONTEXT_PAIRS`（24）与 `MULTI_STROKE_CASES`（16）；跨集词面、读音、非空上文、`writer_id` 交集均为空。计划保留的两条同音对照 `这个工具非常方便+实用` / `请按照说明书正确+使用` 单列于 [preserved_contrasts.jsonl](./s4-dataset-v1/preserved_contrasts.jsonl)。
- **模型与配置**：Mac ARM64 Release，内置 Rust 引擎 + `msime-glide.bin` + `rerank-model-small`（6×256），`learning = false`、`word_lattice = true`、`neural_keyboard = true`。

---

## 1. 数据集规模与分类分布

| 数据集 | 总计 | `daily_common` | `low_freq` | `person_name` | `one_hand_offset` | `corner_cut` | `context_disambig` | `multi_stroke_2_to_6` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `dev_26key.jsonl` | **217** | 65 | 39 | 16 | 35 | 40 | 13 | 9 |
| `holdout_26key.jsonl` | **617** | 195 | 121 | 45 | 95 | 80 | 27 | 54 |
| `dev_ninekey.jsonl` | **153** | 65 | 15 | 16 | 35 | 0 | 13 | 9 |
| `holdout_ninekey.jsonl` | **461** | 195 | 45 | 45 | 95 | 0 | 27 | 54 |

---

## 2. 本轮通用多样性结构修复（零权重/零硬编码）

1. **[glide_lattice.rs](../../../crates/engine/src/nine_key/glide_lattice.rs)**：拆出 `prune_lattice_beam_with_tail_cap`，中间层（`pos + 1 < m`）维持 `(width / 3).max(4)`；终态（`pos == m`）扩展为 `final_width = limit.max(LATTICE_BEAM_WIDTH).max(48)`、`per_tail_cap = 5`，防止 3 个高频尾词占满 30/32 槽而饿死第 4+ 尾词。
2. **[glide_lm.rs](../../../crates/engine/src/nine_key/glide_lm.rs)**：`select_neural_pool` 多笔路径改用三阶段选池（第 1 轮广度保护前 `8` 个不同前缀各 1 槽 → 第 2a 轮前三主前缀回填至 `top_prefix_cap` 槽以护住第 3/4 尾词 → 第 2b 轮其余前缀补至 2 槽 → 第 3 轮顺序补齐 `limit`）；同步将 `rerank_joint_candidates_with_neural_lm` 的 `in_pool` 由固定 `[false; 64]` 改为 `vec![false; candidates.len()]`。

---

## 3. 冻结盲测基线 vs 修复后配对对照

### 3.1 `holdout_ninekey`（n = 461）

| 切片 | 基线 Top1 (Wilson 95% CI) | 修复后 Top1 (Wilson 95% CI) | Top3 | Top10 | 配对 `+wins / -losses` | 分组自助法 95% CI / McNemar p |
|---|---:|---:|---:|---:|---|---|
| **ALL** (`n=461`) | 365/461 (`79.18%`, `[75.24%, 82.63%]`) | **366/461** (`79.39%`, `[75.46%, 82.83%]`) | 425 → **427** | 452 → **453** | **+1 / -0 (net +1)** | `[+0.00%, +0.65%]` / `p=1.0000` |
| `multi_stroke_2_to_6` (`n=54`) | 43/54 (`79.63%`, `[67.10%, 88.23%]`) | **44/54** (`81.48%`, `[69.16%, 89.62%]`) | 47 → **49** | 49 → **50** | **+1 / -0 (net +1)** | `[+0.00%, +5.56%]` / `p=1.0000` |
| `daily_common` (`n=195`) | 181/195 (`92.82%`) | 181/195 (`92.82%`) | 193 → 193 | 195 → 195 | +0 / -0 | `[+0.00%, +0.00%]` |
| `one_hand_offset` (`n=95`) | 71/95 (`74.74%`) | 71/95 (`74.74%`) | 92 → 92 | 95 → 95 | +0 / -0 | `[+0.00%, +0.00%]` |
| `low_freq` (`n=45`) | 33/45 (`73.33%`) | 33/45 (`73.33%`) | 40 → 40 | 45 → 45 | +0 / -0 | `[+0.00%, +0.00%]` |
| `person_name` (`n=45`) | 15/45 (`33.33%`) | 15/45 (`33.33%`) | 26 → 26 | 41 → 41 | +0 / -0 | `[+0.00%, +0.00%]` |
| `context_disambig` (`n=27`) | 22/27 (`81.48%`) | 22/27 (`81.48%`) | 27 → 27 | 27 → 27 | +0 / -0 | `[+0.00%, +0.00%]` |

- **配对新赢样例**：`hnk_0455`（`multi_stroke_2_to_6`，期望「下班一起走」）：排名由 **12 → 1**（`top5=['下班一起走', '下班一日游', '下班只是有']`），**零新输**。
- **首次失败层级（`holdout_ninekey`）**：`{"ok": 366, "recall_miss": 2, "tail_rank_miss": 6, "top10_rank_miss": 26, "top3_rank_miss": 61}`；延迟 `p50=2.46ms / p95=6.49ms`（`multi_stroke_2_to_6 p50=2.45ms / p95=4.06ms`）。

### 3.2 `holdout_26key`（n = 617）与 `dev` 集

- **`holdout_26key` (`n=617`)**：Top1 `576/617`（**`93.3549%`**, Wilson 95% `[91.11%, 95.06%]`），Top3 `601/617 (97.41%)`，Top10 `611/617 (99.03%)`，与基线 `+0/-0` 完全一致；分项 `daily_common` `194/195 (99.49%)`、`one_hand_offset` `95/95 (100.00%)`、`low_freq` `118/121 (97.52%)`、`context_disambig` `26/27 (96.30%)`、`multi_stroke_2_to_6` `51/54 (94.44%)`、`person_name` `33/45 (73.33%)`、`corner_cut` `59/80 (73.75%)`。失败层级：`{"ok": 576, "reading_miss": 28, "top10_rank_miss": 2, "top3_rank_miss": 11}`。
- **`dev_26key` (`n=217`)**：`200/217 (92.1659%)`（`+0/-0`）；**`dev_ninekey` (`n=153`)**：`126/153 (82.3529%)`（`+0/-0`）。

---

## 4. 既有固定基准核验与差距说明

- **`glide26_onnx_eval`**：`daily 46/48`、`context 23/24`、`multi-stroke 16/16`、`pop-undo 16/16`、`shi'yong 6/6`，零回归。
- **`ninekey_glide_onnx_eval`**：`daily 32/48 · 43/48 · 47/48`、`context 23/24`、`multi-stroke 12/16 · 14/16 · 14/16`、`pop-undo 16/16`、`confirm 31->45`、`undo 192 changed=0`，零回归。
- **诚实说明**：在未调整任何权重的前提下，「我想吃草莓」与「找我们老师」仍为 `rank=None`（因前序单字「草莓/老师」与超高频「奥迪/报废/老是/考试」静态词频落差超过 16 槽输出截断与尾罚阈值，属后续权重/LM 调参范畴）；同时 `holdout_26key` 总体 95% Wilson 下界为 `91.11%`（其中常规/偏移/低频达 `97.5%–100%`，强圆角切弯 `corner_cut` 占全部 `reading_miss` 主体），距 ≥98% 总体目标仍需后续针对强切角解码与专名排序专项调参。
