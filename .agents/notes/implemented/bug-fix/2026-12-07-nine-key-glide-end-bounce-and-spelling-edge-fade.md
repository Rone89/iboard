# Agent Note: 修复九键滑行收尾末键误重触与顶栏首选候选拼音左侧羽化遮挡

Status: implemented

## Problem

在 [九键滑行输入对标 Gboard 的四阶引擎升级](../feature/2026-12-02-nine-key-glide-gboard-parity.md) 与 [iOS 候选栏全链路动画对齐 Y 键盘 Build 25](../feature/2026-12-04-ios-candidate-bar-animation-parity.md) 落地后，真机高频输入暴露出两项影响准确度与可读性的问题：

1. **九键滑行收尾容易多按最后一枚按键（如滑 `yijie` 变成 `yijied`）**：
   - **iOS 抬手离屏断触微弹漏入点按**：`glideGesture.onEnded` 在手指抬起瞬间同步调用 `endGlide` 清空 `KeyAreaStackView.suppressesKeyHits`。120Hz 电容屏上拇指指腹在收尾键（如 `DEF = 3`）减速剥离时，极易在抬手后数十毫秒内产生落在同一枚收尾键上的短促二次接触并触发 `onDigitTap`，经 `NineKeySession::character_with_touch` 的 `auto_glide_split` 自动切分为 `94543'3`（读音 `yi'jie'd`，首选变为「一阶段」）。
   - **Rust `detect_end_key_repeat` 混入前键入射段**：`detect_end_key_repeat` 从终点逆向扫描 `r <= 0.58` 邻域时把从上一键滑入末键中心的单调入射段一并计入步数；当手指穿过末键中心惯性微冲 ~0.21 键宽并带瞬时离屏回勾时，仅凭「入射段 + 惯性微冲 + 离屏回勾」即凑满 `3` 步并误判 `has_end_repeat = true`，跳过 `trim_liftoff_hook` 同时给 `945433`（`yi'ji'de`）等尾键重键词施加 `-0.95` 奖励。
2. **原生九键顶栏首选候选拼音被左侧边缘羽化遮罩半透明切边**：
   - `NineKeyStripSpellingBar`（`showsSeparators == true`）设置 `scrollView.contentInset.left = 2`，而 `UIScrollView` 初始及 `setContentOffset(.zero)` 重置后的 `contentOffset.x` 均为 `0`（而非 `-adjustedContentInset.left`）。`CandidateScrollEdgeFadeMask.update(for:)` 计算 `offset + leadingInset = 2.0 > 0.5`，在未溢出且未滚动的短列表（如 `[ j ] | k | l`）上常驻挂载 `12pt` 左侧透明渐变遮罩，直接把首枚选中胶囊左边框羽化遮挡；同时无锁定前缀时滚动区贴在 `leadingAnchor + 0`，比锁定气泡和下方候选胶囊偏左 `8pt`，挤入 iOS 液态玻璃左上角圆弧内。

## Decision

1. **iOS 滑行抬手同末键微弹防抖守卫（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[KeyboardKeyButton.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardKeyButton.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
   - `GlideTypingGestureRecognizer` 记录抬手触摸的 `lastEndedTouchTimestamp`，`KeyboardKeyButton` 在 `beginTracking` 记录真实手指按下的同一单调时钟戳 `touchDownUptime`（`UITouch.timestamp`）。
   - 新增纯值类型 `GlideTyping.PostGlideEndKeyBounceGuard`：仅吸收滑行结束后按下间隔 `<= 115ms` 且抬起间隔 `<= 180ms` 内落在**同一枚收尾键**上的真实短按（同步抑制该次微弹的按下声振），不延迟也不拦截敲击任何其他按键、候选词、空格/功能键或从该键继续发起的下一笔滑行。
2. **Rust 末键回环检测剥离入射段与瞬时回勾（[glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：
   - `detect_end_key_repeat` 接收末键中心 `end_center`，先定位进入末键邻域的起点并跳过距离末键中心单调递减的入射接近段，仅在首次抵达末键核心区（`d <= 0.22` 或最近接近点）之后的轨迹段上统计步数与包络跨度；若前缀尚未形成多段回环且末尾为 `<= 24ms` 的大角度离屏回勾，先剥离该回勾点再判定，完整保留 `2→4` 主动描环打 `chi = 244` 的既有能力。
3. **顶栏候选拼音左缘对齐与边缘羽化溢出守卫（[CandidateScrollEdgeFadeMask.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/CandidateScrollEdgeFadeMask.swift)、[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)）**：
   - `CandidateScrollEdgeFadeMask.update(for:)` 新增总可滚跨度检查 `contentSpan + leadingInset + trailingInset > viewportSpan + scrollThreshold`（非拖拽/减速态下内容未溢出视口时一律卸载 `layer.mask = nil`），并将两侧羽化宽度按实际已滚距离/剩余距离线性渐进至 `fadeSpan`。
   - `NineKeyStripSpellingBar`（`showsSeparators == true`）将左侧 `8pt` 安全留白统一收归 `scrollLeadingToEdgeConstraint`（与 `lockedPrefixBubbleView` 及下方候选胶囊左缘严格齐平），保持 `scrollView.contentInset.left = 0`，并在列表切换或选中第 `0` 项时精确归位至 `leadingOffset`。

## Alternatives considered

- **滑行结束后在全局 `KeyAreaStackView` 上延长 `suppressesKeyHits = true` 120ms**：虽然能挡住末键微弹，但会把用户双手快打紧接滑行点按空格、回车或其他数字/字母键的正常输入一并吞掉；改为按同一收尾键与真实触摸时间戳精准过滤，对异键连打和候选上屏零阻塞。
- **直接删除 Rust `detect_end_key_repeat` 或无条件先跑 `trim_liftoff_hook`**：无条件先跑 `trim_liftoff_hook` 会把 `2→4` 主动小环闭合回键心的末段（`18ms`）裁掉，破坏 `chi = 244` 尾环重键；仅剥离进入末键核心区之前的单调入射段与非回环离屏回勾，可同时守住主动尾环与常规收尾。

## Consequences

- **收益**：九键与 26 键滑行收尾不再因离屏肉垫微弹或减速微勾多出末键字符；原生九键顶栏首选候选拼音左边框完整清晰，并与锁定前缀胶囊及下方首选候选词左缘对齐。
- **代价**：同一手指在滑行抬手后 `115ms` 内对同一收尾键的真实极短重敲会被当作离屏微弹吸收（超出人类单指滑行离屏后再刻意下敲同键的生理下限，正常重敲不受影响）。
- **验证**：由 `cargo test -p msime-engine nine_key::glide`、`pnpm run verify-notes` 及 iOS 模拟器 `MSIMEKeyboardTests`（`GlideTypingTests`、`CandidateTransitionTests`）覆盖验证。
