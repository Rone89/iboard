# Agent Note: 真机滑行可追溯性 P0（渲染串笔修复、共享匿名笔号、评测程序自证与逐笔耗时分解）

Status: implemented

## Problem

[首轮真机分析](../../../../device-glide-2026-12-22/README.md)（`gboard` 仓）暴露三类可追溯性缺陷：

1. **渲染耗时串笔**：性能 ID 23 / 61 两笔 `handled=false` 的滑行跳过了 `render()`，但 `fallbackGlideToSession` 的记录闭包无条件 `RenderPhaseTimeline.takePendingRecord()`，把上一笔（或普通打字）`render()` 留在共享槽里的子阶段（候选栏 4.59 / 8.94 ms）错记到未处理笔上；`render_ms` 为 0 而子阶段非 0 即其症状。
2. **两份日志没有共享笔号**：`glide-start-touches.jsonl` 与 `glide-performance-timeline.jsonl` 各自计数，分析只能靠"性能记录向前 100 ms 内有且仅有一条触摸"的时间就近匹配，且该匹配依赖本批时间分布；缺构建号、输入方案、起滑曲线、实际引擎路径与拒绝原因。
3. **抬手后耗时无法定位瓶颈**：首轮 75 笔已处理请求中 7 笔渲染返回超过 50 ms 且引擎占其累计耗时 90.2%，但 `engine_phase_ffi_ms` 只有 FFI/解码/快照三段，无法区分匹配、束搜索、词典、组词、重排与序列化各自的成本；两表也没有“按下→首次起滑反馈→真实抬手→请求就绪”的分段。
4. **评测程序无版本自证**：S5 ONNX 对照曾把 4.0 二进制的输出误标为 10.0 归档（[复核记录](../../../gboard仓/S5_ONNX_AUDIT_2026-12-22.json) 以 S4 开发集首选数校对才纠正，4.0=597 vs 10.0=602/626）；两个评测程序（`glide26_p2_baseline`、`s4_blind_eval`）既不输出实际编入的 `SHAPE_DIR_SCALE`，也不校验数据集样本 ID 重复，`compare_s4_runs.py` 无法发现"同权重自比"或错标程序。

## Decision

1. **渲染子阶段绑定本次调用**（[RenderPhaseTimeline.swift](../../../../platforms/ios/SharedUI/core/RenderPhaseTimeline.swift)、[KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)）：
   - 新增 `beginCall()` 调用令牌（每次 `render()` 递增）与 `setPendingRecord(_:token:)`/`takePendingRecord(onOrAfter:)`；`render()` 在 defer 里连同令牌一起写入。
   - 手势侧在抬手前取令牌快照 `glideRenderTokenMark`，`handled=true` 时仅消费令牌大于快照的记录，`handled=false` 时完全不触碰槽位——未渲染的笔不再消费、也不清掉无关残留。
2. **贯通匿名笔号**（新增 [GlideDiagnosticStrokeIds.swift](../../../../platforms/ios/SharedUI/core/GlideDiagnosticStrokeIds.swift)）：
   - 进程内单调分配器，`GlideTypingGesture` 每次按下分配一次并保留到下一笔，触摸行与性能行同号；`GlidePerformanceTimelineRecorder.allocateStrokeId()` 改为委托同一分配器。
   - 触摸行新增 `stroke_id`、`build`；性能行新增 `engine_path`（`builtin`/`glidebeam_sync`/`glidebeam_async`）、`reject_reason`（`engine_unhandled`/`superseded_by_newer_gesture`/`stale_epoch`/`scheme_changed`/`mode_changed`/`credential_field`/`document_changed`/`not_armed`/`request_build_failed`）、`build`、`scheme`、`curve`；异步交付的取代与过期分支也补写带原因的时间线行。
   - 隐私边界不变：全部字段为匿名枚举/毫秒数/版本号，不写输入正文、坐标与候选文字。
