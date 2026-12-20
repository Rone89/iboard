# Agent Note: 九键滑行真机漏召回修复、三音节索引扩容与停顿子序列补扫

Status: implemented

## Problem

基于真机九键滑行轨迹日志（2026-12-20 共 150 笔，53 笔被清除或重写）与离线探针复现，定位到五类导致常用词、三字词和多笔连滑滑不出来的根因：

1. **`msime-glide.bin` 三音节索引截断过低且未并入内置补词表**：`msime-pinyin.db` 含 `219,583` 个 3 音节键，但 `binary.rs` 的 `SYLLABLE_CAPS` 将 `word_trie` 与 `nine_key_index` 截断在 `60,000`（`cutoff_w = 2797`），导致 `wei'hua'bing`（威化饼，`w=635`，rank `#108,011`）、`ye'ju'hua`（野菊花，`w=1159`，rank `#91,181`）在单笔 `MSGL v3` 和多笔 `word_trie` 双双缺席；且内置 19 个高频现代/职场补词未写入 `.bin`，导致 `si'qing`（司庆）在旧树中仍吃陈旧低频先验或树外罚分。
2. **多笔格网 `word_trie` 硬剪枝与跨段下界一刀切**：`glide_lattice.rs` 对树外跨段整词直接跳过，使 `威+化+饼`、`野+菊+花` 及用户自造词（如 `夏+桑+菊`）在查词前即被丢弃；而 `CROSS_SPAN_WEIGHT_FLOOR = 220_000.0` 对 `1+1`、`1+1+1` 单字合词同样生效，且低权三字词入树后相对 `min_tc` 换算出的 `trie_rel` 反而重于树外 `sqlite_rel + 0.65`。
3. **3 键单字被过路 4 键双字词劫持**：当存在 3 键单音节（`wei 934`、`duo 386`）而无 4 键单音节时，手指顺路掠过 `5`/`6` 产生的 4 键词（`业绩 9354`、`我没 96634`、`俄军 3586`、`德军 33586`）只要几何在 `+0.45` 内即可获得 `exceeds_single_span` 高额加分（`+1.22`/`+0.78`）。
4. **多笔终层尾词上限与神经池弱前缀槽位偏窄**：终层 `per_tail_cap = 8` 易被共享尾词（如 `老师`）的前 8 个高频弱前缀占满，将 `找我们老师` 挤出终审；大池（`limit >= 16`）中第 4+ 前缀仅限 2 槽，也容易漏掉主前缀的第 3 个尾词。
5. **大桶深处低频清晰长轨迹漏扫**：即便 `wei'hua'bing` 进入 `MSGL v3`，其折叠路径 `93482464` 在 `(9, 4)` 桶内排 `#15,993 / 19,251`（前面有 `9,928` 条满足触达掩码且长度 `>= 6` 的路径），常规 `per_bucket_paths = 2400` 无法触达。

## Decision

保持 `msime-pinyin.db` SHA-256 锁定不动、不改 `.bin` 二进制格式、不改 C ABI，在 7 个模块内收敛落地以下修改：

1. **暴露补词表 O(1) 只读查询接口**（`crates/engine/src/dictionary/supplement.rs`）：
   - 开放 `pub(crate)` `SupplementEntry`、`contains_key`、`contains_word`、`all_entries`。
2. **三音节索引扩容至 15 万并原生并入补词表**（`crates/engine/src/pinyin/glide/binary.rs`）：
   - 检测到 `metadata` 元信息表时将 `supplement::all_entries()` 合并进 `per_len_rows`（同键取 `max(weight)`），避免干扰微型单测夹具。
   - 新增 `TRIE_AND_NK_3SYL_CAP = 150_000` 仅写入 `trie_dedup`（供 `word_trie` 与 `nine_key_index` 使用），不写入 `qp_dedup` Tier 0，零扰动 26 键桶前段排序。重建后 `msime-glide.bin` 由 `23 MB` 增至 `27.21 MB`（`+4.2 MB`，`word_trie_nodes = 324,857`），未触及任何容量上限。
3. **运行时豁免补词表的陈旧 `word_trie` 惩罚**（`crates/engine/src/nine_key/glide_lexicon.rs`、`glide.rs`、`glide_lattice.rs`）：
   - `supplement::contains_word` 命中的词直接按 `sqlite_rel` 计权（不叠加 75% 陈旧 `trie_rel` 或树外 `+0.80`/`+0.65` 罚分，也不做 `min(1.15)` 封顶，保证无上文时 `事情` 仍自然领先 `司庆`）。
   - `build_joint_candidates_for_batch` 将 `supplement::contains_key` 纳入 `is_user_key` 查词窗口保护。
