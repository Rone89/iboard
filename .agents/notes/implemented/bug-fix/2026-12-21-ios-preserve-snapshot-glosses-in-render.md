# Agent Note: 修复 `render(...)` 后误清本帧自带候选释义的问题

Status: implemented

## Problem

在 [iOS 模拟器依赖重建、工程重生成与测试验收](../testing/2026-12-21-ios-simulator-staging-and-test-verification.md) 中，`GlideTypingTests` 有 3 项双语英文候选测试稳定失败：

- `testBilingualEnglishCandidatesHideRedundantEnglishCaptions`
- `testBilingualEnglishCandidatesKeepUsefulChineseMeaningsWithoutSpellingHints`
- `testEveryBilingualEnglishAlternativeHidesTheDecodedSpelling`

三者均报错候选按钮 `accessibilityLabel` 缺失 `释义`。追踪链路后确认根因不在 `BilingualCandidateCaptionPolicy` 或 `CandidateGlossPreference`：[KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift) 的 `render(...)` 先把 `snapshot.candidateGlosses` 写入 `visibleCandidateGlosses` 并调用 `renderCandidateStrip()` 绘制出 `释义`，紧接着第 350 行在 `glossResponseEpoch == nil` 时调用 `scheduleCandidateGlosses(panelAlreadyRefreshed: true)`；而 `scheduleCandidateGlosses` 已不再启动异步查词，只剩“若 `hadVisibleGlosses` 为真则将 `visibleCandidateGlosses` 置空并立即重画候选条”，当场擦除了本帧 `snapshot` 自带的全部释义（还额外多跑了一次 `renderCandidateStrip()`）。

## Decision

在 [KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift) 中为 `scheduleCandidateGlosses` 增加向后兼容的默认参数 `clearVisibleGlosses: Bool = true`：

- `render(...)`（第 350 行）调用 `scheduleCandidateGlosses(panelAlreadyRefreshed: true, clearVisibleGlosses: false)`：保留本帧 `snapshot` 自带的 `visibleCandidateGlosses`，同时照常递增 `candidateGlossEpoch`、清空 `candidateGlossRequestedGeneration` 与旧的附加语言词典缓存 `candidateTargetGlosses`，并在清掉 `candidateTargetGlosses` 时补刷候选条与面板；
- `viewWillAppear`（`KeyboardViewController.swift:1560`）与偏好重载（`KeyboardViewController+CandidatePanels.swift:455`）继续使用默认值 `clearVisibleGlosses: true`，保持原有清理语义不变。

另外确认保持 [stage-glide-engine.sh](../../../../platforms/ios/stage-glide-engine.sh) 中的原有 SHA-256 锁值不变（`glide.wmdict` 重编哈希已完全匹配 `9b1a39c1...`，两切片 `.a` 因本机工具链版本不同产生差异且生产扩展未链接 `GlideBeam`，不静默放宽锁值）。

## Verification

目标模拟器：`iPhone Duo`（`04780036-FD65-4893-BEC1-1401DD821C06`，`iOS 27.1`，ad-hoc 签名）。

| 测试范围 | 修复前 | 修复后 |
| --- | --- | --- |
| `GlideTypingTests` | 44/48（12 断言失败） | **47/48**（仅余 `.korean`/`.wubi` 2 断言，属 `isOfferedByEdition` 精简版策略） |
| 3 项 `testBilingualEnglish*` | 全部失败（缺 `释义`） | **3/3 通过** |
| `CandidateGlossCardTests` | — | **8/8 通过（1 跳过，0 失败）** |
| `KeystrokeLatencyTests/testOfflineGlossMetadataRenderKeepsTheRequestUntilInputChanges` | — | **通过** |

注：`MSIMEApp` Release 模拟器构建与启动已在上一提交 `f8c4f50f0f` 验证，本次仅改动带默认值的参数，未重复执行 Release 全量构建。

## Alternatives considered

- **直接删除 `render(...)` 第 350 行对 `scheduleCandidateGlosses` 的调用**：会破坏 `testOfflineGlossMetadataRenderKeepsTheRequestUntilInputChanges` 所要求的新输入到达时递增 `candidateGlossEpoch`、清空 `candidateGlossRequestedGeneration` 与 `candidateTargetGlosses` 的不变式。
- **修改 3 项 `testBilingualEnglish*` 改为传入 `glossResponseEpoch`**：只能绕开测试，无法修复真实运行路径中 `render(snapshot)` 携带内联 `candidateGlosses` 时被立刻抹除且重复渲染候选条的问题。

## Consequences

- 修复了 `render(snapshot)` 内联 `candidateGlosses` 被立即擦除的缺陷，同时避免了带释义帧上的一次多余 `renderCandidateStrip()` 调用。
- 严格保留旧世代 `candidateGlossEpoch` / `candidateGlossRequestedGeneration` / `candidateTargetGlosses` 的作废语义，未触碰 `isOfferedByEdition` 与 `stage-glide-engine.sh` 锁值。