3. **评测程序自证**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs) 新增 `compiled_shape_dir_scale()` 并经 `glide.rs`/`lib.rs` 导出；[glide26_p2_baseline.rs](../../../../crates/engine/examples/glide26_p2_baseline.rs)、[s4_blind_eval.rs](../../../../crates/onnx-rerank/examples/s4_blind_eval.rs)、[compare_s4_runs.py](../../../../scripts/compare_s4_runs.py)）：
   - 两个评测程序输出并（`s4_blind_eval` 还写入结果文件首行）attestation：实际编入权重、`IBOARD_BUILD_COMMIT`（未设置则 `unknown`）、重排开关、可执行文件 SHA-256、词库/模型摘要、数据集摘要与样本 ID 数。
   - 两个程序预扫数据集，重复样本 ID 直接报错退出；`glide26_p2_baseline` 新增第 4 参数输出与 `ResultEntry` 同构的逐样本 JSONL，供 `compare_s4_runs.py` 直接配对。
   - `compare_s4_runs.py` 校验两侧 attestation：程序哈希相同报错、权重相同报错（`--allow-same-weights` 可豁免）、重复 ID 报错、缺自证行报错（`--trust-unattested` 可豁免旧归档）。

4. **分解耗时**（[engine `GlideProfileSample`](../../../../crates/engine/src/pinyin/glide.rs)、[ffi/input.rs](../../../../crates/host-api/src/ffi/input.rs)、[MetasequoiaInputSessionBridge.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)、[GlidePerformanceTimelineRecorder.swift](../../../../platforms/ios/SharedUI/core/GlidePerformanceTimelineRecorder.swift)）：
   - 引擎侧复用既有 thread_local `GlideProfileSample`（matcher/beam/词典 regular+long/组词/sqlite 兜底/词典重排/重排/后处理），补 `serde::Serialize` 并新增两个 FFI 导出：`msime_client_set_glide_profile`（诊断开关，关闭时埋点只走一次原子读）与 `msime_client_take_glide_profile`（取走并清零当前输入线程的累计）。
   - Swift 侧在 `MSIMEInputThread` 同一线程、每次异步滑行解码完成后逐笔 take（与该笔一一对应），解析为 `GlideStageProfile` 随 `GlideExecutionTiming` 交给性能行；性能时间线开关打开时由 `configureDiagnosticLog()` 同步开/关引擎计时。
   - 同一单调时钟（`CACurrentMediaTime`）分段：`GlideTypingGesture` 在按下处理、首次起滑反馈（`onBegan`，预览/触感启动处）、抬手处理三处打点，`fallbackGlideToSession` 在请求构建完成处打点；性能行新增 `down_to_feedback_ms`、`feedback_to_lift_ms`、`lift_to_request_ms` 与 `engine_stage_*` 九段毫秒/评测数/超时标志，`firstFrameProxyMs` 仍单列为事务回调代理指标。同步路径不经 FFI，`engine_stage_*` 为 nil。

## Consequences

- **已验证（本机，提交基线 `2c026210b7` + 本轮改动）**：
  - 渲染绑定：`swiftc` 独立编译 `RenderPhaseTimeline.swift` + 15 项断言全过，覆盖"正常渲染 → 预览（不渲染）→ 未处理 → 正常渲染"序列——未处理笔 0 开销、无子阶段、不清残留，前后两笔各取完整子阶段；XCTest 版断言写入 `RenderPhaseTimelineTests`。
  - 笔号贯通：分配器串行/并发唯一且单调、性能记录器与共享分配器同序列（离线 5 项断言全过）；`GlideDiagnosticStrokeIdsTests` 覆盖触摸/性能同号落盘、拒绝原因字段、单侧开关不串笔。
  - 评测自证：S4 开发集上 `4.0`（`exe 6a479c1b77a3`）与 `10.0`（`exe abd82cf876bb`）经 `compare_s4_runs.py` 校验后配对，内置与 ONNX 两路均为 `204 → 206/217`、`+2/-0`（`d26_0167 做的`、`d26_0175 对方`），样本 ID 一致无重复；同权重/同程序比较被明确拒绝（exit 1）。自证在验证过程中就抓到一次真实错标（target 内残留 4.0 二进制被当 10.0 运行，输出首行 `shape_dir_scale=4.0` 暴露）。
  - P0-3：引擎侧 `glide_profile_sample_accumulates_only_when_enabled_and_resets_on_take` 单测（关闭无操作、开启累计、take 清零）通过，`--lib glide` 242 通过 / 0 失败；Swift 侧 `GlideStageProfile` 解析与 `engine_stage_*`/分段落盘字段由 `GlideDiagnosticStrokeIdsTests` 覆盖；改动文件全部通过 iOS 17 simulator SDK 解析检查；`xcodegen generate` 仅新增两条源引用。
