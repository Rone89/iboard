# iBoard iOS 滑行输入开发计划

**复审日期 2026-12-17 · 中文 26 键全拼与九键 · 当前状态为工作区候选，尚未完成真机验收。**

**下一步先做三件事。** 固定可重建的对照包和候选包，验证九键抬手补判在真实输入框中只触发一次，同时定位九键日常词为何排在第二、第三位。26 键继续按慢笔画拆分耗时。保留内置 Rust 引擎和现有出厂设置。

| 复审发现 | 对计划的影响 |
|---|---|
| 26 键日常首选 46/48，抬手 P95 为 28.83 ms，预览 P50 为 5.415 ms | 三项均未达标。优先定位慢笔画，不能仅凭中位数下降宣布完成 |
| 九键日常首选 32/48，前三 43/48。16 次首选失败中有 11 次目标在第 2–3 位 | S0 后即启动单笔排序诊断。先查候选分数和来源，再决定是否扩大搜索 |
| 九键多笔首选 12/16，其中 2 条目标未出现在返回的候选列表 | 将多笔分段、路径保留和候选截断分开排查，不能只调同音词权重 |
| 退回最后一笔后，26 键与九键各有 16/16 恢复上一笔首选 | 只证明一次回退后的首选一致。组字状态、宿主删字、学习撤销须分别验收 |
| 已安装的 18pm 版早于本轮补判与缓存改动，当前工作区的资源校验只允许精简包 | S0 和 S1 是真机推广前置条件。先复现当前精简包，完整包独立验收 |