4. **多笔格网召回豁免、分层跨段下界与终层/神经池扩容**（`crates/engine/src/nine_key/glide_lattice.rs`、`glide_lm.rs`、`glide.rs`）：
   - `decode_multi_stroke_lattice` 接收 `user_words_cache`，在 `word_trie` 缺失时对跨 2 段 top `2×2`、跨 3 段 top `2×2×2`、个人词缓存及补词键豁免硬剪枝。
   - 分层锚定归一化下界：保留 `CROSS_SPAN_WEIGHT_FLOOR = 220_000.0`（偏移 `+0.38`）用于 `1+2`/`2+1` 混合跨段（防 `普遍是` 等误并），对 `1+1` 双字整词使用 `CROSS_SPAN_2SYL_WEIGHT_FLOOR = 45_000.0`（偏移 `+0.55`），对 `1+1+1` 三字整词使用 `CROSS_SPAN_3SYL_WEIGHT_FLOOR = 12_000.0`（偏移 `+1.25`）并将 `trie_rel` 封顶为 `raw_trie_rel.min(sqlite_rel)`，彻底消除低权三字词入树后的罚分倒挂。
   - 终层 `per_tail_cap` 从 `8` 放宽至 `16`；`select_neural_pool` 在 `limit >= 16` 的多笔大池中将第 4+ 前缀上限从 `2` 放宽至 `3`。
5. **3 键单字防过路 4 键双字词劫持**（`crates/engine/src/nine_key/glide_lexicon.rs`、`glide_lattice.rs`）：
   - 当竞争池存在 3 键单音节时，将 `syl_n == 2 && collapsed_len == 4` 的 `exceeds_single_span` 几何容差从 `+0.45` 收紧至 `+0.16`，拦截顺路掠过 `5`/`6` 的伪双字词（如 `业绩`、`我没`、`俄军`、`德军`），同时保留几何贴合的真实 4 键双字词（如 `我们`、`草莓`）。
6. **大桶物理停顿键时序子序列零拷贝补扫**（`crates/engine/src/pinyin/glide/nine_key_index.rs`、`binary.rs`、`glide_lexicon.rs`）：
   - 新增 `for_each_bucket_paths_matching_dwell_seq`，仅在 `!is_preview && decoder.arc_length > 11.0` 且物理停顿键（`s.dwell == true`，`>= 115ms`）去重后 `>= 3` 处时，跳过已扫头部 `per_bucket_paths`，按 `dwell_mask` 与时序子序列零分配补扫前 2 个起止桶（上限 `600` 条且附超时护栏），将 `(9, 4)` 桶内 `L460` 类轨迹候选从 `9,928` 条压至百条量级；快滑与无停顿轨迹零触发。

## 离线 A/B 与真机原始轨迹回放结果

基于 `Rone89/iboard:main`（`2509354edc`）与 `target/ios/rerank-model-small` 在本机 macOS 对比（注：下述真机原始点位耗时对比中，旧值取自真机日志记录，新值为本机 macOS 实测耗时，两者硬件平台不同，不可直接等价为真机绝对耗时）：

- `dev_ninekey.jsonl`（`n=153`）：Top1 `127/153 (83.01%)`（`+0/-0`），Top3 `146/153`，Top10 `152/153`，`p50=2.99ms p95=5.93ms`（基线 `p95=6.15ms`）。
- `holdout_ninekey.jsonl`（`n=461`）：Top1 `367/461 (79.61%)`（`+0/-0`），Top3 **`429 → 430/461 (93.28%)`**，Top10 **`454 → 455/461 (98.70%)`**（`recall_miss` 降至 `1`），`p50=2.70ms p95=6.84ms`。
- `ninekey_glide_onnx_eval`：
  - `daily/center`：Top1 `32/48 (66.7%)`、Top3 `43/48`、Top10 `47/48`（持平）。
  - `context/24 primed`：Top1 `23/24 (95.8%)`、Top3/10 `24/24 (100%)`（持平）。
  - `multi-stroke/16`：Top1 **`12/16 (75.0%) → 13/16 (81.2%)`**（`我想吃草莓` 跃升 Top1），Top3/10 **`14/16 → 15/16 (93.8%)`**，`pop-undo=16/16`。
  - `confirm`：round1 `46/48`、round2 `48/48`；`undo`：4 轮全 `32/48`；`retry`：`recovered=9/16`、`top2=12/16`（均零回退）。
