# Agent Note: iOS 滑行时间线细分（渲染九阶段与候选条五子阶段、引擎三段、缺页数）与顺序测量基准

Status: implemented

## Problem

真机（`RCe2027`，2026-12-19 报告）九键滑行 `render_ms` P50/P95 `10.66/16.21 ms`、`engine_ms` `11.58/25.98 ms`，26 键真机 `engine_ms` `43–56 ms`（仅 6 笔）；而九键真机引擎约为 Mac 引擎内部的 4.4 倍。当时的时间线只有四段（`queue_wait_ms`/`engine_ms`/`main_hop_ms`/`render_ms`，见 [12-09 四段计时](2026-12-09-glide-bos-cache-skip-double-rerank-and-timing.md)），三个问题答不了：

1. `render_ms` 内部是黑盒：12-09 的渲染热路径优化（[candidate-render-hotpath](2026-12-09-ios-candidate-render-hotpath.md)）按读代码找冗余做，单测全绿，真机数字没压下去——渲染侧需要数据，不是更多猜测。
2. 真机口径的 `engine_ms` 混着 FFI、Swift 侧 JSON 解码、快照映射三段，慢 4.4 倍说不清是引擎本身、桥接还是缺页。
3. 没有一套可重复的 Mac 基准来对照：哪些差距是平台差异，哪些是测量错误。

## Decision

- **渲染内部分阶段计时**（新文件 `platforms/ios/SharedUI/core/RenderPhaseTimeline.swift`）：`render()` 分九个阶段（状态更新、候选合并、候选条、面板注释、拼音条、释义调度、在线候选、收尾、其余）；`renderCandidateStrip()` 内部再分五个子阶段 `stripChrome/stripChips/stripLayout/stripPill/stripTransition`，`candidateStripMs` 的口径是父阶段自身加五个子阶段之和，九个顶层阶段之和恒等于计时窗口总长。计时器只在 `GlidePerformanceTimelineRecorder` 开启时读时钟，关闭时 `render()` 路径上只多一次布尔读、零分配、零布局。
- **引擎三段与缺页数**（新文件 `platforms/ios/SharedUI/core/EnginePhaseDiagnostics.swift`）：`enqueueGlide` 输入线程闭包把 `engine_ms` 拆成 FFI（`msimeClientGlideRaw`）、JSON 解码、快照映射三段，并记录调用期间的进程缺页增量。缺页数取 `getrusage(RUSAGE_SELF)` 的 `ru_minflt + ru_majflt`——本机（macOS 27，M5）实测 `ru_minflt` 恒为 0、`ru_majflt` 随缺页增长（新触碰 256 MiB 后 1428 → 21912），`proc_pid_rusage` 的同类字段恒为 0，不可用。
- **顺序测量基准**（新文件 `platforms/ios/KeyboardTests/input/RenderPhaseTimelineBenchmarkTests.swift`）：测试宿主内 Release 构建下，三种布局（原生九键、标准九键、26 键全拼）× 三档长度（`ni`/`nihao`/`zhongguo` 的合成笔迹）× 每档 40 笔，默认门控每组每档 4 笔。**各组按顺序整段测量：建一块键盘、断言布局、等异步重读、量完 120 笔、收起，再建下一块**；量完再断言三块键盘仍是目标布局（只查控制器自身证据）。真实 `typeGlide` 全链路（异步解码、真词块、真上屏），非 mock `textDocumentProxy`。
- **落盘键**（只落毫秒数与整数，不含输入内容；沿用 12-18 笔记的隐私闸与 `documentIdentifier` 门控）：
  - `render_phase_<state_update|candidate_merge|candidate_strip|panel_annotations|spelling_strip|glosses|online_candidates|tail|other>_ms`
  - `render_phase_strip_<chrome|chips|layout|pill|transition>_ms`
  - `engine_phase_<ffi|decode|snapshot>_ms`（同步路径没有，不落）
  - `engine_page_faults`
- 分析脚本 `platforms/ios/scripts/analyze_ios_glide_device_logs.py` 新增候选条内部拆解表、按采样数分档/按笔序分组表、引擎三段表与缺页分档表，`self-test` 全覆盖。

