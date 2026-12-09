# Agent Note: 九键滑行无损束定界提速与长单字防双字误抢

Status: implemented

## Problem

在完成 [九键滑行引擎 Gboard 超越级升级](./2026-12-05-glide-gboard-surpass-engine-upgrade.md) 与 [尾键回勾与拼音边缘渐隐修复](../bug-fix/2026-12-07-nine-key-glide-end-bounce-and-spelling-edge-fade.md) 后，对 284 条移动端真实九键滑行轨迹与 7 维合成评测 `ninekey_glide_eval` 做全链路审计，暴露出两项明确短板：

1. **超长笔画 CPU 长尾延迟突破 16 ms 帧预算**：284 条真机轨迹整笔总耗时 `p50 = 6.27 ms`、`p95 = 38.83 ms`（含首笔冷启动 `max = 62.06 ms`），合成长词 `long/center` 提交耗时 `p50 = 22.49 ms / p95 = 30.69 ms`、`long/cut` `p95 = 32.55 ms`。分阶段打点显示 76% 的长尾来自无界音节束搜索（`beam_search` 单项 `p95 = 29.62 ms / max = 42.59 ms`）：
   - `NineKeyDecoder::match_syllable` 与 `score_collapsed_path_dp_bounded` 均未接入分支定界上界，也未利用前缀和 `lines` 的单调性在内外层循环早退；
   - `beam_search` 在前 3 步未产生成词前始终保持 `step_ceiling = INFINITY`，即便 `MSGL` v3 整词直评（`lexicon_hits`）在 3–6 ms 内已给出高质量参考代价，仍放任全表音节无界展开；
   - `score_collapsed_path_dual` 计算 `dp_bound` 与 `shape_budget` 时未扣除 `ShapeContext::score_keys` 的严格常数下界 `s_min = SHAPE_BASE_BIAS + klen * LEX_KEY_STEP_COST`，导致大量注定超界的路径仍跑完 `unvisited_pen`、重采样与带状 DTW。
2. **5–6 键长单字滑行被 7 键双字词借结构加分误抢**：30 条真机单字轨迹中，6 条干净的 6 键长单字（`zhuang`/`shuang`/`chuang` 类）纯几何领先 7 键双字词 `0.28–1.01` 分，却因中文合法单音节最长只有 6 键（`best_single_from_len[7] == INFINITY`），让 7 键双字词照样触发 `exceeds_single_span`（`+1.22/+1.05`）或 `collapsed_len >= 7`（`+0.90/+0.85`）高额结构加分，进而把长单字压出首位并把同音字挤到第 12–21 位。

## Decision

全部改动保持在 `crates/engine/src/nine_key/{glide.rs, glide_lexicon.rs}` 内部，不新增或修改任何 C ABI 符号，也不改动任何默认用户偏好。

### 1. 数学无损分支定界（`beam_search` + `lexicon_v3`）

- **`NineKeyDecoder::match_syllable` 接入 `max_delta: f32` 严格上界**：
  - 按 `dp_ceiling = max_delta + bonus_slack - SYLLABLE_COST`（保留 `START_REPEAT_LOOP_BONUS` 与 `END_REPEAT_LOOP_BONUS` 的保守余量，防止在扣除重键奖励前误剪）约束起跳与每步转移；
  - 将 `NineKeyDecoder::lines` 升为 `pub(super)`，外层扫描目标采样点 `t` 时依据 `run_min + (line[t - 1] - line_at_max_prev) >= dp_ceiling` 单调 `break`；内层倒序遍历 `prev_t < t` 并维护 `prefix_min_dp`，在 `prefix_min_dp[j] + align_t + (line_tm1 - line[prev_t]) >= best` 时无损 `break`；
  - 扣除重键奖励后仅保留 `final_cost < max_delta` 的转移项，严格履行上界契约。
- **`beam_search` 步内固定上界预热**：
  - 当 `lexicon_hits.len() >= 4` 时，在每步遍历 `state_groups` **之前**用 `min_lex_geom + 7.0` 预热该步固定 `step_ceiling`（不随组遍历动态收紧，守住既有确定性顺序不变量），并向 `match_syllable` 传入 `max_delta = live_ceiling - min_group_cost`。
