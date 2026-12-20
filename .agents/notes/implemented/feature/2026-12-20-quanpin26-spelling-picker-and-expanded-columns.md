# Agent Note: 26 键全拼支持候选拼音选择与三栏展开面板

Status: implemented

## Problem

真机验收反馈希望 26 键全拼能与 Gboard 及现有九键一样选择候选拼音（同时覆盖滑行备选读音与点按前缀切分/易混音节）。此前：

1. [session/mod.rs](../../../../crates/engine/src/session/mod.rs) 中的 `nine_key_spellings`、`choose_nine_key_spelling`、`set_nine_key_filter` 只服务九键/14/18 键（及注音读音），26 键全拼快照不暴露备选拼音，也无临时单字/笔画筛选；
2. [runtime.rs](../../../../crates/input-runtime/src/runtime.rs) 的 `ChooseNineKeySpelling` 硬要求 `self.cached.key_grid.is_some()`，直接拦截非网格方案的选拼音动作；
3. iOS 端 [KeyboardViewController+CandidatePanels.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidatePanels.swift) 中的 `opensNineKeyPanel` 排除了 `.quanpin`，且收起态顶栏 `NineKeyStripSpellingBar` 仅展示纯文本 `previewLabel`。

## Decision

复用既有 `nine_key_spellings` / `choose_nine_key_spelling` / `set_nine_key_filter` 契约，零 C ABI 变更落地 26 键全拼候选拼音选择与三栏展开面板：

1. **共享 Rust 引擎模块（[quanpin_spellings.rs](../../../../crates/engine/src/session/quanpin_spellings.rs)、[input.rs](../../../../crates/engine/src/session/input.rs)、[candidates.rs](../../../../crates/engine/src/session/candidates.rs)、[mod.rs](../../../../crates/engine/src/session/mod.rs)）**：
   - **滑行态（对齐原生九键）**：在 `InputSession` 新增 `QuanpinGlideLockState`，通过零 C ABI 破坏的两个可选快照字段 `quanpin_locked_spelling` 与 `quanpin_glide_spelling_active` 向宿主透传锁定前缀；顶栏去掉左侧重复 `previewLabel`，未锁定时整行直排当前段候选音节，点选某音节后锁进左侧合并气泡 `[xuan]` / `[xuan'yuan]`、右侧切到剩余音节备选（全部锁完后清空右侧），退格优先撤回浏览态或最后一段锁定供重选；展开态右栏「选拼音」左右滑原地浏览高亮且不锁段，单击在多音节下锁当前段进气泡、仅剩最后一段时原地循环；
   - **点按态**：针对未锁定尾段枚举合法前缀切分（如 `xian` → `xian / xi`；过滤掉剩余串非合理音节的无效切分，如 `meiyou` 不露出 `me'iyou`）与常见易混首音节变体（如 `m↔n`、`z↔zh`、`c↔ch`、`s↔sh`、`n↔l`、`f↔h`、`r↔l`、前后鼻音，如 `meiyou` → `mei / nei`）；点选后插入 `'` 或替换首音节并立即刷新候选；
   - **独立面板临时筛选**：在 `InputSession` 新增独立于全局 `single_character_only` 的 `panel_single_character` / `panel_strokes` / `panel_stroke_texts` 与 `panel_unfiltered_glide` 备份；开启/关闭筛选时可对 `mixed_candidates` 与 `glide_candidates` 均无损生效与恢复，随 `reset_composition()` 自动归零。
2. **放行 `input-runtime` 选拼音校验（[runtime.rs](../../../../crates/input-runtime/src/runtime.rs)）**：
   - `Action::ChooseNineKeySpelling` 在 `self.cached.key_grid.is_some() || !self.cached.nine_key_spellings.is_empty()` 时放行（仍严格校验 `session`、`generation` 与下标越界）；`Action::BrowseNineKeySpelling` 维持 `key_grid.is_some()` 不变。
