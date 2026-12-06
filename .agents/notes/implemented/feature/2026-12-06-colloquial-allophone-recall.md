# Agent Note: 口语合音词条的标准读音兼容召回与九键搭配整句可比分对齐

Status: implemented

## Problem

在[轻声助词加分只对非首音节生效并排除「着」](../bug-fix/2026-12-06-function-word-bonus-scope.md)修掉 `着不去` 反超后，九键输入 `9432878`（哪怕已锁定首音节 `[zhe]`，余下 `2878`）候选栏依次为「1. 这不如 | 2. 这不算 | 3. 这不去」——尚未打完的四字前缀补全词「这不算」（`zhe'bu'suan`，8906）排在完整匹配当前 7 位按键的日常短语「这不去」之前。

根因在词库收录形态与九键来源分档的交互：

1. **口语合音词条与标准读音键脱节**。`msime-pinyin.db` 构建自自动注音语料，大量高频日常短语仅收录在口语合音键下——如 `zhei'bu'qu`「这不去」（1656）、`zhei'li'mei`「这里没」（4232）、`zhei'da'an`「这答案」（4140）、`zhei'de'kan`「这得看」（3864）、`song'shei`「送谁」（2760）、`shei'xuan`「谁选」（2208）——而对应的标准读音键 `zhe'bu'qu`、`song'shui` 等没有该词条。用户输入标准拼音时，引擎只能经词网格临时拼出 `CandidateSource::Generated` 候选。
2. **九键词典块恒先于整句块**。九键 `rank_key_for_reading` 为保证 `interleave_initials` 的词典行连续块不变量，在同一数字覆盖桶内将所有词典行（含半截补全 `这不算`）排在 `Generated` 整句行之前；[九键首页补全折算](../bug-fix/2026-10-27-nine-key-completion-discount-on-first-page.md)与[九键模型裁决标记](2026-10-29-nine-key-model-contests.md)也只作用于 `Database` 词典行。只要「这不去」不是词典行，它既无法享受完整读音对补全词的 6 倍折算优势，也进不了 `CONTEST_RUNNER_UP` 与「这不如」竞争。
3. **`Collocation` 整句跨切分可比分漏扣音节奖励**。`nine_key.rs` 的 `is_lattice_sentence` 已将 `CandidateSource::Collocation` 与 `CandidateSource::Generated` 同等视为词网格整句，但 `comparable_weight_for_reading` 只对 `Generated` 扣除了 `PHRASE_LENGTH_BONUS * 1000 * syllables`，命中八股文语法模型的 `Collocation` 整句在跨切分排序和重排签名里多保留了按音节数累加的虚高分。

## Decision

在 `crates/engine/src/dictionary/colloquial.rs` 新增口语合音标准音兼容召回（对标 Gboard `DirectMappingTokenExpander`），接入 `PinyinDatabase` 的单切分查询（`query_segments_keyed_flat`、`query_fixed_tail_segments_keyed_flat`）、精确多切分批量查询（`query_exact_segmentations_keyed_flat`）与词格跨度查询（`query_lattice_span`），并对齐 `nine_key.rs` 中 `Collocation` 的可比分换算：

- **按音节与词长精确映射**：`shui -> shei` 作用于 2–6 音节（单字「水」261 万远重于「谁」54 万，二字词如「送谁」「谁选」必须靠词表召回）；`zhe -> zhei` 与 `na -> nei` 作用于 3–6 音节（二字定指词如「这个」「这件」「那天」「哪天」在标准键下已完整收录，而三字及以上习语如「这不去」「这里没」「这答案」「这得看」才是标准键缺失区）。单音节或不含目标音节的查询零分配直接返回。
- **汉字位本字守卫**：召回的每条词库行必须满足总字数等于音节数，且发生合音替换的下标位置上的汉字属于本字集合（`zhe -> 这/這`、`shui -> 谁/誰`、`na -> 那/哪/吶`），从根源杜绝同音串字（如 `na'rong` 绝不召回 `nei'rong`「内容」）。
- **标准键优先与词格跨度支配剪枝**：标准键下已存在同词面条目时保留标准键原权重不重复追加；补入条目统一将 `row.key` 重写为标准读音键，使上层全拼、双拼与九键直接按 `CandidateSource::Database` 处理。在多词词格跨度查询（`append_span_rows`）中，若标准键已有同字头主词且权重超过合音行 4 倍（如 `zhe'jian'zhi`「这简直」），不再塞入次要合音分支，避免九键长句跨切分组合膨胀挤占 `CANDIDATE_LIMIT`。
- **`Collocation` 可比分对齐**：`nine_key.rs` 的 `comparable_weight_for_reading` 将 `CandidateSource::Collocation` 与 `CandidateSource::Generated` 一并扣除每音节 `PHRASE_LENGTH_BONUS`。

