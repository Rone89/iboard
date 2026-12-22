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
5. **复核修复轮（2026-12-22，`f508516627`/`4dbb1930c0`/`896cca4f30`/`c34a6d7799` 与对照脚本提交）**——上轮复核发现的三类问题在本轮修复：
   - **预览污染提交样本**：`msime_client_glide` 入口先 `reset_glide_profile()`（引擎侧改为无条件清零），预览/同步提交/异步提交/解析失败/开关切换各自成样本，宿主仍只在请求结束后 take；`enqueueGlide` 失败分支同样 take 丢弃，保持每笔结束线程内不残留。设备毫秒级 `engine_stage_*` 的归因从“预览+提交混合累计”变为每笔独立。
   - **`set/take_glide_profile` 双重信封**：处理器自包一层 `{"ok":true,"value":…}` 而 `response()` 又包一层，Swift `GlideStageProfile` 展开一层后读到的是内层信封——真机/模拟器所有 `engine_stage_*` 实际全为零（单测用单层构造，与线上脱节，所以模拟器全绿）。FFI 改为只返回载荷，Swift 解析器加形状校验（`value` 里再出现 `ok`/`value` 即整体返回 nil，不静默读零），两侧测试钉住单层契约。
   - **跨进程同号错配**：新增 `GlideDiagnosticSessionId`（进程生命周期内一次的随机 16 位十六进制），触摸行与性能行都写 `session_id`；分析脚本 `pair_by_stroke_id` 改按 `(session_id, stroke_id)` 一对一，输出已配对且已处理/已配对但拒绝/非滑行触摸行/仅性能/仅触摸/缺会话号（旧格式报歧义不合并）/重复键/构建号与键区不一致分类计数；主表分段、引擎阶段与分层统计（布局/引擎路径/曲线/手势是否达 1 秒）只统计已配对且已处理的行，全量性能降级为明确标注的附表，终端与 Markdown 同样本集。
   - **计时起点重叠**：`lift_to_request_ms` 与 `total_to_render_ms`（从请求构建入口起算）有重叠不可相加；新增无重叠分段 `lift_to_session_ms`（抬手处理→会话入口）、`request_build_ms`（会话入口→请求就绪）、`build_to_enqueue_ms`（就绪→入队），与 `queue_wait/engine/main_hop/render` 首尾相接铺满全程，旧字段保留回溯并在文档注释标明语义。真实抬手（UITouch 时间戳）到可见帧的测量需另采输入事件与显示帧，本轮未做。
   - **对照完整性**：`compare_s4_runs.py` 新增声明行数/唯一 ID 数核对（截断归档拒绝）、评测程序类型一致（误混内置与 ONNX 拒绝）、共享资源摘要核对（单侧替换词库拒绝）、数据集摘要不同默认拒绝、`build_commit=unknown` 拒绝；跨配置研究经 `--allow-different-programs/datasets/resources` 与 `--allow-unknown-commit` 显式声明并在报告标注。评测统一经 `scripts/run_glide_eval.sh` 注入 `IBOARD_BUILD_COMMIT=$(git rev-parse HEAD)`。

## Consequences

- **已验证（本机，提交基线 `2c026210b7` + 本轮改动）**：
  - 渲染绑定：`swiftc` 独立编译 `RenderPhaseTimeline.swift` + 15 项断言全过，覆盖"正常渲染 → 预览（不渲染）→ 未处理 → 正常渲染"序列——未处理笔 0 开销、无子阶段、不清残留，前后两笔各取完整子阶段；XCTest 版断言写入 `RenderPhaseTimelineTests`。
  - 笔号贯通：分配器串行/并发唯一且单调、性能记录器与共享分配器同序列（离线 5 项断言全过）；`GlideDiagnosticStrokeIdsTests` 覆盖触摸/性能同号落盘、拒绝原因字段、单侧开关不串笔。
  - 评测自证：S4 开发集上 `4.0`（`exe 6a479c1b77a3`）与 `10.0`（`exe abd82cf876bb`）经 `compare_s4_runs.py` 校验后配对，内置与 ONNX 两路均为 `204 → 206/217`、`+2/-0`（`d26_0167 做的`、`d26_0175 对方`），样本 ID 一致无重复；同权重/同程序比较被明确拒绝（exit 1）。自证在验证过程中就抓到一次真实错标（target 内残留 4.0 二进制被当 10.0 运行，输出首行 `shape_dir_scale=4.0` 暴露）。
  - P0-3：引擎侧 `glide_profile_sample_accumulates_only_when_enabled_and_resets_on_take` 单测（关闭无操作、开启累计、take 清零）通过，`--lib glide` 242 通过 / 0 失败；Swift 侧 `GlideStageProfile` 解析与 `engine_stage_*`/分段落盘字段由 `GlideDiagnosticStrokeIdsTests` 覆盖；改动文件全部通过 iOS 17 simulator SDK 解析检查；`xcodegen generate` 仅新增两条源引用。
