# Agent Note: iOS 大圆角自定义皮肤键帽的按压层、阴影与弹泡底座圆角对齐

Status: implemented

## Problem

在自定义大圆角扁平皮肤（例如 `74×46 pt` 配 `20 pt` 圆角的 `UIButton.Configuration` 键帽）以及 `SkinKeySurfaceView` 自定义/胶囊皮肤上，按键按压视觉存在四处几何分叉：

1. **UIKit `UIBezierPath(roundedRect:cornerRadius:)` 大圆角退化**：当 `cornerRadius > min(w, h) * 0.32` 时，UIKit 内部会将圆角矩形退化为半高胶囊路径。此前 `KeyboardKeyButton` 在 `UIButton.Configuration` 模式下用 `UIBezierPath` 绘制 `pressShade`、`pressRimLayer` 与静息 `layer.shadowPath`，导致按压遮罩、细边提亮和阴影四角比键帽真实 `.continuous` 圆角更圆、出现四角露白或错位。
2. **自定义皮肤切态脏状态残留**：同一枚按键在 `SkinKeySurfaceView`（如异形/特殊材质皮肤）与 `UIButton.Configuration` 间切换时，`pressShade` / `pressGlowLayer` / `pressRimLayer` 的 `path`、`mask`、`borderWidth`、`strokeColor` 与 `cornerRadius` 未彻底重置，残留旧模式轮廓。
3. **弹泡底座圆角读错**：`showPressPreview` 此前只读 `configuration?.background.cornerRadius`，切到 `SkinKeySurfaceView` 时该值为 `0`，导致放大弹泡底部变成直角；胶囊键形也未按半高解析圆角。
4. **尺寸变更未同步微光与细边**：`layoutSubviews` 仅在可见时重排 `pressShade`，未同步重排 `pressGlowLayer` 与 `pressRimLayer`。

## Decision

全部改动收敛在 [KeyboardKeyButton.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardKeyButton.swift) 与 [KeyPressFeedbackTests.swift](../../../../platforms/ios/KeyboardTests/input/KeyPressFeedbackTests.swift)（零新设置项、零默认值变化）：

1. **`UIButton.Configuration` 模式走 `CALayer` 原生连续圆角**：`pressShade` 使用 `backgroundColor + cornerRadius + cornerCurve = .continuous`（清 `path` / `fillColor`），`pressRimLayer` 使用 `borderWidth + borderColor + cornerRadius + cornerCurve = .continuous`（清 `path` / `strokeColor` / `lineWidth`），与键帽背景圆角像素级重合。
2. **`SkinKeySurfaceView` 模式统一复用 `SkinKeySurfaceView.path` 并清零切态残留**：`pressShade`、`pressGlowMaskLayer` 与 `pressRimLayer` 全部复用同一条 `SkinKeySurfaceView.path`，并在切入/切出时显式清掉另一模式的属性。
3. **阴影路径防退化**：新增 `KeyboardKeyButton.roundedKeyShadowPath(in:cornerRadius:)`，当 `clamped > minSide * 0.32` 时改用 `CGPath(roundedRect:cornerWidth:cornerHeight:transform:)` 保持真实圆角半径。
4. **弹泡底座圆角解析与动态布局同步**：新增 `resolvedPressPreviewFootRadius` 解析 `SkinKeySurfaceView`（胶囊按半高，圆角按 `design.cornerRadius * scale`）或 `configuration` 圆角；`layoutSubviews` 补齐 `pressGlowLayer` / `pressRimLayer` 尺寸同步，`setPressGlow` 合并末尾单次 `layoutPressGlowAndRim()`。

## Alternatives considered

1. **继续用 `UIBezierPath` 并对大圆角手工乘以经验缩放系数**：
   - 最强理由：不用把 `pressShade` / `pressRimLayer` 拆成 `CALayer` 属性与 `CAShapeLayer.path` 两条路径。
   - 放弃原因：UIKit 对 `UIBezierPath(roundedRect:cornerRadius:)` 的 `0.32×` 退化并非线性缩放，不同宽高比键帽上无法与 `CALayer(.continuous)` 精确对齐；直接使用原生 `.continuous` 圆角零路径构建开销且与系统键帽完全同源。

## Consequences

- **收益**：大圆角扁平皮肤与异形/胶囊自定义皮肤在按下、缩放与切肤全流程下，压暗层、径向微光、细边提亮、静息阴影与弹泡底座均与键帽轮廓严丝合缝且不留切态脏数据。
- **验证**：由 `MSIMEKeyboardTests/KeyPressFeedbackTests`（含新增 `testCustomSkinPressLayersAndPreviewFootMatchButtonCornerGeometry`）及模拟器改前/改后对比截图覆盖验证。
