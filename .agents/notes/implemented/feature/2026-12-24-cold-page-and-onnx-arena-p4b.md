# Agent Note: P4-B 九键全阶段打点、精简 ONNX 受控内存池与热结构页预读

Status: implemented

## Problem

P4-A 双端真机终验（`RCe2027`，78 笔）虽然已把 `engine_ms` 全量压进 `50 ms` 以内，但真机遥测同时暴露出三处可继续无损压平的性能与可观测性短板：

1. **iOS 精简模型 `rerank-model-small`（`6×256`）每次推理反复产生 `338–496` 次匿名零页缺页**：
   - `crates/host-api/src/ffi.rs` 在 iOS 上把 `RERANK_MEMORY_ARENA` 全局设为 `false`（原本为防止 `8×448` 大模型内存池暴涨 `+34 MiB` 触发 Jetsam）。
   - iOS `libmalloc` 对大于 128 KB 的临时堆块在释放时立即 `vm_deallocate` 归还内核；多笔连滑（28 槽 × ~5 字 ≈ 130 前缀树节点）与带前文单笔每次图运行分配约 `7.5 MiB` logits/激活缓冲（`vocab = 12,288`），在 `no-arena` 下稳定触发 `~480` 次 16 KB 内核零页缺页（P4-A `#52/#53/#55/#56` 笔笔 `444–496` 次，P3-F 末段达 `701–1,061` 次），算完立刻释放、下一笔重复触发。
2. **`msime-glide.bin` 冷启首访缺少热目录预读提示**：
   - 映射 `27.69 MB` 词库后未对极小的只读热结构区（`177 KB` 音节 Bigram、`word_trie` 顶层、九键桶目录）发出 `MADV_WILLNEED`，冷启前几笔易伴随同步页表缺页。
3. **九键滑行缺少子阶段耗时打点**：
   - 真机 `glide-performance-timeline.jsonl` 中 26 键完整输出 `matcher / beam / lex_regular / compositional / dict_rank / post_collect / rerank / post_multi_lattice`，而九键侧所有 `engine_stage_*` 均为 `0`，无法直接定位真机各段占比。

## Decision

在**零准确率漂移、零 C ABI / Swift 协议变更、严守 iOS 扩展 Jetsam 内存红线**的前提下，实施三项正交无损优化：

1. **精简模型受控 CPU Arena + `trim_memory` 自动收缩**（`crates/onnx-rerank/src/scorer.rs`、`shared.rs`、`crates/host-api/src/ffi.rs`）：
   - 新增 `OnnxScorer::is_compact_model(model_json)`，仅对 `layers <= 6 && width <= 256` 的精简档模型（`rerank-model-small`）在 iOS 启用 CPU Arena；`8×448` 大模型严格保持 `memory_arena = false` 不变。
   - 在 `OnnxScorer` 新增 `pending_arena_shrink` 标记；`SharedOnnxScorer::trim_memory(level)` 对 `level >= 1`（键盘收起/空闲轻度裁剪与中/重度内存警告）转发至 `OnnxScorer::trim_memory`，标记下次 `run_once` 附加官方 `RunOptions::set("memory.enable_memory_arena_shrinkage", "cpu:0")`，在活跃连滑期间复用张量池消除 450+ 零页缺页，空闲或受压时自动收缩归还内核。
2. **`msime-glide.bin` 热结构清洁页非阻塞预读**（`crates/engine/src/pinyin/glide/binary.rs`）：
   - 在 `GlideLexiconBin::load` 校验通过后（`#[cfg(unix)]`，零新增 `unsafe`），通过 `memmap2::Mmap::advise_range(Advice::WillNeed, ...)` 仅对 `< 700 KB` 只读热结构清洁页发出非阻塞预读提示（`177 KB` Bigram、`<= 256 KB` 词前缀树顶层、九键 64 桶表与 `<= 256 KB` 热路径前段），不增加任何脏内存与 Jetsam 计费。
3. **九键全阶段零开销打点**（`crates/engine/src/nine_key/glide.rs`）：
   - 全部 `Instant::now()` 门控在 `!is_preview && glide_profile_enabled()` 之后（诊断关闭时仅 1 次原子松弛读、零额外开销），直接复用既有 `GlideProfileSample` 字段记录 `matcher_ms`、`lex_regular_ms`、`compositional_ms/hits`、`beam_ms`、`dict_rank_ms`、`post_collect_*`、`rerank_ms / post_first_rerank_*`、`post_multi_lattice_*` 与 `post_path`（`"single_stroke"` / `"continuation_lattice"`）。

## Alternatives considered

- **对所有 iOS ONNX 模型（含 `8×448` 大模型）统一开启 CPU Arena**：实测 `8×448` 开启 arena 后 `phys_footprint` 会增加约 `+34 MiB`（`46 → 80 MiB`），在 iOS 键盘扩展硬上限下存在 Jetsam 风险；仅对 `6×256` 精简模型开启并绑定 `trim_memory` 自动收缩兼顾极速与内存安全。
- **对整份 `27.69 MB` `msime-glide.bin` 做全文件 `MADV_WILLNEED`**：全量预读会在冷启瞬间拉高磁盘 I/O 与常驻页占用；仅预读 `< 700 KB` 热结构目录页即可覆盖跨桶/Bigram/词树顶层热路径。

## Consequences

- **零漂移与单测门禁**：
  - `msime-onnx-rerank` golden 回归 `16/16` 全通过（含新增 `compact_model_classifier_separates_small_from_large` 与 `trim_memory_triggers_arena_shrinkage_without_score_drift`，验证轻/中压收缩后打分零漂移）；
  - `msime-engine` 全量核心单测全绿（`session::tests::glide_profile 7/7` 含新增九键单笔/续滑阶段打点测试、`binary 4/4`、`nine_key 450/450`、`glide 306/306`）与 `msime-host-api glide` 全通过；
  - P4-A 真机 78 笔双端轨迹同源 ONNX 回放 `0/78` 零漂移，九键各子阶段耗时完整可观测。
