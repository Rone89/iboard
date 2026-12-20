# Agent Note: 九键滑行拆选造词学习闭环、语境感知 OOV 拼词与内置高频补词表

Status: implemented

## Problem

真机反馈表明，许多九键滑行输入（例如 `747464` 输入「司庆」）并非路径不准，候选拼音栏已能给出正确音节（`si'qing`），但用户仍打不出目标词，只能手动拆选单字：

1. **主词库缺少部分高频现代/职场双字词**：`dict-v2.1.2` 的 `msime-pinyin.db` 中 `si'qing` 仅有 `私情/四清/思情`（仅收录三字词 `司庆日`），抽查 251 个常见现代/职场词还缺失 `机建`、`热更`、`封版`、`终面`、`谈薪`、`提需` 等 19 个高频双字词。
2. **拆选造词完全丢失滑行纠错学习，且静态前缀树压制用户词**：`NineKeySession::select` 在部分选字（如先点「司」剩 `7464`）时即 `.take()` 丢弃 `active_glide_stroke`，导致拼完「庆」入库后 `glide_calibrator` 零记录；此外 `rank_joint_nine_key_candidates` 仍按静态 `msime-glide.bin` 低频/缺失先验对用户自造词施加 `75%` 权重与 `+0.80` 树外罚分，且单笔查词窗口（`SECONDARY_SCORE_MARGIN = 2.2`）窄于选拼音窗口（`ALT_SPELLING_MARGIN = 3.0`）。
3. **无整词、无个人记录时缺乏语境 OOV 兜底**：首轮输入未收录双字词时，即便已有明确前文（如「公司」）或用户已点选锁定首音节（`si`），引擎也完全无法借助随包神经 LM 合成流畅的双字组合。

## Decision

在不改动受 SHA-256 锁定的上游 `msime-pinyin.db`、不增加随包模型体积、不修改 C ABI 的前提下，分三条轨道收敛在独立模块与极简接线点中：

1. **内置现代/职场高频补词表**（`crates/engine/src/dictionary/supplement.rs`、`dictionary/pinyin.rs`）：
   - 收录经核验在 `dict-v2.1.2` `msime-pinyin.db` 中确实缺失的 19 个现代/职场双字词：`司庆`、`机建`、`热更`、`封版`、`终面`、`谈薪`、`提需`、`促活`、`超充`、`公域`、`互关`、`揽件`、`极兔`、`增粉`、`落盘`、`拉通`、`电面`、`二面`、`春招`。
   - 统一赋予温和权重 `SUPPLEMENT_WEIGHT = 14_000`（高于 `INSERTED_WEIGHT = 10_000` 与低频干扰词，但不压制高频主词如 `事情`）。
   - `PinyinDatabase::open` 仅在检测到 `metadata` 元信息表时开启 `supplement_enabled`，严格屏蔽微型单测夹具，在精确查词、批量 `query_top_rows_per_key`/`query_exact_keys_per_key`、`query_max_weights` 和 `query_lattice_span` 入口去重合并。

2. **打通滑行拆选造词学习闭环、用户词免罚与窗口对齐**（`crates/engine/src/nine_key.rs`、`glide_user_words.rs`、`glide_lexicon.rs`、`glide.rs`）：
   - `NineKeySession::select` 在部分选字（`self.active()` 为真且可存词）期间保留 `active_glide_stroke`；整词拼完时以合成词与拼读（如 `司庆` / `si'qing`）调用 `observe_confirmed_stroke` 并立即落盘，同时仅在 `confirmed_glide_stroke.is_some()` 时才分配 `cal_word`/`cal_pinyin`，保证非滑行选词零额外堆分配。
   - `NineKeyUserGlideCache` 同步 `key, value, operation`（支持 `'delete'` 墓碑），提供 O(1) 的 `contains_key` 与 `contains_word`。
   - `JointRankingExtras` 新增 `user_words: &[bool]`：用户自造词的 `rel_freq` 收敛为 `sqlite_rel.min(1.15)`，免除静态 `msime-glide.bin` 的低频或 `+0.80` 树外罚分；有个人学习加分且树外词同样免除 `+0.80` 罚分。
   - `build_joint_candidates_for_batch` 将同路径次优读音查词窗口与 `ALT_SPELLING_MARGIN = 3.0` 对齐，并对命中 `glide_user_words.contains_key` 的读音放宽至 `best_score + 3.5`（上限 60）。

