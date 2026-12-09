# Agent Note: iOS 原生九键顶栏保留滑行同路径跨码重键拼音

Status: implemented

## Problem

在 iOS 原生九键（`.iosNative`）布局下，顶栏横向选拼音条由 `NineKeySpellingCyclePolicy.nativeDisplayedItems`（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）过滤引擎返回的 `nine_key_spellings`。此前该过滤只按长度裁剪 `raw.utf8.count <= unlockedDigitCount`，本意是在逐键点按 `746`/`96` 时隐藏未按完的超长前缀补全（`shou`/`qing`/`ping`/`qiong`/`you`/`zou`）。

但九键滑行引擎（[九键滑行输入](../feature/2026-11-23-nine-key-glide-typing.md)）会在单笔或连滑后把同几何轨迹的跨码重键备选拼音注入 `nine_key_spellings`（`glide_alt_spellings`，如 `2→4` 选定 `24` 后附带 `cai`/`bai` → `224`、`chi` → `244`；`2→6` 附带 `cao`/`bao`/`ban`/`can` → `226`；`7→4` 附带 `shi` → `744`；`9→4→6→4` 附带 `zhong`/`xiong` → `94664`）。这些重键备选拼音的长度比 `unlockedDigitCount` 多 1–2 位，被 `nativeDisplayedItems` 一刀切过滤，导致 iOS 原生九键下用户滑出 `2→4` 无法在顶栏看到并点选 `cai`/`bai`/`chi`。

## Decision

只改 iOS 顶栏展现策略与调用方，零 Rust/C ABI 改动、零出厂默认值变更：

1. **按折叠轨迹放行滑行跨码重键拼音（[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
   - 在 `NineKeySpellingCyclePolicy` 新增纯函数 `collapsedNineKeyDigits(forSyllable:)` 与 `collapsedNineKeyDigits(forDigits:)`，将拼音字母与九键数字 `2`–`9` 分别映射到连续重复折叠后的轨迹（例如 `cai`/`bai`/`chi` 均折叠为 `24`，`shi` 折叠为 `74`，`zhong` 折叠为 `9464`）。
   - `nativeDisplayedItems(...)` 新增 `allowGlideCollapsedAlternatives: Bool = false`。当该标志为 `true` 时，对于 `raw.utf8.count > maxSyllableLength` 的音节，若其折叠轨迹非空且是当前未锁定数字串折叠结果 `unlockedCollapsed` 的前缀，则保留原 `engineIndex` 放行；凡需要额外落键的前缀补全（如 `24` 下的 `chao` `2426`、`26` 下的 `bang` `264`、`74` 下的 `shou` `7468`）折叠后均非前缀，继续严格过滤。
   - 逐键点按时 `allowGlideCollapsedAlternatives` 保持 `false`，既有长度上限过滤与 `746`/`96` 行为零变化。
2. **接入已有逐字来源追踪器（[KeyboardViewController+CandidatePanels.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidatePanels.swift)）**：
   - `visibleTopBarNineKeySpellings` 基于已锁定的前缀长度 `lockedCount` 检查 `glideOriginTracker.origins[lockedCount] == .glide`（`render(_:compositionOrigin:)` 已在刷新顶栏前同步更新 `glideOriginTracker`），仅在当前未锁定段源自滑行时传入 `allowGlideCollapsedAlternatives: true`。
   - 前段锁定后若尾段源自滑行则尾段照常放行，若尾段源自逐键点按则严格按点按过滤；原地浏览 `cai`/`chi` 时数字串临时展开为 `224`/`244`，`glideOriginTracker.reconcile` 保留首字符 `.glide` 且折叠轨迹仍为 `24`，顶栏选项稳定不跳动。
3. **回归测试（[KeyLayoutStyleTests.swift](../../../../platforms/ios/KeyboardTests/settings/KeyLayoutStyleTests.swift)）**：
   - 新增 `testIOSNativeNineKeyTopBarShowsCollapsedGlideAlternativesWithoutLeakingCompletions` 覆盖点按/滑行对照、`24`/`26`/`74`/`9464`、前段锁定混合来源及浏览态；
   - 新增 `testIOSNativeNineKeyGlideDisplaysAndSelectsCollapsedAltSpellingsInTopBar` 在 `KeyboardViewController` 真实引擎下验证 `.iosNative` 九键滑行 `2→4` 露出并点选锁定 `cai`，清空后逐键点按 `24` 仍不露出 3 字母音节。

## Alternatives considered

1. **直接放开 `nativeDisplayedItems` 的 `maxSyllableLength` 上限**：
   - 最强理由：实现最简单，删掉长度判断即可露出全部 `glide_alt_spellings`。
   - 放弃原因：会同时把 `spelling_table` 返回的未按完超长预测补全（如 `746` 下的 `shou`/`qing`/`ping`/`qiong`、`96` 下的 `you`/`zou`）全部放进顶栏，违背 [iOS 原生九键布局](../feature/2026-11-23-ios-native-nine-key-layout.md) 顶栏仅展示已按落键可达音节的既定设计并破坏既有回归测试。
2. **扩充 C ABI / `MetasequoiaInputSnapshot` 单独传出 `glide_alt_spellings` 标记**：
   - 最强理由：可由引擎显式区分 `glide_alt_spellings` 与前缀补全，无需端侧折叠比对。
   - 放弃原因：跨 Rust/C/ObjC/Swift 修改 ABI 成本高且属于多平台契约变更；而在 3×3 九键几何上，同路径重键滑行的数学等价类就是连续重复折叠轨迹一致，结合 iOS 端已有的 `glideOriginTracker` 即可零 ABI 变更地精确判定。

## Consequences

- **收益**：iOS 原生九键滑行后可直接在顶栏看到并点选 `cai`/`bai`/`chi`、`cao`/`bao`/`ban`/`can`、`shi`/`zhi`/`fei`、`zhong`/`xiong` 等同路径跨码重键备选拼音；配合多笔连滑首笔备选拼音保留，连滑整句也能在顶栏原地改选首笔重键读音。
- **验证**：iOS 模拟器（`iPhone 18 Pro Max`）运行 `MSIMEKeyboardTests/KeyLayoutStyleTests` 中的 4 条九键顶栏核心单测（含新增 2 条与既有 `testIOSNativeNineKeyMultiKeyFilteringDoubleNineAndBackspaceRules`、`testNineKeyExpandedPanel56DoesNotFalselyHighlightLoBeforeSelection`）4/4 全绿、无新增编译告警。
- **验证边界**：模拟器已通过端到端控制器与引擎联调；待随六合一合打包装入 `RCe2027` 真机复验真机滑行体验。