- **日志分析跟进**（`daf95b10ce`）：[analyze_ios_glide_device_logs.py](../../../../platforms/ios/scripts/analyze_ios_glide_device_logs.py) 新增“笔号配对（stroke_id）”汇总段——两侧带笔号行数、同号配对数、仅触摸（点按/取消/丢弃）与仅性能计数、`reject_reason` 计数、构建号分布、按下→反馈→抬手→请求分段与 `engine_stage_*` 九段分位数；旧格式日志如实报未配对，不再按时间就近猜测，self-test 通过。
- **模拟器实测（iPhone Duo，iOS 27.1，`build-for-testing` 后 `-only-testing` 三组 + 回归五组）**：`RenderPhaseTimelineTests` 21/21、`GlideDiagnosticStrokeIdsTests` 7/7、`EnginePhaseDiagnosticsTests` 4/4；`GlideLivePreviewAndUndoTests` 19/19、`GlideStartReplayTests` 10/10、`GlideStartSpecTests` 7/7、`GlideStartTouchRecorderTests` 3/3；`GlideTypingTests` 48 用例 2 条断言失败，失败用例即既有债务 `testGlideIsArmedOnlyOnTheQuanpinLettersWithTheSettingOn` 第 913/914 行（韩文/五笔，精简版 `isOfferedByEdition` 仅开放全拼/九键），无新增回归。跨项目回放 `check_iboard_compat.sh` 224/224、Gboard 原型 94 测试通过。
- **待验证 / 边界**：下一轮真机录制（验证按 `(session_id, stroke_id)` 配对、`engine_stage_*` 真实落盘与长短滑分解）仍待执行；此前归档的 `engine_stage_*` 因双重信封全为零，不能用于归因，需要重采；历史 S4 存档 `build_commit` 均为 `unknown`，新归档一律经 `run_glide_eval.sh` 注入，核对旧档用 `--allow-unknown-commit`；同步路径（非异步）不经 FFI，`engine_stage_*` 为 nil——生产键盘默认异步，影响有限；真实抬手到可见帧的端到端测量（输入事件时间戳 + 显示帧）本轮未做。
- **真机数据链路修复（2026-12-22 下午，`d7e464a0c1`/`1efc8587f0`/`f9feeb1d6e`）**：设备构建暴露第三层断点——`MSIMEHostAPI` 动态库的 `-Wl,-exported_symbols_list` 清单缺两个新 FFI（测试目标静态链所以模拟器全绿，正式扩展链接即失败）；补齐后装机又发现信封修复的另一半：`decodeResponse` 本就会解掉 `{"ok","value"}` 信封，Swift 拿到的是裸样本，`GlideStageProfile` 的 guard 反而拒绝 → 键全不落盘。解析兼容裸样本/单层信封、仍拒双信封，测试补裸样本断言。调试设施：扩展进程自诊断探针（进程内 App Group/目录/开关/门控/take 原始返回写 JSON 到扩展沙盒）与组容器日志镜像（设备拷贝策略挡住 devicectl 访问 Shared/AppGroup，只能拉扩展沙盒或走 App 内 ShareLink）。另确认：无「完全访问」键盘写不进 App Group（录制硬前提）；键盘扩展在 iOS 27.3 beta 上偶发 `_UITextDocumentInterface` 悬垂 SIGSEGV（12-19/21/22 各一次，既有模式）。**首批真机数据验证通过**（63 触摸/51 性能行/3 会话）：配对 51、点按 12 仅触摸、重复 0；`engine_stage_*` 首次非零（matcher 0.21 / beam 7.45 / 词典 3.38 ms·5 千次评估 / dict_rank 4.75 / rerank 3.59 / post_decode 0.66，P50）；无重叠分段全量落盘；<1s 46 笔、≥1s 5 笔分层可用；engine P50 23.15 ms、首帧代理 P50 34.7 ms、内存峰值 83 MiB。
- **任务 E2 Beam 搜索规模（2026-12-22 晚，`28a574b867`）**：`GlideProfileSample` 新增 `beam_expansions`、`beam_states_peak`、`beam_pruned`，只在 `glide_profile_enabled()` 为真时于 `run_with_mode_and_budget` 循环内累加（普通路径零成本），在返回前汇入 thread-local；`glide_profile_records_beam_search_scale` 用例验证三项均非零；Swift `GlideStageProfile` 与性能行（`engine_stage_beam_expansions/states_peak/pruned`）、分析脚本 `BEAM_SCALE_KEYS` 与「Beam 搜索规模」小节同步。复用 E1 的测试级互斥锁避免全局开关竞态。引擎 glide 245 通过、模拟器 14/14、脚本 self-test 通过。**待真机复测**看 #31/#90 的实际数字。
- **复核修复轮验证（2026-12-22）**：`glide_profile_isolation.rs` 集成测试 3/3——同一合成轨迹下无预览/1 次预览/4 次预览/取消/坏请求/开关切换各前缀，提交样本与“先取走预览样本”的对照逐计数器一致，坏请求残留为零，预览自身评估非零（小词库现场编译 `msime-glide.bin`，SQLite 回退路径评估为零样本不可用）；分析脚本 self-test 扩展配对夹具全过（乱序、轮转、两次启动同号、重复行、取消、单侧开关、旧格式、构建号不一致；配对 1 笔 20 ms、未配对 2 笔 1 ms 时主表恰为 1 笔、P50 20 ms）；`test_compare_s4_runs.py` 合成验收全过（真实 S4 开发集 217 ID 与真实资源摘要，正确配对复现 204 → 206，六类不完整对照全部非零退出）；模拟器 iPhone Duo（iOS 27.1）完整 `build-for-testing` 后 `EnginePhaseDiagnosticsTests` 7/7、`GlideDiagnosticStrokeIdsTests` 8/8、`RenderPhaseTimelineTests` 21/21、`GlideLivePreviewAndUndoTests` 19/19、`GlideStartReplayTests` 10/10、`GlideStartSpecTests` 7/7、`GlideStartTouchRecorderTests` 3/3、`GlideTypingTests` 48 用例 2 失败仍为既有债务（韩文/五笔，第 913/914 行）；跨项目回放 qwerty 112/112、t9 112/112；host-api 全量 lib 测试 1163 通过，2 失败为基线既有债务（`pack_downloads` 的 `local-translation` 特性门控、C 头文件与导出同步），与本轮无关；真机 Rust 库 `target/ios/device/libmsime_host_api.a` 重建后 `msime_client_set/take_glide_profile` 符号齐备，模拟器库同步重建。

