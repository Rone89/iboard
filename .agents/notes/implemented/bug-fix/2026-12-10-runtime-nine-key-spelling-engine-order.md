# Agent Note: 修复运行时重排旋转九键候选拼音后点选第 1 项错选成第 2 项

Status: implemented

## Problem

在 [九键滑行前缀剪枝与语境重排](../feature/2026-11-30-nine-key-glide-prefix-pruning-and-context.md) 中，`crates/input-runtime/src/runtime.rs` 新增了 `sync_nine_key_presentation_leader`：当运行时逐键重排（如 ONNX 神经 LM 重排、停顿重排或行提升）改写九宫格首候选时，该函数调用 `snapshot.nine_key_spellings[..=found].rotate_right(1)` 把新首候选对应的拼音旋到视图第 `0` 位，使顶部拼音条与首候选读音保持一致。

然而 `Runtime` 虽然为候选词维护了 `engine_order` + `engine_index(seat)`，却没有为旋转后的 `nine_key_spellings` 维护对应的引擎下标映射：`Action::ChooseNineKeySpelling(id)` 与 `Action::BrowseNineKeySpelling(id)` 仍把视图下标 `id.index` 原样传给 `self.engine.choose_nine_key_spelling` / `browse_nine_key_spelling`。

只要重排把引擎第 `1` 位的拼音（如 `xiang`）旋到视图第 `0` 位（视图变为 `["xiang", "zhang", ...]`，引擎内部仍是 `["zhang", "xiang", ...]`），用户在顶栏点选第 `1` 个候选拼音（`index = 0`）就会命中引擎的 `self.spellings[0]`（`zhang`），也就是屏幕上排在第 `2` 位的候选拼音；该问题在开启 `--features onnx-rerank` 的真机环境上极易高频复现，全平台（iOS/Android/macOS/Windows/Linux/HarmonyOS）共用同一运行时路径。

## Decision

在 [runtime.rs](../../../../crates/input-runtime/src/runtime.rs) 中沿用与 `engine_order` / `engine_index` 完全对称的惰性置换表机制：

1. 在 `Runtime` 新增 `nine_key_spelling_engine_order: Vec<usize>`，以及查询方法 `nine_key_spelling_engine_index(&self, seat: usize) -> usize`（未发生旋转时保持空向量、零分配并恒等透传 `seat`）。
2. 在 `load_snapshot` 与 `refresh_with_rerank` 中与 `engine_order.clear()` 同步清空 `nine_key_spelling_engine_order`。
3. `sync_nine_key_presentation_leader(&mut self.cached, &mut self.nine_key_spelling_engine_order)` 在 `found > 0` 时通过 `ensure_engine_order` 惰性初始化并同步执行 `rotate_to_front(&mut snapshot.nine_key_spellings, found)` 与 `rotate_to_front(spelling_order, found)`，天然支持同帧多次旋转复合。
4. `Action::ChooseNineKeySpelling(id)` 与 `Action::BrowseNineKeySpelling(id)` 统一经 `self.nine_key_spelling_engine_index(id.index)` 转换为引擎真实下标后再派发给引擎。

## Alternatives considered

1. **在 `InputEngine` 新增方法把旋转后的首拼音回写给引擎 `NineKeySession.spellings`**：
   - 最强理由：回写后视图与引擎始终同序，无需在 `Runtime` 额外维护一份映射数组。
   - 放弃原因：`Runtime` 的架构边界明确规定展示层重排（`rerank`、行提升、在线座位整理）只改 `cached` 快照与座位映射、不反向污染 `InputEngine` 内部状态（与 `engine_order` 保持一致），且改 `InputEngine` trait 会牵连多处测试桩与注音/网格分支；在 `Runtime` 内维护惰性 `Vec<usize>` 零分配、自包含且与候选词映射完全同构。
2. **宿主按拼音字符串反查引擎列表而非下标**：
   - 最强理由：字符串匹配不依赖下标排列。
   - 放弃原因：C ABI（`msime_client_choose_nine_key_spelling` / `msime_client_browse_nine_key_spelling`）与六端宿主均按 `(generation, index)` 约定契约通信，在 `Runtime` 内部还原真实引擎下标无需触碰任何 C ABI 或六端宿主代码。

## Consequences

- **收益**：彻底修复开启 ONNX/语境重排后全平台九键点选或浏览第 1 个候选拼音错选成第 2 个（及任意被旋位错位）的缺陷；未触发展示层拼音旋转时保持零堆分配。
- **代价**：`Runtime` 结构体增加一个空 `Vec<usize>` 字段（24 字节），仅在首候选拼音确实发生展示层旋转时分配与 `nine_key_spellings` 等长的 `usize` 切片。
- **验证**：由 `cargo test -p msime-input-runtime`（含新增 `nine_key_presentation_reorder_maps_choose_and_browse_spelling_to_engine_index` 与 `repeated_nine_key_spelling_rotations_preserve_exact_engine_index_mapping`）、`pnpm run verify-notes` 及真机 `RCe2027` 重编安装实测覆盖验证。