3. **语境感知 OOV 双字神经拼词**（`crates/engine/src/nine_key/glide_oov.rs`）：
   - **滑行抬手合成**：仅在 `!is_preview`、存在有效从句前文且挂载神经 LM 时运行，最多选 3 个几何领先（`<= leader_geom + 0.55`）的双音节读音，经两阶段前缀缓存复用打分（最多 2 次条件前向 + 1 次小型无条件前向），排除纯助词首/尾字；严格要求 `cond_lp >= -4.8`、`pmi >= leader_pmi + 0.25` 与领先条件差护栏，最多注入 2 个 `CandidateSource::NeuralKeyboard` 双字词（常规入第 2–3 槽，压倒性优势入第 2 槽，绝不轻易劫持词典 Top1）。
   - **锁首音节合成**：用户点选锁定首音节且剩余数字恰为单个合法尾音节时，把流畅度达标（有前文 `>= -4.8` / 无前文 `>= -5.2`）的最多 2 个双字 OOV 词插入已有整词之后、单字候选之前，一键点选即入个人词库。

## 离线 A/B 实测数据

基于 `Rone89/iboard:main`（`6d33f6aafd`）与 `target/ios/rerank-model-small` 在本机 macOS 对比：

- `dev_ninekey.jsonl`（`n=153`）：Top1 `127/153 (83.01%)` → `127/153 (83.01%)`（`+0/-0`），Top3 `146 → 146`，`p50 2.86ms → 2.78ms`、`p95 6.21ms → 6.15ms`。
- `holdout_ninekey.jsonl`（`n=461`）：Top1 `367/461 (79.61%)` → `367/461 (79.61%)`（`+0/-0`），Top3 `429 → 429`，`p50 2.71ms → 2.52ms`、`p95 6.78ms → 6.28ms`。
- `ninekey_glide_onnx_eval`：
  - `daily/center`：Top1 `32/48 (66.7%)`、Top3 `43/48`、Top10 `47/48`，`commit p50=2.50ms p95=5.60ms`（零回退）。
  - `context/24 primed`：Top1 `23/24 (95.8%)`、Top3/10 `24/24`，`commit p50=3.40ms p95=6.66ms`（`p95` 仅 `+0.14ms`）。
  - `multi-stroke/16`：Top1 `12/16 (75.0%)`、Top3/10 `14/16`，`pop-undo=16/16`、`errors=0`。
  - `confirm`（个人纠错收敛）：`round=1` `44/48 → 46/48`（**仅 1 次纠错即翻转 15/17**），`round=2` `47/48 → 48/48`（**`100%` 满分收敛**）。
  - `undo`（无损撤回）：4 轮全部严格回到 `32/48`。
  - `retry`：`recovered=9/16`、`top2=12/16`（零回退）。

## Alternatives considered

1. **直接修改随包 `msime-pinyin.db` 二进制词库补录「司庆」等词**：
   - 最强理由：SQLite 原生查询无需额外 Rust 模块，且可同步进上游词典。
   - 放弃原因：`msime-pinyin.db` 由 `resources/desktop-dictionary.lock.json` 按 SHA-256 严格锁定至 `metasequoiaime/msime-dictionary` 的 `dict-v2.1.2` 发布包，在本仓库原地改写会破坏下载校验与构建可复现性。改为引擎内置轻量补词表（后续可同步向上游词库提 PR），同时零风险保护微型单测夹具。

2. **在 `select()` 入口无条件构建 `cal_word`/`cal_pinyin`**：
   - 最强理由：代码分支更扁平。
   - 放弃原因：触发 `selecting_a_nine_key_candidate_does_not_clone_unused_row_fields` 分配预算护栏（非滑行路径多了 2 次堆分配）。收敛到 `if !self.active() { if let Some(stroke) = confirmed_glide_stroke { ... } }` 后非滑行选词零额外分配。

## Consequences

- **收益**：
  - 滑行输入「司庆」「机建」等 19 个缺失高频现代/职场词可直接出词；
  - 任意未收录词只需拆选 1 次，下次滑行即可直接出现在前 2 名（`confirm` 首轮达 `46/48`、第 2 轮 `48/48`），彻底打通滑行学习闭环；
  - 有前文或锁首音节时，神经 LM 可安全兜底合成双字 OOV 词，一键点选即入库学习。
- **代价与后续边界**：
  - 锁首音节与带前文滑行抬手会增加至多 1–2 次小型神经前向（实测 `context/24` `p95` 仅 `+0.14ms`，`holdout` 零回退）；
  - 内置补词表为临时轻量补充（19 条），后续应同步向 `metasequoiaime/msime-dictionary` 提 PR 并在换锁后清理重复项。
