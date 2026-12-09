# Agent Note: 修复九键多笔滑行跨边界过切与标点断句上文污染

Status: implemented

## Problem

在真机 `RCe2027` 采集的 358 笔七合一九键滑行轨迹（含 46 条 2–4 笔多笔连滑链）中，3 条全部放弃清空链（`Chains 32–34`）及 `Chain 35 / 40` 暴露出完全同型的多笔过切现象：首笔 4 键单独滑出时正常命中 1 音节单字，但续滑第 2、3 笔后，候选字数被拉长至 3–5 字，把正确 3 字候选挤出前排。

通过隐私安全的离线「关 LM / 开真机小模型（空上文）/ 开真机小模型（带标点无关上文）」三组对照诊断与纯数值分项拆解，精准定位到三个叠加根因：

1. **标点/换行断句后的无关前文直接送入滑行神经 LM（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)）**：
   - `Session::set_rescoring_context` 原样保留光标前文本（含 `，。！？；\n` 与中文后空格）。用户在备忘录/聊天框输入标点或换行新起一句时，`score_neural_penalties` 仍把前一句无关内容判定为 `has_context = true`：
     - 单笔在标点后误触发高权重贝叶斯 PMI，把无语境关联的双字词顶到单字之前；
     - 多笔 2 字短句（`leader_chars <= 2`）绕过 `!has_context` 的 `0.32` 轻权重保护，直接吃满 `1.35` 权重。
   - 在 46 条真机多笔链上，仅加入一段常见标点结尾的无关上文，就导致 Top1 从 `51.2%` 暴跌至 `37.2%`（`-14.0%`）、Top3 从 `72.1%` 跌至 `60.5%`、首候选过切数放大 5 倍（`1 → 5`）。
2. **多笔空上文逐字均值 `S(w)/N` 存在句首 BOS 长度摊薄偏置（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)）**：
   - 空上文起句时首字承受约 `-6.5 ~ -7.5` 的高额 BOS 无条件惊奇度，后续词内字仅约 `-2.5 ~ -3.0`。逐字平均把额外 BOS 代价 `-B` 按 `1/N` 摊薄，天然给更长字数候选白送 `B*(1/N1 - 1/N2)` 的免费增益（`3→4` 字白赚 ~`0.3` nat/字），即便纯词网格无过切，接入 ONNX LM 后仍把 3 字句翻成 4 字句。
3. **词网格单笔内对「同折叠路径 + 隐藏重键拆长」的双字词缺少几何护栏（[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)）**：
   - `Chain 32` 末笔纯数值表显示，抢跑的 4 字候选与干净 3 字首位共享同一折叠键路径，仅在首笔靠隐藏重键多插 1 键把单字拆成超高频双字词（几何代价落后精确 `+0.320`），但在词网格仍拿到 `phrase_bonus` 且未受隐藏重键过切约束，进神经 LM 后借超高频双字词的逐字均值反超干净 3 字首位。

## Decision

全部改动收敛在 [glide_lm.rs](../../../../crates/engine/src/glide_lm.rs) 与 [glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs) 两个引擎模块内，零 C ABI 变更、零出厂默认值变更：

1. **提取当前从句有效上文 `effective_glide_lm_context`（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)）**：
   - 截取最后一个句末/分句标点或换行（`。！？；，、：…\n\r.!?;,:`）之后的文本作为当前从句上文；若原串以非 ASCII 字符紧跟空白结尾同样视作新起段返回空串。
   - 句内连续上文（如「把你的收货」「晚上想吃」）100% 原样保留；前一句带标点文本（如「第一条。把你的收货」）自动只留当前从句「把你的收货」；标点或换行后直接归空，恢复单笔静默与多笔 2 字短句轻权重护栏。
2. **多笔空上文精确加性 BOS 去偏（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)）**：
   - 当 `is_multi_stroke && !has_context` 时，对每条候选逐字均值补回 `+MULTI_STROKE_BOS_DEBIAS / n_chars`（`MULTI_STROKE_BOS_DEBIAS = 3.5`）。
   - 该变换是 `-B/N` 稀释项的精确逆运算：对同字数候选零影响，在 `2→3` 与 `3→4` 字上精准抵消 BOS 长度偏置，而在 `4→5` 字上自然衰减 40%，不伤害高流畅度长整句。
