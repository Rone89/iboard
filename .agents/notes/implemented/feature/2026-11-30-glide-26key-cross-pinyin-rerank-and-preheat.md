# Agent Note: 26 键滑行外部读音去双重计权、跨拼音汉字联合重排与 GlideBeam 按模式预热

Status: implemented

## Problem

在完成 [GlideBeam 统一会话链路与 Rust 解码优化](./2026-11-22-glide-typing-feel-accuracy-and-glidebeam-pipeline.md) 后，对 72 笔真人 26 键录制轨迹与 49 词合成轨迹做逐笔回放分析，暴露出四处直接影响首选命中率与内存开销的缺陷：

1. **外部带分读音词频双重计权**：GlideBeam 返回的分数已融合 `glide.wmdict` 静态词频，但 `InputSession::glide` 直接把它送进为纯几何解码器调参的 `rank_by_dictionary_with_options`（`DICTIONARY_WEIGHT = 0.7`），导致水杉词典里静态词频更高的异读词频繁把 GlideBeam 明显领先的第 1 读音翻盘（如 `rili → duli`、`mian → nian`、`huzhao → bushao`、`tingjian → tongjian`）。
2. **单读音锁死导致次优读音无法按前文夺回首选**：`InputSession::glide` 原先先锁死 `ranked[0].letters` 写进组字，再把次优读音候选机械插到第 2 位之后；当两读音空间接近但前文强偏爱次优读音的汉字（如「给手机充电，换个……」下的 `dianchi`「电池」vs `dianci`「点此」）时，无法靠词级语境统一竞争并同步组字。
3. **`reset_commit_context` 漏清 `rejected_glide_readings`**：用户取消一笔滑行后切换输入框或移动光标（宿主调用 `Session::reset_context()`），短期拒绝读音列表未被清零，导致下一个输入框滑同一个词仍被施加 `+2.2` 惩罚。
4. **GlideBeam 预热条件过宽且暂存脚本哈希失配**：iOS `glideGesture.onBegan` 仅判断 `GlideEnginePreference.choice == .glidebeam`，导致纯九键、双拼、14/18 键网格、本地模式或纯英文起滑时也会触发 17+ MiB 词典预热；同时 `platforms/ios/stage-glide-engine.sh` 锁定的两个静态库 SHA-256 与上游 `GlideKeyboard @ 0fcf00b` 及 `target/ios/` 实际产物不一致。

## Decision

