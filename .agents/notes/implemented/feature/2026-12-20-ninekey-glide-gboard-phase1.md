# Agent Note: 九键滑行 Phase 1：入网多样性、中段重键驻留特征与起止分偏移混淆学习

Status: implemented

## Problem

在不增加随包模型体积、不改动 C ABI 的约束下，当前九键滑行引擎在三个维度仍有明显结构瓶颈：

1. **多笔词网格入网偏窄与个人低频跨笔整词被权重下界吞没**：`MAX_OPTIONS_PER_STROKE` 为 12，且第一轮入网未限制同一首音节的槽位占用，单一高频首音节的多种尾变体容易挤掉其他首音节读音；跨段整词权重下界 `CROSS_SPAN_WEIGHT_FLOOR`（`220_000.0`）抬高基线后，用户已确认过的低频定制词/专名缺少针对性补偿。
2. **中段同键重键缺少连续驻留证据建模**：`match_syllable` 对音节起止端已有 `START_REPEAT_LOOP_BONUS` 与 `END_REPEAT_LOOP_BONUS`，但音节内或音节边界的中段重键（如 `shi = 744`、`ni|hao = 64|426`）仅做布尔 `dwell/slow` 去罚，未能将真实驻留强度连续折算为温和加权。
3. **拇指偏移未区分起止与途经角色，且纠错反馈收敛偏慢**：`NineKeyGlideCalibrator` 仅维护每键单一偏移，但真机起手/收尾触点与中段掠过触点的漂移方向经常不同；用户从候选栏主动纠错（`selected_word != stroke.top_word`）时只按通用词面计 `+1`，同一折叠轨迹上的混淆词对需要多次确认才能翻转。

## Decision

本次 Phase 1 改动全部收敛在 `crates/engine/src/nine_key/` 纯 Rust 模块中，保持向后兼容与可逆：

1. **分层入网多样性与个人跨笔低频护栏**（`crates/engine/src/nine_key/glide_lattice.rs`）：
   - `MAX_OPTIONS_PER_STROKE` 从 `12` 提升至 `14`，新增 `MAX_OPTIONS_PER_FIRST_SYLLABLE = 3`。
   - 第一轮入网在保留 `3+` 音节 `4` 槽上限的同时，按 `is_long = syl_n >= 3` 对短音节（1–2）与长音节（3+）**分层**限制同一首音节最多占 `3` 槽；不足 `14` 槽时从延后池顺序补齐，避免长噪声耗尽同首音节短真词配额。
   - `decode_multi_stroke_lattice` 使用 `word_bonus_for_path(&collapsed, &row.value)` 替代 `word_bonus`；当 `span_len >= 2`、已有个人加分（`base > 0.0`）且 `row.weight < CROSS_SPAN_WEIGHT_FLOOR` 时，叠加封顶 `<= 0.65` 的温和补偿（`ln(CROSS_SPAN_WEIGHT_FLOOR / weight) * 0.25`），不对未学过的低频偶合词放水。

2. **中段重键连续驻留特征**（`crates/engine/src/nine_key/glide.rs`）：
   - `DigitSyllable` 新增 `repeat_key_mask: u8`（记录音节内相邻同键重复的键位掩码），`NineKeyDecoder` 新增 `key_mid_repeat_evidence: [f32; 8]`，新增 `MID_REPEAT_DWELL_BONUS = 0.28`。
   - `key_mid_repeat_evidence` 在中段（`i > 1 && i + 2 < count`）且 `cell_d <= 0.45` 时仅响应真实物理停留 `s.dwell`（`>= 115ms` → `1.0`）与深度急减速 `s.slow`（`<= 30%` 中位速度持续 `55..115ms` → `0.75..=0.90`）；无时间戳或匀速轨迹严格为 `0.0`。
   - `match_syllable` 将该证据用于音节边界同键续接与音节内非起止重键；与 `END_REPEAT_LOOP_BONUS` 严格互斥（防双重加分），并同步把 `boundary_repeat_bonus` 与 `end_repeat_slack.max(intra_mid_repeat_bonus)` 纳入 `dp_ceiling` 松弛量，保持分支定界与无剪枝 DP 数学等价。

3. **起止/途经分偏移与同轨迹混淆学习**（`crates/engine/src/nine_key/glide_adapt.rs`、`crates/engine/src/nine_key/glide.rs`）：
   - `NineKeyOrientationCalibration` 与 `NineKeyGlideCalibrator` 新增带 `#[serde(default)]` 的 `endpoint_offsets`/`endpoint_counts`/`mid_offsets`/`mid_counts`（兼容旧版 JSON），提供 `apply_role_centers_for_posture`（返回类型别名 `RoleKeyCenters`）。
   - `NineKeyDecoder::new` 接收 `endpoint_centers` 与 `mid_centers`：起止共模平移、`i == 0 || i == last` 对齐、`start_mask`/`end_mask` 及 `end_center` 使用 `endpoint_centers`；中段采样、`reach`、`key_paused_mask`、`key_mid_repeat_evidence`、`iso_centers` 与 `lines` 使用 `mid_centers`；整词 `ShapeContext` 仍保留合并偏移后的 `centers`。
   - 新增 `path_word_counts`（键格式 `"{collapsed_keys}:{word}"`，上限 `512`）与 `word_bonus_for_path`（合并通用与定向加分并封顶）：当 `selected_word != stroke.top_word`（用户显式纠错）时定向权重 `+2`，普通确认 `+1`。
   - `StrokeUndo` 记录 `path_word_key`、`previous_path_word_count`、`evicted_path_word`，保障 `undo_confirmed_stroke` 完全无损回退。
   - `glide.rs` 三处 `cal.word_bonus` 调用点统一切换为 `cal.word_bonus_for_path`。

