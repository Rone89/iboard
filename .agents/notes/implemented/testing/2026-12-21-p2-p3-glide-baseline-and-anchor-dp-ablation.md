# Agent Note: P2/P3 滑行 Rust 基线与 Gboard 锚点 DP 几何重排消融

Status: implemented

## Problem

在完成 [起滑意图评测与 `.gboardSpec` 实验曲线](../feature/2026-12-21-glide-start-intent-eval-and-gboard-spec.md) 后，P2 阶段需要回答三个问题：

1. 当前 `main` 基线（`83ac0f5624`）在 `msime-glide.bin` 与内置 `sentence-model.safetensors`（无 ONNX、关闭学习）下，于 `s4-dataset-v1` 的实际准确率和延迟是多少？
2. 内置 `decode_quanpin_merged` 有界读音候选池的目标读音覆盖率是否足够？失误主要发生在检索阶段、读音排序阶段还是汉字排序阶段？
3. 将 Gboard 原型（`Path.swift` / `Decoder.swift`）的纯拼音路径锚点 DP 几何评分用于同池重排（不跑第二套全量搜索），能否在未见保留集上带来稳定收益？

## Decision

1. **新增独立模块 `anchor_dp.rs` 与只读对照接口**（[anchor_dp.rs](../../../../crates/engine/src/pinyin/glide/anchor_dp.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[glide26_p2_baseline.rs](../../../../crates/engine/examples/glide26_p2_baseline.rs)）：
   - `AnchorDpScorer` 严格复现 Gboard Swift 原型的锚点提取（起点/终点/停留/转角 `< 35°`/RDP `0.22W`）、`0.30W` 重采样（途经权重 `0.65`）与单调对齐 DP（`sigma=0.55`、`stay=0.12`、`skip=0.08`、`start=end=0.9`），单测验证 `nihao` / `zhongguo` / `tianqi` / `xianzai` 与 Swift 原型误差 `< 1e-12`。
   - `eval_quanpin_anchor_dp_rerank` 为只读方法（不改动组字、上下文或学习状态），仅在 `decode_quanpin_merged` 产出的同一批有界候选上执行单因素消融 `cost - alpha * anchor_dp`，`alpha = 0.0` 即原路径对照。
   - **选定接入方向**：因为内置 `decode_quanpin_merged` 在开发集和保留集上的目标读音覆盖率均为 **100%**（全部进入 Top-16），无需再走 Swift 外部读音接口或重复跑第二套全量搜索；任何后续读音重排试验应直接在 Rust `decode_quanpin_merged` 之后、汉字排序之前进行。
2. **基于保留集盲测结果，维持原引擎默认，不将 `anchor_dp` 接入生产排序**：
   - 开发集（`dev_26key.jsonl`, `n=217`, 单笔 `208`）上 `alpha = 4.0`（`+2/-1`）与 `alpha = 8.0`（`+3/-1`）微增，但冻结参数后于未见保留集（`holdout_26key.jsonl`, `n=617`, 单笔 `563`）盲测时，两者均回退至 `547/563`（净 `-1`，仅 Top-5 `562 → 563/563`）。
   - 回退集中在高切角样本（`h26_0466 当年 0.32`、`h26_0483 带来 0.28`、`h26_0485 身体 0.36`、`h26_0488 我也 0.36`）；保留集 `anchor_dp` 独立排序仅 `150/563` Top-1（对比内置纯几何 `451/563` 与词典排序基线 `548/563`）。

### 实测基线汇总（无 ONNX，关闭学习，`msime-glide.bin` 已映射）

| 数据集 / 指标 | Top-1 | Top-3 | Top-5 | Top-10 | 延迟 P50 / P95 | 备注 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `dev_26key`（`n=217`） | 204/217 (94.01%) | 216/217 (99.54%) | 217/217 (100.00%) | 217/217 (100.00%) | 6.48 / 15.07 ms | 读音失误 9、汉字失误 4 |
| `holdout_26key`（`n=617`） | 586/617 (94.98%) | 609/617 (98.70%) | 614/617 (99.51%) | 616/617 (99.84%) | 6.17 / 16.41 ms | 读音失误 16、汉字失误 15 |
| `glide26_eval` `daily/center` | 46/48 | 48/48 | — | 48/48 | 8.44 / 20.62 ms | `preview 1.82 / 6.02 ms` |
| `glide26_eval` `daily/cut23` | 43/48 | 47/48 | — | 47/48 | 3.62 / 10.50 ms | — |
| `glide26_eval` `long/center` / `cut23` | 20/20 / 17/20 | 20/20 / 18/20 | — | 20/20 / 18/20 | — | — |
| `glide26_eval` `context/24` / `multi/16` / `en/16` | 14/24 / 15/16 / 16/16 | 23/24 / 16/16 / 16/16 | — | — | — | 无 ONNX 重排器 |
| `ninekey_glide_eval` `daily/center` / `cut` | 32/48 / 29/48 | 43/48 / 41/48 | — | 48/48 / 46/48 | 2.51 / 5.74 ms | P3 独立基线 |
| `ninekey_glide_eval` `long/center` / `context/24` / `multi/16` | 17/20 / 18/24 / 10/16 | 19/20 / 23/24 / 12/16 | — | 20/20 / — / — | — | `en-ded 17/20`, `en-bi 14/20` |

## Alternatives considered

- **在 Swift 侧用 14 万条词表扫描并经外部 `readings` 接口送入 Rust**：违反键盘主线程与性能约束，且内置 `decode_quanpin_merged` 已做到 100% Top-16 覆盖率，双路全量搜索纯属浪费。
- **直接用 `anchor_dp` 替代内置几何评分或根据开发集 `+3/-1` 开启生产开关**：保留集盲测证实 `anchor_dp` 在高切角样本上系统性不如内置曲率/圆角/DTW 双通道几何评分，强行接入会降低保留集 Top-1。

## Consequences

- **收益**：
  - 建立起可一键复现的 26 键与九键当前提交 Rust 基线（`msime-glide.bin` 由锁定词库构建，585,500 全拼词条、74,067 英文词条、104,278 Bigram 对、324,857 词树节点）。
  - 明确后续提升空间：保留集 `31` 条 Top-1 失误中，`0` 条是读音未检索到、`15` 条（48%）是同音汉字/人名/语境排序、`16` 条（52%）是切角与多笔读音排序，因此后续优先级应放在 ONNX 语境重排验证与高切角读音打分而非接入 Gboard 原型 DP。
- **代价与未验证项**：
  - 本次评测未启用 ONNX Runtime（缺少 `ORT_LIB_LOCATION` 与 `rerank-model` ORT 文件），`s4_blind_eval` 带 ONNX 对比待后续补齐；
  - 完整 `MSIMEKeyboardTests` / `MSIMEApp` 模拟器与真机验收仍待暂存 `target/ios/simulator` 原生库与完整 `EngineResources`。
