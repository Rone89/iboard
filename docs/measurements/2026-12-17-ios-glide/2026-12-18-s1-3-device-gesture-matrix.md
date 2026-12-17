# S1.3 真实手势交互不变式验证与真机验收矩阵

**日期**：2026-12-18  
**状态**：手势状态机加固与模拟器自动化矩阵已全部通过；**真机人工采样（标准九键 100+100、原生十键 100+100、26 键对照及中断注入）待真机人工完成（未验证）**。

---

## 1. 已加固的代码不变式与自动化验证结果

1. **手势状态机加固（[GlideTypingGesture.swift](../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)）**：
   - 在 `early_rollover`、`short_slip`、`ended`、`touchesCancelled` 四条出口统一先置 `unfinished = false`，再修改 `state` 与发出 `onEnded / onCancelled`，杜绝 UIKit 在状态切换瞬间同步重入 `reset()` 造成二次取消或无效回调。
   - 在 `touchesEnded` 的九键抬手补判分支补齐 `event.coalescedTouches(for: touch)` 合并采样读取，确保 120Hz 高刷帧合并下不丢失中间点，且维持 `samples.count >= 3` 硬门槛；成功补判时仅调用 `onBegan()` 1 次、`onEnded()` 1 次、`onMoved()` **0 次**（不发无效尾帧预览）。
2. **离线时序等价复验**：
   - `main.swift` + `GlideTyping.swift` + `HostStubs.swift` 共 4800 组相位（7→4 1600 组 + 同键/邻键反例 3200 组）输出与基线 [lift.csv](lift.csv) **逐字节一致**（`cmp` 退出码 0）。
3. **模拟器自动化手势矩阵（[NineKeyLiftAndEditorOwnershipTests.swift](../../../platforms/ios/KeyboardTests/input/NineKeyLiftAndEditorOwnershipTests.swift)）**：
   - `testNineKeyLiftSuccessInvariantsSingleBeginSingleEndZeroExtraTapZeroTrailingPreview`：验证九键 `7→4` 补判（含 `coalescedTouches` 补全中间点）满足 `down=1 / began=1 / moved=0 / ended=1 / cancelled=0`、`cancelsTouchesInView == true`、控制器 `activeGlideLivePreview == nil`。
   - `testGestureMatrixRolloverRapidTapHoldCornerGapLoopCancelAndReset`：自动化覆盖横（`2→3`）/竖（`7→4`）/斜（`7→5`）、九键主动回环保留采样、起滑前双指交错 `.failed`、起滑后 `< 80ms` `early_rollover`、起滑后长路径忽略第二指、连点后快划阈值保护、长按弹窗中止、26 键同向角标保护、键缝起手禁九键补判、超短误滑 `short_slip`、系统取消 `touchesCancelled` 以及旋转/重载/退后台 `reset()` 单次补取消。

---

## 2. 真机人工验收操作步骤（`iBoard 18pm`）

1. 在 `iBoard 18pm` 设置页启用「起滑触摸记录」（仅测试用，验收完即关并清理）；
2. 在真实系统备忘录 / 短信输入框中分别切换**标准九键**、**iOS 原生十键**、**26 键全拼**，按第 3 节矩阵逐行完成采样并记录样本号；
3. 将扩展容器中的起滑触摸 JSONL 导出后，运行离线重放校验：
   ```bash
   bash platforms/ios/scripts/glide-start-replay.sh <exported-touch-log.jsonl>
   ```
4. 验收结束后关闭「起滑触摸记录」并清理调试日志文件。

---

## 3. 真机手势验收矩阵（待真机人工采样填写）

| 场景类别 | 覆盖要求（每版） | 分母要求 | 目标通过条件 | 状态 | 实测计数（通过 / 失败 / 归类） |
|---|---|---|---|---|---|
| 标准九键 · 目标短滑 | 横/竖/斜、键缝起手禁用补判、主动回环（`744`/`244`） | `>= 100` 笔 | 补判 1 起滑 1 结束、零额外点按、零无效尾帧预览 | **待真机人工采样** | _未填写_ |
| 标准九键 · 点按与反例 | 快打连点、同键轻抖、功能键、边缘蹭键、长按弹窗 | `>= 100` 次 | `no_start_after_up`（零误起滑、零吞键） | **待真机人工采样** | _未填写_ |
| iOS 原生十键 · 目标短滑 | 横/竖/斜、60/120Hz、主动回环 | `>= 100` 笔 | 补判 1 起滑 1 结束、零额外点按、零无效尾帧预览 | **待真机人工采样** | _未填写_ |
| iOS 原生十键 · 点按与反例 | 快打连点、同键轻抖、功能键、长按 | `>= 100` 次 | 零误起滑、零吞键 | **待真机人工采样** | _未填写_ |
| 26 键全拼 · 对照组 | 短滑、连点后快划、双指交错、同向角标纵滑、键缝 | 点按/短滑对照 | 零误抢角标、双指 rollover 正确取消 | **待真机人工采样** | _未填写_ |
| 中断与宿主生命周期 | 系统取消、横竖屏旋转、键盘重载、切后台、滑中切输入框 | 每项注入 `>= 10` 次 | 跨框写入为 0、旧取消不影响新输入框 | **待真机人工采样** | _未填写_ |