- **任务 E1 候选处理互不重叠拆分（2026-12-22 晚，`82782d9f7c` 引擎 + `ba5b3b7172` 接线）**：`GlideProfileSample` 新增 `post_collect_batches_ms`、`post_first_rerank_ms`、`post_second_rerank_ms`、`post_merge_ms` 与数量字段（读音数/行数/候选数/二次重排标志）、`compositional_hits`；`rerank_ms` 保留为两次重排之和、`post_decode_ms` 为收集+首轮（旧语义不变并注明包含关系，不可与新拆分相加）。`session::tests::glide_profile` 两组用例（无二次重排 / 固定位 `head_changed` 触发二次重排）2/2；`glide_profile_isolation` 3/3；引擎 glide 244 通过（发现并修复全局 `GLIDE_PROFILE_ENABLED` 的测试竞态：加 `GLIDE_PROFILE_TEST_LOCK` 串行化后连跑 6 轮稳定）；模拟器 14/14；脚本 self-test 通过。旧 13 笔九段相加超引擎总耗时的原因（后处理嵌套重排）由新拆分可直接核对，待真机复测。

- **F1/F2/F3 复核修复（2026-12-22 晚，`5924290248`/`f693cc087c`/`34dc1a45c1`/`ba81815e33`）**：复核指出旧引擎字段可能被补零、续滑绕过单笔计时、二次重排分母错位、Beam 剪枝单位混杂。修复：`GlideProfileSample` 加 `profile_schema=3`、`post_path` 与 `post_*_executed` 执行标记、续滑 `post_multi_lattice_ms/candidates`/`post_backtrack_ms`；Swift 字段改 Optional 区分缺失/非适用/实测零（布尔不当数值，缺键不写伪零）；分析器按 missing/partial/complete 分组、分位数只在适用完整行算、触发率同分母、统一公式 `round((n-1)*p)` 并注明与 07:05 报告 `ceil(n*p)-1` 差异；Beam 精确计数按同单位拆分（尝试=可达+字典+进入几何；进入=淘汰+保留），旧 `beam_expansions/beam_pruned` 保留历史语义；Swift 写入改回完整字面量键（包检查工具漏检动态拼接）；F3 重链重打包 `check_iboard_glide_package.py` 两端 5/5+3/3 返回 0，旧 18pm 包返回 1。验证：引擎 `glide` 246 通过 3 忽略、`glide_profile` 5/5、isolation 3/3、模拟器 16/16、self-test 通过。待重新 18pm 签装后小批现场采集验证。

