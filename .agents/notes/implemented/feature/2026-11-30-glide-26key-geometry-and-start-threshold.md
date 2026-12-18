# Agent Note: 26 键内置滑行曲率/速度/停顿透传、GlideBeam 仅加载 Trie 实测与 iOS 平滑起滑曲线抽象

Status: implemented

## Problem

完成 [26 键跨读音重排](./2026-11-30-glide-26key-cross-pinyin-rerank-and-preheat.md)、[九键前缀剪枝](./2026-11-30-nine-key-glide-prefix-pruning-and-context.md) 与 [iOS 预览队前取消](./2026-11-30-ios-glide-preview-coalescing-and-liftoff-priority.md) 后，26 键滑行仍有三块待核实与改进：

1. **单因素切角归因未分离 & 内置 26 键几何短板**：合成回放中的 `cut` 条件同时改变了折线几何（内拐点 23% 切角）与重采样时序；内置 26 键在 72 条实录轨迹上仍有 `29/72` Top1 失误（集中于 `yusan`、`dianchi`、`dayinji`、`jidan`、`mifan`、`niuzai` 等含共线目标键的词）。排查发现两条直接根因：
   - 人手蓄意经过共线目标键时并不完全静止，而是以 `0.37–0.53×` 中位速度减速经过 `138–458 ms`（高速路过则为 `2.5–3.9×`、仅 `8–25 ms`），现有 `SLOW_SPEED_RATIO = 0.30` 与 `SKIPPED_SLOW_COST = 0.40 < LETTER_COST (0.55)` 无法捕获该信号；
   - 更致命的是 `GlideMatcher::score_pinyin_dual_with_mode` 在短词跳过停顿导致位置代价 `t` 升高后，会触发忽略时间停顿的 SHARK2 `score_shape_channel` 并执行 `t.min(s)`，直接抹平位置通道的 `SKIPPED_DWELL_COST` / `SKIPPED_SLOW_VALLEY_COST` 罚分；同时 `score_binary_lexicon` 按字母序 `0..26` 扫起手桶，在带停顿高 `cutoff` 场景下可能让相邻桶耗光 16ms 预算并饿死真实起手桶。
2. **GlideBeam 资产常驻内存过大**：iBoard 仅消费 GlideBeam 的拼音读音，当前 `gk_load_pinyin_compiled` 仍连带加载 14.94 MiB 的 `pinyin.wmcd` 与 `ngrams.wmcn`，在 iOS 键盘扩展的 Jetsam 内存预算下负担偏重。
3. **iOS 点按后起滑门槛为硬阶跃**：`GlideTyping.startsGlide` 在 `240ms` 连打保护窗边界存在阶跃跳变，缺少与 Gboard 连续衰减曲线做 A/B 对比的纯值策略抽象（同时遵守不静默改变现有用户出厂默认手感的原则）。

## Decision

1. **单因素切角消融（49 双字词 × 6 条件）**：
   - 分离纯时序（`sharp_cut_timing`）与纯几何恒速切角（`15% / 23% / 30%`）：纯时序下内置 `msime` 保持 `47/49`（Top3 `49/49`）、`GlideBeam` 保持 `46/49`（拼音召回 `49/49`），证实切角掉分 100% 源自几何变形而非时间戳伪影；且内置 `msime` 在 `15% / 23% / 30%` 切角下 Top1 分别为 `41/49`、`41/49`、`31/49`，显著稳于 `GlideBeam`（`27/49`、`5/49`、`2/49`）。
