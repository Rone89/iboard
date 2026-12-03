# Agent Note: iOS 滑行预览队前 O(1) 取消、抬手优先与九键自适应尾随合并

Status: implemented

## Problem

在 [iOS 滑行实时候选预览与滑后退格一键撤整词](./2026-11-22-ios-glide-live-preview-and-word-undo.md) 落地后，对照九键主机回放（预览 p95 35.10 ms、提交 p95 64.46 ms）与源码核查，实时预览调度存在两处瓶颈：

1. **在途只读预览队头阻塞抬手提交**：`MetasequoiaInputSessionBridge.previewGlideAsync` 与 `enqueueGlide` 共用同一条 `MSIMEInputThread.shared` 串行队列；虽然 `KeyboardViewController` 在主线程回调里校验了 `glideLivePreviewGeneration`，但后台线程在调用 `msimeClientGlideRaw` 前没有代次取消判定，排队中的慢预览仍会跑完整轮解码，直接拖慢紧随其后的抬手 `enqueueGlide`。
2. **固定 55ms 节流未区分九键与忙时负载，且在途期间丢弃最新轨迹**：九键高歧义路径与低端设备预览耗时较高时，55ms 固定间隔容易反复排队；而在 `inFlight == true` 期间到达的最新手指轨迹被直接丢弃，若手指随即停顿，需要等下一事件或抬手才能看到最新预览。

## Decision

1. **桥接层原子预览代次与队前 O(1) 取消（[MetasequoiaInputSessionBridge.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift)）**：
   - 新增受 `glidePreviewTokenLock` 保护的 `glidePreviewToken` 与 `cancelPendingGlidePreviews()`。
   - 仅对携带 `"preview":true` 的只读实时预览分配并校验代次（携带 `"english_only":true` 但无 `"preview":true` 的纯英文抬手提交不参与淘汰）；新预览入队、手势冻结/清空、异步 `enqueueGlide` 与同步 `glide` 均立即递增代次。
   - `MSIMEInputThread.shared.async` 在调用 `msimeClientGlideRaw` 前后各核对一次代次：若已过期则直接 O(1) 跳过解码并记录 `skippedStaleGlidePreviewCount`，让排在后面的抬手提交第一时间接管线程且绝不被旧预览覆盖。
2. **九键自适应合并与尾随最新轨迹合并器（[GlideLivePreviewAndUndo.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
   - `GlideLivePreviewPolicy.effectiveMinimumInterval(isNineKey:lastDecodeDuration:)` 按布局与上一轮预览耗时自适应调整最小间隔：26 键常态 `55ms`（忙时 `>= 35ms` 退让至 `80ms`），九键常态 `80ms`（忙时 `>= 30ms` 退让至 `100ms`）。
   - 新增纯值类型 `GlideLivePreviewCoalescer` 收口 `KeyboardViewController` 原本分散的 4 个预览状态字段：在途期间新到达的 `onMoved` 仅覆写单槽 `pending`（永远保留最新轨迹、不积压队列），上一轮完成时若仍属当前代次则立即消费 `pending`；手势开始、冻结或清空时统一 `reset()` 并调用 `session.cancelPendingGlidePreviews()`。

## Alternatives considered

- **为滑行预览另开一条独立并发 Rust 会话线程**：`msime_client_glide` 读的是同一会话句柄上的动态词库、个人语境与活跃组字，复制第二套会话会成倍增加内存占用（触碰 iOS 键盘扩展 Jetsam 红线）且难以保持组字态同步；在现有串行线程上做队前 O(1) 原子代次跳过零额外内存成本，已能消除排队阻塞。
- **直接把全平台最小预览间隔一刀切拉长到 100ms**：26 键 GlideBeam 路径预览耗时仅 ~1–3ms，拉长到 100ms 会明显削弱 26 键跟手性；按布局和上轮耗时自适应分档（55ms / 80ms / 100ms）兼顾 26 键跟手性与九键/慢机流畅度。

## Consequences

- **收益**：抬手提交不再被排队中的过期只读预览阻塞、跨手势旧预览零覆盖，九键与慢设备预览自动退让至 80–100ms 且在途期间保留最新轨迹不漏帧；`KeyboardViewController` 预览状态收口至纯值合并器，易于单测维护。
- **代价与后续关注**：已在 `MSIMEInputThread` 上开始执行的单次 C ABI 解码无法中途抢占，极端慢机上最坏仍需等待当前这一笔在途预览收尾；后续可在真机实测首帧、抬手到候选 p95 与三档间隔体感对比。
- **验证**：由 [GlideLivePreviewAndUndoTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideLivePreviewAndUndoTests.swift)（新增自适应间隔、尾随最新轨迹合并与跨代次丢弃、桥接队前跳过过期预览单测）、[GlideEngineTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideEngineTests.swift) 与 `pnpm run verify-notes` 覆盖验证。