3. **iOS 键盘顶栏与展开面板（[QuanpinSpellingPickerPolicy.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/QuanpinSpellingPickerPolicy.swift)、[NineKeyStripSpellingBar.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/NineKeyStripSpellingBar.swift)、[KeyboardViewController+CandidatePanels.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidatePanels.swift)、[KeyboardViewController+CandidateStrip.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+CandidateStrip.swift)）**：
   - 26 键存在 `>= 2` 条候选拼音且非滑行实时预览、非笔顺模式时，收起态与展开态均调用 `showPreviewReadingWithChoices(..., selectedIndex: nil, ...)`：**左侧保留可见 `previewLabel`**（保持与 `BackspaceSyllableTests` 等既有读音断言完全兼容，并在 `canRouteLeadingEdgeToFirstButton` 增加 `previewLabel.isHidden` 防止左侧误触），右侧紧接淡竖线与原生九键同款横向滚动备选拼音按钮，且**不单独高亮首个已选中项**（点 `mei` 仍可锁定首音节继续改后段）；
   - 展开态放开 `opensNineKeyPanel` 给 `.quanpin`，并通过 `quanpinTopSpellingPanelExpanded` 对齐原生九键（`7603939c3d`）：候选拼音留在键盘顶部原位不动，顶部候选词条使用 `preservingSpace` 保持原位，左栏仅在笔顺模式时展开、常规选拼音时隐藏避免重复，右栏顶部改为「选拼音」按钮（支持左右滑原地往返切换与单击循环浏览，经 `browse_nine_key_spelling` + `QuanpinBrowseState` 不提前锁段；面板通过顶部 `expandCandidates` 箭头收起），其余为「⌫ / 重输 / 笔画 / 单字」；
   - 26 键点选拼音后置空 `lastChosenNineKeySpelling`，不污染九键状态；`discardStaleNineKeyCompositionAtControlBoundary()` 原已限定 `.nineKey`，不会误拦 26 键。

## Alternatives considered

1. **新增一套独立的 C ABI 字段和接口（如 `quanpin_spellings` / `choose_quanpin_spelling`）**：
   - 最强理由：命名上与九键完全解耦。
   - 放弃原因：注音与 14/18 键本就共用 `nine_key_spellings` / `choose_nine_key_spelling`；复用既有契约零 ABI 破坏，各宿主（包括 iOS 与后续原生平台）无需重新生成跨语言桥接代码。
2. **在 `meiyou` 下像 Gboard 截图一样强行露出截断项 `me`**：
   - 最强理由：视觉上更贴近 Gboard 截图示例。
   - 放弃原因：`me` 之后的 `iyou` 在全拼里不是合法音节，插入分隔符会得到无意义的 `me'iyou`；保留 `is_plausible_tail` 过滤，确保每一项点选后都能产生合法切分或替换（如 `meiyou → mei / nei`、`xian → xian / xi`）。
3. **26 键收起态直接隐藏 `previewLabel` 只显示备选按钮条**：
   - 最强理由：横向空间更宽。
   - 放弃原因：会破坏用户随时查看完整未确认拼音（如 `mei'you`、`xuan'yuan`）的习惯，同时破坏 `BackspaceSyllableTests` 等校验 `iosNativeNineKeyTopSpellingBar_previewReading` 的既有回归测试。

## Consequences

- **收益**：
  - 26 键全拼滑行后可直接切换多个备选读音（包括 PR #19 保送进来的纯几何冠军梯队读音如 `xuan'yuan`），且切换后备选列表保持不变供反复对比；
  - 26 键点按全拼支持一键前缀切分（如 `xian → xi'an`）与易混首音节替换（如 `meiyou → nei'you`）；
  - 展开候选面板升级为与九键同源的三栏结构，支持左栏选拼音/笔画与右栏临时单字筛选，收起面板自动清除筛选，不污染全局 `single_character_only`。
- **代价**：当全拼尾段没有任何合法前缀切分或易混变体时（例如单字母或无变体单音节），左栏自动隐藏，收起态仅展示纯读音。
