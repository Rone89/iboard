# Agent Note: 滑行 ONNX 持久化 [BOS] 缓存、收紧单笔 PMI 池、去 runtime 二次盲重排与端侧四段计时

Status: implemented

## Problem

在将六合一九键优化装机到真机 `RCe2027` 并采集 90 笔真实滑行轨迹后，聚合统计与源码审计暴露出三项直接拉高真机端到端延迟并偶尔翻坏多笔滑行候选的问题：

1. **单笔带前文滑行每笔触发多次无内存池 ONNX `run_once`**：iOS 键盘扩展因 176 MB 内存上限关闭了 ORT 内存池（`RERANK_MEMORY_ARENA = false`），每次 `run_once` 都要重新分配与释放张量。而 [scorer.rs](../../../../crates/onnx-rerank/src/scorer.rs) 的 `score_unconditioned_ephemeral` 在每次空前文无条件 PMI 查询时都会从零重跑一次独立的 `[BOS]` 图推理，同时 [glide_lm.rs](../../../../crates/engine/src/glide_lm.rs) 对单笔 PMI 与多笔整句共用 `MAX_SCORER_PATHS = 20`，导致单笔带前文反比不做 PMI 的多笔连滑中位慢 `7.6 ms`（真机单笔 `p50 37.4 ms` vs 多笔 `29.8 ms`）。
2. **`input-runtime` 在 `Action::Glide` 后重复执行无几何护栏的二次 ONNX 重排**：九键与 26 键滑行引擎内部均已携带几何护栏调用共享 `SentenceScorer` 完成神经终审，但多笔与复合滑行输出的 `CandidateSource::Generated` 候选进入 [runtime.rs](../../../../crates/input-runtime/src/runtime.rs) 的 `refresh() -> order_presentation() -> rerank(true)` 后，仍被判定为非可信词典首选并再次调用 `rerank_pick_for_grid` / `best_where`。离线回放真机多笔链 `Chain 2 step 3` 时已直接复现该路径无视几何代价将 3 字候选翻为 4 字候选（`flip=Some(1)`）。
3. **真机轨迹 `decode_ms` 混算队列等待与主线程 UI 渲染**：[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift) 在 `enqueueGlide` 前取 `traceStartedAt`、在 `self.render(snapshot)` 之后计算 `decode_ms`，导致 Rust 仅 `0.12 ms` 的 2 键短滑在日志里录得 `22.9 ms`，无法定位瓶颈究竟在输入线程排队、纯 FFI 引擎、主线程切回还是候选条渲染。

## Decision

全部改动收敛在一个独立切片内，零 C ABI 变更、零出厂默认值变更：

1. **持久化单 `[BOS]` KV-Cache（[scorer.rs](../../../../crates/onnx-rerank/src/scorer.rs)）**：
   - 新增轻量 `BosCache`（`6×256` 仅约 13 KB），首次跑空上文或 `score_unconditioned_ephemeral` 时缓存 `[BOS]` 节点 `(k, v, h, z)` 原始浮点快照；后续所有空前文无条件 PMI 查询与空上文切换直接重建张量并跳过 `[BOS]` 图推理，每次 PMI 少跑 1 次 ONNX `run_once`；常规 `forget()` 保留该常量缓存，仅在高压 `trim_memory(level >= 2)` 时释放并按需透明重建。
2. **拆分单笔 PMI 与多笔整句的 ONNX 打分池上限（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)、[nine_key/glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)、[session/glide/rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs)）**：
   - 新增 `SINGLE_STROKE_SCORER_PATHS = 12` 与 `GlideLmBackend::pool_limit_for(is_multi_stroke)`：单笔带前文（需算条件+无条件两路）收敛为 12 槽，多笔整句（单路条件、长句需宽池）维持 `MAX_SCORER_PATHS = 20`。
3. **`Action::Glide` 刷新视图时跳过 runtime 无几何二次 `rerank(true)`（[runtime.rs](../../../../crates/input-runtime/src/runtime.rs)）**：
   - 将 `order_presentation` 与 `refresh` 扩充为带 `allow_rerank: bool` 的内部路径（既有 `refresh()` 默认 `true`），在 `dispatch` 遇到 `Action::Glide { .. }` 时传入 `false`，保留 `lift_opening_particle`、`demote_runner_up_readings`、`normalize_online_slots` 与插件/代次同步，同时彻底消除滑行后的重复 ONNX 推理与无几何盲排翻盘。
