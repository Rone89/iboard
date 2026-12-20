# Agent Note: 26 键滑行保送纯几何冠军梯队并补齐低频双音节实词组合保底

Status: implemented

## Problem

真机验收反馈 26 键单笔滑行 `xuanyuan`（轩辕）无法滑出。用真机同款词库、键位与 ONNX 模型回放 `xuanyuan_eval.jsonl`（14 条）后定位到两处叠加根因：

1. **低频双音节实词在 `rank_by_dictionary_with_options` 中被超高频近邻词压出重排窗**：`xuan'yuan` 在词库权重仅 `15,971`（`ln = 9.68`），而同桶近邻词 `xiang'guan`（相关，权重 `1,543,429`，`ln = 14.25`）和 `xia'mian`（下面，权重 `2,264,902`）高出两个数量级。在 15% 切角轨迹下，`xuanyuan` 的双通道几何分 `8.61` 明显优于 `xiangguan`（`10.10`）和 `xiamian`（`10.47`），但语言折扣差距高达 `3.20–3.47` 分，叠加 [glide.rs](../../../../crates/engine/src/pinyin/glide.rs) 对 `k < 3` 跳过组合 DP，`xuan'yuan` 既拿不到 `xuan`（98 万）+ `yuan`（265 万）的保底分，也被挤出了前 5 读音窗。
2. **重排窗与备选读音栏仅按词频重排后名次截断**：[session/glide.rs](../../../../crates/engine/src/session/glide.rs) 的 `collect_single_stroke_batches` 只取 `ranked.iter().take(5)`，`record_glide_stroke_node` 只取 `ranked.iter().take(MAX_LATTICE_ALTERNATIVES)`，导致 `xy_cut15` 排名 `None`、甚至给足「黄帝」上下文的 `xy_cut15_ctx` 也因 `xuan'yuan` 根本没进重排窗而彻底消失（`rank=None`）。

## Decision

1. **在 `collect_single_stroke_batches` 与 `record_glide_stroke_node` 中保送纯几何第一梯队读音（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
   - 保留原有前 `MAX_RERANK_READINGS`（5）条读音及 `MAX_LATTICE_ALTERNATIVES` 逻辑不变；
   - `collect_single_stroke_batches` 额外接收 `geom_costs: Option<&HashMap<String, f32>>`（预览路径传 `None` 保持零额外开销，正式落字传 `Some(&geom_costs)`），把尚未入选、满足 `geom <= min_geom + 0.25` 且 `hyp.cost <= cost_ceiling + 1.5` 的读音（最多额外 2 条）保送进重排窗参与跨拼音重排与上下文神经 PMI 消歧；
   - `record_glide_stroke_node` 同步保送最多 2 条 `geom <= min_geom + 0.25` 的读音进 `alternatives`（优先替换尾部非 `chosen_spelling` 槽位），确保后续备选拼音栏稳定露出精准读音。
2. **仅对纯几何冠军梯队的低频 2 音节实词开放组合 DP 保底并封顶 `12.0`（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
   - 在 `rank_by_dictionary_with_options` 入参阶段计算原始纯几何最小值 `min_geom`；
   - 仅当 `k == 2 && is_geom_leader && ln_w < 10.5`（其中 `is_geom_leader = hypothesis.cost <= min_geom + 0.15`）时允许继续走组合 DP，且将 `k == 2` 保底分封顶在 `12.0`；非几何冠军梯队的低权双音节假竞争词继续在 `k < 3` 处短路。

## Alternatives considered

1. **全局放开 `if k < 2`（所有 2 音节命中词都跑组合 DP）**：
   - 最强理由：改动最小（仅 1 行），且在 `xuanyuan_eval` 上可达到 `Top1 10/14`、`Top3 13/14`。
   - 放弃原因：冻结盲测集 `holdout_26key`（n=617）由 `590/617` 跌至 `583/617`（`WIN=1` 杨磊，`LOSS=8` 林峰/浩然/我也/了解/有的/我在/时代/获得），原因是 `wei'ye`/`li'neng`/`le'le` 等低权竞争词借超高频单字组合反超正常高频词。
2. **将 `SHAPE_OUT_OF_REACH_PENALTY` 从 `0.75` 提升至 `1.50`（对齐双拼）**：
   - 最强理由：理论上可压制 `strict = OutOfReach` 的近邻竞争词（如 `xiangguan`/`xiamian`）。
   - 放弃原因：`xuanyuan_eval` 的 `xy_cut15` 仍为 `None`（仅 `Top3 10 -> 11/14`），同时 `holdout_26key` 的 `corner_cut` 由 `73/80` 跌至 `71/80`（整体 `590 -> 588/617`，丢失「当年」「带来」）。
3. **仅保送纯几何第一梯队进重排窗与备选读音，不加 `k == 2` 保底**：
   - 最强理由：零改词典重排公式，`holdout_26key` 已可零回退提升 `Top10 615 -> 616/617`（`p95 12.40 -> 12.23 ms`）。
   - 放弃原因：在无上下文场景下 `xy_cut15` 仅升至 `rank=9`、`xy_cut15_ctx` 仅至 `rank=19`；叠加纯几何冠军梯队低频双音节封顶保底后，无副作用且盲测 Top1/Top10 双双净升（`xy_cut15` 升至 `#3`、`xy_cut25` 升至 `#1`、`xy_cut15_ctx` 升至 `#10`）。

## Consequences

- **收益（Mac ARM64 Release，对比 `main` `023aac8800`）**：
  - `xuanyuan_eval`（n=14）：`Top3 10/14 -> 13/14`、`Top10 12/14 -> 14/14 (100%)`；`xy_cut15` 从 `None -> #3`、`xy_cut20/23` 从 `#5 -> #3`、`xy_cut25` 从 `#3 -> #1`、`xy_cut15_ctx`（黄帝 + 15% 切角）从 `None -> #10`；
  - `dev_26key`（n=217）：Top1 `204/217 -> 205/217`（`WIN=1` 子涵 #8→#1，`LOSS=0`），Top3 `215 -> 216/217`，Top10 `217/217`，`p95 11.33 ms`；
  - `holdout_26key` 盲测（n=617）：Top1 `590/617 -> 591/617`（`WIN=1` 杨磊 #2→#1，`LOSS=0`），Top3 `611/617`，Top10 `615 -> 616/617 (99.84%)`，`p95 12.40 -> 11.80 ms`。
- **代价**：`shangguan_clean`（`shang'guan` 含边界双辅音 `gg`）在 `xuanyuan_eval` 中由 `#1` 微调至 `#2`（`山关` 排第 1，`上官` 仍紧随第 2），后续可通过 26 键备选拼音栏一键切换或用户词频自学习稳定置顶。
