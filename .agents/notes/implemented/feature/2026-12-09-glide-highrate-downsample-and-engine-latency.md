# Agent Note: 120Hz 高密轨迹保形降采样、零分配 FFI 解析与九键滑行引擎热路径加速

Status: implemented

## Problem

在 358 笔真机九键滑行实测轨迹（iPhone 18 Pro Max `RCe2027`，120Hz/240Hz 触控采样，七合一组合包）上做端到端微阶段剖析，定位到以下剩余可无损压缩的 `engine_ms` 与跨 FFI 开销：

1. **120Hz/240Hz 原始触控流冗余发送与 Foundation 格式化开销**：真机单笔原始采样点数达 `p50 = 144`、`p90 = 251`、`p95 = 305`、`max = 488`，[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift) 此前沿用硬上限 `pointLimit = 1_024` 原样序列化并调用 `String(format: "%.1f", ...)` 近千次构造 JSON（同时影响 80ms 实时预览与抬手提交），而引擎内部最终仅等距重采样至 `MAX_SAMPLES = 96`。
2. **FFI 逐点堆分配**：[crates/host-api/src/ffi/input.rs](../../../../crates/host-api/src/ffi/input.rs) 的 `parse_glide_request` 用 `points: Vec<Vec<f32>>` 反序列化采样数组，单笔长滑额外触发 300–1024 次小块堆分配。
3. **九键 `v3_lex` 整词直评形状通道（占 `v3_lex` 85%）**：358 笔全链路剖析中 `v3_lex` 是头号耗时阶段（Mac Release `p50 = 1.61 ms`、`p95 = 5.19 ms`、`max = 12.03 ms`），99.2% 的候选折叠路径（单笔 3,571–14,027 条）进入 `ShapeContext::score_keys`；其内部对每条路径重复计算同 `(first, last)` 桶不变的共模平移、端点误差、停顿/尖角锚点覆盖，并在 `unvisited_pen` 局部窗口内调用 450+ 次库函数 `f32::hypot`，且在通过双带状 DTW 之前即提前为全部淘汰模板计算 19 段切向量。
4. **SQLite 批量查权/查词无界排序与语句缓存抖动**：`sql_w`（`best_weights_with_context`）在全量 358 笔上稳定消耗 `p50 = 0.91 ms`、`p95 = 1.40 ms`、`max = 2.18 ms`（每笔 225–778 键）。底层的 `query_exact_keys_per_key` 对每张多音节分表按动态 `keys.len()` 生成变长 `WHERE key IN (?,?,...) ORDER BY weight DESC LIMIT 2147483647`，既撑爆语句缓存导致重复编译，又迫使 SQLite 建临时 B-tree 排序全部同音词并为丢弃行分配 `value: String`；无语境路径甚至只需 `MAX(weight)` 却仍完整读取 `value`。

## Decision

在保持零 C ABI 变更、零出厂默认值改动、零已有回归测试前置条件改动、且引擎内部打分数学 100% 等价的前提下，实施四项正交优化：

1. **iOS 高密保形保时序降采样与零 `String(format:)` JSON 编码**（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)）：
   - 保留原有泛型 `downsampled<Element>(..., limit: pointLimit)` 与 `pointLimit = 1_024` 契约不动，新增 `wirePointLimit = 220` 与 `downsampledPreservingGeometry(_:frames:limit:)`，在实时预览与抬手提交的 4 处活体调用点接入（原始 `samples` 仍完整留给轨迹录制）；
   - 算法先取约 3/4 配额的均匀时序骨架确保中位速度与减速谷无偏，再强制并入首尾端点、末段 24ms 回勾参考帧、按宽边尺度覆盖起止键全半径（`0.65–0.68×`）的局部回环步进点、35ms+ 静止停留段入/出边界与紧容差 Ramer-Douglas-Peucker（`0.03×` 键短边）拐点；
   - `GlideTyping.request(...)` 改为单次预留容量的 UTF-8 `String` 拼接与纯整数定点缩放写入（`appendRoundedTenth` / `appendRoundedTenThousandth`），彻底消除高频 `String(format:)` 与中间 `[String]` 数组分配。
