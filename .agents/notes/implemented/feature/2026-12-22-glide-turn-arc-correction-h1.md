# Agent Note: 26 键滑行切角局部急转弧长修正（H1 离线实验）

Status: implemented

## Problem

S4 开发集 `dev_26key.jsonl`（n=217）在方向权重 `SHAPE_DIR_SCALE=10.0` 后的复跑为 Top1 206/217、Top3 216/217、Top5 217/217。11 条错例中 7 条为读音排序：5 条 `corner_cut`（强切角 28%–36%）几何先败于低一词或少音节近邻（如 `d26_0161 位置` 读数 `wei'zhi` 第 4、汉字第 5，`d26_0182 今年` 读数 `jin'nian` 第 2、汉字第 3），另 2 条 `low_freq` 是词典折扣压过几何，4 条同音字错例（首选汉字均第 2）是静态词频顺序。

切角使模板顶点内缩，候选弧长比 `arc_ratio > 1` 不再代表候选真的绕路；原形状通道对超额弧长按 `ln(ratio) * 5.0` 线性罚分，长词比短近邻多承受 0.8–1.3 分，压过了切向/形状误差优势。评测程序此前也没有逐条输出目标/首选轨迹对齐、转折附近分量、词典折扣以及合并前后名次，`post_merge_hanzi_rank` 与 `reading_rank` 容易混看。

## Decision

1. **局部急转弧长罚分修正（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 在 `GlideMatcher` 构建时把 24 个重采样点各自映射回最近采样点的 `turn`，并预计算其中 `turn >= TURN_ARC_TURN_THRESHOLD (0.45)` 的点数 `turn_arc_count`，仅依赖轨迹局部转角与候选几何，不读取目标词、类别或用例编号。
   - `effective_arc_penalty` 仅对 `arc_ratio > 1` 的超额部分按 `1 - 0.35 * turn_arc_count` 折减（下限 0），弧长比 `<= 1` 或无急转采样点时与原版完全一致。实验值 `0.35` 来自开发集和 480 条新样本上 0.35–0.40 的平台；H1 原计划仅限离线实验，且验证集存在首选退位，因此运行默认值已由最初的 `0.35` 改回 `0.0`（无环境变量时完全保持原版几何）。实验本身保留，仅离线评测显式传入 `H1_TURN_ARC_DISCOUNT=0.35` 时开启并写入 attestation。
   - 不扩 Beam、不改全局词频/词典权重/方向权重，不增设候选或重排分支。