4. **iOS 轨迹录制器新增四段耗时拆解（[MetasequoiaInputSessionBridge.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift)、[NineKeyGlideTraceRecorder.swift](../../../../platforms/ios/SharedUI/core/NineKeyGlideTraceRecorder.swift)、[NineKeyGlideTraceBridge.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/NineKeyGlideTraceBridge.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)）**：
   - 在 `enqueueGlide` 新增可选 `onTiming` 回调记录 `enqueuedAt` / `engineStartedAt` / `engineFinishedAt`，结合主线程渲染前后时间戳，在保留兼容字段 `decode_ms` 的同时写入 `queue_wait_ms`、`engine_ms`、`main_hop_ms`、`render_ms` 四段毫秒拆分。

## Verification

- `cargo test -p msime-onnx-rerank --features runtime`：14/14 通过（扩展 `empty_context_scoring_preserves_warm_context_kv_cache` 校验连续复用 `[BOS]` 缓存及 `trim_memory(2)` 透明重建与冷启动在 `TOLERANCE` 内严格一致，且不驱逐非空上文缓存）。
- `cargo test -p msime-engine --lib glide_lm`（7/7）与 `nine_key::glide`（54/54）全通过；新增 `shared_scorer_caps_single_stroke_pmi_pool_tighter_than_multi_stroke`。
- `cargo test -p msime-input-runtime --lib`：482/482 通过；新增 `glide_action_skips_runtime_geometry_blind_rerank` 证明 `Action::Glide` 不触发 `CandidateScorer`、普通 `Action::Character` 照常触发。
- `cargo check -p msime-host-api`：通过。
- iOS 模拟器 `MSIMEKeyboardTests/NineKeyGlideTraceRecorderTests`：3/3 通过（新增 `testRecordsStageTimingBreakdownAlongsideDecodeMs` 验证四段耗时序列化）。
- ONNX 小模型离线对照（`rerank-model-small`）：
  - `ninekey_glide_onnx_eval`：`[context/24 primed]` `Top1=23/24 (95.8%)`，`Top3` 由 `23/24 (95.8%)` 升至 **`24/24 (100.0%)`**；
  - `glide26_onnx_eval`：`daily 47/48`、`context/24 23/24`、`multi-stroke 16/16` 全部零回归，`[context/24 primed]` `commit p50` 由 `21.18 ms` 降至 **`16.92 ms (-20.1%)`**，`p95` 由 `47.18 ms` 降至 **`40.27 ms (-14.6%)`**。

## Alternatives considered

1. **在 iOS 键盘扩展重新开启 ORT `RERANK_MEMORY_ARENA = true`**：
   - 最强理由：可省去每次 ONNX `run_once` 向系统申请临时张量缓冲的开销。
   - 放弃原因：[scorer.rs](../../../../crates/onnx-rerank/src/scorer.rs) 已有实测记录，开启内存池会让 `6×256` 在 iOS 键盘扩展上的物理占用从 11 MiB 涨至 28 MiB（`8×448` 从 46 MiB 涨至 80 MiB），极易触碰 iOS 键盘扩展 176 MB 强杀红线；通过持久化仅 13 KB 的 `[BOS]` 缓存、收紧单笔池并去掉重复重排，几乎零内存代价即可减少 1–2 次整图运行。
2. **仅对九键滑行关闭 `runtime::rerank(true)` 而对 26 键保留**：
   - 最强理由：本次异常样本来自九键真机多笔链。
   - 放弃原因：26 键单笔与多笔滑行（[session/glide/rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs)、[session/glide/lattice.rs](../../../../crates/engine/src/session/glide/lattice.rs)）同样已在引擎内接入共享 `GlideLmBackend` 与几何护栏，保留 `runtime::rerank(true)` 同样会在复合词与多笔整句上造成无几何二次盲排与重复推理。

## Consequences

- **收益**：单笔带前文 PMI 推理少跑一次 `[BOS]` 图且批宽从 20 降至 12，多笔与复合滑行消除无几何二次 ONNX 翻盘与重复耗时；下一次真机采数可直接按 `queue_wait_ms` / `engine_ms` / `main_hop_ms` / `render_ms` 精确定位端侧残留延迟。2026-12-19 起这四段又各自向内细分（渲染九阶段与候选条五子阶段、引擎 FFI/解码/快照三段与缺页数），见 [渲染时间线细分与顺序测量基准](2026-12-19-ios-glide-render-phase-timeline-and-benchmark.md)。
- **验证边界**：本地 Rust 单测、ONNX 离线基准与 iOS 模拟器测试已全部通过；待合入七合一真机包并装入 `RCe2027` 实测四段耗时分布。
