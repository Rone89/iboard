# S5 GlideBeam 26 键全拼受控对照评测与接入决策报告

**日期**：2026-12-18  
**范围**：[S5 GlideBeam 接入决策](../ios-glide-development-plan.md#s5-glidebeam-接入决策)（S5.1 参考边界、S5.2 A/B/C 实验与依赖/许可证审计、S5.3 单次接管加固与默认后端决策）

---

## 1. S5.1 参考边界（Gboard vs GlideBeam vs 水杉内置）

1. **Gboard 18.6 Android ARM64 静态分析边界**：可见独立的布局更新、移动与抬手事件、轨迹解码和局部组字更新，分别对应 iBoard 的 S1（末点保护与编辑器归属）、S2（前缀复用实验）和 S4（分层归因）。
2. **证据限制**：局部组字更新不能证明底层几何同样按前缀复用；静态分析无法给出 Gboard 的训练集、权重或同机延迟指标。
3. **归属边界**：`GlideBeam` 是源自 `GlideKeyboard`（MIT）并打包 `wmkeyboard-data` 编译词典的**独立候选后端**，本次实测的 `B_GlideBeam` 与 `C_Supplement` 数据仅代表 `GlideBeam + 水杉会话重排`，绝不标称为 Gboard 成绩。

---

## 2. S5.2 工程依赖、构建链、内存与许可证审计

| 审计维度 | 实测现状 | 风险与评价 |
|---|---|---|
| 暂存脚本与 SHA-256 锁 | [stage-glide-engine.sh](../../../platforms/ios/stage-glide-engine.sh) 校验 3 份产物：`device/libglide_ios_bridge.a`（`fd34db7f...`）、`simulator/libglide_ios_bridge.a`（`bdce1010...`）、`glide-engine/glide.wmdict`（`9b1a39c1...`） | 当前本地 `target/ios/` 3 份文件 SHA-256 全部匹配，**但上游 `~/Desktop/GlideKeyboard/build/GlideEngine.xcframework` 不存在**，脱离本地缓存后存在供应链重编断链风险 |
| 编译条件与实际链接 | [project.yml](../../../platforms/ios/project.yml) 仅在 `MSIMEKeyboardTests` 目标开启 `GLIDE_ENGINE_LINKED` 与 `-lglide_ios_bridge` | 生产扩展 `MSIMEKeyboardExtension.appex` **未链接** `gk_*` 符号且**未打包** `glide.wmdict`；生产用户实际不可见 GlideBeam 选项 |
| 包体增量 | `device/libglide_ios_bridge.a` raw `30 MiB`（`size` 段合计 `__TEXT 8.18 MiB + __DATA 0.20 MiB`）；`glide.wmdict` `2.38 MiB`（`2,498,096 B`） | 若打入生产扩展，仅 `glide.wmdict` 即增加 `2.38 MiB` 词典包体 + 静态代码段增量 |
| 初始化成功率与耗时 | iOS Simulator (`iPhone Duo`) 3 轮冷/热加载：`3/3`（`100%`），首次冷加载 `14.32 ms`，OS 页缓存命中后热加载 `0.42–0.49 ms` | 可用性稳定 |
| 模拟器物理内存增量（`TASK_VM_INFO phys_footprint`） | 基线 `22.50 MB` → 加载 `glide.wmdict` 后均值 `24.94 MB`（**`+2.44 MB`**）→ `releaseForMemoryPressureSync()` 释放后回落至 `22.53 MB`；跑完 834 条（997 笔）峰值 `28.96 MB` | 模拟器内存仅作横向参考，不直接等同真机 Jetsam 峰值，但多出一份常驻 mmap 词典会推高扩展内存压力 |
| 许可证合规 | 代码为 MIT（`LICENSE-GlideEngine.txt`），`glide.wmdict` 为 `CC-CEDICT + OpenSubtitles/FrequencyWords + Leipzig Corpora` 衍生产物，适用 **CC BY-SA 4.0 / CC BY 4.0**（`NOTICE-GlideEngine.md`） | `platforms/ios/App/Resources/` 尚无 `GlideEngine-LICENSE.txt` 与 `GlideEngine-NOTICE.txt`（脚本注释提及但未落盘）；若进生产须完整随 App 分发 CC BY-SA 4.0 衍生声明与上游源码指引 |

---

## 3. S5.2 26 键全拼受控对照实测数据

### 3.1 实验方法与盲测纪律

- **变量隔离**：固定数据集（`s4-dataset-v1`，`dev_26key=217`、`holdout_26key=617`）、固定 `synth_stroke` 合成轨迹、固定 `EngineResources`（`qp_entries=585495`, `msime-glide.bin`）与 `rerank-model-small` ONNX 神经重排（`learning=false`）。
- **三组对照**：
  - **A 组（`A_Builtin`）**：水杉内置 `session.glide(&kb, &pts)`。
  - **B 组（`B_GlideBeam`）**：iOS Simulator 实调真实 `libglide_ios_bridge.a`（`gk_decode(..., limit=5)`）导出每笔 `(readings, scores, gb_decode_ms)`，经 `session.glide_with_readings_and_scores` 走 `ExternalScored` 重排与单次内置回退。
  - **C 组（`C_Supplement`）**：当 `gb_readings.is_empty()` 或 `gb_scores.len() >= 2 && (gb_scores[0] - gb_scores[1]) < margin_tau` 时，由内置路径单次接管补召回。先仅在 `dev_26key` 扫描 `margin_tau ∈ {0.5, 1.0, 1.5}`，锁定 `dev` 最优分差门槛 `tau = 1.5`，随后在 `holdout_26key` 上执行**唯一一次**盲测。

### 3.2 `dev_26key`（`n = 217`）门槛扫描与分层对照

| 组别 | 汉字 Top1 (Wilson 95% CI) | Top3 | Top10 | 读音 Top1 / Top5 | Rust (P50/P95) | GlideBeam (P50/P95) | 端到端串联 (P50/P95/首笔) | 补召回次数 | vs A (McNemar p) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **A 内置 `msime`** | **205/217 (94.47%, [90.58%, 96.81%])** | **215 (99.08%)** | **217 (100.0%)** | **95.85% / 95.85%** | 5.52 / 15.15 ms | — | 5.52 / 15.15 / 10.42 ms | 0 | 基线 |
| **B `GlideBeam`** | 155/217 (71.43%, [65.09%, 77.03%]) | 168 (77.42%) | 169 (77.88%) | 72.35% / 77.88% | 0.39 / 1.40 ms | 1.44 / 3.84 ms | 1.90 / 5.15 / 1.38 ms | 0 | `+0/-50` (`p=0.0000`) |
| **C (`tau=0.5`)** | 173/217 (79.72%, [73.88%, 84.53%]) | 186 (85.71%) | 188 (86.64%) | 72.35% / 77.88% | 0.32 / 4.05 ms | 1.44 / 3.84 ms | 1.99 / 7.30 / 1.38 ms | 32 (14.7%) | `+0/-32` (`p=0.0000`) |
| **C (`tau=1.0`)** | 184/217 (84.79%, [79.41%, 88.96%]) | 197 (90.78%) | 198 (91.24%) | 72.35% / 77.88% | 0.41 / 5.46 ms | 1.44 / 3.84 ms | 2.26 / 8.63 / 1.36 ms | 58 (26.7%) | `+0/-21` (`p=0.0000`) |
| **C (`tau=1.5` 锁定)** | 194/217 (89.40%, [84.60%, 92.83%]) | 204 (94.01%) | 205 (94.47%) | 72.35% / 77.88% | 0.59 / 8.78 ms | 1.44 / 3.84 ms | 2.51 / 11.50 / 1.35 ms | 85 (39.2%) | `+0/-11` (`p=0.0010`) |

### 3.3 `holdout_26key`（`n = 617`，`tau = 1.5` 唯一一次盲测）

| 组别 | 汉字 Top1 (Wilson 95% CI) | Top3 | Top10 | 读音 Top1 / Top5 | Rust (P50/P95) | GlideBeam (P50/P95) | 端到端串联 (P50/P95/首笔) | 补召回次数 | vs A (McNemar p) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **A 内置 `msime`** | **591/617 (95.79%, [93.90%, 97.11%])** | **610 (98.87%)** | **614 (99.51%)** | **97.89% / 97.89%** | 5.47 / 17.40 ms | — | 5.47 / 17.40 / 8.22 ms | 0 | 基线 |
| **B `GlideBeam`** | 473/617 (76.66%, [73.16%, 79.83%]) | 497 (80.55%) | 506 (82.01%) | 77.63% / 82.01% | 0.82 / 2.58 ms | 1.26 / 5.17 ms | 2.17 / 6.77 / 0.92 ms | 0 | `+0/-118` (`p=0.0000`) |
| **C (`tau=1.5`)** | 551/617 (89.30%, [86.62%, 91.50%]) | 574 (93.03%) | 580 (94.00%) | 77.63% / 82.01% | 1.26 / 9.35 ms | 1.26 / 5.17 ms | 3.08 / 11.55 / 3.83 ms | 215 (34.8%) | `+0/-40` (`p=0.0000`) |

**`holdout_26key` 分层 Top1 拆解**：

| 分层 (`n`) | A 内置 Top1 | B GlideBeam Top1 | C 补召回 Top1 | 说明 |
|---|---:|---:|---:|---|
| `daily_common` (195) | **99.49%** (194) | 96.92% (189) | 98.46% (192) | 干净常用词差距较小，但 A 仍领先 |
| `multi_stroke_2_to_6` (54) | **94.44%** (51) | **94.44%** (51) | **94.44%** (51) | 多笔连滑持平 |
| `context_disambig` (27) | **96.30%** (26) | 92.59% (25) | **96.30%** (26) | 语境消歧主要由下游承担 |
| `one_hand_offset` (95) | **100.00%** (95) | 85.26% (81) | 90.53% (86) | 整体偏移下内置全部命中 |
| `low_freq` (121) | **97.52%** (118) | 70.25% (85) | 85.95% (104) | 长低频词 `glide.wmdict` 覆盖率不足 |
| `corner_cut` (80) | **92.50%** (74) | **17.50%** (14) | 78.75% (63) | Stage 1 内置强切角优化大幅拉开代差 |
| `person_name` (45) | **73.33%** (33) | 62.22% (28) | 64.44% (29) | 人名读音覆盖 A 更优 |

> 注：同进程 iOS Simulator FFI（无 ONNX、前 100 条 `dev_26key`）端到端：`A 内置` 首笔 `88.13 ms`（含索引首次懒加载）、`P50 = 11.02 ms`、`P95 = 29.39 ms`；`B GlideBeam` 首笔 `2.14 ms`、`P50 = 2.41 ms`、`P95 = 8.63 ms`。

---

## 4. S5.3 单次接管加固与最终决策

1. **已落地的安全加固**：
   - 修复 [KeyboardViewController+Glide.swift](../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift) 中 `decodeGlideWithGlideBeamAsync` 与 `scheduleGlideLivePreview`（`#if GLIDE_ENGINE_LINKED` 分支）缺少 `document / epoch / scheme / chinese / credential` 5 项编辑器归属校验的隐患，并通过模拟器 `testGlideBeamAsyncDecodeBlocksCommitAfterEditorSwitch` 阻断跨框写入。
   - 补齐 `testGlideBeamUnreadyOrReleasedFallsBackToBuiltinOnce`、`testGlideBeamEmptyOrUnusableReadingsFallBackToBuiltinOnce` 与 Rust 侧 `external_glide_fallback_takes_over_builtin_at_most_once_and_preserves_composition`，证实外部库未就绪、被内存释放或外部读音无效时，**同一笔只由内置路径单次接管且保留既有组字**。
2. **S5.3 最终接入决策**：
   - **保留当前出厂默认（`GlideEnginePreference = .msime`）且生产扩展继续不接入 `GlideBeam`**。
   - **理由**：在 `holdout_26key`（617 条）上，A 组内置引擎以 `95.79%` 显著碾压 B 组（`76.66%`，`+0/-118, p=0.0000`）及补召回 C 组（`89.30%`，`+0/-40, p=0.0000`），且经过 Stage 2 延迟冲刺，Mac Release 日常 `commit p95 = 18.24 ms`、`preview p50 = 2.25 ms` 已全部达标；接入 `GlideBeam` 不仅在强切角与低频词上出现大幅准确率退化，还会引入 `2.38 MiB` 额外词典、`+2.44 MB` 运行时内存占用、CC BY-SA 4.0 衍生分发要求及上游构建产物缺失风险。
