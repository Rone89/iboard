# Agent Note: I8-A 26 键滑行轻量词网格作用域护栏与空组字直插提速

Status: implemented

## Problem

I7-B 真机 45 笔验收（`RCe2027`，单会话 `1d5f8e9e3a1a0283`）暴露出两段同源的长尾延迟尖峰，合计占全部 45 笔引擎总耗时（`1,804.2 ms`）的 **44.1%（`796.3 ms`）**：

1. **无精确整词命中的长词（14 笔）**：`collect_single_stroke_batches` 回退 `query_raw_candidates` 触发 `QuanpinDictionary::query_exact`，真机 `post_collect_batches_ms` 平时仅 `0.13 ms`，但在该路径上突刺至 **`12.3–55.2 ms`**（伴随 `c_row = 24 / 48` 与 `1,038–6,467` 次缺页）。
2. **命中精确整词的词（13 笔）**：`collect` 仅 `0.05–0.14 ms`，但紧随其后的 `insert_glide_letters -> replace_editing_text` 首次未命中 `series_cache`，同样走完同一条 `query_exact` 吃掉 **`13–38 ms`** 与 `751–3,750` 次缺页。

根因剖析并在 Mac 上启用 `--features onnx-rerank` 挂载真机同款 `rerank-model`/`rerank-model-small` 100% 复现后确认：
- 真机 iOS 宿主挂载了高速 ONNX `OnnxScorer`（下发 `sentence_pool = 24` 与 `SentenceScorer`），且为防扩展 OOM 在 iOS 上关闭了 ONNX Runtime CPU 内存池；
- 逐键点按每键只推进 1 列并复用 `beam_prefixes` / `beam_model_memo`，但滑行抬手一次塞入 2–7 个完整音节，导致 `merge_sentences_with_typos` 同步对全长音节逐列冷跑无内存池 ONNX `BeamModel`，并按 `sentence_pool = 24`（双切分 `48` 条）膨胀 N-best 整句搜索；而 `input-runtime` 对 `Action::Glide` 已明确 `allow_rerank = false`，滑行内部 `run_cross_pinyin_rerank` 也仅消费前 8 条并独立调用共享 `SentenceScorer` 做带几何护栏的语境 PMI 重排；
- 此外，`insert_glide_letters` 在空组字时先调用 `handle_character(first, false)` 执行一次完整单字母 SQLite 查询与混排，紧接着即被 `replace_editing_text` 覆盖。

## Decision

在不改动 `QueryRequest` 公共结构、不改动任何打分/权重/阈值/起滑曲线/H1(`0.0`)/I4/I5(默认关闭)配置、不新增 `unsafe`、不清空既有缓存的前提下，实施两项最小正交改动：

