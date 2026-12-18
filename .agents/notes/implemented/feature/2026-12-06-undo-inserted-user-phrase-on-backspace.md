# Agent Note: 误上屏退格自动回滚新造词并接入 iOS 键盘扩展

Status: implemented

## Problem

在[轻声助词加分只对非首音节生效并排除「着」](../bug-fix/2026-12-06-function-word-bonus-scope.md)上线前，用户仅在真机上误触上屏过一次 `着不去`（`Generated` 整句）随即按退格删掉，之后哪怕升级了修复后的引擎，九键打 `9432878` 首位依然长期霸占着「着不去」。

排查暴露出全链路上的两处断层：

1. **引擎侧 `undo_last_learning` 漏掉自动新造词**。26 键（`InputSession::learn_sentence_candidate`、`learn_glide_chinese_candidate` 与连段造词）和九键（`NineKeySession::learn_selection`）在首次上屏 `Generated` 整句或连段合成词时，都会立刻以 `INSERTED_WEIGHT = 10_000` 写入主词库工作表并在 `msime_user.db` 的 `user_dictionary_operations` 记下 `user_inserted = 1`；但 `InputSession::undo_last_learning` 与 `NineKeySession::undo_last_learning` 只回滚调频权重、九键第 1 槽最近选择和个人二元/三元计数，完全没有跟踪与回滚本次新插入的用户词条。
2. **iOS 键盘扩展未接入 `session.undoLastLearning(expectedText:)`**。桥接层 `MetasequoiaInputSessionBridge.undoLastLearning(expectedText:)` 与导出符号 `_msime_client_undo_last_learning` 早已存在（[九键滑行前缀剪枝与误滑避重](2026-11-30-nine-key-glide-prefix-pruning-and-context.md)也依赖它），但 `KeyboardViewController.swift` 中关闭原 `chineseCommitUndo` 退回重组字后从未调用过 `undoLastLearning`。

## Decision

打通 Rust 引擎到 iOS 键盘扩展的「误上屏秒删 → 无墓碑回滚自动学习与新造词」全闭环：

- **新增无墓碑事务回滚模块 `crates/engine/src/user_dictionary/rollback.rs`**：提供 `InsertedUserWord` 与 `rollback_inserted_user_words`，在同一 `IMMEDIATE` 事务里校验 `user_dictionary_operations` 确为 `operation = 'upsert' AND user_inserted = 1` 后，删除该条日志记录与主词库对应工作行，且**绝不写入 `operation = 'delete'` 墓碑**。自带词条或非用户自动插入词条受条件守卫保护，不会被误删；被回滚的词日后若再次刻意上屏仍可正常重新学习。
- **全链路跟踪本次新增词条**：`QuanpinDictionary::create_word_tracking_insert` 与 `wubi_learning::learn_tracking_inserts` 仅在实际插入原本不存在的词条时返回 `(kind, key, value)`；`LastSessionLearning`（涵盖 26 键点选、滑行纯中文上屏、`finish_composition` 与连段造词）和 `LastNineKeyLearning`（涵盖九键点选与 `finish` 连段上屏）记录 `inserted_words`，并在 `finish_composition` / `NineKeySession::finish` 多段合并上屏后把 `committed_word` 同步为返回给宿主的完整文本。调用 `undo_last_learning` 命中时同步回滚权重、新造词（含拼音与连带五笔词条）、九键最近选择槽位及个人上下文转移并刷新词典缓存。
- **iOS 侧新增独立状态机 `platforms/ios/KeyboardExtension/Sources/input/CommitLearningUndoTracker.swift`**：在 `KeyboardViewController.render(_:)` 完成无剩余组字的中文上屏时记录文档词面（兼容简繁转换）、附带字面标点、引擎原始 `commitText`、输入框身份与单调时间戳（15 秒过期）；当用户紧接着轻点 ⌫、长按连删（`repeatBackspace` → `handleBackspace` / `deleteWordBackward`）或左滑整词删除（`performBackspaceSwipeDeleteStep`）删到该词面时，一次性调用 `session.undoLastLearning(expectedText:)`。若因直接按标点结束组字（如「这不去，」），单点一次 ⌫ 仅删掉标点不触发回滚，继续删进词面或左滑整词删除时才触发。