[基线和目标](#基线和目标) · [开发顺序](#开发顺序) · [验收与回退](#验收与回退) · [复测命令](#复测命令) · [测试证据](measurements/2026-12-17-ios-glide/runs.csv)

## 基线和目标

### 哪个版本测了什么

| 对象 | 证据边界 |
|---|---|
| 本地 `main` 的 `8ebd27515f` | 已提交正式词典与派生锁、分配优化、九键交互、完整包资源引用和滑行静态库锁。本轮依赖未提交和未跟踪文件，仅检出该提交不能复现当前候选 |
| 手机上的 iBoard 18pm | 上次安装记录为 RCe2027、0.54.0 (1)，已启动主应用。此次复审核对了留存签名包的资源，未重新安装、未测设备端延迟 |
| 工作区候选 | ONNX 示例的 `runtime` 声明、iOS 宿主导出、九键补判、词树静态分数复用与预览缓存校验已有实现。第一轮引擎测试 3331 通过、62 忽略，运行时 488 通过，模拟器起滑回放 8 项和手势专项 3 项通过。未覆盖真实按钮与手势仲裁 |
| 生产解码路径 | [工程配置](../platforms/ios/project.yml)中 `GLIDE_ENGINE_LINKED` 和 `-lglide_ios_bridge` 在测试目标。当前扩展使用内置引擎。[二进制词库](../crates/engine/src/pinyin/glide/binary.rs)可从资源目录或同级目录加载，缺失时 26 键可走 SQLite。GlideBeam 测试通过不代表生产启用 |

**工作范围。** 覆盖起滑、轨迹传输、预览、抬手、拼音召回、汉字排序、多笔连滑、撤销和安全回退。双拼、英文、混输、角标、语音和手写做交互回归。首轮不训练新模型，不采集日常输入，不改变默认偏好，不发布远端或商店版本。

### 26 键对照

Mac ARM64 Release，使用上一份已签名扩展的词典、二进制索引与小型 ONNX 模型。对照为上一轮优化后的归档程序，实验组包含第一轮工作区改动。两版各运行 6 次，按 AB、BA 交替，表中为每轮分位数的中位数。下表和九键表的计时单位均为毫秒。

| 场景 | 第一轮前 P50 / P95 | 第一轮后 P50 / P95 | 第一轮后 Top1 / Top3 |
|---|---:|---:|---:|
| 日常抬手 | 9.260 / 29.230 | 9.075 / 28.830 | 46/48 · 48/48 |
| 日常预览 | 5.440 / 10.815 | 5.415 / 10.935 | 未统计预览准确率 |
| 带上文抬手 | 7.830 / 20.760 | 7.610 / 20.855 | 23/24 · 24/24 |
| 带上文预览 | 6.200 / 11.950 | 6.065 / 12.115 | 未统计预览准确率 |
| 多笔最后一笔 | 8.340 / 23.660 | 7.930 / 23.210 | 16/16 · 16/16 |

前后命中数相同。日常预览、带上文预览和带上文抬手 P95 分别上升约 1.1%、1.4%、0.5%。现有结果不足以认定所有场景都变快。早期 SQLite 回退数据另列，不与本表计算提速比。复审时重新构建并单跑一次，三个场景的命中数与上表一致，该次不计入历史六轮。附加的 6 条“使用／实用”等同音对照首选为 6/6，原上文组仍有 1 条错误。

### 九键新基线

复审时用同一份签名包资源、新建 Cargo 目录独立构建，默认关闭学习，连续运行 6 个独立进程。另用独立进程确认评测程序映射了 `msime-glide.bin`，尚未逐笔记录每条候选走了哪条索引路径。**这是当前候选的单版本基线，没有同批旧版对照，不能据此判断九键变快或退化。**

| 场景 | Top1 | Top3 | Top10 | 抬手 P50 / P95 | 预览 P50 / P95 |
|---|---:|---:|---:|---:|---:|
| 日常 48 词 | 32/48 | 43/48 | 47/48 | 2.200 / 5.120 | 1.245 / 2.320 |
| 上文 24 组 | 23/24 | 24/24 | 24/24 | 3.210 / 6.870 | 2.205 / 3.125 |
| 多笔 16 组 | 12/16 | 14/16 | 14/16 | 3.735 / 4.440 | 未测 |

- [16 个日常首选失败样例](measurements/2026-12-17-ios-glide/nine-key-misses.csv)在 6 轮中的名次一致。9 个排第 2，2 个排第 3，4 个排第 4–10，1 个排第 11。例如“你好”首选为“年”，目标排第 3，“谢谢”首选为“这些”，目标排第 2。这类错误要同时核对读音竞争与汉字排序。“稍等”排第 11，已被召回。
- 多笔中“招商”“给我发地址”在前三，“我想吃草莓”“找我们老师”未出现在返回列表。先找目标第一次消失的步骤，不能由最终缺词直接推断是数字路径剪枝。
- 另跑[四种诊断模式](measurements/2026-12-17-ios-glide/diagnostics.txt)，各 1 次。关闭学习后，退回首笔误选并原样重滑，16 个误选纠正 9 个，12 个进入前二，最多两次滑行命中 41/48。连续四次强制重滑有 4/48 出现过重复首选。两者均不计入首滑准确率。
- 正常确认五轮的首选数为 31、36、42、44、45。确认后立即撤销组每轮均为 32/48，前四轮共 192 次学习撤销返回成功，后四轮相对首轮的首选变化数均为零。正常确认从第一轮就在学习，不与关闭学习的首轮直接相减。历史隔离参考库的 38/48 不作为本次门槛。

### 起滑回放与统计边界

[九键时序表](measurements/2026-12-17-ios-glide/lift.csv)覆盖 40、60、80、100 ms，60 / 120 Hz 移动回调，距上次点按 50 / 1000 ms，每组 100 个相位。7→4 的 1600 种时序中，移动结束时尚未起滑 24 次，加入抬手判定后为 0 次。全部漏判来自 40 ms、60 Hz 两组，距点按 50 ms 时有 16 次，距点按 1000 ms 时有 8 次。同键移动 20 pt 和邻键边缘 33 pt 的 3200 种反例均未起滑。反例行的 `no_start_after_up=100` 表示成功保持点按。复审重新编译回放程序，输出逐字节一致。相位扫描没有覆盖 UIKit 手势竞争，24/1600 不能解释为用户漏滑率。

[26 键示例](../crates/onnx-rerank/examples/glide26_onnx_eval.rs)和[九键示例](../crates/onnx-rerank/examples/ninekey_glide_onnx_eval.rs)均先预热。日常与上文只在约 75% 轨迹处测一次预览，上文另行预热模型。抬手只计 `session.glide` 调用，候选快照在计时后读取。多笔只计最后一笔。当前部分调用忽略返回值，复测必须补记错误、空候选、未处理和超时，不能拿进程成功代替逐笔成功。

各轮采用从零开始的 `round((n−1) × p)` 下标，日志保留两位小数后再取跨轮中位数。48、24、16 例的 P95 分别取升序第 46、23、15 个值。只有少量慢例能影响这个指标。6 次重复用于观察波动，48 个词仍是 48 个样例。正式验收另保留逐笔数据，分别报告冷启动、预热和连续输入。

## 开发顺序

建议单人有效开发量 **14–23 天**，不含设备等待、独立标注、缺陷返工和发布审批。以下是规划估算。完成诊断与达到产品目标分别登记。任务可以带着未达标结果进入下一轮实验，未达标项目不能改记为通过。

| 阶段 | 优先级与预计 | 前置条件 | 交付物与完成标准 |
|---|---|---|---|
| S0 固定构建 | P0 · 1 天 | 当前工作区 | 对照与候选清单、可恢复旧包、双配置校验结果。未复现的配置必须标为阻塞 |
| S1 真机正确性与计时 | P0 · 1–2 天 | S0 精简包可复现且可回退 | 手势矩阵、逐笔时间线、编辑器隔离结果和慢笔画分解 |
| S2 预览与增量计算 | P0 · 2–3 天 | S1 定位排队或重复计算 | 完整计算与增量对照、过期结果计数、实测耗时 |
| S3 搜索长尾 | P0 · 2–4 天 | S1 定位引擎热点 | 分段成本、截断与召回报告。与 S2 合并后再复测 |
| S4 候选质量 | 诊断 P0、调参 P1 · 3–5 天 | S0 后即可诊断，调参前冻结数据集 | 九键失败归因、26 键语境对照、独立保留集及回归清单 |
| S5 后端对照 | P1 · 2–3 天 | S0、S4 | 内置、外部、低置信补召回三组结果及接入决定 |
| S6 个性化和稳定性 | P2 · 3–5 天 | S4，按 S5 选后端 | 学习、隔离、重启、内存压力和回退报告 |

**下一迭代的执行顺序**为 S0 精简包 → S1 与 S4 只读诊断 → S2 或 S3。按最慢 5% 笔画中各段实际耗时决定先后。如果排队或主线程占主要时间，先修调度和渲染。如果词库扫描或重排占主要时间，先做引擎优化。证据不足时先补计时，不先改权重。

### S0　冻结对照和候选

> 2026-12-17 交付证据见 [S0 清单与路径证明](measurements/2026-12-17-ios-glide/s0-manifest.md)。

- [x] **S0.1 版本清单。** 分别记录提交、补丁及未跟踪文件摘要、工具链、目标架构、包标识、共享组配置、签名后可执行文件和资源摘要。用相同脚本从干净目录重建 A、B。优化实验只允许待测改动不同。若必须补公共构建修复，双方先应用同一补丁。
- [x] **S0.2 依赖核对。** 检查 `phrase_cache.rs`、`lexicon_equivalence.rs`、九键 `glide_undo.rs` 及其测试、`short_english.rs`、`keyboard_resources.py`、ONNX 示例特性声明和 iOS 的 `_msime_client_select_any_edge` 导出。逐项查明依赖，不把所有未跟踪文件一并纳入。
- [x] **S0.3 资源规则。** 核对[构建入口](../platforms/ios/build-app.sh)、[暂存脚本](../platforms/ios/stage-resources.sh)、[校验器](../platforms/ios/scripts/keyboard_resources.py)与工程引用。已扩展支持 `--profile slim | full` 双配置校验；`slim` 下保留空 `rerank-model/` 目录占位以适配 XcodeGen `type: folder` 且校验器拒绝其内部存在任何文件。
- [x] **S0.4 路径证明。** 在诊断构建记录实际后端、索引加载与版本、词树及九键索引可用性、模型加载结果和回退原因。已补齐 `glide_runtime_provenance()`、`missing_corrupt_magic_and_truncated_files_fail_safely` 故障样本单测及两套 ONNX 示例的 `[provenance]` 实测输出。

| 配置 | 必须验证 | 负向验证 |
|---|---|---|
| 精简真机包 | iOS 精简清单、辅助码、紧凑语法、小模型、当前中英文词典重建的索引、键音和许可。签名前后对比清单 | 拒绝大模型、额外语言库及精简清单排除的文件。检查旧构建残留和缺失目录引用 |
| 完整包 | 保留此前 12 个锁定文件、6 个附加语言文件和两档各 3 个模型文件校验。新增索引、语法、键音和许可另列清单 | 缺任一承诺文件、混用旧索引、摘要不符均须失败。分别跑空目录构建、完整转精简和精简转完整 |

### S1　验证末点补判和宿主交付

入口为[起滑判定](../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[手势识别器](../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)与[控制器](../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)。

- [x] **S1.1 边界。** 只补判仍处于等待状态的九键单指手势。按下在键内，时长 14–100 ms，至少三个采样，终点位于另一键宽和高的中央 50%，净位移至少为目标键短边的 0.85 倍，弧长不超过净位移的 1.2 倍。至少一个中间点到终点距离不超过净位移的 0.65 倍。继续执行原起滑曲线、角标、长按、布局和误滑检查。覆盖阈值两侧及恰好相等的情况。（已补齐 [NineKeyLiftAndEditorOwnershipTests](../platforms/ios/KeyboardTests/input/NineKeyLiftAndEditorOwnershipTests.swift) 边界单测并全绿）
- [x] **S1.2 编辑器归属。** 控制器在 `onBegan` 捕获编辑器，末点补判可能在抬手才执行该回调。已新增 `onTouchDown` 与 `canBeginFromDown` 在按下时捕获并在起滑/补判前校验文档、输入代次、敏感框与布局，并将异步回调归属守卫扩至 26 键中文；已通过模拟器 `testEditorOwnershipChangeBetweenTouchDownAndBeginBlocksLiftAndAsyncCommit` 验证，真机人工复验仍待 S1.3。
- [ ] **S1.3 真实交互。** 每个版本、每种九键布局各做至少 100 笔目标短滑和 100 次反例，标准与原生分别计数。再做 26 键点按、短滑对照。覆盖横竖斜、双指交错、连点后快划、长按、角标、键缝、主动回环、系统取消、旋转、键盘重载和后台切换。补判成功只允许一次起滑、一次结束、零次额外点按，不发无效尾帧预览。（已完成状态机 `unfinished`/合并采样加固、模拟器自动化矩阵单测与 `lift.csv` 逐字节复验；2026-12-19 已在 `RCe2027` 完成首轮 21.3h 真机采样 1,147 笔触摸与 `1,145/1,147` 离线回放保真校验，见 [真机实测验收报告](measurements/2026-12-17-ios-glide/2026-12-19-s1-3-s6-device-verification.md) 与 [S1.3 验收矩阵](measurements/2026-12-17-ios-glide/2026-12-18-s1-3-device-gesture-matrix.md)，原生十键独立分表、九键抬手补判、横屏与中断注入人工计数待补）
- [x] **S1.4 回放一致性。** [起滑记录器](../platforms/ios/SharedUI/core/GlideStartTouchRecorder.swift)和[历史回放](../platforms/ios/scripts/glide-start-replay/GlideStartReplay.swift)已区分移动起滑（`.move`）、抬手补判（`.lift`）和未起滑，缺中间采样、已截断或缺宿主状态的记录标为 `undecidable`，独立 CLI `glide-start-replay.sh` 与 `GlideStartReplayTests`（10 项，含零移动纯点按与多指打断）全绿。
- [x] **S1.5 时间线。** 已统一 `CACurrentMediaTime()` 单调时钟并新增匿名全链路记录器 [GlidePerformanceTimelineRecorder](../platforms/ios/SharedUI/core/GlidePerformanceTimelineRecorder.swift)（受统一隐私闸默认关闭，含 `phys_footprint_mb` 读数），覆盖 26 键与九键抬手→入队→排队→引擎→主线程→渲染→首帧提交代理；2026-12-19 真机 208 笔实测已定位九键 `render_ms` P50/P95 `10.66/16.21 ms` 与 26 键真机 `engine_ms` `43.34/56.36 ms`（6 笔小样本）两大热点，见 [真机实测验收报告](measurements/2026-12-17-ios-glide/2026-12-19-s1-3-s6-device-verification.md)。

| 样本 | 分母 | 失败如何归类 |
|---|---|---|
| 目标滑行 | 预先标注意图的全部有效目标笔画 | 未起滑记漏判，已起滑无结果另记吞滑，错误候选另记排名 |
| 点按与非滑行 | 预设的点按、连点、功能键和角标操作 | 意外起滑记误判，丢失点按、重复落字再单列 |
| 系统取消或换框 | 主动注入的中断次数 | 不应有旧写入。中断不混入正常延迟分布 |
| 延迟与可靠性 | 每类每版建议至少 200 笔有效完成样本，另报全部尝试数 | 缺事件、超时、空结果和回退均计数。只对完整时间线计算延迟，同时公开有效率 |

### S2　预览调度与增量几何

> 2026-12-17 交付证据见 [方向 1（Opt B1–B6 + S2）实测报告](measurements/2026-12-17-ios-glide/dir1-beam-s2-report.md) 与 [6 轮 AB/BA 明细](measurements/2026-12-17-ios-glide/dir1-beam-s2-ab-runs.csv)。

- [x] **S2.1 调度。** [预览合并器](../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift)已新增 `Metrics`（`requestsReceived`、`decodesStarted`、`coalescedOverwrites`、`staleDrops`、`firstPreviewLatencyMs`、`primaryCandidateFlips`）并接入 [控制器](../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)，`GlideLivePreviewAndUndoTests`（18 tests）全绿。
- [x] **S2.2 缓存。** [预览缓存](../crates/engine/src/pinyin/glide/stream_cache.rs)已新增 `PreviewCacheStats` 并补齐高频静止、沿原路折返、时间倒退、分号位置变化、拒绝读音替换、切换输入方案与清空失效 7 类边界单测（3/3 通过）。
- [x] **S2.3 增量原型。** 已在 `Decoder::new_with_incremental_prefix` 与 `GlidePreviewCache::incremental` 实现仅在键盘指纹、采样步长、共模平移、起点半径与非末点前缀（`>= 4`）完全位级一致时复用 `align` 与 `seed_lines`；不满足条件时无损回退全量构建，抬手始终运行 `Final` 解码并清空缓存。
- [x] **S2.4 等价性。** 已在 [preview_equivalence.rs](../crates/engine/src/pinyin/glide/tests/preview_equivalence.rs) 覆盖 25%–100% 与转角前后截断的逐位等价单测及抬手清缓存验证；经 Stage 2 延迟冲刺（确定性 `Preview` 束裁剪 + 次选读音无效全句解码消除 + `max_splits=4`）后，6 轮 AB/BA 中位数 `daily_preview_p50` 降至 **2.25 ms**（**达成 ≤4 ms 目标**），`context_preview_p50` 降至 **1.31 ms**。

### S3　正式索引与慢笔画

- [x] **S3.1 拆分热点。** 为[束搜索](../crates/engine/src/pinyin/glide.rs)、[常规词桶和长词补扫](../crates/engine/src/pinyin/glide/lexicon.rs)、[双段组合](../crates/engine/src/pinyin/glide/compositional.rs)、SQLite 和 ONNX 分别计时（通过零开销 `AtomicBool` 只读剖析，详表见 [26 键剖析与只读诊断报告](measurements/2026-12-17-ios-glide/s3-s4-26key-diagnosis.md)；最慢笔画 50%–65% 耗时集中于 `lex_long` 重复扫描与 `comp`）。
- [x] **S3.2 定位长尾。** 已确认 2 字长词因弧长 ≥27.5/28.0 键同时触发 `lex_long`（8,283–15,679 条线性扫描与 DTW 模板评估）与 `comp`；6 轮 AB/BA 配对基线及优化详情见 [S3 优化报告](measurements/2026-12-17-ios-glide/s3-optimization-report.md) 与 [s3-ab-runs.csv](measurements/2026-12-17-ios-glide/s3-ab-runs.csv)。
- [x] **S3.3 一次只验证一种优化。** 已完成两轮渐进优化并验证零召回损失（46/48 · 23/24 · 16/16 · undo 16/16）：
  1. 首轮与方向 1（Opt B1–B6 + S2）实测中位数：`daily_commit_p95` 28.50→22.98 ms、`daily_preview_p50` 6.01→5.19 ms（见 [dir1-beam-s2-report.md](measurements/2026-12-17-ios-glide/dir1-beam-s2-report.md)）。
  2. **Stage 2 延迟冲刺**（无损 `score_strict_bounded` 早退、`lex_long` 以 `best_reg_cost + 12.5` 预热上界、`compositional` 干净词跳过与 `dp_rows` 复用、`Prefix` 级 `word_trie` A* 缓存、次选读音 OOV 无效全句回退消除、确定性 `Preview` 裁剪）：6 轮 AB/BA 实测中位数 `daily_commit_p95` 24.26→**18.24 ms**（-24.8%，**达成 ≤20 ms 目标**）、`daily_preview_p50` 5.24→**2.25 ms**（-57.1%，**达成 ≤4 ms 目标**）、`context_commit_p95` 14.51→**9.25 ms**、 `context_preview_p50` 4.24→**1.31 ms**、`multi_p95` 17.19→**13.89 ms**，`dev_26key` (205/217) 与 `holdout_26key` (591/617) 零回退（见 [2026-12-18-s4-stage2-latency-sprint.md](measurements/2026-12-17-ios-glide/2026-12-18-s4-stage2-latency-sprint.md)）。
- [x] **S3.4 静态词树缓存。** [当前实现](../crates/engine/src/pinyin/glide/binary/phrase_cache.rs)每份带词树的索引使用 1024 个槽、8 KiB，仅复用一至三个音节的静态分数。已补齐 `concurrent_readers_and_writers_always_observe_exact_bits` 多线程争用测试与 [binary.rs](../crates/engine/src/pinyin/glide/binary.rs) 整词/前缀、切换词库、释放重载与无缓存位级等价测试（5/5 通过）。

### S4　先区分召回和排序，再调参数

> 2026-12-17 只读诊断与 S4.4 冻结盲测报告已完成：[九键单笔与多笔诊断报告](measurements/2026-12-17-ios-glide/s4-nine-key-diagnosis.md) · [26 键剖析与只读诊断报告](measurements/2026-12-17-ios-glide/s3-s4-26key-diagnosis.md) · [S4 盲测与多笔多样性修复报告](measurements/2026-12-17-ios-glide/s4-blind-and-lattice-report.md) · [Stage 1 26 键强切角专项调优报告](measurements/2026-12-17-ios-glide/2026-12-18-s4-stage1-corner-cut-tuning.md) · [S4 Round 2 消融与帕累托边界报告](measurements/2026-12-17-ios-glide/2026-12-18-s4-round2-ablation-report.md)。S4.1–S4.3 只读诊断、S4.2 终态/神经打分池多样性修复、S4.4 冻结开发/保留集（`s4-dataset-v1`，`holdout_26key=617`、`holdout_ninekey=461`）及 **Stage 1（26 键强切角拐点制动解耦 + 外法向窄锥扩域 + 形状越界罚分校准）** 已完成：`holdout_26key` 从 `576/617 (93.35%)` 跃升至 `591/617 (95.79%)`（`+15 wins / 0 losses`, `McNemar p = 0.0001`，`corner_cut` `59/80 -> 74/80`）；Round 2 已验证静态启发式调参触及帕累托边界并回滚试验改动。

| 顺序 | 实验 | 产物和判断 |
|---|---|---|
| S4.1 九键单笔 | 对 16 个误选保存匿名样例号、目标数字串是否保留、拼音位置、重排前后目标名次、同路径候选分差 | 先看第 2–3 位的 11 条。目标已在前三时优先核对几何、词频、语境和个人分。第 11 位另查候选展示截断 |
| S4.2 九键多笔 | 沿[数字路径剪枝](../crates/engine/src/nine_key/glide_prune.rs)、[多笔词网格](../crates/engine/src/nine_key/glide_lattice.rs)与[神经重排选池](../crates/engine/src/nine_key/glide_lm.rs)逐笔找首次分歧，分别检查前缀、分段、完整覆盖和输出上限 | 已完成通用多样性结构修复（终态放宽至 48/tail_cap=5、多笔选池广度优先+前三主前缀深回填）：`holdout_ninekey` 取得纯正净收益（`365->366` Top1、`425->427` Top3，`multi_stroke_2_to_6` `43/54->44/54`、`47->49` Top3，「下班一起走」由第 12 升至第 1）；固定 16 题里「我想吃草莓」「找我们老师」因静态词频差距留待后续词网格结构改版 |
| S4.3 26 键 | 用[联合排序](../crates/engine/src/session/glide/rerank.rs)和[语言模型评分](../crates/engine/src/glide_lm.rs)拆解同音词与跨读音竞争 | 保留“这个工具非常方便＋实用”与“请按照说明书正确＋使用”（独立 `preserved_contrasts.jsonl`）。新增语境对照另计，禁止按短语写死规则；Stage 1 已通过拐点制动解耦与外法向窄锥扩域解决强切角 `reading_miss` |
| S4.4 盲测 | 已按词面、前文、书写者/扰动源分组冻结 `s4-dataset-v1`（[manifest.json](measurements/2026-12-17-ios-glide/s4-dataset-v1/manifest.json)），配对工具输出 Wilson 95% CI、分组自助法 95% CI、新赢/新输与 McNemar p 值 | 基线对比：`holdout_26key` `576/617`（`93.35%`）→ **`591/617`（`95.79%`, Wilson `[93.90%, 97.11%]`, `+15/-0`, `corner_cut 59/80 -> 74/80`）**；`holdout_ninekey` `366/461`（`79.39%`, Wilson `[75.46%, 82.83%]`） |

每笔按首次失败位置归类。依次检查手势、数字路径、拼音前五、词典或词网格、汉字前十、最终排序、宿主交付。不能观察的环节标记为未知，禁止将最终错误直接计为某层的失败。发现明显误差后先写可重复的失败测试，再改代码。

### S5　GlideBeam 接入决策

> 2026-12-18 完整实测与决策报告见 [S5 GlideBeam 接入决策报告](measurements/2026-12-17-ios-glide/2026-12-18-s5-glidebeam-decision.md)。

- [x] **S5.1 参考边界。** 既有 Gboard 18.6 Android ARM64 静态分析可见独立的布局更新、移动与抬手事件、轨迹解码和局部组字更新。对应 iBoard 的 S1 末点保护、S2 前缀复用实验、S4 分层归因。局部更新不能证明底层几何也按前缀复用，静态分析也无法给出训练集、权重或同机指标。GlideBeam 是独立候选后端，不能把它的结果标成 Gboard 成绩。
- [x] **S5.2 实验。** 已在模拟器调真实 `libglide_ios_bridge.a` 导出 `dev_26key` (217) 与 `holdout_26key` (617) 共 997 笔读音/分数，并在固定词库与 ONNX 重排下完成 A 内置 / B 外部 / C 低置信度补召回三组对照：`holdout_26key` 上 A 组 `591/617 (95.79%)` 显著优于 B 组 `473/617 (76.66%, +0/-118, p=0.0000)` 与 C 组 `551/617 (89.30%, +0/-40, p=0.0000)`；另核对 `stage-glide-engine.sh` SHA-256、上游 `xcframework` 缺失风险、包体（`glide.wmdict` 2.38 MiB）、模拟器 `phys_footprint`（`+2.44 MB`）、`3/3` 初始化及 CC BY-SA 4.0 许可。
- [x] **S5.3 决策。** 已补齐 `decodeGlideWithGlideBeamAsync` / `scheduleGlideLivePreview` 五项编辑器归属守卫及单次接管单测；综合准确率、延迟（内置 `e2e P95 17.40 ms` vs C 组 `11.55 ms`）、包体与许可成本，**正式决定保留内置 `msime` 为出厂默认，生产扩展不接入 `GlideBeam`**。

### S6　学习、撤销与稳定性

| 操作 | 必须验证 | 目前证据 |
|---|---|---|
| 组字中退回 | 从 2–6 笔逐次退回，核对编辑文本、分段、锁音、前缀、光标、候选身份和首选 | [glide_undo.rs](../crates/engine/src/nine_key/glide_undo.rs) 与 [glide_adaptive.rs](../crates/engine/src/session/tests/glide_adaptive.rs) 已补齐九键与 26 键 2–6 笔逐笔状态机与锁音失效全量断言；模拟器 `GlideLivePreviewAndUndoTests` 已验 |
| 已经上屏后撤销 | 同一文档、代次、光标和文本匹配才允许删除本次输入。换框、外部编辑、重复撤销均不得删除无关文字 | [GlideLivePreviewAndUndo.swift](../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift) 已加固非空文档、代次与上下文尾段校验并通过模拟器端到端防误删测试；真机人工复验仍待 S1.3 |
| 学习撤销 | 核对词频、校准、被挤出的旧词、个人上下文、落盘和重启。验证错误请求不消耗正确撤销机会 | 九键与 26 键 `undo_last_learning`（含 `GlideCalibrationUndo` 淘汰恢复与 `PersonalNgramStore::unrecord` `CHECK(count>0)` 内存/磁盘对称修复）均已通过重启持久化与错词不消耗验证 |

- [x] 只对明确确认的本地反馈学习。分握姿限制校准偏移，验证关闭、重置、错选与撤销，先冻结非个性化基线。（已补齐四握姿隔离封顶、`reset`、关闭学习隔离与撤销闭环单测）
- [ ] 每版至少 30 分钟连续输入，覆盖横竖屏、切换宿主、低电量、重载、冷启动和内存压力。记录扩展进程峰值、压力前后常驻量和恢复后首笔。模拟器内存单列，不当作设备峰值。（引擎与模拟器自动化已验；2026-12-19 `RCe2027` 真机 208 笔实测已验证最长单进程连续 5.25 小时无泄漏、`phys_footprint` 峰值 `86.27 MiB`、最低剩余可用内存 `90.73 MiB`，见 [真机实测验收报告](measurements/2026-12-17-ios-glide/2026-12-19-s1-3-s6-device-verification.md)；`diagnostic.log` 为 0 字节致缺 `memory_warning` / 压力恢复首笔记录，该项待补）
- [x] 默认关闭详细录制。[现有九键记录器](../platforms/ios/SharedUI/core/NineKeyGlideTraceRecorder.swift)、[起滑触摸记录器](../platforms/ios/SharedUI/core/GlideStartTouchRecorder.swift)与[耗时记录器](../platforms/ios/SharedUI/core/GlidePerformanceTimelineRecorder.swift)默认关闭，敏感框、隐私模式与归属不明时强制拒绝记录，已补齐符号/硬链接防护、`removeFiles` 清理及模拟器单测。

## 验收与回退

### 判定规则

以下分为原计划中的产品目标和本次建议的回归底线。后者用于筛选候选，不能代替产品目标。无可比对照、样本不足或资源路径未知时，结论为“未验证”。

| 检查项 | 通过条件或处理 |
|---|---|
| 安全硬条件 | 跨框写入、非预期吞键、重复提交、取消后写入、旧预览覆盖新结果、误删和敏感输入泄露均为 0。任一出现立即停止推广，不以平均收益抵消 |
| 26 键日常目标 | Top1 ≥98%。48 条固定题需 48/48，47/48 约 97.92%。独立保留集至少 500 条，以未四舍五入的命中率判定，500 条时至少 490 条命中。单列 95% 置信区间，点估计达标不等于总体下界达标 |
| 26 键速度目标 | 同资源 Mac Release 日常抬手 P95 ≤20 ms，日常预览 P50 ≤4 ms。另报带上文和多笔 P95。设备端目标在 S1 确定基线后冻结，禁止用 Mac 引擎耗时替代真机可见延迟 |
| 26 键回归底线 | 日常首选 ≥46/48、带上文 ≥23/24，两者前三均全中，多笔首选与末笔回退各 16/16。六条额外同音对照独立报告 |
| 九键回归底线（建议） | 单笔首选／前三／前十至少 32／43／47（共 48），上文首选 ≥23/24、前三 24/24，多笔首选 ≥12/16、前三 ≥14/16，末笔回退 16/16。目标短滑 1600 次和反例 3200 次均须正确。再次调参需证明保留集净收益 |
| 九键重滑和学习（建议） | 固定题最多两次命中至少 41/48。首滑改善时不再固定要求有 16 次误选，按实际误选数报告纠正率。强制四滑重复首选不超过 4/48，立即撤销 192 次成功且不累积首选漂移 |
| 波动和内存（建议） | 同分层 P95 相对同批对照上升超过 5% 时再做一批配对复测，重复出现则暂停合入。按设备冻结扩展峰值及持续增量上限。系统异常终止扩展或压力后无法恢复时回退，持续增长须定位 |

每轮均报告分母和最差轮，不能用累计平均掩盖单轮失败。盲测按独立样例报告 Wilson 区间。同一书写者或同源扰动集中时按来源分组重采样，并报告配对差异。测试集一旦用于调参即转入开发集，补充新的保留样本。

### 合入、发布与回退

1. 按构建修复、九键补判、预览缓存、词树优化、评测与文档拆分变更，检查未跟踪源码和同文件内的其他修改。先验待提交树，记录树哈希，提交后核对一致。不整目录暂存。
2. 记录原始基线与候选的失败名称、差异和退出码。历史黄金快照、格式及跨平台检查曾失败，不能自动豁免新失败。ONNX 示例的导入问题在当前工作区已经修复。不得覆盖预期快照或将专项通过标为全仓通过。
3. 安装前按项目真机约定使用 `ios-18pm-install`，无签名构建后重签，保留既有真机变体标识。核对主应用、键盘扩展、共享组、签名和资源。已装变体是 `com.rayc.corvid.18pm`，与默认工程标识不同。不能改用证书描述文件的显式包名。主应用启动后还要在输入框实际调起键盘。
4. 安装前保留上一份可安装包、证书有效性检查结果、资源清单和源版本。先确认旧版能读新版写入的数据。如遇安全硬失败，停止使用候选，按原标识恢复已验证包及配套词典与索引，复测调起、打字、撤销和换框。不可逆数据变更先设计兼容恢复，禁止卸载或清用户数据来回退。
5. 交付报告至少填写版本／树哈希、补丁、设备与系统、资源摘要、实际后端、模型、样本集与学习开关、命中和耗时、内存、失败样例号、未测项、责任模块与回退结论。状态分为通过、未通过、未验证。代码提交、推送、安装和商店发布分别记录、分别授权。

## 复测命令

从项目根目录运行。复审环境为 Apple Silicon、Xcode 27.1 (27A9269)、rustc 1.97.1。保留日志路径和工具版本。以下两组回放可以分别执行，每次建立新目录，避免覆盖历史证据。

### 九键抬手补判

使用[合成轨迹程序](measurements/2026-12-17-ios-glide/main.swift)直接调用项目纯函数。最后一步逐字节比较基线。若有差异，先定位具体时序和意图，再判断是否为预期改进。

```bash
set -euo pipefail
m="$PWD/docs/measurements/2026-12-17-ios-glide"
out="$(mktemp -d "${TMPDIR:-/tmp}/iboard-lift.XXXXXX")"
echo "$out"
swiftc -O platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift \
  platforms/ios/scripts/glide-start-replay/HostStubs.swift "$m/main.swift" -o "$out/lift"
"$out/lift" > "$out/lift.csv"
cmp "$m/lift.csv" "$out/lift.csv"
```

### 同资源引擎回放

将 `RES` 设为留存扩展包根目录的绝对路径，下面应同时存在 `EngineResources`、`glide-lexicon` 和 `rerank-model-small`。[资源摘要](measurements/2026-12-17-ios-glide/resources.sha256)只校验本轮选定的 9 个文件。它既不证明各文件被调用，也不代替 S0 全包清单。资源升级时新建独立基线，保留旧清单。

```bash
set -euo pipefail
: "${RES:?请先指定留存的 MSIMEKeyboardExtension.appex 绝对路径}"
m="$PWD/docs/measurements/2026-12-17-ios-glide"
(cd "$RES" && shasum -a 256 -c "$m/resources.sha256")
out="$(mktemp -d "${TMPDIR:-/tmp}/iboard-eval.XXXXXX")"
echo "$out"
export CARGO_TARGET_DIR="$out/target"
ORT_LIB_LOCATION="$(python3 scripts/fetch_onnxruntime.py --target aarch64-apple-darwin)"
export ORT_LIB_LOCATION
cargo build --locked --release -p msime-onnx-rerank --features runtime \
  --example glide26_onnx_eval --example ninekey_glide_onnx_eval
bin="$CARGO_TARGET_DIR/release/examples"
args=("$RES/EngineResources" "$RES/rerank-model-small")
"$bin/glide26_onnx_eval" "${args[@]}" > "$out/26-smoke.log" 2>&1
for i in 1 2 3 4 5 6; do
  PRINT_DAILY_MISSES=1 "$bin/ninekey_glide_onnx_eval" "${args[@]}" > "$out/9-$i.log" 2>&1
done
for mode in cycle retry confirm undo; do
  "$bin/ninekey_glide_onnx_eval" "${args[@]}" "$mode" > "$out/$mode.log" 2>&1
done
```

- [逐轮表](measurements/2026-12-17-ios-glide/runs.csv)中的 `before` 和 `after` 来自第一轮归档的 26 键前后两版，`audit` 来自本次九键复审。共 18 个进程、54 条分场景记录。空字段表示未测或不适用。上面的单版本命令不会重现历史 A/B 对照。
- 九键 `daily miss` 原始名次从 0 开始，`retry` 名次从 1 开始。附件统一从 1 开始，样例号按当期 `DAILY_WORDS` 顺序。附件中的读音和汉字仅来自程序内置合成题，首滑与重滑各列首选和目标名次。改动词表前先冻结原版及样例映射。
- 新的 A/B 需要各自独立的源码与构建目录，固定设备、功耗、温度区间、输入和学习状态。预先构建完毕，按 AB、BA 交替至少 6 对，测量时不并行编译。保留原始日志、分场景计数、最差轮及逐笔配对差异。示例尚未输出的逐笔字段由 S1、S3 补齐。

### 合入前回归

以下命令逐项执行并分别保存退出码。复审执行了上述两组回放（Cargo 使用本地缓存离线构建），未重跑整套回归、模拟器、签名安装或真机测试。

```bash
cargo test --locked -p msime-engine -p msime-input-runtime --lib
cargo test --locked -p msime-engine --test golden --test scheme_data_sets --test session_threads --no-fail-fast
cargo check --locked --workspace --all-targets --exclude msime-desktop
pnpm run verify-notes
bash scripts/verify-local.sh --quick
```

- 重点核对[九键结束组字](../crates/engine/src/nine_key.rs)的 `finish_reuses_the_first_commit_buffer`（≤32 次分配）和[滑行排序](../crates/engine/src/pinyin/glide/tests.rs)的 `ranking_a_decoded_stroke_keeps_dictionary_key_allocations_bounded`（≤200 次）。保留上限。精确值断言发生变化时先核对功能和调用路径，区分真实超支与分配减少。
- iOS 模拟器使用 `MSIMEClientTests` 的 Debug 配置。先跑 [GlideStartReplayTests](../platforms/ios/KeyboardTests/input/GlideStartReplayTests.swift) 和 [GlideTypingTests](../platforms/ios/KeyboardTests/input/GlideTypingTests.swift) 中的九键抬手、九键防误滑与回勾、26 键防误滑三项，再跑[预览与撤销](../platforms/ios/KeyboardTests/input/GlideLivePreviewAndUndoTests.swift)、[实际引擎](../platforms/ios/KeyboardTests/input/GlideEngineTests.swift)及输入框切换专项。逐项记录使用的后端，缺失用例先补测。

**下次评审需要四份结果。** S0 交付可恢复的 A/B 构建清单，S1 交付真机手势与编辑器隔离对照表、最慢笔画分段耗时，S4 交付九键 16 个单笔误选与 4 个多笔误选的逐例归因。按结果决定先做 S2 还是 S3，并明确哪些问题仍阻止推广。