- **`lexicon_v3` 双通道无损定界收紧**：
  - `score_collapsed_path_dp_bounded` 同步接入相同的 `lines` 外层单调 `break`、内层倒序 `prefix_min_dp` 早退与末步直取 `last_sample`；
  - `score_collapsed_path_dual` 以 `s_min = SHAPE_BASE_BIAS + klen * LEX_KEY_STEP_COST` 为严格下界收紧 `dp_bound` 与 `DpOutcome::Exact(t)` 下的融合 `shape_budget`，当 `shape_budget <= s_min` 时直接跳过 `ShapeContext::score_keys`；
  - `ShapeContext::score_keys` 在 `unvisited_pen` 循环前后加入 `base_floor >= max_cost` 与累积超界早退。

### 2. 长单字竞争下抑制多音节结构加分

- 在 `glide_lexicon.rs` 抽出共用函数 `nine_key_phrase_bonus`，统一 `score_sequence_dictionary`（假设入池层）与 `rank_joint_nine_key_candidates`（联合候选排序层）的结构加分口径；
- 当 `syl_n >= 2 && collapsed_len >= 6 && best_single_from_len[5].is_finite() && item_geom > best_single_geom + 0.10` 时，`nine_key_phrase_bonus` 直接返回 `0.0`：
  - 仅在候选池已存在 5–6 键合法单音节且该多音节词纯几何明显落后于最优单音节时生效，禁止其借「中文无 7 键单音节」骗取 `exceeds_single_span` 或 `collapsed_len >= 7` 加分，改由纯几何代价与真实词频公平竞争；
  - 多音节词几何本身占优（`item_geom <= best_single_geom + 0.10`）或短轨迹无 5–6 键单音节竞争（如 `2634` 对 `234` 切角单字）时，行为保持完全不变。

## Benchmarks

全部离线指标均在相同词库资源（`EngineResources`）下以 `--release` 复测（零学习、隐私安全聚合统计，不包含任何用户输入文本）：

| 评测集 / 指标 | 优化前（基线） | 优化后 | 变化 |
|---|---:|---:|---:|
| 真机 284 笔 `ninekey_trace_replay` `p50` | 6.27 ms | **3.43 ms** | **-45.3%** |
| 真机 284 笔 `ninekey_trace_replay` `p95` | 38.83 ms | **9.61 ms** | **-75.3%** |
| 真机分阶段 `beam_search` `p95` / `max` | 29.62 / 42.59 ms | **4.84 / 8.87 ms** | **-83.7% / -79.2%** |
| 真机分阶段 `lexicon_v3` `p95` / `max` | 6.90 / 12.09 ms | **4.01 / 7.80 ms** | **-41.9% / -35.5%** |
| 真机 284 笔 `Top1 / Top3 / Top10` | 184 / 224 / 244 (85.9%) | **184 / 224 / 250 (88.0%)** | **Top10 +6 / -0** |
| 真机 30 笔单字 `Top10` / 首位单字领跑 | 13/30 (43.3%) / 18/30 | **19/30 (63.3%) / 24/30** | **+6 (+20.0 pp)** |
| 合成 `daily/center` commit `p50 / p95` | 5.17 / 16.71 ms | **3.35 / 7.48 ms** | **-35.2% / -55.2%** |
| 合成 `daily/center` preview `p50 / p95` | 2.52 / 5.28 ms | **1.81 / 3.08 ms** | **-28.2% / -41.7%** |
| 合成 `long/center` commit `p50 / p95` | 22.49 / 30.69 ms | **7.07 / 13.03 ms** | **-68.6% / -57.5%** |
| 合成 `long/cut` commit `p50 / p95` | 15.41 / 32.55 ms | **8.82 / 13.47 ms** | **-42.8% / -58.6%** |
| 合成 `context/24` commit `p50 / p95` | 11.30 / 22.93 ms | **8.13 / 12.02 ms** | **-28.1% / -47.6%** |
| 合成 `multi-stroke/16` last-stroke `p95` | 11.14 ms | **8.29 ms** | **-25.6%** |
| 合成 `single/cut_offset` `SingleTop1` | 43/48 (89.6%) | **44/48 (91.7%)** | **+1** |
| 合成其余 7 维全项准确率（`daily`/`long`/`context`/`multi`/`fuzzy`/`en-*`） | 见基线 | **100% 持平** | **0 回归** |