2. **零逐点堆分配 FFI 请求反序列化**（[crates/host-api/src/ffi/input.rs](../../../../crates/host-api/src/ffi/input.rs)）：
   - 用自定义 `Deserialize` 包装 `WireGlidePoint(Option<GlidePoint>)` 直接按 `SeqAccess` 读取 `[x, y]` 或 `[x, y, ms]`，彻底消除 `Vec<Vec<f32>>` 的逐点堆分配，同时严格保持非法元组/负时间戳返回 `invalid glide stroke` 的既有错误语义。
3. **`ShapeContext` 笔画级与 `(first, last)` 桶级预计算及无损分支定界**（[crates/engine/src/nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）：
   - 笔画级预计算 `iso_key_dist: [[f32; 8]; 8]`、`key_turn: [[[f32; 8]; 8]; 8]` 与 `window_max_turn: Vec<f32>`；
   - 在 `ShapeContext` 内增加单线程同桶缓存 `BucketShapeCache`，每切换一个 `(first, last)` 桶（单笔仅 2–6 次）预计算一次共模偏移、端点误差、8 键停顿/尖角覆盖位掩码与平铺的 `shifted_dist_sq` 距离表；
   - 利用「Chaikin 圆角只缩不长」的三角不等式在 `unvisited_pen` 与锚点检查前增加严格双通道下界早退（`tpl_len / stroke_len < 0.58` 及 `base_floor + endpoint_cost + min_arc_pen >= max_cost`）；
   - `unvisited_pen` 改用连续 L1 平方距离扫描并在 `min_d2 <= 0.65^2` 时完全跳过开方与拐角放宽判定；`eval_template` 将 19 段切向量方向误差推迟到形状/位置双 DTW 均通过之后按需计算，并用 `(dx*dx + dy*dy).sqrt()` 替代高频 `f32::hypot`。
4. **固定块长免排序 SQLite 批量查权与小 `top-K` 查词**（[crates/engine/src/dictionary/pinyin.rs](../../../../crates/engine/src/dictionary/pinyin.rs)、[crates/engine/src/quanpin/dictionary.rs](../../../../crates/engine/src/quanpin/dictionary.rs)、[crates/engine/src/shuangpin/dictionary.rs](../../../../crates/engine/src/shuangpin/dictionary.rs)）：
   - 保留原 `PinyinDatabase::query_exact_keys_per_key` 以守住全部 142 条精确分配回归测试；
   - 新增 `query_max_weights`（无语境路径直接查 `key, weight` 或单音节 `GROUP BY key` 取 `MAX(weight)`，零 `value` 分配、零临时排序）与 `query_top_rows_per_key`（按 `1/4/8/16/32` 固定块长复用 `prepare_cached`，跳过 SQLite `ORDER BY weight DESC` 并在 Rust 侧按稳定降序仅对入围行分配 `value`），接入全拼/双拼 `best_weights_with_context` 与 `exact_rows_for_keys`。

## Verification

- **Rust 单元测试**：
  - `cargo test -p msime-engine --lib dictionary::pinyin`：**143/143 通过**（含新增 `query_max_weights_and_top_rows_match_exact_keys_per_key`，覆盖跨 `1/4/8/16/32` 块长、同权 rowid 稳定排序与缺失键）；
  - `cargo test -p msime-engine --lib nine_key::glide`：**55/55 通过**（含新增 `shape_context_bucket_cache_and_early_exit_preserve_exact_scores`，覆盖跨桶切换、停顿/尖角掩码与紧上界无损裁剪）；
  - `cargo test -p msime-engine --lib session::glide`：**7/7 通过**；`pinyin::glide::tests` **40/40 通过**；`shuangpin::dictionary` **24/24 通过**；
  - `cargo test -p msime-host-api --lib glide`：**9/9 通过**（含负时间戳与四元点组 `invalid glide stroke` 断言）。
- **iOS 模拟器单测（`iPhone Duo`，`xcodebuild test -scheme MSIMEClientTests`）**：
  - `GlideTypingTests` 专项（含新增 `testGeometryPreservingDownsamplingKeepsEndpointsCornersLoopsAndDwells`、`testFastRequestFormattingPreservesSignAndFractionalZeroPadding` 以及原有 `testDownsamplingKeepsBothEndsWithinTheLimit`、`testALongStrokeStaysWithinTheEngineLimits`）：**7/7 通过**。
- **ONNX 基准与 358 笔真机轨迹实测（Mac Release，`rerank-model-small`）**：
  - `ninekey_glide_onnx_eval`（独立分支）：`daily/48 Top1=38/48 (79.2%) Top3=47/48 (97.9%)`，`context/24 Top1=23/24 (95.8%)`，`multi-stroke/16 Top1=14/16`（十合一组合包达 `15/16 = 93.8%`），零精度回归；
  - `glide26_onnx_eval`：`daily/48 Top1=47/48 (97.9%)`，`context/24 Top1=23/24 (95.8%)`，`multi-stroke/16 Top1=16/16 (100.0%)`；
  - 358 笔真机轨迹微阶段实测（九合一 -> 十合一）：
    - `v3_lex`：`p50 1.61 -> 0.96 ms (-40%)`，`p95 5.19 -> 2.51 ms (-52%)`，`max 12.03 -> 5.13 ms (-57%, 2.35×)`；
    - `user_en`：`p50 0.19 -> 0.11 ms (-42%)`，`max 1.21 -> 0.66 ms`；
    - `sql_w`：`p50 0.91 -> 0.66 ms (-27%)`，`p95 1.40 -> 1.08 ms (-23%)`；
    - `total_glide`：`p50 4.12 -> 2.93 ms (-29%)`，`p95 9.87 -> 6.71 ms (-32%)`，`max 30.00 -> 20.00 ms (-33%)`（最慢单笔 `seq=91` 从 `30.00 -> 19.39 ms`）；
  - 保形降采样一致率（358 笔真机轨迹）：`wirePointLimit = 220` 下将最长 `488` 点压半至 `<= 220`（均值 `147.7 -> 129.9`），Top-1 一致率 **`354/358 (98.9%)`**、Top-3 一致率 **`356/358 (99.4%)`**。
- `pnpm run verify-notes`：通过。

## Alternatives considered

1. **把 `wirePointLimit` 压到 144 并采用纯 RDP 优先抽稀**：
   - 最强理由：能把单笔线协议 JSON 载荷再缩小约 30%。
   - 放弃原因：在 358 笔真机轨迹上实测发现，纯 RDP 优先会把采样集中到弯角、稀疏化直线段，导致 `slow_locations` 的相邻点速度中位数偏斜，且 `144` 上限在宽扁九键上 Top-1 一致率降至 `94.1%`（21/358 漂移）；改为 `220` 配合 3/4 均匀时序骨架 + 全宽边半径起止回环 + 紧容差 `0.03` RDP 后，Top-1 一致率立刻回到 `98.9%`（Top-3 `99.4%`），同时仍将 300–488 点超长笔画压缩 1.5–2.2×。
2. **用单键缓存语句 `SELECT MAX(weight) FROM tbl WHERE key = ?` 替代 `IN (...)` 批量查权**：
   - 最强理由：每表只需 1 条准备语句，逻辑最简单。
   - 放弃原因：在真实 `msime-pinyin.db` 上按滑行批次基准实测，逐键往返 SQLite 的开销达 `0.879 ms/批`，反而是原 `IN (...) ORDER BY`（`0.442 ms/批`）的两倍；改为 `1/4/8/16/32` 固定块长 `IN (...)` 且去掉 `ORDER BY` 后，真实高未命中率下从 `1.018 ms` 降到 `0.506 ms`（2.0× 提速）。
3. **直接原地修改 `PinyinDatabase::query_exact_keys_per_key`**：
   - 最强理由：避免在 `PinyinDatabase` 新增两个公开辅助方法。
   - 放弃原因：仓库已有 20 条精确分配计数回归测试锁死了 `query_exact_keys_per_key` 的历史逐次分配差值，独立提供 `query_max_weights` 与 `query_top_rows_per_key` 既守住全部既有测试，又让滑行大批量热路径获得零 `value` 分配与免排序收益。

## Consequences

- **收益**：在已有 9 项优化基础上，无损把九键滑行引擎核心解码耗时再降 ~30%（`v3_lex` 最高提速 2.35×），并把 120Hz/240Hz 超长轨迹的跨 FFI 序列化与反序列化开销压半以上，同时惠及 26 键与双拼滑行的批量词库查权。
- **验证边界**：全部 Rust/Swift 单测与桌面 Release ONNX/358 笔离线回放已通过；真机 `engine_ms` 与高刷长滑实测降幅待随十合一真机包在 `RCe2027` 上复采确认。
