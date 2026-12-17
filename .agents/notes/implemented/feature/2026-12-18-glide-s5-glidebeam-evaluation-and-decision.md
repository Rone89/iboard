# Agent Note: S5 GlideBeam 26 键受控评测决策、单次接管加固与 S1.3 手势不变式验证

Status: implemented

## Problem

在 iOS 26 键内置滑行引擎完成 Stage 1 强切角专项调优与 Stage 2 延迟冲刺后，需要按规划（S5.1–S5.3）在固定数据集、词库与 ONNX 神经重排条件下完成对独立候选后端 `GlideBeam`（`libglide_ios_bridge.a` + `glide.wmdict`）的受控 A/B/C 对比与供应链/内存/许可审计，同时补齐异步 `GlideBeam` 路径的编辑器归属守卫与 S1.3 手势状态机交互不变式验证。

## Decision

1. **受控 A/B/C 评测与 S5.3 默认后端决策（[2026-12-18-s5-glidebeam-decision.md](../../../../docs/measurements/2026-12-17-ios-glide/2026-12-18-s5-glidebeam-decision.md)）**：
   - 在 iOS Simulator (`MSIMEKeyboardTests`) 对接真实 `libglide_ios_bridge.a` 导出 `dev_26key`（217 条）与 `holdout_26key`（617 条）共 997 笔的 Top5 读音、真实分数与耗时，再通过新增的 [s5_glidebeam_eval.rs](../../../../crates/onnx-rerank/examples/s5_glidebeam_eval.rs) 在相同 `EngineResources` + `rerank-model-small` ONNX 下运行三组对照：
     - **A 组（内置 `msime`）**：`holdout_26key` 汉字 `Top1 = 591/617 (95.79%, CI=[93.90%, 97.11%])`、`Top3 = 98.87%`、`Reading Top5 = 97.89%`、`e2e P50/P95 = 5.47/17.40 ms`。
     - **B 组（`GlideBeam` 外部读音）**：`Top1 = 473/617 (76.66%)`、`Reading Top5 = 82.01%`、配对 `vsA = +0/-118 (McNemar p = 0.0000)`，其中强切角 `corner_cut` 仅 `14/80 (17.50%)`。
     - **C 组（`GlideBeam` + 低置信度分差 `< 1.5` 内置补召回）**：触发 `215/617`（34.8%）后仍只有 `551/617 (89.30%)`、`vsA = +0/-40 (p = 0.0000)`，串联 `e2e P95 = 11.55 ms`。
   - 此外，`GlideBeam` 需额外 `2.38 MiB` `glide.wmdict`、模拟器运行时 `+2.44 MB` `phys_footprint`、`CC BY-SA 4.0` 衍生声明要求且上游 `GlideEngine.xcframework` 不在本地，因此 **S5.3 正式决定保留内置 `msime` 为出厂默认，生产扩展不接入 `GlideBeam`**。
2. **S5.3 异步归属与单次接管加固（[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)）**：
   - 为 `decodeGlideWithGlideBeamAsync` 与 `scheduleGlideLivePreview`（`#if GLIDE_ENGINE_LINKED` 分支）补齐 `document / epoch / scheme / chinese / credential` 五项编辑器归属守卫，防止异步 `GlideBeam` 回调跨框提交。
   - 补齐 iOS (`GlideEngineTests`) 与 Rust (`glide_adaptive.rs`) 单次接管单测，验证外部未就绪、内存释放或外部读音无效时每笔至多触发一次内置解码并保留既有组字。
3. **S1.3 手势状态机加固与自动化矩阵（[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[NineKeyLiftAndEditorOwnershipTests.swift](../../../../platforms/ios/KeyboardTests/input/NineKeyLiftAndEditorOwnershipTests.swift)）**：
   - 在 `early_rollover / short_slip / ended / touchesCancelled` 出口统一先置 `unfinished = false` 再变更状态与发回调，防止重入 `reset()` 重复触发 `onCancelled`；在 `touchesEnded` 补全 `coalescedTouches` 采样读取并验证九键抬手补判 `1 起滑 / 1 结束 / 0 预览 / 0 额外点按` 与全交互矩阵。

## Alternatives considered

- **在生产扩展中默认切换为 `GlideBeam` 或双引擎并行加载**：`GlideBeam` 在延迟基准下较未优化会话路径曾有一定单次解码速度优势（纯几何 `P50 = 1.26–1.44 ms`），但经 Stage 1/2 优化后水杉内置引擎已达成 `holdout 95.79%` 与 `daily commit P95 18.24 ms`，而 `GlideBeam` 带来 `-19.13 pct` 绝对准确率跌幅、强切角 `17.50%` 崩塌与额外内存/包体/许可负担，因此不采纳。
- **使用 C 组低置信度分差回退内置作为生产折中方案**：即便把约 35%–39% 的笔画转回内置重跑，`holdout` 准确率仍显著落后内置 A 组 `-6.49 pct`（`+0/-40, p = 0.0000`），且同时背负两套引擎内存与串联长尾，没有上线价值。

## Consequences

- `GlideEnginePreference` 保持出厂默认 `.msime`，生产 `.appex` 保持精简与零 `gk_*` 符号。
- `MSIMEKeyboardTests` 保留 `GlideBeam` 静态链接用于持续回归与归属守卫验证；测试侧新增 `MSIME_S5_BENCH_OUT` 环境变量门控基准导出，默认跳过不影响常规单测速度。
- 验证：离线 `lift.csv` 逐字节一致、`cargo test -p msime-engine --lib`、`s5_glidebeam_eval`、`MSIMEKeyboardTests` 7 套件与 `pnpm run verify-notes` 全绿，真机人工 100+100 采样清单已落盘待人工复验。