3. **单笔内隐藏重键过切几何护栏 `single_stroke_phrase_terms`（[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)）**：
   - 当单段边（`span_len == 1, syl_n >= 2`）未真实跨越更长折叠键长（`!single_span_exceeds`）且同笔已有合法单音节纯几何领先 `> 0.15` 时，取消多音节 `phrase_bonus`；
   - 若该多音节边还包含隐藏重键（`collapsed_len < raw_digit_len`）且同折叠长度单音节几何领先 `> 0.15`，额外施加 `HIDDEN_REPEAT_OVER_SPLIT_PENALTY = 0.58`，抑制同路径隐藏重键高频双字词在多笔连滑中劫持干净单字，同时不影响无隐藏重键的跨键双字词（如 `wo'men 9636` 对 `wen 936`）与跨段整词边（`span_len >= 2`）。

## Verification

- `cargo test -p msime-engine --lib glide_lm`：**9/9 通过**（新增 `effective_glide_lm_context_strips_clause_and_sentence_boundaries`、`score_neural_penalties_debiases_multi_stroke_bos_length_dilution`、`score_neural_penalties_treats_punctuation_ended_context_as_empty`）。
- `cargo test -p msime-engine --lib nine_key::glide`：**55/55 通过**（新增 `single_stroke_hidden_repeat_over_split_guard_penalizes_only_inferior_hidden_repeat`）。
- `cargo test -p msime-engine --lib session::glide`：**7/7 通过**。
- 46 条真机多笔链离线对照（`rerank-model-small`，零词面聚合统计）：
  - 空上文：Top1 `22/43 (51.2%) -> 24/43 (55.8%, +4.6%)`，Top3 `31/43 (72.1%) -> 33/43 (76.7%, +4.6%)`，Top10 `33/43 (76.7%) -> 35/43 (81.4%, +4.7%)`，`oversplit` `1 -> 0`，`Chains 32–34` 末笔前五全部恢复干净 3 字；
  - 带标点无关上文：Top1 `16/43 (37.2%) -> 24/43 (55.8%, +18.6%)`，Top3 `26/43 (60.5%) -> 33/43 (76.7%, +16.2%)`，`oversplit` `5 -> 0`。
- ONNX 离线基准（`rerank-model-small`）：
  - `glide26_onnx_eval`：`daily 47/48`、`context/24 23/24`、`multi-stroke/16 16/16 (100.0%)` 全部零回归；
  - `ninekey_glide_onnx_eval`：`daily 38/48`、`context/24 Top1 23/24 (95.8%) / Top3 24/24 (100.0%)` 零回归，`multi-stroke/16 Top1 13/16 / Top3 15/16 (93.8%)`（未合入 Audit C 跨段下界锚定的 `main` 上仅「点一份外卖」居 Top-2，合入 Audit C 后一起验收）。
- `pnpm run verify-notes`：通过。

## Alternatives considered

1. **在 `score_neural_penalties` 用幂律长度缩放 `mean_lp * (N / ref_len)^α`（Google NMT 风格 `S(w)/N^γ`）替代加性 BOS 去偏**：
   - 最强理由：单一连续参数即可跨所有句长抑制偏长偏好。
   - 放弃原因：实测扫描 `α ∈ [0.28, 0.85]` 显示，直到 `α = 0.70` 才足以翻回 `Chains 32–34`，但高幂律指数会按 `|mean_lp|` 等比例重罚 4→5 字真实长整句，先将「点一份外卖」推落第 2，到 `0.85` 连「找我们老师」也受波及；而加性 `+B/N` 精确对应句首 BOS 一次性成本，配合词网格单笔隐藏重键护栏，可把惩罚严格限定在几何劣势的隐藏重键过切边上。
2. **在多笔连滑时把首笔（`pos == 0`）直接锁死为单笔首候选音节，不允许回溯重切**：
   - 最强理由：可一劳永逸杜绝首笔单字被后续笔段改写。
   - 放弃原因：会破坏多笔词网格的核心跨笔纠错能力（如首笔误判后靠后半句语境回溯修正「我想爱报废 → 我想吃草莓」「普遍是买水果 → 去超市买水果」）；仅对同路径几何明显落后的隐藏重键拆词加护栏，既止住过切又保留全部跨笔纠错收益。

## Consequences

- **收益**：彻底消除标点/换行断句后无关前文对单笔与多笔滑行 LM 的污染，并在不损跨笔整词回溯与 26 键 100% 多笔准确率的前提下，将真机 46 条多笔链的过切率压至 0、真实场景多笔 Top1 提升 +18.6%。
- **验证边界**：本地引擎单测、ONNX 离线基准与 46 条真机轨迹离线回放已全部通过；待与 Audit C 及其余分支合入九合一真机包后核对「点一份外卖」与真机实测手感。