2. **内置 26 键曲率/速度/停顿锚点透传与按距排桶（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 新建 `crates/engine/src/pinyin/glide/geometry.rs`：用 `±2` / `±4` 多尺度弦窗计算连续局部转角 `turn` 与宽弦圆角峰值，在 `Decoder::new` 中按 `1 + 0.75 * turn` 适度放宽中段拐点对齐尺度（起止点严格维持 `ENDPOINT_ALIGN_WEIGHT`）；按 `±2` 采样点（约 1 键）计算平滑相对速度 `rel_speed`，对高速路过（`> 1.50×`）增加对齐罚分、对蓄意减速谷（`<= 0.62×` 且跨键 `>= 75 ms`、经 `±4` NMS 去重且豁免首尾）施加 `SKIPPED_SLOW_VALLEY_COST = 1.15`（无时间戳或匀速合成轨迹零影响）。
   - 将去重后的停顿/减速锚点（`PauseAnchor`）透传给 `GlideMatcher::score_shape_channel`：未在 `0.75` 键宽内覆盖锚点的候选在形状通道补记同等罚分，彻底堵住 `t.min(s)` 抹平停顿信号的漏洞。
   - `score_binary_lexicon` 的起手/收尾桶改为按距首尾采样点距离升序遍历，确保真实起手桶最先收紧分支定界 `cutoff`，杜绝邻键桶按字母序耗光时间预算。
3. **GlideBeam 仅加载 Trie 上游固定提交、打包与本仓接入（[stage-glide-engine.sh](../../../../platforms/ios/stage-glide-engine.sh)、[GlideBeamEngine.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideBeamEngine.swift)、[GlideEnginePreference.swift](../../../../platforms/ios/SharedUI/preferences/GlideEnginePreference.swift)）**：
   - 在上游 `GlideKeyboard` 固定提交 `14cd7f3`（`feat(ios-bridge): add gk_load_pinyin_trie_only for trie-only glide loading`）新增 `gk_load_pinyin_trie_only(engine, glide, glide_len)`（仅加载 2.38 MiB `glide.wmdict` 并保留 `glide_tuning::pinyin()`、`state.cjk = None`），并通过 `Scripts/build-rust.sh` 重新产出 `GlideEngine.xcframework`。
   - 实测在 72 条实录上与 `gk_load_pinyin_compiled` **72/72 读音与 `f64` 分数逐比特等价**，进程 `phys_footprint` 增量从 `+19.38 MiB` 降到 `+2.42 MiB`（**-16.96 MiB / -87.5%**），加载耗时从 `4.350 ms` 降到 `0.320 ms`（**13.6×**）。
   - 更新 `stage-glide-engine.sh` 锁定 `14cd7f3` 的双切片 SHA-256 并仅暂存 `glide.wmdict`（省去 14.94 MiB `pinyin.wmcd` + `ngrams.wmcn` 打包体积），`GlideBeamEngine.swift` 切换调用 `gk_load_pinyin_trie_only`，`GlideEnginePreference.hasDictionaries` 同步改为仅校验 `glide.wmdict`。