- 合成探针 `probe-trace-cases.jsonl`：
  - `whb_3`（威化饼 3 笔）：`rank=None → 6`；`yjh_3`（野菊花 3 笔）：`rank=None → 4`；`zwmls_3`（找我们老师 3 笔）：`rank=None → 14`。
  - `wh_2`（威化 2 笔）：`3 → 2`；`sq_1`（司庆 1 笔）：`9 → 6`；`sq_2`（司庆 2 笔）：`15 → 7`。
  - `sq_ctx`（公司准备办 + 司庆）：`28 → 25`（受限于随包小模型对低频新词的条件概率偏低，与 `word_trie` 无关；拆选学习 1 次后即可翻转至 Top1）。
- 真机原始轨迹点回放：
  - `multi_whb_L462_464`（3 笔 `威化饼`）：真机 `None` → **`rank=13`**（本机 `6.3ms`）。
  - `multi_whb_L466_468`（3 笔 `威化饼`）：真机 `None` → **`rank=13`**（本机 `4.8ms`）。
  - `multi_whb_L471_473`（3 笔 `威化饼`）：真机 `None` → **`rank=8`**（本机 `6.8ms`）。
  - `single_wei_L466`：真机 `wo'mei ["我没", "为", ...]` → **`["为", "贼", "我没", ...]`（Top1）**。
  - `single_wei_L462`：真机 `ye'ji ["业绩", "夜里", "为"]` → **`["业绩", "为", "夜里"]`（`3 → 2`）**。
  - `multi_dyr_L417_419`：真机 `de'jun'yi'qi ["德军一起", "得多一起", "俄军一起", "多一起"]` → `["多只是", "多一起", "多知识", ...]`（彻底消除 `德军`/`俄军` 劫持）。
  - `single_whb_L460/L484/L486`（超长低频单笔 `威化饼`，本机耗时 `10.7 / 18.5 / 15.3ms`）：当前 3 笔方式已全线召回，超长单笔仍受 `w=635` 与手写轨迹偏离影响未进前排，拆选或选词 1 次后可由个人热词直达首位。

## Alternatives considered

1. **收紧 `glide.rs` 的长轨迹兜底束预算（`144/6/40 → 96/5/32`）以压低长尾延迟**：
   - 最强理由：可在 `msime-glide.bin` 扩展后进一步降低超长单笔兜底束的 CPU 开销。
   - 放弃原因：2×2 对照实验证实，10 键高频词 `zhuan'zhang`（`9482694264`）的弧长也超过 `14.0`，收紧至 `96/5/32` 会导致 `context/24 primed` 的 `用手机扫描并+转账` 从 Top1 回退至 Top2（`23/24 → 22/24`）；而保留 `144/6/40` 时 `dev`/`holdout` 零回退且 `context/24` 稳居 `23/24`。
2. **在 `glide_lm.rs` 中调整 `tail_bump` 比例以提升 `sq_ctx`（司庆）带上下文排名**：
   - 最强理由：可避免池外词相对池内触顶词出现 `0.5 × max_pen` 倒挂。
   - 放弃原因：该系数影响全部单笔带前文场景，本轮优先维持全局神经打分稳定性，避免引发其他高频词排序扰动。

## Consequences

- **收益**：
  - `holdout_ninekey` Top3/Top10 创新高（`430/461`、`455/461`，`recall_miss` 仅 `1` 条），`multi-stroke/16` Top1 提升至 `13/16`（Top3/Top10 `15/16`），`dev_ninekey`/`context/24`/`confirm`/`undo`/`retry` 全部零回退；
  - 真实日志中的 `威化饼` 三笔输入全部恢复召回，3 键单字 `wei`/`duo` 不再轻易被 `我没`/`俄军`/`德军` 劫持；
  - 补词表 19 词原生进入 `.bin` 并豁免陈旧树罚分，不再依赖旧索引重建窗口。
- **代价**：
  - `msime-glide.bin` 体积增加约 `4.2 MB`（`23 MB → 27.21 MB`，仍为只读 `mmap` 不占进程堆）；
  - 带 `>= 3` 处物理停顿的超长慢滑会增加一次有超时护栏的零拷贝深桶补扫（`holdout` `p95` 从 `6.28ms` 变为 `6.84ms`），快滑与预览路径零开销。