## 离线 A/B 实测数据

基于 `Rone89/iboard:main`（`24d7302471`）与 `target/ios/rerank-model-small` 在本机 macOS 执行对比：

- `dev_ninekey.jsonl`（`n=153`）：Top1 `127/153 (83.01%)` → `127/153 (83.01%)`（`+0/-0`），Top3 `146 → 146`，`p50 2.65ms → 2.86ms`、`p95 5.87ms → 6.21ms`（`final` 评估期间并行执行了 `cargo test/clippy`）。
- `holdout_ninekey.jsonl`（`n=461`）：Top1 `367/461 (79.61%)` → `367/461 (79.61%)`（`+0/-0`），Top3 `429 → 429`，`p50 2.45ms → 2.71ms`、`p95 6.21ms → 6.78ms`。
- `ninekey_glide_onnx_eval`：
  - `daily/center`：Top1 `32/48 (66.7%)`、Top3 `43/48 (89.6%)`、Top10 `47/48 (97.9%)`，`errors=0`（零回退）。
  - `context/24 primed`：Top1 `23/24 (95.8%)`、Top3 `24/24`、Top10 `24/24`（零回退）。
  - `multi-stroke/16`：Top1 `12/16 (75.0%)`、Top3 `14/16`、Top10 `14/16`，`pop-undo=16/16`（零回退）。
  - `confirm`（个人纠错收敛）：`round=1` `36/48 → 44/48`（`+8`），`round=2` `42/48 → 47/48`（`+5`），`round=3` `44/48 → 48/48`（`100%`），`round=4` `45/48 → 48/48`（`100%`）。
  - `undo`（无损撤回）：4 轮全部严格回到 `32/48`。
  - `retry`：`recovered=9/16`、`top2=12/16`（与基线一致）。

## Alternatives considered

1. **用 `slow_valley`（相对速度谷）与连续 `rel_speed < 0.65`（后收紧至 `< 0.45`）慢速段驱动 `key_mid_repeat_evidence`**：
   - 最强理由：即使用户没有停够 `115ms` 物理 `dwell`，也能捕捉中段有意识的轻度放慢，从而在首轮 `ninekey_glide_onnx_eval` 中让 `multi-stroke/16` 从 `12/16` 升至 `13/16`（「我想吃草莓」命中）。
   - 放弃原因：宽扁九键（`80×49pt`）下短边（如 `6→3`、`3→2`）与长斜边（如 `6→4`、`4→3`）的物理长度悬殊，每段近似等时滑行即可产生 `0.48–0.55` 的相对速度比。实测该方案在旧回归单测 `nine_key_glide_does_not_hallucinate_extra_syllables_for_two_syllable_strokes` 中将 `64326`（米饭）误判为 `64333226`（你的答案），并在第一版还导致 `2634`（保底）被 `226|634`（草莓）抢跑；「我想吃草莓」在试跑中的增益也证实来自短边速度差误偏置而非真正停顿。因此收敛为仅响应真实物理停留 `s.dwell` 与深度急减速 `s.slow`。

2. **将 1–2 音节与 3+ 音节合并共享 `MAX_OPTIONS_PER_FIRST_SYLLABLE = 3` 计数**：
   - 最强理由：数据结构更简单，只需一张 `HashMap`。
   - 放弃原因：当输入中排在前排的是 3+ 音节噪声（如单测里的 `yi'de'f0..f9`）时，它们会率先占满首音节 `yi` 的 `3` 个槽位，把双音节真词 `yi'fen` 挤出前 6 槽，直接破坏 `build_stroke_segment_caps_long_syllable_noise_to_preserve_short_options`。改为短/长分层计数后，既防止长噪声挤占短真词配额，又保持同层内首音节多样性。

## Consequences

- **收益**：
  - 个人显式纠错 1 次即可覆盖大多数高频混淆词对（`confirm` 第 1 轮 `+8`、第 3 轮达 `100%`），且 `undo` 完整可逆；
  - 静态盲测（`dev_ninekey`/`holdout_ninekey`）与 `ninekey_glide_onnx_eval` 零回退，零模型增量，零 C ABI 变更；
  - 起止与途经偏移解耦后，为后续真机长周期采集与 Phase 2 调优奠定干净的数据结构。
- **代价与后续边界**：
  - `MAX_OPTIONS_PER_STROKE` 从 `12` 增至 `14`，单笔网格展开略微增多，在无并发争抢环境下需持续盯住真机 `p95` 尾延迟；
  - `key_mid_repeat_evidence` 目前只对真实 `s.dwell`/`s.slow` 触发，离线合成数据集无物理长驻留，其正向增益需待真机实滑日志验收。