4. **iOS 起滑阈值曲线策略抽象（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)）**：
   - 纯值类型 `GlideTyping.StartThresholdCurve`（`.discrete` / `.smoothDecay` / `.gatedDecay`）与 `StartThresholdSpec`。接口参数默认 `.discrete`，键盘实际用哪条曲线只在 `installGlideTyping` 里指定一处。
   - `.smoothDecay` 在点按后 350ms 窗内以余弦曲线将起滑距离倍数从连打峰值连续回落至常态阈值，并叠加 `22ms → 0ms` 最小防抖按住时长（整键跨度主动滑行自动豁免）。它当初按「Gboard 风格」设计，但和 Gboard iOS 2.3.19 键盘扩展的实际判定并不相同（静态分析读出，未运行）：Gboard 是线性衰减，距离 `5.0 → 0.35` 倍键宽，时间从手开始移动算起，另有 `250ms → 20ms` 的最短按住时长。
   - `.gatedDecay` 按 Gboard 的判定结构另立一条供 A/B，只作用于 26 键（九键靠短距跨排起滑，规格、距离原点与计时都照 `.smoothDecay` 走，不读首次移动点）：最短按住时长与起滑距离联立。按下时距上一次字母点按不足 0.5 秒的每一笔都从峰值（`250ms`、`4.0` 倍键宽）起，自手开始移动起 350ms 内线性降到稳态（`20ms`、`0.45` 倍键宽）；其余时候恒为稳态值。距离与回落时间都从手开始移动前的最后一帧参照点量起（相邻两次移动事件间的速度超过 1.5 倍键宽每秒即锁存该步之前的参照点 `lastEventLocation` / `lastEventTime`，既完整排除起手停顿与慢漂，又不清零 120Hz 首帧大步移动的 25ms 与约 `0.4` 键宽位移），最短按住时长不因走得远而豁免。稳态距离能从 `0.72` 降到 `0.45`，前提就是这道时长闸。
   - **怎么量（一次采集、离线配对回放）**：起滑判定只取决于触摸事件序列（位置、时刻、距上次点按的时间、键位），所以不用装两个包各打一遍，也不用先适应新曲线——在现行曲线下正常打字时把原始触摸记下来，同一批触摸在 Mac 上按不同曲线逐事件重放（[GlideStartTouchRecorder.swift](../../../../platforms/ios/SharedUI/core/GlideStartTouchRecorder.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[GlideStartAbView.swift](../../../../platforms/ios/App/Sources/settings/GlideStartAbView.swift)、[glide-start-replay.sh](../../../../platforms/ios/scripts/glide-start-replay.sh)、[glide-start-ab.sh](../../../../platforms/ios/scripts/glide-start-ab.sh)）。开发者在「设置 → 开发者选项」打开「录制滑行起滑触摸」后，识别器把每一根落在字母键上的手指记成一行 JSONL（按下时的上下文、整笔触摸含起滑后直至抬手的移动事件序列、这一笔的结局——首轮真机 65 笔回放暴露出起滑即停录会让比录制曲线晚 1 帧起滑的曲线被截断误判为「不起滑」，故改为起滑后继续追加至抬手或达上限），只存本机 App Group、默认关闭、隐私模式下不写；回放工具逐事件照识别器的判定重放（调用同一个 `GlideTyping.startsGlide`），先用录制时的曲线复现实际起滑点做保真自检，再按「滑行 / 起滑后被兜底丢弃 / 点按 / 跨键但没起滑」和「点按后 / 不紧跟点按」分组出对比表。开发者选项里的「起滑曲线」覆盖只存在本机 App Group（`keyboard.debug.glideStartCurve`），没有这个键就是出厂曲线，同一个包里切 A/B。

   - **26 键键缝/行缝起滑逃逸（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)）**：上述 100 笔无截断真机记录同步暴露出 26 键现行 `.smoothDecay` 的另一主要起滑瓶颈——横排间约 `11.3 pt` 行缝与列间 `6 pt` 纵缝导致 `22/54`（40.7%）的真实滑行在越过距离阈值后仍被「必须严格命中另一枚字母键矩形」连续卡住 1–6 帧（最重 3 笔拖到 `117–183 ms`、`2.94–4.75` 倍键宽）。为此在 `startsGlide` 中为 26 键补充键缝/行缝逃逸（九键不动）：触点落在 26 字母键整体包围盒内、不命中任何键但最近字母键（容差约 1/3 键宽，至少 12 pt）非按下键，且位移满足 `max(当前曲线门槛, 0.85 倍键宽)` 时直接起滑，同时完整保留最短按住时长防抖与角标同向纵滑保护；在两轮 165 笔真机数据上经 Swift 回放器离线验证：点按误起滑保持 `0/89`，次轮 54 笔 26 键滑行起滑耗时 `p50 / p90 / p95 / max` 由 `67 / 117 / 125 / 183 ms` 降至 `58 / 92 / 100 / 108 ms`，起滑距离 `p90 / p95 / max` 由 `2.94 / 3.72 / 4.75` 倍键宽降至 `1.72 / 1.77 / 2.21` 倍键宽（`14/54` 笔提早、`0` 笔变慢，单笔最大省 `100 ms`）。

### 起滑阈值：Gboard 出厂值与本仓现值

对齐的验收是能力可达，不是把默认值改成对方出厂值；下表只记录差异，现行手感不动。

