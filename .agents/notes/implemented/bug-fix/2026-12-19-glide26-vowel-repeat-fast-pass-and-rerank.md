# Agent Note: 26 键全拼滑行元音重复、共线高速过键与次选低频插队修复

Status: implemented

## Problem

在第二批 65 笔日常快滑真机轨迹（`sid=60..124`）及第一批 59 笔对照轨迹（`sid=1..59`）的离线复盘中，发现三类高频且可在本地稳定复现的准确度缺陷：

1. **元音重复被按辅音连字折叠（`#104` `dan → da'an`）**：[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 在词典直评与 SHARK2 形状通道中将所有相邻重复字母统一只收 `BOUNDARY_CONSONANT_REPEAT_COST`（`0.30`），远低于束搜索对元音重复收取的 `LETTER_COST + REPEAT_COST`（`1.40`）。`da'an` 与 `dan` 共用同一条 `d→a→n` 折线且仅贵 `0.30`，叠加音节加成后在零噪声理想轨迹上也会把 `答案` 推到 `单`/`但` 前面。
2. **共线高速直穿键位被双音节词典加成抢走（`#94–#96` `niao → ni'yao/ni'hao`、`#40` `pa → pu'fa`）**：真实人手轨迹在 `n→i→a→o` 的 `i→a` 段飞越 `y`/`h`（时间域相对速度 `2.27–3.43×`），但既有 `populate_speed_profile` 按 0.25 键宽等距重采样计算空间中位数，停顿/慢速段采样极少，导致基准中位数被抬高约 `1.7×`；同时往返轨迹会让 `d <= 1.0` 邻域混入相邻制动点低速采样，且 `score_strict_bounded` 的高速路过罚分封顶过低（`0.56`），无法抵消 `WORD_SYLLABLE_BONUS`（`1.50`）与高频词频差。
3. **跨拼音重排对次选读音首位零词频落差免罚（`#122–#124` `bian'cheng`）**：[rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs) 对 `batch_idx > 0 && within_rank == 0` 强行将 `within_freq_drop` 置 `0.0`，当读音重排借组合子词抬高冷门读音时，权重仅 `26` 的 `必然呈`、`1,996` 的 `不完成` 零惩罚插到权重 `374,468` 的 `编程` 前面；尾部极低频词（如权重 `99` 的 `辨证`、`5` 的 `辨正`）也易污染前排并挤占 12 槽神经 LM 池。

## Decision

1. **区分元音重复与音节边界同辅音（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 新增 `chinese_repeat_cost`：同辅音连字（如 `dian'nao`、`jin'nian`）维持 `BOUNDARY_CONSONANT_REPEAT_COST`（`0.30`）；
   - 元音重复（如 `da'an` 的 `aa`）若在 `raw_dwell_points`（不受折返拐角制动抑制的原始主动停留点）或 `pause_anchors` 半径 `0.75` 键宽内存在停顿，收 `LETTER_COST`（`0.55`），否则与束搜索对齐收 `LETTER_COST + REPEAT_COST`（`1.40`）；
   - 同步纳入 `score_pinyin_dual_bounded` 的 `shape_floor` 与 `eval_shape_template_bounded` 的 `base_lb`，保持有界/无界等价性。
2. **独立时间加权高速直线过键通道与伪拆音节去加成（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
   - 保持 [geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs) 既有空间中位数逻辑不动，避免干扰 `slow_valley` 与拐角切弯回归；
   - 在 `GlideMatcher` 中单独依据原始采样时间序列计算时间加权中位速度与各字母**最贴近非端点采样点**的直线高速罚分 `key_min_fast_pass`（系数 `0.85`、直线度衰减至 `0.35`），避免 `n→i→a→o` 往返路径互相污染；
   - 新增 `collinear_fast_pass_onset_count` 并经 `GlideRankOptions::collinear_fast_pass_onsets` 接入全拼词典重排：对 `k >= 2` 整词中高共线（`cos >= 0.72`）且仅被高速直线掠过的非首音节首字母，撤销其 `WORD_SYLLABLE_BONUS` 并附加 `0.50` 惩罚（不影响单音节声母与减速/拐弯双字词）。
3. **跨拼音重排次选低频护栏与锚点封顶（[rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs)）**：
   - 过滤 `batch_idx > 0 && within_rank > 0` 且未置顶、同时满足 `ln_w < 6.0`（权重 `< 400`）且低于该读音自身锚点超过 `4.0` 的极低频尾部噪音；
   - 计算 `primary_anchor_ln` 时封顶至 `13.5`（避免 `就是` 等千万级功能词拉高基准误伤 `局势`/`居室`），并按 `SECONDARY_CROSS_FREQ_DEADZONE = 2.5` 与长词字数台阶 `1.2 * char_diff` 计算次选读音（含首位）的跨读音低频赤字；次选首位非词典合成行收取全额 `lattice_fallback_penalty`。

## Alternatives considered

1. **直接调低全局 `WORD_SYLLABLE_BONUS`（`1.5 → 0.8`）**：
   - 最强理由：改动仅一行，可同时减弱 `da'an`、`ni'yao`、`pu'fa` 对单音节的压制。
   - 放弃原因：会系统性削弱所有正常多音节双/三字词相对高频单字的优势，导致日常快滑中真实长词召回整体退化。
2. **在 `populate_speed_profile` 中全局改用时间加权中位数**：
   - 最强理由：复用现有速度字段，不必在 `GlideMatcher` 中额外投影 `time_rel_speeds`。
   - 放弃原因：实测会使 `slow_valley` 相对速度基线偏离既有 `0.62` 门槛（导致 `speed_profile_stays_neutral_on_constant_speed_and_flags_deliberate_slow_valley` 失败），并在强切角弯道外直线段误加对齐罚分（`weilai` 从 `< 7.0` 升至 `8.62`）。独立通道可保持既有几何行为零回归。
3. **在 `key_min_fast_pass` 中使用 `d <= 1.0` 或 `d <= 0.50` 邻域最小值**：
   - 最强理由：可防止单次抖动误触发高速惩罚。
   - 放弃原因：在 `n→i→a→o` 这类往返轨迹中，`i→a` 飞越与 `a→o` 慢速返回均擦过 `y` 边缘，邻域最小值恒被返回段清零而失效；改为最贴近单点后 `#95` 与 `#96` 立即翻盘。

## Consequences

- **单元测试**：`cargo test -p msime-engine glide` `213 passed; 0 failed`（含 `lexicon_equivalence`、`preview_equivalence` 及新增 `vowel_repeat_daan_costs_more_than_dan_without_pause_but_consonant_repeat_stays_cheap`、`fast_collinear_pass_through_rejects_niyao_nihao_and_pufa`、`rare_secondary_reading_does_not_outrank_high_freq_primary_homophone`）。
- **合成基准 `glide26_eval`**：5 个集合（`daily` 5 档、`long`、`context/24`、`multi-stroke/16`、`bilingual-en/16`）全部持平零回归，`daily/center preview p50/p95` 从 `1.81/4.32 ms` 降至 `1.59/3.57 ms`。
- **124 笔真机实录严格 A/B（精简词典 + 无 ONNX）**：共 28 处变化，核心修复包括 `#104 dan`（`[但,答案,单] → [但,单,答案]`）、`#95 shi'niao`（`shi'niyao → shi'niao`）、`#96 niao`（`niyao → niao`）、`#94`（`屎尿` 升至第 2）、`#21/#24`（`wozai'jida → wozai'jia`）、`#112`（维持 `[就是,局势,居室]` 零回归）、`#122–#124`（维持 `[变成,编程,编成]` 零回归），并消除 `#18`/`#66`/`#69`/`#100`/`#116` 中的多余异词。已知边界：`#59` 极快滑 `jiandan` 时因 `n→d→a` 相对速度达 `2.27×` 退至第 2（`jiaban` 居首）；`#40` 在精简词典下仍为 `qu'pusa`，需结合真机万象词库与 ONNX 复验。