1. **滑行提交作用域轻量词网格护栏（`glide_fast_lattice`）**（[dictionary.rs](../../../../crates/engine/src/quanpin/dictionary.rs)、[engine.rs](../../../../crates/engine/src/quanpin/engine.rs)、[registry.rs](../../../../crates/engine/src/ime/registry.rs)、[ime/mod.rs](../../../../crates/engine/src/ime/mod.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - 在 `QuanpinDictionary` 新增 `glide_fast_lattice: bool`（由 `InputSession::glide` 入口置 `true`、退出无条件复原 `false`，普通点按 100% 保持 `false`）。
   - 开启时：① 跳过词网格逐列 ONNX `BeamModel`；② `options.nbest` 不按 `self.sentence_pool`（24/32）膨胀，维持默认 `SENTENCE_PATHS = 6`；③ 跳过点按错字纠错整句（`typo_eligible = false`）与点按跨音节换位纠错（`merge_cross_syllable_transpositions`）；④ 共享 `self.engine.sentence_scorer()` 原样保留给滑行自身的 `run_cross_pinyin_rerank` 与 `run_quanpin_multi_stroke_lattice`。
   - 缓存完全隔离：`series_slot` / `query_exact_projected` 在 `glide_fast_lattice == true` 时为缓存键追加 `\u{1f}G`，`sentence_decode_key` 追加 `\u{1f}g`，不清空也不污染普通逐键点按的既有缓存。
2. **空组字多字母滑行直插（消除首字母白查）**（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - `insert_glide_letters` 在空组字、常规全拼/双拼且无辅助码/本地模式/改字/光标偏移的安全条件下，完成与 `handle_character` 等价的前置状态清理（引号撤销、日期菜单、待处理触点、大写透传、连词超时重置）后直接一次调用 `replace_editing_text(letters, letters.len())`，省去对首字母的无效单字母查询。

新增单测（[session/tests.rs](../../../../crates/engine/src/session/tests.rs)）：
- `glide_fast_lattice_skips_beam_model_and_isolates_typing_cache`：验证无前文滑行不触发逐列 `BeamModel`、退出后立即复原且后续同串逐键点按正常触发 `BeamModel`、缓存完全隔离。
- `glide_fast_insert_preserves_state_and_context_neural_rerank`：验证空组字多字母直插保留完整组字与光标状态，且有前文滑行仍保留跨拼音联合重排的共享 `SentenceScorer` 语境消歧。

## Alternatives considered

- **在滑行入口调用 `set_sentence_pool(0)` / `set_sentence_scorer(None)` 并在退出时恢复**：最强理由是无需新增字段。但 `set_sentence_pool` 与 `set_sentence_scorer` 均会清空 `series_cache`、`sentence_decode_cache` 与 `beam_prefixes`，每次滑行都会摧毁点按缓存并破坏滑行内部 `run_cross_pinyin_rerank` 对 `sentence_scorer()` 的读取，故否决。
- **把 `glide_fast_lattice` 放进公共 `QueryRequest`**：最强理由是显式按请求传参。但会波及外部 crate 与大量冻结测试构造器；而 `glide_fast_lattice` 仅由 `InputSession::glide` 单线程作用域短暂切换并在返回前必复原，保持 `QueryRequest` 零变动更干净安全。
- **完全移除 `collect_single_stroke_batches` 的 `query_raw_candidates` 回退**：最强理由是进一步省去非整词解码。但「谷歌邮箱」「腾讯会议」等词典外组合词正是依赖词网格生成完整候选参与跨拼音重排，去掉会直接丢召回，故否决。

## Consequences

- 真机同构 ONNX（`--features onnx-rerank` + `rerank-model`/`rerank-model-small`，`sentence_pool = 32`）328 笔 Mac A/B 实测：
  - `I7B-45`：`post_collect_batches_ms` 合计 `107.39 → 8.22 ms`（**-92.3%**，Max `13.31 → 0.76 ms`），`unattributed_ms` 合计 `79.80 → 28.53 ms`（**-64.2%**），总 FFI `569.42 → 415.01 ms`（**-27.1%**），P95 `21.59 → 13.79 ms`（**-36.1%**），有效词 Top1 零退化；
  - `I6-15` 总 FFI **-32.6%**（P95 `26.18 → 12.38 ms` **-52.7%**）；`I7A-15` 总 FFI **-28.5%**（Top1 0/15 漂移）；`I5-13` 总 FFI **-15.3%**（Top1 0/13 漂移）；`I4-240` 总 FFI **-22.9%**（Top1 0/240 漂移）；
  - 1,200 笔 ONNX 内存长测：PRE `152.0 → 159.0 MiB` vs POST `139.0 → 144.0 MiB`（**峰值直降 15.0 MiB**）。
- 已完成的全量离线与模拟器回归：
  - `S4 dev_26key`（206/217）、`S4 holdout_26key`（588/617）、`VAL_LONG30`（91/120）、`glide26_eval`、`ninekey_glide_eval` 全项 0 退化；
  - Rust 单元测试（`quanpin::dictionary` 165、`glide` 281、`nine_key` 428、`session` 734、`msime-host-api glide` 13）、`check_iboard_compat.sh` 224/224、`pnpm run verify-notes` 与 iOS Simulator 7 套件（77/77）全绿。
- 已完成的真机验收（`RCe2027` 单会话 57 笔 `509686c0255d7866`，57/57 有候选、零回归）：
  - `total_to_render_ms > 50 ms` 从 `15/45 (33.3%)` 归零至 **`0/57 (0.0%)`**，P50/P95/Max 降至 **`32.70 / 42.67 / 49.61 ms`**（P95 **-53.7%**、Max **-57.1%**）；
  - `engine_ms` P50/P95/Max 降至 **`24.70 / 35.55 / 38.66 ms`**，`post_collect_batches_ms` P95 `51.38 → 2.37 ms`（**-95.4%**），`unattributed_ms` P95 `30.44 → 5.01 ms`（**-83.5%**）；
  - `engine_page_faults` 中位数降至 `7`（Max `6,467 → 153` **-97.6%**）；57 笔内存峰值从 `95.19` 降至 **`74.47 MiB`（-20.72 MiB）**，后 15 笔稳态 `-0.41 MiB`；
  - 同源 57 笔 Mac+ONNX 校验有效目标词 Top1 0 退化（「谷歌邮箱」7/8），Mac FFI `-27.3%`。