| 项 | Gboard iOS 2.3.19 | 本仓现行 `.smoothDecay` | 本仓 `.gatedDecay`（未启用） |
|---|---|---|---|
| 稳态起滑距离 | `0.35` 倍键宽 | `0.72`（快滑 `0.56`） | `0.45` |
| 紧跟点按的距离峰值 | `5.0` 倍键宽 | `0.95` | `4.0` |
| 衰减 | 线性，350ms，自首次移动起 | 余弦，350ms，自上次点按起 | 线性，350ms，自首次移动起 |
| 最短按住时长 | `250ms → 20ms`，平时恒 `20ms` | `22ms → 0` | `250ms → 20ms`，平时恒 `20ms` |
| 紧跟点按的窗口 | 静态分析读成距上次抬手 2.0s，实测约几百毫秒 | 240ms 连打窗 | 距上次字母点按 0.5s |
| 距离原点 | 首次移动的事件点 | 按下点 | 首次移动前的最后一帧参照点 |

`.gatedDecay` 与 Gboard 还剩两处差别：Gboard 不要求进入另一枚键，这里保留「进入目标键内部」与角标保护；稳态距离取 `0.45` 而不是 `0.35`，是保守的 A/B 起点，真机上慢划如果仍显得迟滞再往下调。「紧跟点按」的语义原本按静态分析写成「距上次抬手 2 秒」，用户在真机 Gboard 上实测：滑行到滑行不受闸，「只对点按生效」是对的；点按后约 1 秒再滑也已不受闸，窗口比 2 秒短得多。这里改成 0.5 秒，把窗口放宽到几百毫秒这个量级作为 A/B 起点，之后由数据来决定准不准。

### 2026-12-17 九键短滑抬手补判与词库分数复用

九键最后一次移动可能在键缝里，抬手才落入下一键。对仍在等待起滑的单指手势，仅在布局未变、没有触发长按或角标、从键内按下且有中间移动采样时补判。14 至 100 毫秒内须进入不同目标键中央一半区域，净位移至少为键短边的 0.85 倍，弧长不超过净位移的 1.2 倍。再调用原起滑曲线。成功时沿用正常编辑器绑定和提交，省略末帧预览。26 键、取消和双指退出路径保持原样。合成时序覆盖不了 UIKit 对触摸取消和按钮抬手的分派，仍需验机。

26 键的同一份二进制词库在支持 64 位原子的目标上用 1024 个槽位（8 KiB）复用一至三个音节的词树静态分数。键包含音节顺序、长度、末尾完整标志，冲突回到原计算。跨预览和抬手共用的只有与轨迹无关的静态结果。停顿预览另行核对中段坐标、时间、末端全部新增触点、握姿、分号布局和拒绝读音内容。完整解码仍会按当前笔画重新计算几何代价和语言模型分数。

## Alternatives considered

放宽所有起滑距离可以减少漏判，但会同时改变快速点按和跨键擦碰的边界。这里只补判特定九键短滑。以首尾位置作为唯一缓存依据开销低，却会误用折返前的结果，所以相同首尾仍需检查中段。

