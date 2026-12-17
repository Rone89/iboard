# Agent Note: S4.4 盲测集冻结与九键多笔词网格/神经打分池多样性修复

Status: implemented

## Problem

1. **缺少调参前的独立冻结开发/保留集（S4.4）**：此前的离线评测集中于固定 48/24/16 题，缺少按词面、读音、前文、书写者/扰动源严格隔离的 `dev` 与 `holdout` 数据集，也缺乏未四舍五入的 Wilson 95% 置信区间、分组自助法 CI 与首次失败层级统计，无法在调参前防止过拟合。
2. **九键多笔连滑终态与神经打分池存在前缀/尾词饥饿截断（S4.2）**：
   - 在 [glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs) 中，`decode_multi_stroke_lattice` 终态仍沿用中间层的 `width = 32`、`per_tail_cap = 10`（`width / 3`），仅 3 个高频尾词即可占满 30/32 槽，导致第 4+ 尾词被直接截断在神经 LM 终审之外；
   - 在 [glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs) 中，`select_neural_pool`（`is_multi_stroke == true`）对所有前缀一律硬限 `p_cnt < 2` 且按 `joint_score` 顺序回填，导致弱前缀的次优尾词先抢光 20 槽打分池，把最优主前缀的第 3/4 个尾词挤出池外并施加 `+2.60` 尾罚；同时 `in_pool` 使用固定 `[false; 64]` 数组。

## Decision

1. **冻结 `s4-dataset-v1` 与盲测评测/配对工具链**：
   - 新增 [freeze_s4_blind_dataset.py](../../../../scripts/freeze_s4_blind_dataset.py)，从 `msime-pinyin.db` 只读抽样并按 `source_group` 哈希切分，硬断言 `dev`/`holdout` 在词面、读音、非空前文、`writer_id` 上零重叠，排除全部固定 48/24/16 题，生成 `holdout_26key`（617 条）、`dev_26key`（217 条）、`holdout_ninekey`（461 条，含 54 条 2–6 笔连滑）、`dev_ninekey`（153 条）及 SHA-256 清单。
   - 新增 [s4_blind_eval.rs](../../../../crates/onnx-rerank/examples/s4_blind_eval.rs) 与 [compare_s4_runs.py](../../../../scripts/compare_s4_runs.py)，输出精确 Wilson 95% CI、按 `source_group` 的 2000 次确定性聚类自助法 95% CI、精确 McNemar 检验及首次失败层级统计。
2. **修复九键多笔终态与神经打分池多样性（零权重、零默认设置改动）**：
   - 继 [2026-12-09-nine-key-multi-stroke-over-split-and-context-boundary.md](./2026-12-09-nine-key-multi-stroke-over-split-and-context-boundary.md) 后，在 `glide_lattice.rs` 拆出 `prune_lattice_beam_with_tail_cap`：中间层保持原 `(width / 3).max(4)`，终态改为 `final_width = limit.max(LATTICE_BEAM_WIDTH).max(48)`、`per_tail_cap = 5`。
   - 在 `glide_lm.rs` 将 `select_neural_pool` 多笔路径改为三阶段选池（前 `8` 个不同前缀各 1 槽广度保护 → 前三主前缀回填至 `top_prefix_cap` 槽 → 其余前缀补至 2 槽 → 空槽顺序补齐），并将 `in_pool` 改为 `vec![false; candidates.len()]`。

## Alternatives considered

1. **直接将所有候选的 `MAX_SCORER_PATHS` 从 20 放大到 48**：
   - 最强理由：一次放大即可无条件把更多尾词送入神经打分池，无需改动选池算法。
   - 放弃原因：ONNX 前向推理开销随打分池线性上升，在真机 60/120 Hz 连滑场景会直接拖高多笔 P95 延迟与扩展内存占用；三阶段广度+主前缀深度选池在维持 `20` 槽上限与同等延迟的前提下解决饥饿截断。
2. **在 `select_neural_pool` 第 2 轮仅按 `joint_score` 混排回填而非优先前三主前缀**：
   - 最强理由：实现更简单，表面上只改一行 `p_cap`。
   - 放弃原因：实测单测与真实词网格候选表明，多条弱前缀的次优尾词联合分往往高于主前缀的第 3/4 尾词，混排回填仍会抢光 20 槽导致主前缀第 4 尾词入池失败。

## Consequences

- **收益**：在 `holdout_ninekey`（n=461）上取得纯正净收益（Top1 `365 -> 366`, Top3 `425 -> 427`, Top10 `452 -> 453`；`multi_stroke_2_to_6` Top1 `43/54 -> 44/54`, Top3 `47 -> 49`, `+1 win / 0 loss`），`holdout_26key`（n=617）与既有固定基准零回归。
- **验证**：`cargo test --locked -p msime-engine --lib nine_key::glide`（81/81 通过，含新增 `prune_lattice_beam_prevents_three_tail_words_from_starving_fourth_tail` 与 `multi_stroke_pool_allows_top_prefix_third_and_fourth_tail_words`）、`s4_blind_eval` 4 份冻结集配对对比及 `pnpm run verify-notes` 均通过；详表见 [s4-blind-and-lattice-report.md](../../../../docs/measurements/2026-12-17-ios-glide/s4-blind-and-lattice-report.md)。