- **G1/G2/G3 离线验收修复（2026-12-22 深夜，`6c93ab3f6f`/`7a3f94abe7`/`8698c18a4f`）**：复核发现 `JSONSerialization` 的 `NSNumber` 0/1 经 Swift 桥接会被 `is Bool`/`as? Bool` 误判为布尔，旧实现把数值 0/1 丢弃（10 条合成样本完整 Beam 0/10）；改 `CFGetTypeID(num) != CFBooleanGetTypeID()` 判数值、布尔只认 CFBoolean，计数拒负数/小数/越界，补真实 JSON 字节往返测试。分析器改按 `post_path` 区分单笔/续滑词网格/回溯/其他，新增 `post_multi_lattice_executed`/`post_backtrack_executed` 独立执行标记（词网格跑空可转回溯），字段完整性按值/类型判定（null/字符串/布尔不算），续滑不进入单笔分母。`check_pipeline.py` 退出 0（Beam 10/10、单笔 5、续滑 5、二次重排 4/5=0.8）；引擎 `glide` 247 通过、`glide_profile` 6/6、isolation 3/3、模拟器 17/17、self-test 通过。G3 复跑 S4 206/216/217 与存档逐 ID 一致，11 条错例归因：7 读音排序（切角 5 条几何先败、低频 2 条词典压过）+ 4 同音汉字排序（第 2，词频序列）。

## Alternatives considered

- **给 `RenderPhaseRecord` 加代次字段而不是令牌筛选**：需改所有构造点与既有测试的相等断言；令牌只加一个静态筛选函数，`takePendingRecord()` 旧接口原样保留，改动面更小，已采用。
- **在 `GlideStartTouchRecorder` 内自建笔号而性能侧沿用原计数器**：两表仍无法按笔配对，等于只加字段不解问题，否决。
- **把拒绝原因写进触摸行 `out` 字段**：`out` 描述手势结局（glide/tap/cancelled），引擎层拒绝发生在抬手之后，写进触摸行会把两套语义混在一列；改在性能行新增 `reject_reason`，两侧各留各的语义。
- **在 `onnx-rerank` 里手写哈希而避开新增 `sha2`/`hex` 依赖**：自造摘要无法与既有审计记录（SHA-256）对齐，复用工作区已有 `sha2` + `hex = "0.4"`（缓存内离线可解，Cargo.lock 仅 +2 行）。