2. **只读评测诊断（[glide26_p2_baseline.rs](../../../../crates/engine/examples/glide26_p2_baseline.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[session/mod.rs](../../../../crates/engine/src/session/mod.rs)、[host/session.rs](../../../../crates/engine/src/host/session.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - `eval_quanpin_pool_features` / `eval_quanpin_stroke_diagnostics` 输出读音池各候选的 `geom_cost`、`ranked_cost`、`dict_discount`、目标/首选对齐（`align_source`: `dp` 或 `nearest_fallback`）、模板分量（`base_lb`、`arc_ratio`/`arc_penalty`、`shape_mse`、`loc_mse`、`peak_excess`、`dir_mean`、`loc_turn_mse` 等），并分别落盘 `reading_rank`、`pre_merge_hanzi_rank`、`post_merge_hanzi_rank` 及合并前后词表；`nearest_fallback` 仅用于严格通道 `OutOfReach` 无法反推对齐的切角候选，不参与生产打分。
   - 评测 JSONL 每行新增 `reading_rank`/`pre_merge_hanzi_rank`/`post_merge_hanzi_rank`；attestation 增加 `turn_arc_discount`；`compare_s4_runs.py` 允许同一可执行文件仅在 `turn_arc_discount` 不同的对照，仍拒绝同程序同开关，并显示两侧 `turn=`。
3. **固定池离线对照样本**：
   - 从参考词典选词排除全部 S4 词面，按词哈希拆分 `dev`/`validation`（120 词 × 4 档 = 480 条）；档位为 `clean`（无切角）、`light` 0.28、`medium` 0.32、`heavy` 0.36。保留 `h1-turn-samples.jsonl` 供复跑，另补 16 条同音错例的上下文/无上下文双向对照（`h1-homophone-context-samples.jsonl`，彼此仅在 `context` 的 2 列切换）。

## Alternatives considered

- **仅提高方向/形状权重或降低全局词典权重**：旧轮已证伪（B2/B3 无净增益且延迟回退）；本次只改弧长罚分的超额部分，不触碰 `SHAPE_DIR_SCALE=10.0` 冻结值与词典权重。
- **为切角候选增加一个全局常数粘连/放宽邻域**：会同时放松未切角样本，480 条新样本的 `clean` 组会非零变化；按局部急转点数折减对 `clean` 与 `low_freq` 零影响（实测一致 115/120、37/39）。
- **把 `turn_arc_count` 改成最近采样点归并或按样本序号特判**：前者实算 208/217 且会改变轨迹归属，后者违反“禁止目标词/类别/用例 ID 分支”；沿用最近重采样点映射并预计算，保持逐位可复现。

## Consequences

- **S4 开发集**（[h1-s4-candidate.jsonl](../../../../glide-review-2026-12-22-f/)）：Top1 206→**209/217**，Top3 216→**217/217**，Top5 217/217 不变；逐 ID 仅 `d26_0161` 5→1、`d26_0182` 3→1、`d26_0185` 2→1，其余 ID 名次不变（15 条非名次 Top5 顺序变化已记录）。Top1 分层 `corner_cut` 35→38/40；`low_freq` 37/39 与 35 条命中切角样本零回退。延迟 P50 6.90→6.67 ms、P95 15.99→16.45 ms（217 条同机 Release 单次，噪声范围内）。
- **新增 480 条样本**（[h1-turn-samples.jsonl](../../../../glide-review-2026-12-22-f/)、baseline/candidate 文件同目录）：全量 Top1 431→434、Top3 464→465、Top5 468→470；`dev` 204→207、`validation` Top1 227/252 持平（并非无损失：`h1_validation_031_medium` 首选升位，`h1_validation_044_heavy` 首选退位）；`light` 111→112、`medium` 108→110、`heavy` 97→97、`clean` 115→115。4 条新 Top1 胜、1 条新 Top1 失（`h1_validation_044_heavy 适合` 1→2）；无 Top3 损失。
- **固定读音池对照**：S4 读音 Top1 201→204 / Top3 207→208，`d26_0161` 4→1、`d26_0182` 2→1、`d26_0185` 2→1；`d26_0166`、`d26_0187` 固定池读音名次不变。480 新样本固定读数 Top1 447→448、Top3 471→473，无 Top3 损失。
- **同音错例 4 组对照**：无上下文时目标与对手的排序为：`胡斌/湖滨` 目标第 2，`曾毅/增益` 目标第 2，`大连/打脸` 目标第 1，`吃晚饭/吃完饭` 目标第 2；加入短前文后 `大连`、`吃晚饭` 两组翻为目标第 1，`胡斌`、`曾毅` 仍第 2（内置小模型未覆盖人名语境）；该组仅作后续语境研究入口，不纳入本轮切角收益。
- 预计算 `turn_arc_count` 每笔只多一趟 24 点最近采样扫描。历史实现曾把运行默认值设为 `0.35`，现已改回默认 `0.0`：未设置 `H1_TURN_ARC_DISCOUNT` 时完全走原版几何，只有离线评测显式设 `H1_TURN_ARC_DISCOUNT=0.35` 才启用该实验；非法显式参数直接报错，attestation 记录引擎实际生效值。此前 0.35 的实验结果保留如上，供离线复跑对照，不代表当前产品默认行为。

### 验收记录

- `cargo test --offline -p msime-engine --lib pinyin::glide -- --test-threads=4`：**80 passed, 0 failed, 3 ignored**（含新增 `turn_arc_discount_reduces_only_excess_arc_penalty_on_turning_traces`）。
- `cargo test --offline -p msime-engine --lib session::tests::glide_profile -- --test-threads=4`：**6 passed**（含新增 `quanpin_diagnostics_separate_reading_and_hanzi_ranks`）。
- `python3 -B scripts/test_compare_s4_runs.py`：通过（204→206 复现、H1 同程序不同 turn 放行、同程序同开关拒绝及六类不完整对照）。
- `python3 -B platforms/ios/scripts/analyze_ios_glide_device_logs.py self-test` 与 `python3 -B glide-review-2026-12-22-f/check_pipeline.py`：通过。
- 资源/证据：`glide-review-2026-12-22-f/h1-s4-{baseline,candidate}.jsonl`、`h1-turn-{baseline,candidate}.jsonl`、`h1-homophone-{baseline,candidate}.jsonl`、`h1-turn-samples.jsonl`、`h1-homophone-context-samples.jsonl`；运行命令见同目录 logs。