1. **拆分读音重排来源（[crates/engine/src/pinyin/glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
   - 新增 `GlideRankSource::{Geometric, ExternalScored}` 并接入 `GlideRankOptions`。
   - `ExternalScored`（对齐传入真实外部分数时启用）将单笔静态词频权重收敛至 `0.18`，保留 `WORD_SYLLABLE_BONUS = 1.5` 以维持词典单字（百万级）与多字词（十万级）的对数量级对齐，并对非词典读音施加固定未知罚分 `2.5`；跨笔拼接词（`prefix'key`）是外部引擎不可见的增量信号，维持全权重 `DICTIONARY_WEIGHT = 0.7`。
   - `Geometric` 路径（内置 `GlideMatcher` 及未传分数的旧外部接口）保持原有权重逐字不变。
2. **新增词级零 SQL 语境加成接口与跨拼音汉字联合重排模块（[crates/engine/src/quanpin/dictionary.rs](../../../../crates/engine/src/quanpin/dictionary.rs)、[crates/engine/src/session/glide/rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs)、[crates/engine/src/session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
   - `QuanpinDictionary::context_log_bonuses` 复用与 `best_weights_with_context` 同一套静态二元 PMI、`.gram` 搭配与个人模型，零 SQL 批量返回自然对数尺度的词级语境加成。
   - 新建独立模块 `crates/engine/src/session/glide/rerank.rs`，对前 5 条代价窗口内读音的完整覆盖中文候选做同一汉字去重与联合重排：`GEOMETRIC` 档首词残差语境权重为 `0.0`、次选同音词 `0.70`；`EXTERNAL_SCORED` 档首词补足 `0.62`、次选同音词 `0.80`（总语境权重统一 `0.80`），零重复计权。
   - 当次优读音候选联合胜出时，会话先将胜出读音写入 `insert_glide_letters`，再用经 `update_mixed_candidates`（置顶、固定位、动态调频、敏感词后置）处理过的权威候选替换主读音批次生成最终 `glide_candidates`；`preview_glide` 共用同一重排逻辑，确保拖动预览与抬手落字首选一致。
3. **焦点切换清空滑行拒绝记忆（[crates/engine/src/session/input.rs](../../../../crates/engine/src/session/input.rs)）**：
   - `InputSession::reset_commit_context` 清空 `self.rejected_glide_readings = None`，确保不跨输入框误伤正常滑行，同时保持同一输入框内取消后立即重滑的翻盘语义不变。
4. **iOS 预热按模式门控与产物哈希对齐（[GlideEnginePreference.swift](../../../../platforms/ios/SharedUI/preferences/GlideEnginePreference.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)、[stage-glide-engine.sh](../../../../platforms/ios/stage-glide-engine.sh)）**：
   - 新增共享纯函数 `GlideEnginePreference.shouldUseGlideBeam(choice:isChineseMode:inputScheme:usesLetterGrid:isInLocalMode:)`，仅在中文 26 键全拼时返回 `true`，统一接入起滑预热、实时预览与抬手提交三处入口。
   - 将 `stage-glide-engine.sh` 的真机与模拟器静态库 SHA-256 更新为与 `GlideKeyboard @ 0fcf00b` 构建产物及 `target/ios/` 逐字节一致的值。
5. **全拼滑行后补按自动分音节与单步退格对称恢复（[crates/engine/src/session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[crates/engine/src/session/input.rs](../../../../crates/engine/src/session/input.rs)、[crates/engine/src/session/glide/composition.rs](../../../../crates/engine/src/session/glide/composition.rs)）**：
   - 用户完成一笔中文全拼滑行（如 `ju`）后紧接着点按字母（如 `e`），意图是追加下一个独立音节而非把已确认抬手的滑行音节改写为 `jue`；新增 `InputSession::should_separate_typed_after_glide`，仅在全拼、小写字母、未进入辅码、光标位于完整未编辑尾滑行段 `GlideSegment::Stroke` 末尾且无尾随 `'` 时，在 `dispatch_character` 与中英混滑 `edit_pending_glide` 前自动馈入 `SchemeKey::Apostrophe`（`ju` + `e` → `ju'e`），双拼第 3 键直接辅码、大写辅码与英文词尾补按（如 `work` + `s` → `works`）保持原样不插 `'`。
   - `InputSession::backspace` 在删除自动隔音符后的首个补按字符时一并弹出该自动 `'`，保证单次退格对称恢复至原滑行组字 `ju`。

## Alternatives considered

- **直接扩大 GlideBeam 输出条数（5 → 8）或独立搜索上限（→ 24）**：实测 72 笔回放中 8 条输出仅多召回 1 笔读音却少命中 1 笔汉字首选、少命中 3 笔 Top3，扩搜收益集中在尾部且引入噪声，因此维持默认 5 条，优先修排序层。
- **在 `ExternalScored` 中把 `syllable_bonus` 一并压低到 `0.25`**：实测会导致词典里数百万权重的常用单字（如 `jian`/`mian`）借量级差压倒数十万权重的双字词（`jidan`/`mifan`），因此保持 `WORD_SYLLABLE_BONUS = 1.5` 做量级归一化，仅收敛 `EXTERNAL_DICTIONARY_WEIGHT = 0.18`。
- **在 `rerank.rs` 中不回读 `self.candidates()` 直接用 `query_raw_candidates` 覆写 `glide_candidates`**：会绕过会话层的 `FrequencyAdjustmentMode::Pin`、固定位与敏感词后置规则，导致动态调频回归测试失败；先插入胜出读音再用权威 `self.candidates()` 替换主读音批次可完整保留会话调频语义。

## Consequences

- **收益**：
  - 72 笔真人录制回放中，GlideBeam 5 条读音链路汉字 Top1 由 `40/72` 升至 `49/72`（+9）、Top3 由 `58/72` 升至 `62/72`、Top10 由 `65/72` 升至 `67/72`（全部 67 笔读音召回样本 100% 进前 10，零空间第 1 名误翻盘）；内置默认引擎 Top1 由 `30/72` 升至 `43/72`（+13）、Top3 由 `52/72` 升至 `60/72`、Top10 由 `57/72` 升至 `69/72`。
  - 49 词合成 26 键中心与偏移轨迹 Top3 均达到 `49/49`（原 `48/49`），中心 Top1 稳定在 `47/49`。
  - iOS 纯九键、双拼、英文等模式起滑不再误触发 GlideBeam 词典预热。
- **代价与后续关注**：
  - 联合重排需查询最多 5 条读音的候选，Mac Release 下单笔提交 p50/p95 约 `0.90 / 3.36 ms`（原 `0.56 / 2.01 ms`），仍远低于交互帧预算；若低端机实测吃紧可进一步收紧次优读音候选查询条数。
  - `GlideBeam` 漏召回样本（如 `shoujihao`）与 23% 切角空间容错留待后续低置信度补召回与空间模型阶段处理。
- **验证**：由 `cargo test -p msime-engine --lib glide`（94 项全过，含外部去双重计权、带前文「电池/点此」成对重排与 `reset_context` 清拒绝列表回归）、`cargo test -p msime-host-api glide`、`pnpm run verify-notes`、iOS `GlideEngineTests` 与 72 笔/合成全量离线回放对照覆盖。