- **日志分析跟进**（`daf95b10ce`）：[analyze_ios_glide_device_logs.py](../../../../platforms/ios/scripts/analyze_ios_glide_device_logs.py) 新增“笔号配对（stroke_id）”汇总段——两侧带笔号行数、同号配对数、仅触摸（点按/取消/丢弃）与仅性能计数、`reject_reason` 计数、构建号分布、按下→反馈→抬手→请求分段与 `engine_stage_*` 九段分位数；旧格式日志如实报未配对，不再按时间就近猜测，self-test 通过。
- **模拟器实测（iPhone Duo，iOS 27.1，`build-for-testing` 后 `-only-testing` 三组 + 回归五组）**：`RenderPhaseTimelineTests` 21/21、`GlideDiagnosticStrokeIdsTests` 7/7、`EnginePhaseDiagnosticsTests` 4/4；`GlideLivePreviewAndUndoTests` 19/19、`GlideStartReplayTests` 10/10、`GlideStartSpecTests` 7/7、`GlideStartTouchRecorderTests` 3/3；`GlideTypingTests` 48 用例 2 条断言失败，失败用例即既有债务 `testGlideIsArmedOnlyOnTheQuanpinLettersWithTheSettingOn` 第 913/914 行（韩文/五笔，精简版 `isOfferedByEdition` 仅开放全拼/九键），无新增回归。跨项目回放 `check_iboard_compat.sh` 224/224、Gboard 原型 94 测试通过。
- **待验证 / 边界**：下一轮真机录制（验证按 `stroke_id` 配对、`engine_stage_*` 落盘与长短滑分解）仍待执行；`build_commit` 目前为 `unknown`，需在构建脚本注入 `IBOARD_BUILD_COMMIT` 后才记录提交号；同步路径（非异步）不经 FFI，`engine_stage_*` 为 nil——生产键盘默认异步，影响有限；`build_commit` 目前为 `unknown`，需在构建脚本注入 `IBOARD_BUILD_COMMIT` 后才记录提交号。

## Alternatives considered

- **给 `RenderPhaseRecord` 加代次字段而不是令牌筛选**：需改所有构造点与既有测试的相等断言；令牌只加一个静态筛选函数，`takePendingRecord()` 旧接口原样保留，改动面更小，已采用。
- **在 `GlideStartTouchRecorder` 内自建笔号而性能侧沿用原计数器**：两表仍无法按笔配对，等于只加字段不解问题，否决。
- **把拒绝原因写进触摸行 `out` 字段**：`out` 描述手势结局（glide/tap/cancelled），引擎层拒绝发生在抬手之后，写进触摸行会把两套语义混在一列；改在性能行新增 `reject_reason`，两侧各留各的语义。
- **在 `onnx-rerank` 里手写哈希而避开新增 `sha2`/`hex` 依赖**：自造摘要无法与既有审计记录（SHA-256）对齐，复用工作区已有 `sha2` + `hex = "0.4"`（缓存内离线可解，Cargo.lock 仅 +2 行）。