## Alternatives considered

1. **三块键盘共存、交替采样** — 最强理由：各组交替进行能让机器状态漂移均匀摊到每组。放弃原因：共享偏好里只有一份方案与布局样式，产品在每次落笔（`typeGlide` → `synchronizeInputSchemePreference`）和每次出现时都把控制器同步成共享值——共存时后建的块覆盖先建的块：旧版 19 轮基准里标着「九键」的行实际在全拼方案下解码（`engine_ms` 虚高到 24 ms，正确口径约 6.5 ms），数据全部作废；共存还会让九键的空格上屏整轮失效（两轮各有一或两块九键从第一次提交起全部失败，全拼永远正常）。顺序测量后 7/7 轮全绿，轮间极差在几个百分点内，漂移问题由多轮取中位数吸收。
2. **用 `proc_pid_rusage` 拿缺页数** — 最强理由：同一系统调用还能拿到 resident/footprint。放弃原因：实测其 `ri_minflt`/`ri_majflt` 恒为 0（Darwin 上 V2 信息区的缺页字段不随缺页增长），`getrusage` 的 `ru_majflt` 才是活的。
3. **继续按读代码找渲染冗余并直接优化** — 最强理由：12-09 那轮确实清掉了真实的冗余（同步布局 8–9 次收敛到 1–2 次、拼音条记忆化）。放弃原因：Mac 基准显示 `render()` P50 只有 1.06–1.82 ms，九键多出的约 0.4 ms 拆开是词块 +0.2、布局 +0.15、过渡 +0.02，没有单一子阶段占到一半；且真机 7 ms 差距在 Mac 上完全不出现。继续在 Mac 上优化是在解一个不存在的问题，先采真机子阶段数据。

## Consequences

- **真机采样包重建后即可分辨两件事**：真机引擎慢 4.4 倍是引擎内部（FFI 占比同样高）还是内存压力下的重新缺页（`engine_page_faults` 偏大）；九键多出的渲染落在哪个子阶段。Mac 的对照数字已固化在 [2026-12-19-render-phase-benchmark.md](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-19-render-phase-benchmark.md)。
- **成本**：采样开启时每笔 `render()` 多十几次 `CACurrentMediaTime()` 读数与固定槽位累加，Mac 上计时开与关的 `render_ms` 差异在噪声内；引擎三段只在异步路径多两个时间点与两次 `getrusage`。采样关闭时全部路径只多布尔读。
- **旧基准数据作废范围**：2026-12-19 之前三键盘共存轮的九键行（`run-1..3`、`extra-2..4`、`lldb-1..12` 中的九键）不可作为九键口径使用；26 键行与崩溃现场仍可查。
- **遗留**：基准在无调试器下 19 轮出过 1 次收尾崩溃（Auto Layout 引擎 `_engineVar_rawRemove` 断言；lldb 附着下 12 轮零复现，未抓到栈），与 [iOS 键盘重排内存笔记](../bug-fix/2026-11-02-ios-keyboard-reranker-memory.md) 记录的是同一类销毁路径断言，崩溃发生在数据落盘之后，本项不处理。26 键在 Mac 上有约 6–8 ms 的队列/跳回开销而九键没有，原因未知，采真机数据时一并核对。
- **真机采样包的签装流程**（2026-12-19 装机时踩过）：`ios-18pm-install` 脚本的重签只给主程序带 entitlements，framework 和 `.appex` 是裸签——装出来的键盘扩展没有 App Group 权限，组偏好、词典共享与采样落盘全部静默失效（键盘能弹出、点按照常，极易误判成「滑行坏了」）。正确做法：`codesign -f` 逐层重签（`.appex` 与主程序都带描述文件权限并加 `--generate-entitlement-der`），然后用 `xcrun devicectl device install app` 直接安装，不要再过一遍脚本的重签。滑行开关在采样包里应依赖包内置的 `MSIMEValidationEnableGlide=true`（读 Info.plist，不受进程偏好域冲刷影响），不要依赖写 App Group 偏好——运行中的进程会把外部改写的键冲掉。