- **直接把 iOS 默认起滑曲线从 `.discrete` 切成 `.smoothDecay`**：未获单独产品授权前改动起滑防误触手感会静默影响所有老用户；先抽象策略并保持 `.discrete` 为默认，可在真机验证后再决定是否切换或开放选项。
- **把 iOS 起滑曲线直接换成 `.gatedDecay`**：它是三条里最贴近 Gboard 实测判定的，点按后的防蹭也最强；但起滑防误触是手感默认值，没有单独授权不切。时长闸还让「点按后立刻滑」最早也要约 150ms、划出约 3 个键宽才出轨迹——用真实判定代码对合成笔画的推算是：点按后几百毫秒内的两字母短音节，150ms 内划完的一个都不起滑，250ms 的要到最后一刻才起滑（`GlideStartReplayTests.testGatedDecayMissesQuickShortSyllablesRightAfterATapButNotWhenTypingIsIdle` 把这件事锁成了行为断言）。中文拼音短音节是常态，所以按 Gboard 量级的参数不能直接换；真正要回答的是「闸多重才划算」，这要等真实触摸记录的离线回放来定。
- **在真机上各装一条曲线、各打一天凭手感比**：没有数据、要先适应、两天打的内容也不一样。而且现成的九键轨迹录制器只在起滑之后才记，点按和没起滑的触摸不进文件，量不了误起滑和漏起滑。所以走「录一次、离线回放」。
- **把识别器里起滑前的判定状态抽成识别器和回放共用的类型**：能保证两边永远一致，但要在 A/B 分支上重构生产代码；当前回放自己复现那两样状态（首次移动的锁存和速度），用「按录制时的曲线复现实际起滑点」的保真自检兜底，发现不一致就先报出来。
- **不另立曲线，只把 `.smoothDecay` 的峰值和窗口调大**：改动最小，也不给识别器加状态；但它只有距离闸、没有时长闸，点按后 1.2 倍键宽的快蹭在 40ms 内照样起滑，抬手兜底也拦不住（`GlideTypingTests.testGatedDecayHoldsBrushAfterTapUntilBothTimeAndDistanceAreMet` 里有现行曲线的对照）。保护距离和保护时间要联立才起作用，所以另立一条。
- **直接将未提交的 `GlideKeyboard` 新静态库拷贝进 `iboard/target/ios/`**：违反本仓「不复制相邻仓库未提交内容、上游以固定提交与校验和为准」的约定，因此先在上游固定提交 `14cd7f3` 并通过 `Scripts/build-rust.sh` 与 `verify-xcframework.py` 构建校验后再由 `stage-glide-engine.sh` 按 SHA-256 暂存。
- **仅在 `Decoder`（位置通道）增加速度/减速谷罚分、不改 `score_shape_channel`**：实测在 72 条实录上 Top1 增量为 `0`（`43 → 43/72`），因为短词跳停顿后被 `t.min(s)` 路由到忽略停顿的形状通道；补齐 `PauseAnchor` 透传与按距排桶后立即跃升至 `55/72`（`+12`，`0` 回退）。

## Consequences

- **收益**：
  - 内置 26 键引擎（同时惠及 iOS 默认、Android 与 HarmonyOS）在 72 条真实人手实录上达到 **Top1 `43 → 55/72 (+12，0 回退)`、Top3 `60 → 64/72 (+4)`、Top10 `69 → 71/72 (+2，98.6%)`**（较初始基线 `30/52/57` 全面跃升，且反超 `GlideBeam` 的 `49/62/67`），`commit_ms` 为 `p50=23.45 ms / p95=48.24 ms`；
  - 6 组切角消融中 `cut15` Top1 `41 → 44/49 (+3)`、Top3 `48 → 49/49`，`cut23` Top3 各 `+1`，标准 4 条件 `center`/`offset` 均保持 `47/49`、`49/49`，`cut_offset` Top3 达 `49/49`；
  - 上游 `gk_load_pinyin_trie_only` 验证可为 iOS 扩展节省 `16.96 MiB` 物理内存与 `14.94 MiB` 打包体积，且读音与打分零差异；
  - iOS 起滑策略完成无侵入 A/B 抽象：`.discrete` / `.smoothDecay` / `.gatedDecay` 三条曲线可切换，`.smoothDecay` 与 `.gatedDecay` 的行为分别由 `GlideTypingTests` 锁定，切换只需要改 `installGlideTyping` 里的一行。
