# Agent Note: 修复全拼滑行与触点纠错中的 lue/nue 别名错配

Status: implemented

## Problem

主词库（`msime-pinyin.db`）、音节频度表（`syllable_frequency.tsv`）与离线滑行词表（`msime-glide.bin`）统一把 `lue`/`nue` 及 `j/q/x/y+v` 规范化存储为 `lve`/`nve`、`ju`/`jue` 等词库规范键，但 26 键全拼滑行与 26 键触点纠错多处仍按原始字母字节做字面查询与比对：

1. `pinyin/glide.rs` 的 `syllable_splits` / `quanpin_syllable_keys` 未将 `lue`/`nue` 规整为 `lve`/`nve`，导致 `rank_by_dictionary_with_options`、`collect_single_stroke_batches`（`fast_quanpin` 批量查词）和多笔滑行词网格查不到 `lve`/`nve` 词条；
2. `session/glide.rs` 的 `complete_chinese_glide_candidate` 用逐字节相等比较 `row.pinyin` / `row.canonical_pinyin` 与滑行拼写 `spelling`，在 `lue` 回退 `query_raw_candidates` 和落字后核对 `base_candidates` 时把 `lve` 词条（「略」「畧」「掠」）全部过滤掉，只留下拆音节词网格整句「路额」（`lu'e`）；
3. `pinyin/glide.rs` 的 `syllable_trie` 和 `session/glide.rs` 的 `decode_quanpin_merged` 对 `lue`/`nue` 未映射规范 `syl_id`、频度与双通道重标定，导致纯几何滑行 `lue` 吃满生僻罚分、在词典直评里输给同轨迹邻近读音 `lie`/`lijie`；
4. 真机滑行 `l→u→e` 时，上述三点叠加造成「列」「路额」「路热」「咧」「猎」「裂」「理解」「李姐」「力竭」「礼节」全部排在「略」「畧」「掠」前面；
5. 26 键点按的 `quanpin/typo_edges.rs::priced_quanpin_variants` 使用规范化后的 `segments`（`lve`）而非实际按键 `raw`（`lue`）去查 `KeyGeometry`，把按在顶排 `u` 键的触点错按底排 `v` 键计算邻键空间罚分。

## Decision

统一以既有零分配映射 `pinyin::syllables::canonical_lattice_syllable` 对齐词库键，同时在物理键位几何侧保留用户实际按下/滑过的字母：

- **`crates/engine/src/pinyin/glide.rs`**：
  - `syllable_trie()` 查询音节频度与写入 `syl_id` 时按 `canonical_lattice_syllable` 复用 `lve`/`nve` 的频度与音节 ID，使滑行 `lue`/`celue`/`nuedai` 正常命中 `421×421` 二元转移与 `WordTrie` 前缀树；
  - `syllable_splits()` 输出规范音节切片，使 `quanpin_syllable_keys`、`rank_by_dictionary_with_options`、单笔批量查词与多笔词网格统一命中词库规范键 `lve`/`nve`；
- **`crates/engine/src/pinyin/glide/fuzzy.rs`**：`fuzzy_syllable_variants` 与 `syllables_fuzzy_equivalent` 先规范化音节再做模糊音展开与比对，确保 `n=l` 模糊音下 `lue ↔ nve`、`nue ↔ lve` 正常匹配且不混淆 `lu`/`lv`；
- **`crates/engine/src/session/glide.rs`**：
  - 新增零分配 `reading_matches_glide_spelling`（精确字节快路径 + 逐音节 `canonical_lattice_syllable` 慢路径，尊重显式 `'` 边界、拒绝前缀/补全词且不混淆 `lu`/`lv` 与 `nu`/`nv`），用于 `complete_chinese_glide_candidate` 的精确与模糊分支；
  - `decode_quanpin_merged` 对全部含 `lue`/`nue` 的束搜索假设补做 `score_pinyin_dual_bounded` 双通道同尺度重标定；
  - `observe_single_stroke_calibration` 在选词规范音节与原始滑行拼写等价时按原始拼写对齐轨迹，避免把 `u` 键轨迹样本错写进 `v` 键校准偏移；
- **`crates/engine/src/quanpin/typo_edges.rs`、`dictionary/short_words.rs`、`dictionary.rs`**：`priced_quanpin_variants` 接收原始输入 `raw`，以真实按键字节计算 `KeyGeometry` 空间罚分与单音节邻键表，个人纠错档案与自去重仍使用规范音节 `segments`。

## Alternatives considered

- **在 `msime-pinyin.db` 和 `msime-glide.bin` 里为所有 `lve`/`nve` 词条额外复制一份 `lue`/`nue` 冗余键**：优点是无需改滑行查词代码；缺点是违背全仓单规范键约束（见 [2026-12-06-frost-wanxiang-pinyin-dictionary.md](../feature/2026-12-06-frost-wanxiang-pinyin-dictionary.md)），会破坏 `syllable_frequency` 一致性测试、放大词库与二进制索引体积，且仍然修不好 `complete_chinese_glide_candidate` 过滤掉规范 `lve` 行以及点按 `u`/`v` 触点几何错位的问题。
- **在 `complete_chinese_glide_candidate` 中把全局 `u` 和 `v` 一律视为相等**：实现更短，但会把 `lu`（「路」）和 `lv`（「绿」）、`nu`（「怒」）和 `nv`（「女」）错误混淆，导致完全不同音节的候选互相渗漏。

## Consequences

- 收益：26 键滑行（含 GlideBeam 外部读音、内置纯几何、双语滑行、多笔连续滑行与模糊音）输入 `lue`/`nue`/`celue`/`nuedai` 时，词库规范词条「略」「掠」「虐」「策略」正常占据首位；26 键点按 `lue`/`nue` 的触点空间罚分与滑行拇指校准不再错位到 `v` 键；不改动词库与 `msime-glide.bin` 落盘格式或资源锁。
- 代价与边界：`decode_quanpin_merged` 对束搜索假设多了一次极轻量的子串判断（至多 48 条），仅在假设含 `lue`/`nue` 时额外调用 `score_pinyin_dual_bounded`；其余常规拼音零额外计算开销。已补齐 `pinyin::glide::tests`、`session::tests::bilingual_glide`、`quanpin::dictionary::short_words::tests` 与 `quanpin::typo_edges::tests` 回归测试。