## Alternatives considered

- **改为延迟造词（同一 `Generated` 整句必须上屏 2 次以上才写入用户词库）。** 确实能挡住单次误触，但会改变仓库既有的整句学习产品契约（多条 `msime-engine` 与 `golden` 回归测试显式断言 7 音节以内整句首次上屏即入用户词库），且用户真正刻意打一次生僻姓名/短语后第二次就期望直接出词。退格无墓碑回滚既保留首次学习体验，又把误触撤销做到即时零残留。
- **复用 `removal::delete_dictionary_candidate` 回滚新造词。** 该接口会写入 `operation = 'delete'` 永久墓碑并清掉该词所有历史个人 n-gram 统计；如果用户只是手滑删掉重打同一短语，墓碑会导致该短语此后永远学不进用户词库。专用 `rollback_inserted_user_words` 只撤销本次自动插入且不写墓碑。

## Consequences

- **收益**：在 iOS 26 键、滑行或九键上误触上屏任意 `Generated` 整句或错词（如「着不去」）后，紧接着轻点 ⌫、长按连删或左滑删词都会立即清除刚写入的用户词条、调频权重与个人上下文计数，不再出现误触一次永久霸占首位的问题；同时补齐了 `NineKeyRejectedGlide` 误滑避重在 iOS 端的实际触发入口。
- **代价**：误上屏后若已经切换输入框、超过 15 秒或先输入了其他新文字再回头删旧词，本次回滚窗口已关闭，需通过候选长按「从词库中删除」手动清理。

## Verification

- `crates/engine/src/user_dictionary/rollback.rs` 4 条单测：验证自带词防误删、26 键整句上屏→回滚→无墓碑→可再学、九键整句上屏→回滚缓存刷新、九键多段 `finish` 上屏回滚。
- `crates/engine/src/session/learning.rs`、`wubi_learning`、`nine_key` 与 `msime-input-runtime`（481 条）全量单测零警告通过。
- `platforms/ios/KeyboardTests/CommitLearningUndoTrackerTests.swift` 4 条 XCTest：覆盖简繁转换一次性消费、带标点上屏先删标点不误回滚、左滑整块删词与超时/换框/移光标失效边界。

### 2026-12-15 九键滑行撤销与个人词频

滑行确认还在九键校准器中增加个人词频并更新当前握姿的偏移，原有的撤销入口只恢复了词库及上下文学习。合成轨迹连续选中「地址」四次再撤销一次，修复前的加分仍为 0.804719，预期为三次确认的 0.6931472。另一个问题是文字不匹配的撤销请求会先消耗误滑记录。

现在只保存最近一笔确认前的单个姿态、当前词的旧计数以及满表时被淘汰的一项。匹配后只消费一次。尚未写入时抵消脏计数，批量保存刚完成时立即更新磁盘。恢复学习与短期误滑拒绝各自独立，切换输入框仍清除上一笔记录。每次复制整个 512 项词表会增加正常输入的分配和开销，未采用。未改学习开关、时间窗口或磁盘格式。

`cargo test --locked --offline -p msime-engine --lib -- nine_key:: undo_last_learning` 通过 333 项，15 项忽略。测试覆盖错词请求、反复撤销、批量落盘、首次横屏校准和满表淘汰。范围回归发现九键结束组字分配 34 次，改用共享读音与预分配拼接，原 32 次上限保持并通过。

在隔离白霜参考库、紧凑 ONNX 上回放 48 个合成词，每笔重置前文。确认四遍后第五遍首选 46/48，与修复前一致。确认后立即撤销的 192 次操作全部返回成功，第五遍 48 个首选均与本组第一遍相同。此处重复使用同一批词，只验证学习与撤销行为，不能据此估计新词准确率。