单测覆盖：
- `cargo test -p msime-engine --lib nine_key::glide`：56/56 通过（含新增无损定界等价性单测与长单字防误抢单测）；
- `cargo test -p msime-input-runtime --lib`：481/481 通过；
- `cargo check -p msime-host-api`：通过。

## Alternatives considered

1. **将 2–3 键短单字的 `reading_leads` 上限 `lead_cap` 从 `8` 降至 `5`**：
   - 最强理由：看似能提前释放首读音第 2–4 号高频同音单字，把处于第 10–11 位的短单字拉进 Top10。
   - 放弃原因：实测 30 条真机单字排布发现，2 键单字处于第 10–11 位的目标本身是首读音第 4 号同音字，且几何竞争池中实际仅有 4 组读音进入 `reading_leads`（外加 1 个英文混滑槽），`lead_cap = 5` 与 `8` 结果零差异，硬压读音多样性反而可能损及多读音同路径短单字的首屏召回，故保持原值 `8`。
2. **仅把 `long_single_competing` 下的 `collapsed_len` 封顶在 `6`（保留 `0.24/0.48` 残余加分）而非归零**：
   - 最强理由：改动更温和，仍保留少量双字词倾斜。
   - 放弃原因：实测仍有 2 条 6 键单字在纯几何领先 `0.28–0.29` 的情况下被残余 `0.24` 加分反超 `0.16`，且 6 条单字的同音字仍因双字词夹塞停在 `#11–#12`；彻底归零后 6 条全部夺回首位并进入 `#9–#10`，同时 7 维合成评测与真机 2/3/4+ 字集全部零回归。
3. **放宽 `SECONDARY_SCORE_MARGIN`（从 `2.2` 提至 `3.6+`）或关闭 `jnt == 0` 时的 `push_glide_digits -> refresh()` 回退**：
   - 最强理由：可强行把 3 条严重偏航单字轨迹（几何落后 2 字词 `+0.66..+1.38`、总分落后 `+2.84..+3.57`）塞入 `joint`，或削掉 7 条词库外组合长词的 8–18 ms `refresh()` 尾刺。
   - 放弃原因：大幅放宽 `SECONDARY_SCORE_MARGIN` 会将大量劣质多字噪音拉入正常双字词竞争池并拖慢查库；而词库外 4 字组合词（如 `long/center` 中的合成词）依赖 `refresh()` 网格拼词兜底，二者均不可取。

## Consequences

- **收益**：真机九键滑行延迟 `p95` 从 `38.83 ms` 压至 `9.61 ms`（稳入 16 ms 60 fps 帧预算），3–4 字合成长词 `p95` 全面降至 `13–13.5 ms`；长单字滑行不再被多蹭 1 键的双字词劫持，真机单字 `Top10` 提升 20.0 个百分点且全维度零回归。
- **代价与约束**：`NineKeyDecoder::match_syllable` 依赖 `dp_ceiling` 与 `START/END_REPEAT_LOOP_BONUS` 的保守余量、`score_collapsed_path_dual` 依赖 `ShapeContext::score_keys` 非负常数下界 `s_min`；未来若新增**负值**奖励项进入上述两条几何打分路径，必须同步把最大负值幅度补入对应的 `bonus_slack` 或下界常量（已由新增无损等价单测守卫）。
- **验证边界**：本次已通过 Rust 单元测试、284 条真机离线回放与 7 维合成评测；尚未打包安装到真机 `RCe2027` 做端到端手感复验。
