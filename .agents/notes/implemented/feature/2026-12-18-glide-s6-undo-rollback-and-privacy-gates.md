# Agent Note: 滑行 S6 撤销状态机、上屏防误删、学习回滚持久化与隐私闸加固

Status: implemented

## Problem

在 S6 撤销与学习回滚盘点中发现四处缺口与隐患：
1. **26 键滑行 `undo_last_learning` 未回滚校准器与被拒读音**：[session/learning.rs](../../../../crates/engine/src/session/learning.rs) 的 `undo_last_learning` 仅回滚权重、造词与个人上下文，未回滚 [calibration.rs](../../../../crates/engine/src/pinyin/glide/calibration.rs) 的四握姿偏移、个人滑行词频、达上限淘汰旧词及 `glide_calibration.json` 落盘，也未把被撤回读音加入 `rejected_glide_readings`；且 `record_rejected_glide_tail` 在 `learning_enabled == false` 时仍修改校准器 `lm_scale`。
2. **`PersonalNgramStore::unrecord` 在表带 `CHECK(count>0)` 约束下静默失效**：[ngram_store.rs](../../../../crates/engine/src/user_dictionary/ngram_store.rs) 的 `unwrite_transitions` 先 `UPDATE count = count - times` 再 `DELETE WHERE count <= 0`，首次写入（`count == 2`）被 `CHECK(count>0)` 拒绝回滚，且 `unrecord` 误复用了按表删行的 `forget_removed`，导致 `earlier` 非空时内存漏扣二元组、`word_counts` 不归零。
3. **iOS `GlideUndoTracker` 对未知归属与同名词后缀防护不足**：[GlideLivePreviewAndUndo.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift) 原实现允许 `document == nil`（`nil == nil` 成立）且未校验递送代次与前文尾段，存在换框/跳光标同名词后缀误删风险。
4. **隐私与录制文件清理缺口**：[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift) 的九键轨迹与全链路计时录制门控未覆盖 `documentIdentifier == nil` 或 `privacyGate.allows(.diagnosticLog)` 实时变化；[GlidePerformanceTimelineRecorder.swift](../../../../platforms/ios/SharedUI/core/GlidePerformanceTimelineRecorder.swift) 缺少 `lstat`/`fstat` 硬链接竞态检查。

## Decision

1. **26 键校准器原子撤销与开关隔离（[calibration.rs](../../../../crates/engine/src/pinyin/glide/calibration.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[session/learning.rs](../../../../crates/engine/src/session/learning.rs)）**：
   - 新增 `GlideCalibrationUndo`、`observe_alignment_for_posture_tracked`、`observe_confirmed_word_tracked`、`undo_confirmed_batch` 与 `reset`，支持还原四握姿桶快照、个人词频、淘汰旧词及同步修正已落盘的 `glide_calibration.json`；
   - `undo_last_learning` 匹配 `expected_text` 时一并回滚 `glide_undo` 并将被拒读音写入短期避重列表；`record_rejected_glide_tail` 严格受 `self.learning_enabled` 门控。
2. **修复 `PersonalNgramStore::unrecord` 双端对称回滚（[ngram_store.rs](../../../../crates/engine/src/user_dictionary/ngram_store.rs)、[personal.rs](../../../../crates/engine/src/lattice/personal.rs)）**：
   - `unwrite_transitions` 改为先 `DELETE ... WHERE count <= times` 再 `UPDATE ... WHERE count > times`，彻底遵守 `CHECK(count>0)` 约束；
   - `unrecord` 直接对未失效内存模型逐条调用与 `add` 精确对称的 `PersonalNgram::remove(row)`，保证内存即时计数与重启后磁盘重载完全一致。
3. **iOS 上屏防误删与录制隐私闸加固（[GlideLivePreviewAndUndo.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift)、[KeyboardViewController+Glide.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift)、三大录制器）**：
   - `GlideUndoTracker` 强制非空 `document`、匹配 `epoch` 与 `expectedContextTail`/`expectedExactBeforeCursor`；
   - 录制门控将 `perfDocument == nil` 与 `!privacyGate.allows(.diagnosticLog)` 一并纳入屏蔽；`GlidePerformanceTimelineRecorder` 补齐 `lstat`/`fstat` 常规文件与 `st_nlink == 1` 校验；三个录制器统一提供安全 `removeFiles(in:)`。

## Alternatives considered

1. **撤回学习时直接删除 `glide_calibration.json` 或整表重建校准状态**：
   - 最强理由：实现最简单，无需维护逐次提交的快照结构。
   - 放弃原因：会抹除本次误上屏之前用户已积累的合法拇指偏移与个人高频词统计；采用 `GlideCalibrationUndo` 仅记录改前握姿桶与被改动词频，零污染且保留历史校准。
2. **修改 `personal_bigram` 表结构去掉 `CHECK(count>0)`**：
   - 最强理由：无需调整 SQL 语句顺序。
   - 放弃原因：会触动既有数据库 Schema 迁移与数据完整性守卫；先 `DELETE count <= times` 再 `UPDATE count > times` 零 Schema 变更且语义更严谨。

## Consequences

- **Rust 引擎验证**：`cargo test -p msime-engine --lib` **3352 passed, 0 failed**（含九键/26 键 2–6 笔状态级退回、锁音失效、淘汰词回滚、四握姿封顶与内存/重启双端回滚），`scheme_data_sets` 3/3、`session_threads` 3/3、`cargo check --workspace --all-targets --exclude msime-desktop` 通过。
- **iOS 宿主验证**：`MSIMEKeyboardTests` 7 套滑行/撤销/防误删/隐私闸测试套件全部通过，真机 slim 包已重编签名安装到 `RCe2027`。
