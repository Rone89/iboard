# Agent Note: 滑行轨迹 120Hz ProMotion 圆润胶囊丝带渲染升级

Status: implemented

## Problem

真机（iPhone 18 Pro Max / 120Hz ProMotion）实测反馈 iBoard 的滑行轨迹视觉顺滑度与圆润度弱于苹果自带输入法（QuickPath）。排查 `SwipeTrailGeometry.swift` 与 `GlideTypingGesture.swift` 发现 5 处结构性根因：

1. **尾部按整点跳变裁切**：`SwipeTrailGeometry.trim()` 在累计弧长超过 `150 pt` 时直接 `removeSubrange(0..<index)` 丢弃整段采样，高速滑行每帧尾端跳变 `15–25 pt`。
2. **缺少 120Hz 时间驱动流逝**：`GlideTrailView` 仅在 `touchesMoved` 触发时重绘，减速、拐角微停或驻留时色带原地僵直，无法像原生 QuickPath 那样持续沿曲线流向笔尖。
3. **折线边缘抖动与急弯内缘自交/凹陷**：1 轮 Chaikin 切角后又经 `minSpacing = 2 pt` 丢点破坏圆弧，再以直线 `addLines` 拼装轮廓；中心差分法线受 120Hz/240Hz 微颤影响明显，且急弯/九键回环内侧易发生偏移自交或钳位凹腰。
4. **预测点硬阈值突变**：`clampedPredictedPoints` 对速度与方向余弦采用阶跃开关，减速或拐角瞬间预测超前从 `+18 pt` 骤降为 `0`，造成笔尖视觉回弹。
5. **抬手淡出横向压缩变形且未锁定 120Hz**：`fadeOut()` 用 `CABasicAnimation(keyPath: "path")` 将所有顶点沿直线拉向笔尖，导致弯道横向拉扯变形，且常态 `preferredFrameRateRange` 未显式锁定 ProMotion 120Hz。

## Decision

在**纯显示层**升级 `SwipeTrailGeometry` 与 `GlideTrailView`（**100% 保留 `SwipeTrailGeometry` 既有参照 API 与常量，且绝不改动交给 Rust 解码器的原始触控采样 `samples`**）：

1. **`platforms/ios/KeyboardExtension/Sources/keyboard/SwipeTrailGeometry.swift`**：
   - 新增 `TimedPoint` 与 `SmoothRibbonStyle`（满宽 `22 pt`、圆润尾帽半径 `1.6 pt`、起宽弧长 `34 pt`、弧长窗口 `175 pt`、时间寿命 `210 ms`、饱满收窄指数 `u^0.85`、淡出时长 `0.18 s`）。
   - 新增 `continuousWindow(from:nowMs:maxArcLength:maxAgeMs:)` 与 `sliceFromTip(_:retainedFraction:)`：对弧长与存活时长双重截断点执行子像素线性插值，消除尾部整点跳变并支持抬手严格沿原曲线收尾。
   - 新增 `smoothPredictedPoints(_:after:maxDistance:)`：以 `smoothstep` 对末步速度与方向余弦做连续渐变加权，消除拐角与减速时的笔尖回跳。
   - 新增 `smoothCenterline(_:resampleSpacing:)` 与 `smoothRibbonPath(points:style:widthScale:)`：5pt 内部微抖抽稀（精确保留首尾端点）→ Centripetal Catmull-Rom 圆润样条 → `3.5 pt` 均匀弧长重采样 → 4 轮端点固定高斯光顺 → 严格同绕向双圆外公切渐变胶囊链（在单一 `CAShapeLayer` `fillRule = .nonZero` 下一次光栅化求数学并集，零叠色接缝、零弯道凹陷、零 180° 折返自交）。
2. **`platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift`**：
   - 升级 `GlideTrailView`：触摸移动帧零延迟直出当前丝带，同时由弱引用代理 `CADisplayLink`（常态锁定 `80–120Hz` ProMotion、低电量 `15–30Hz`，非滑行及退离窗口立即销毁零耗电）驱动 3ms 帧内去重、停顿时间流逝、预测向量 EMA 阻尼与 `0.18 s` 沿原曲线收尾淡出。
3. **`platforms/ios/KeyboardTests/input/SwipeTrailGeometryTests.swift` & `GlideTypingTests.swift`**：
   - 保留原有 16 项 `SwipeTrailGeometry` 参照断言并新增 4 项单测（双窗子像素插值、L 弯沿轨收尾、预测连续渐变、22pt 圆润胶囊包络与 180° 折返防自交）；更新 `GlideTrailView` 生命周期测试覆盖 120Hz/30Hz 帧率配置、停驻尾迹前移与淡出途中新一笔即时复活。

## Alternatives considered

- **直接沿用偏移法线 + 二次贝塞尔轮廓（`16 pt` + `u^1.35` + 内缘曲率钳位）**：初版真机实测偏细（中段仅 `6.3 pt`），且内侧钳位在普通弯道造成可见凹陷，圆润度不及原生 QuickPath；切回 `22 pt` + `u^0.85` + 同绕向双圆外公切胶囊并集后，真机对比确认圆润度与顺滑度明显逼近苹果自带输入法。
- **把所有绘制延后到 `CADisplayLink` 回调**：会在 `touchesMoved` 与下一帧 VSync 间引入 1 帧（`8.3 ms`）输入到显示延迟；采用「`touchesMoved` 同帧直出 + `CADisplayLink` 3ms 去重补帧」兼得 0 额外延迟与 120Hz 丝滑流逝。

## Consequences

- **回归验证**：Simulator `MSIMEClientTests` 滑行三组套组 **`95/95` 全绿**（`SwipeTrailGeometryTests` `20/20`、`GlideTypingTests` `56/56`、`GlideLivePreviewAndUndoTests` `19/19`），`check_iboard_compat.sh` **`224/224`** 全通过，`pnpm run verify-notes` 通过。
- **真机实测**：已通过 Release 增量构建与 `18pm` 重签无线安装至 `RCe2027`（`com.rayc.corvid`），用户实滑确认粗细、圆润度与流畅度已接近苹果自带输入法。
- **解码零影响**：全部改动局限在纯视觉渲染层，Rust 解码采样与词典/语法模型链路零变动。
