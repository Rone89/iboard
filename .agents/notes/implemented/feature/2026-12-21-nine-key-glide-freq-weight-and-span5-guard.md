# Agent Note: 九键 P3 首轮单因素消融与 5 键跨度护栏补齐

Status: implemented

## Problem

在完成 26 键与 iOS 模拟器验收后，对九键开发集 `dev_ninekey.jsonl`（ONNX `8x448`，`126/153`）与 `ninekey_glide_eval` 进行诊断，确认：

1. `score_nine_key_v3_index` 在全部 694 次评估中 `timed_out=true` 为 **0 次**；`dev_ninekey.jsonl` 唯一 `recall_miss`（`dnk_0087` `zi'han → 子涵`）的折叠路径 `94426` 已以 `g=0.71` 进入池内，落榜源自同路径高频词拥挤（`小/先/一般/找/直播/细胞`）。
2. `ninekey_glide_eval` 中 `daily/cut` 的 `滑行`（`g=3.36`）输给加键词 `观众`（`g=4.46`）、`姐姐`（`g=2.06`）输给漏键词 `结合`（`g=2.59`），`single/cut` 的 `zheng/正`（`g=2.46`）输给 `这里`（`g=3.08`）。
3. [glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs) 的 `nine_key_phrase_bonus` 已为 `collapsed_len == 4` 收紧 `span_margin = 0.16`、为 `>=6` 键加设 `long_single_competing`，但 `collapsed_len == 5` 仍留着 `0.45` 的宽松跨度容差（4 键单字竞争时，多蹭 1 键的 5 键双字词可借 `exceeds_single_span` 白拿 `+1.22`）。

## Decision

保留既有 `rel_freq` 系数 `0.45` 不动（因单测拦截证实降至 `0.40` 会打破 `ni'hao` 胜出 `nian` 的保护下限），仅在 [glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs) 中补齐 `collapsed_len == 5` 的对称跨度护栏：当 `syl_n == 2 && collapsed_len == 5 && best_single_from_len[4].is_finite()` 时同样收紧 `span_margin = 0.16`，并在单测 `nine_key_phrase_bonus_suppresses_worse_geom_phrase_when_long_single_competes` 中补充对应断言。

## Verification

- **开发集与单因素消融记录（`ninekey_glide_eval` + `dev_ninekey.jsonl`）**：
  - 本次保留的 `SPAN5 = 0.16` 单独验证：`ninekey_glide_eval` 全项持平零退化（`daily 32/32/29/29`、`long 17/15`、`context 18/24`、`multi 10/16`、`fuzzy 6/10`、`single 46/46/44/44`），`dev_ninekey`（ONNX `8x448`）保持 `126/153`（Top-3 `146`、Top-10 `152`）。
  - 另记：组合方案 `SPAN5=0.16 + REL=0.40` 曾在 `ninekey_glide_eval` 获 `+4` Top-1（`daily/cut 29→30`、`single/center & offset 46→47`、`single/cut 44→45`）且在冻结 `holdout_ninekey.jsonl`（`n=461`）唯一一次盲测中为 Top-1 `367/461`（`+0/-0, p=1.0000`）、Top-3 `430→431`，但因 `REL=0.40` 未通过 `nine_key` 单元测试（`ni'hao` vs `nian` 及 `司庆` 阈值断言），已按门禁严格撤回 `REL=0.40`。
- **单元测试**：`cargo test --locked --offline -p msime-engine --lib nine_key` 与 `--lib glide` 全过（含 `de → 33`、分段选音节、学习与撤销）。

## Alternatives considered

- **将 `rel_freq` 系数由 `0.45` 降至 `0.40`（或 `0.30 / 0.25`）**：虽在 `ninekey_glide_eval` 上有 `daily/cut +1~+2` 收益，但 `0.40` 直接导致单测 `nine_key_glide_merges_secondary_same_path_candidates_and_commits_cleanly` 与 `nine_key_preview_glide_matches_commit_top_and_secondary_candidates` 中 `6426 (nian)` 反超 `64426 (ni'hao)`，且 `rank_joint_exempts_supplement_words_from_stale_trie_penalty` 断言失败；`0.30/0.25` 还误伤 `context/24`、`fuzzy/10` 与 `single/cut_offset`，故全部否定。
- **提高九键形状通道 `SHAPE_DIR_SCALE`（`2.8 → 5.0 / 7.0 / 10.0`）**：全部 12 项指标零变化且 `p50` 增加 `+0.16–0.49 ms`（切角争胜主要在 DP 通道），予以否定。
- **放宽 `SHAPE_OUT_OF_REACH_PENALTY`（`0.85 → 0.45 / 0.25`）**：使 `long/cut` 由 `15` 降至 `14`，予以否定。
- **降低 `Unreachable` 步长（`0.35 → 0.22`）或调整 `trie_mix`（`0.75 → 0.50 / 0.35 / 0.00`）**：全部指标零变化，予以否定。
- **调整 `segment_cost` 线段惩罚倍率（`0.7 / 1.3 / 1.6 / 2.0`）**：`1.3+` 严重损伤 `long/cut`（`15 → 14 → 11 → 8`），`0.7` 全面退化，予以否定。

## Consequences

- 消除了 `nine_key_phrase_bonus` 在 5 键双字词跨度护栏上的不对称空缺，同时完整守住 `ni'hao`、`de → 33`、学习与撤销等全部单元测试不变式。
- 后续若要进一步攻克 `daily/cut`（`鸡蛋`/`稍等`/`滑行`/`姐姐`）、`long/cut`（`谷歌邮箱`）与 `multi-stroke/16`（`10/16`），需在**新采集的未见九键样本**上针对跨路径几何与跨笔网格回溯做结构性改进，不再针对已看过的 `holdout_ninekey` 调参。