## Alternatives considered

- **把 `zhe -> zhei` 与 `na -> nei` 也放开到 2 音节。** 能顺带把 `zhei'xing`「这行」等二字口语组合作为整词召回，但标准二字定指词（这个、这件、这叫、那天、哪天）在 `tbl_2_z` / `tbl_2_n` 标准键下已完整收录且权重高出 10–1000 倍，而 `zhei'*` 二字表含有大量临时指代 + 单字名词组合（如 `zhei'tie`「这贴/这帖」、`zhei'jiao`「这脚」），放进二字词格跨度不仅让所有含 `zhe`/`na` 的双字跨度多查一次分表，还会把原本应拆为两词的临时组合变成整词边。收敛在 3–6 音节即可覆盖真正缺失的口语短语并省去双字跨度的额外查询。
- **改 `nine_key.rs` 的 `rank_key_for_reading`，把 `completion` 提到 `is_generated_or_fallback()` 之前。** 虽能让未入库的完整 `Generated` 整句越过半截词典补全，但简拼行（如 `6'8` 的 `ming'tian`「明天」）同样满足 `reading_code_len > covered`（`completion == true`），提到前面会把同一覆盖桶的词典行撕裂成两段并让整句行压过显式切分简拼，破坏 `interleave_initials` 与 `interleave_initials_preferring_exact` 的连续块不变量。把缺失口语短语还原为真正的 `Database` 词典行后，无需改动 `rank_key_for_reading` 即可自然排在补全词之前。
- **重编离线词库把 `zhei/shei/nei` 词条复制进标准键。** 需要改动上游词库构建管线并重发十几兆词库包，且会让所有分表体积膨胀；查询期按需在单张目标分表做一次主键 `IN` 批查，不含目标音节时零开销，命中时仅多一次微秒级索引点查。

## Consequences

- **收益**：`zhebuqu`（「这不去」）、`zhelimei`（「这里没」）、`zhedaan`（「这答案」）、`zhedekan`（「这得看」）、`shuixuan`（「谁选」）在 26 键下全部升至第 1 位（`Database`），`songshui` 召回「送谁」；九键 `9432878` 下「这不去」作为完整读音词典行经首页 6 倍折算（$1656 \times 6 = 9936 > 8906$）及精确优先规则稳定排在半截补全「这不算」之前，并进入 `CONTEST_RUNNER_UP` 窄裁决池；六套 `convert_eval`（1,764 条）零退步。
- **代价**：含 `shui`（2–6 音节）或 `zhe`/`na`（3–6 音节）的完整音节查询增加一次同分表主键点查（最多 3 个合音键）；二字 `zhei'*` 临时组合（如 `zhexing`「这行」）不走合音整词召回，仍由原有的单字「这」与词网格合成承接。

## Verification

- `crates/engine/src/dictionary/colloquial.rs` 单元测试 `expands_zhe_shui_na_and_rejects_unrelated_homophones`：验证 `zhe'bu'qu -> 这不去`、`song'shui -> 送谁` 召回，拒绝二字 `zhe'tie`、`着不去` 与 `na'rong -> 内容` 串音，以及标准键去重和词格跨度 4 倍支配剪枝。
- 六套 `convert_eval` 全量 1,764 条对比与 `nine_key` 补全折算 / 窄裁决单测全部通过。