- **代价与后续关注**：
  - `GlideKeyboard` 本地提交 `14cd7f3` 需随上游分支推送后供 CI/协作者复现 `stage-glide-engine.sh`；
  - iOS `.smoothDecay` 曲线已在获得授权后于 [26 键与九键滑行引擎对标并超越 Gboard 的系统升级与消融边界](./2026-12-05-glide-gboard-surpass-engine-upgrade.md) 中正式在 `KeyboardViewController` 启用，原「默认保持 `.discrete`」的暂缓边界被该篇部分取代。
  - **真机 A/B 实测结论（维持 `.smoothDecay` 为出厂默认）**：在 iPhone 18 Pro Max 真机上完成两轮累计 165 笔采集与离线配对回放（首轮 65 笔、次轮修完录制器截断与首帧锁存参照点后的无截断 100 笔，保真自检分别 `65/65` 与 `100/100` 全通过）：
    - **点按防误触**：两轮 89 笔真机点按（最大指腹位移 `0.353` 倍键宽，余下 85 笔零位移）三条曲线均为 `0/89` 误起滑，现行 `.smoothDecay` 未见点按误触；
    - **点按后滑行（`< 0.5 s`）**：次轮实录 2 笔在 `.gatedDecay` 下分别被拖慢 `+100.1 ms`（划到 `4.74` 键宽才起滑）与 `+91.7 ms`（距点按 `449 ms` 仍套满峰值、划到 `6.16` 键宽才起滑），`0.5 s` 硬阶跃窗边界存在约 `+100 ms / +4` 键宽断崖；把次轮全部 54 笔完整 26 键滑行反事实放进点按后 `0.15 s` / `0.40 s` 重放，现行 `.gatedDecay`（`250 ms / 4.0` 倍键宽）均漏起滑 `1/54`（`179 ms` 短滑行），其余延迟 `p50 +100 ms / p95 +158 ms`；
    - **不紧跟点按的滑行**：次轮 52 笔中 `.gatedDecay` `52/52` 全起滑（45 笔同帧、2 笔提前 `8–17 ms`），但因固定 `fastDeliberateSwipe = false`（目标键内缩维持 16% 而非 8%）反而让 5 笔高速快滑晚了 `8–33 ms`（`p95 +25 ms`）。
    - 因此确定**继续以 `.smoothDecay` 作为 iOS 出厂默认**，`.gatedDecay` 仅保留在开发者选项「滑行起滑 A/B」与离线回放工具中供后续探索；若未来需要探索轻量化时长闸，反事实扫参显示应将 `0.5 s` 硬窗改为连续衰减、压低峰值（如 `120 ms / 2.0` 键宽、`0.35 s` 连续衰减）并对稳态快滑放行 8% 内缩（54 笔全量反事实可降至 `0/54` 漏起滑、`p50 +0 ms / p95 +33 ms`）。
  - 触摸记录里有原始触摸坐标（等于记下了按过哪些键，不记候选和上屏文字），默认关、隐私模式和密码框下不写；识别器在每次移动事件上多一次可选调用，关着时是空操作。回放逻辑和识别器各自维护起滑前的那两样状态，靠保真自检兜底。`MSIMEKeyboardTests` 的 sources 里多编一个 `scripts/glide-start-replay` 下的源文件。
- **验证**：由 `crates/engine/src/pinyin/glide/geometry.rs` 单元测试、`cargo test -p msime-engine --lib glide`、`cargo test -p msime-host-api --lib glide`、[GlideEngineTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideEngineTests.swift)、[GlideTypingTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideTypingTests.swift)（`.gatedDecay` 的五条：`testGatedDecaySpecFallsBackLinearlyFromPeakAndKeepsFloorWhenNotAfterTap`、`testGatedDecayHoldsBrushAfterTapUntilBothTimeAndDistanceAreMet`、`testGatedDecayMeasuresElapsedTimeAndDistanceFromFirstMovement`、`testGatedDecayLatchesFirstMovementOnSpeedBetweenMoveEvents`、`testGatedDecayLeavesNineKeyOnTheSmoothDecayCurve`，在 iOS 模拟器上用 `xcodebuild test -only-testing:MSIMEKeyboardTests/GlideTypingTests` 跑）、[GlideStartTouchRecorderTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideStartTouchRecorderTests.swift)（3/3）、[GlideStartReplayTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideStartReplayTests.swift)（8/8，含首帧大步移动与起滑后持续录帧用例）、iPhone 18 Pro Max 真机两轮 165 笔采集与 `glide-start-replay.sh` 离线回放（`65/65` 与 `100/100` 保真通过）、`GlideKeyboard` `load_pinyin_trie_only_matches_compiled_decode_bit_for_bit` 与 `pnpm run verify-notes` 覆盖验证。
