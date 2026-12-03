import QuartzCore
import UIKit
import XCTest

/// 候选栏词语切换动画偏好、参数映射、槽位差异判定、表现层动画器以及键盘主控端到端接线测试。
@MainActor
final class CandidateTransitionTests: XCTestCase {
  private var previousStyle: CandidateTransitionStyle = CandidateTransitionPreference.defaultStyle
  private var savedScheme: ChineseInputScheme?

  override func setUp() {
    super.setUp()
    previousStyle = CandidateTransitionPreference.style
    savedScheme = InputSchemePreference.scheme
  }

  override func tearDown() {
    CandidateTransitionPreference.style = previousStyle
    if let savedScheme { InputSchemePreference.scheme = savedScheme }
    super.tearDown()
  }

  // MARK: - 偏好与减弱动态效果映射

  func testPreferencePersistsAllStylesAndFallsBackToDefault() {
    XCTAssertEqual(CandidateTransitionStyle.allCases.count, 11)
    for style in CandidateTransitionStyle.allCases {
      CandidateTransitionPreference.style = style
      XCTAssertEqual(CandidateTransitionPreference.style, style)
      XCTAssertFalse(style.title.isEmpty)
    }

    XCTAssertEqual(CandidateTransitionPreference.parse(nil), CandidateTransitionPreference.defaultStyle)
    XCTAssertEqual(CandidateTransitionPreference.parse("unknown_style"), CandidateTransitionPreference.defaultStyle)

    XCTAssertEqual(CandidateTransitionStyle.none.resolved(reduceMotion: true), .none)
    for style in CandidateTransitionStyle.allCases where style != .none {
      XCTAssertEqual(style.resolved(reduceMotion: true), .fade, "\(style) 在减弱动态效果下应柔化为淡入")
      XCTAssertEqual(style.resolved(reduceMotion: false), style)
    }
  }

  func testSpecParametersMatchEachStyle() throws {
    XCTAssertNil(CandidateStripTransitionAnimator.spec(for: .none, reduceMotion: false))
    XCTAssertNil(CandidateStripTransitionAnimator.spec(for: .none, reduceMotion: true))

    func assertSpringFormula(_ spec: CandidateTransitionSpec, response: CFTimeInterval, damping: CGFloat, stagger: CFTimeInterval) {
      XCTAssertTrue(spec.usesSpring)
      XCTAssertEqual(spec.response, response, accuracy: 0.0001)
      XCTAssertEqual(spec.dampingFraction, damping, accuracy: 0.0001)
      XCTAssertEqual(spec.stagger, stagger, accuracy: 0.0001)
      XCTAssertEqual(spec.maxStaggerStep, 6)
      let expectedOmega = (2 * CGFloat.pi) / CGFloat(response)
      XCTAssertEqual(spec.springStiffness, expectedOmega * expectedOmega, accuracy: 0.01)
      XCTAssertEqual(spec.springDamping, (4 * CGFloat.pi * damping) / CGFloat(response), accuracy: 0.01)
      XCTAssertEqual(spec.springInitialVelocity, 0)
    }

    let morph = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .morph, reduceMotion: false))
    XCTAssertEqual(morph.effectiveStyle, .morph)
    XCTAssertTrue(morph.usesMorph)
    XCTAssertEqual(morph.morphHorizontalInset, 9)
    XCTAssertEqual(morph.morphMinScaleX, 0.2, accuracy: 0.0001)
    XCTAssertEqual(morph.morphFromOpacity, 0.35, accuracy: 0.0001)
    XCTAssertEqual(morph.entryFromOpacity(hasPreviousFrame: true), 0.35, accuracy: 0.0001)
    XCTAssertEqual(morph.entryFromOpacity(hasPreviousFrame: false), 0.0, accuracy: 0.0001)
    XCTAssertEqual(morph.selectionPillBehavior, .morphFrame)
    XCTAssertEqual(morph.exit.duration, 0.12, accuracy: 0.0001)
    assertSpringFormula(morph, response: 0.32, damping: 0.86, stagger: 0.012)

    let fade = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .fade, reduceMotion: false))
    XCTAssertEqual(fade.effectiveStyle, .fade)
    XCTAssertEqual(fade.translationX, 0)
    XCTAssertEqual(fade.verticalHeightFactor, 0)
    XCTAssertEqual(fade.fromScale, 1)
    XCTAssertFalse(fade.usesMorph)
    XCTAssertEqual(fade.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(fade.exit.duration, 0.16, accuracy: 0.0001)
    assertSpringFormula(fade, response: 0.28, damping: 1.0, stagger: 0.022)

    let rise = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .rise, reduceMotion: false))
    XCTAssertEqual(rise.effectiveStyle, .rise)
    XCTAssertEqual(rise.verticalHeightFactor, 0.45, accuracy: 0.0001)
    XCTAssertEqual(rise.resolvedTranslationY(forHeight: 40), 18.0, accuracy: 0.001)
    XCTAssertEqual(rise.translationX, 0)
    XCTAssertEqual(rise.fromScale, 1)
    XCTAssertEqual(rise.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(rise.exit.verticalHeightFactor, -0.35, accuracy: 0.0001)
    XCTAssertEqual(rise.exit.duration, 0.16, accuracy: 0.0001)
    assertSpringFormula(rise, response: 0.32, damping: 0.88, stagger: 0.022)

    let drop = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .drop, reduceMotion: false))
    XCTAssertEqual(drop.effectiveStyle, .drop)
    XCTAssertEqual(drop.verticalHeightFactor, -rise.verticalHeightFactor, accuracy: 0.0001, "下落比例应与上升严格镜像")
    XCTAssertEqual(drop.translationY, -rise.translationY, accuracy: 0.0001, "下落行程应与上升严格镜像")
    XCTAssertEqual(drop.exit.verticalHeightFactor, -rise.exit.verticalHeightFactor, accuracy: 0.0001, "下落退场应与上升镜像")
    XCTAssertEqual(drop.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(drop.translationX, rise.translationX)
    XCTAssertEqual(drop.fromScale, rise.fromScale)
    XCTAssertEqual(drop.fromOpacity, rise.fromOpacity)
    XCTAssertEqual(drop.stagger, rise.stagger)
    XCTAssertEqual(drop.maxStaggerStep, rise.maxStaggerStep)
    XCTAssertEqual(drop.springStiffness, rise.springStiffness)
    XCTAssertEqual(drop.springDamping, rise.springDamping)
    XCTAssertEqual(drop.springInitialVelocity, rise.springInitialVelocity)

    let scale = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .scale, reduceMotion: false))
    XCTAssertEqual(scale.effectiveStyle, .scale)
    XCTAssertEqual(scale.fromScale, 0.80, accuracy: 0.0001)
    XCTAssertEqual(scale.exit.toScale, 0.90, accuracy: 0.0001)
    XCTAssertEqual(scale.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(scale.translationX, 0)
    XCTAssertEqual(scale.verticalHeightFactor, 0)
    assertSpringFormula(scale, response: 0.26, damping: 0.68, stagger: 0.022)

    let slide = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .slide, reduceMotion: false))
    XCTAssertEqual(slide.effectiveStyle, .slide)
    XCTAssertEqual(slide.translationX, 26, accuracy: 0.0001)
    XCTAssertEqual(slide.exit.resolvedTranslationX(forWidth: 80), -24, accuracy: 0.001)
    XCTAssertEqual(slide.exit.resolvedTranslationX(forWidth: 30), -15, accuracy: 0.001)
    XCTAssertEqual(slide.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(slide.verticalHeightFactor, 0)
    assertSpringFormula(slide, response: 0.32, damping: 0.88, stagger: 0.022)

    let zoom = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .zoom, reduceMotion: false))
    XCTAssertEqual(zoom.effectiveStyle, .zoom)
    XCTAssertEqual(zoom.fromScale, 1.30, accuracy: 0.0001)
    XCTAssertEqual(zoom.exit.toScale, 1.14, accuracy: 0.0001)
    XCTAssertEqual(zoom.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(zoom.translationX, 0)
    XCTAssertEqual(zoom.verticalHeightFactor, 0)
    assertSpringFormula(zoom, response: 0.30, damping: 0.84, stagger: 0.022)

    let flip = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .flip, reduceMotion: false))
    XCTAssertEqual(flip.effectiveStyle, .flip)
    XCTAssertEqual(flip.flipAngleX, 1.427996660722633, accuracy: 0.0001)
    XCTAssertEqual(flip.flipPerspectiveM34, -1.0 / 140.0, accuracy: 0.00001)
    XCTAssertEqual(flip.exit.flipAngleX, -1.3089969389957472, accuracy: 0.0001)
    XCTAssertEqual(flip.exit.flipPerspectiveM34, -1.0 / 140.0, accuracy: 0.00001)
    XCTAssertEqual(flip.selectionPillBehavior, .syncWithSelectedWord)
    assertSpringFormula(flip, response: 0.36, damping: 0.86, stagger: 0.022)

    let wave = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .wave, reduceMotion: false))
    XCTAssertEqual(wave.effectiveStyle, .wave)
    XCTAssertEqual(wave.verticalHeightFactor, 0.55, accuracy: 0.0001)
    XCTAssertEqual(wave.resolvedTranslationY(forHeight: 40), 22.0, accuracy: 0.001)
    XCTAssertEqual(wave.exit.verticalHeightFactor, -0.20, accuracy: 0.0001)
    XCTAssertEqual(wave.selectionPillBehavior, .syncWithSelectedWord)
    assertSpringFormula(wave, response: 0.36, damping: 0.62, stagger: 0.045)

    let sweep = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .sweep, reduceMotion: false))
    XCTAssertEqual(sweep.effectiveStyle, .sweep)
    XCTAssertEqual(sweep.translationX, -8, accuracy: 0.0001)
    XCTAssertEqual(sweep.verticalHeightFactor, 0)
    XCTAssertEqual(sweep.selectionPillBehavior, .syncWithSelectedWord)
    XCTAssertEqual(sweep.exit, .fadeOnly)
    assertSpringFormula(sweep, response: 0.28, damping: 1.0, stagger: 0.045)

    let reduced = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .flip, reduceMotion: true))
    XCTAssertEqual(reduced.effectiveStyle, .fade)
    XCTAssertEqual(reduced.flipAngleX, 0)
    XCTAssertEqual(reduced.translationX, 0)

    // 列表缩短时被裁掉的尾词向右扫出参数（0.24s，min(width * 0.6, 36)）。
    let droppedTrailing = CandidateTransitionExitSpec.droppedTrailing
    XCTAssertEqual(droppedTrailing.duration, 0.24, accuracy: 0.0001)
    XCTAssertEqual(droppedTrailing.resolvedTranslationX(forWidth: 80), 36, accuracy: 0.001)
    XCTAssertEqual(droppedTrailing.resolvedTranslationX(forWidth: 40), 24, accuracy: 0.001)
  }

  // MARK: - 槽位差异与纯 CALayer 动画

  func testChangedOffsetsOnlyReturnsModifiedSlotsAndHandlesHiddenToVisible() {
    XCTAssertEqual(
      CandidateStripTransitionAnimator.changedOffsets(previous: [], current: ["你", "年", "能"], stripWasHidden: true),
      [0, 1, 2]
    )
    XCTAssertEqual(
      CandidateStripTransitionAnimator.changedOffsets(previous: ["你", "年", "能"], current: ["你", "拟", "泥"], stripWasHidden: false),
      [1, 2],
      "未变化的首词不应重复触发切换动画"
    )
    XCTAssertEqual(
      CandidateStripTransitionAnimator.changedOffsets(previous: ["你", "拟", "泥"], current: ["你", "拟", "泥"], stripWasHidden: false),
      [],
      "仅音标/释义或皮肤刷新而候选词不变时不应误触重播"
    )
    XCTAssertEqual(
      CandidateStripTransitionAnimator.changedOffsets(previous: ["你"], current: ["你"], stripWasHidden: true),
      [0],
      "候选栏从隐藏态重新出现时应播放入场过渡"
    )
    XCTAssertEqual(
      CandidateStripTransitionAnimator.changedOffsets(previous: ["你"], current: [], stripWasHidden: false),
      []
    )
  }

  func testAnimatorAttachesExpectedLayerAnimationsWithoutMutatingModelLayer() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<4).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 70, y: 0, width: 64, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()
    let targetLayer: (UIButton) -> CALayer = { CandidateStripTransitionAnimator.animationTargetLayer(for: $0) }
    let clearAll: () -> Void = {
      buttons.forEach {
        $0.layer.removeAllAnimations()
        $0.titleLabel?.layer.removeAllAnimations()
      }
    }

    // 上升动画：首次出现时所有可见词块整块图层（选中气泡与文字同步）都带 opacity + transform.translation.y(>0)，且 titleLabel 不叠加二次动画。
    animator.animateIfNeeded(
      words: ["你", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 1.0
    )
    XCTAssertNil(buttons[0].titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "文字图层不应叠加重复动画")
    let riseGroup = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let riseMotion = try XCTUnwrap(riseGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    let riseOpacity = try XCTUnwrap(riseGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } as? CABasicAnimation)
    let riseFromY = try XCTUnwrap(riseMotion.fromValue as? CGFloat)
    XCTAssertGreaterThan(riseFromY, 0)
    XCTAssertEqual(buttons[0].alpha, 1, "纯表现层动画不得修改模型层 alpha")
    XCTAssertEqual(buttons[0].transform, .identity, "纯表现层动画不得修改模型层 transform")
    XCTAssertNil(targetLayer(buttons[3]).animation(forKey: CandidateStripTransitionAnimator.animationKey), "超出词数的槽位不应挂动画")

    // 清掉旧动画，验证仅发生变化的槽位才触发动画（槽位 0 保持 "你" 不动），且下落弹簧与上升严格镜像对等。
    clearAll()
    animator.animateIfNeeded(
      words: ["你", "拟", "泥"], buttons: buttons, scrollView: scrollView,
      style: .drop, stripVisible: true, suppressed: false, reduceMotion: false, now: 2.0
    )
    XCTAssertNil(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.animationKey), "词面未变的槽位 0 不应重播动画")
    let dropGroup = try XCTUnwrap(targetLayer(buttons[1]).animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let dropMotion = try XCTUnwrap(dropGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    let dropOpacity = try XCTUnwrap(dropGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } as? CABasicAnimation)
    let dropFromY = try XCTUnwrap(dropMotion.fromValue as? CGFloat)
    XCTAssertEqual(dropFromY, -riseFromY, accuracy: 0.001, "下落位移起点应与上升镜像")
    XCTAssertEqual((dropMotion.toValue as? CGFloat) ?? 1, 0, accuracy: 0.001)
    XCTAssertEqual(dropMotion.stiffness, riseMotion.stiffness)
    XCTAssertEqual(dropMotion.damping, riseMotion.damping)
    XCTAssertEqual(dropMotion.mass, riseMotion.mass)
    XCTAssertEqual(dropMotion.initialVelocity, riseMotion.initialVelocity)
    XCTAssertEqual(dropMotion.duration, riseMotion.duration, accuracy: 0.001)
    XCTAssertEqual(dropOpacity.duration, riseOpacity.duration, accuracy: 0.001)

    // 横移与弹出动画分别使用 transform.translation.x 与 transform.scale。
    clearAll()
    animator.animateIfNeeded(
      words: ["明", "天", "见"], buttons: buttons, scrollView: scrollView,
      style: .slide, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let slideGroup = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let slideMotion = try XCTUnwrap(slideGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.x" } as? CABasicAnimation)
    XCTAssertGreaterThan((slideMotion.fromValue as? CGFloat) ?? 0, 0)

    clearAll()
    animator.animateIfNeeded(
      words: ["好", "的", "呀"], buttons: buttons, scrollView: scrollView,
      style: .scale, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let scaleGroup = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let scaleMotion = try XCTUnwrap(scaleGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.scale" } as? CABasicAnimation)
    XCTAssertLessThan((scaleMotion.fromValue as? CGFloat) ?? 1, 1)

    // 淡入动画只含 opacity。
    clearAll()
    animator.animateIfNeeded(
      words: ["谢", "谢"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let fadeGroup = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(fadeGroup.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath }, ["opacity"])

    // 关闭样式清除残留动画且不添加新动画。
    animator.animateIfNeeded(
      words: ["再", "见"], buttons: buttons, scrollView: scrollView,
      style: .none, stripVisible: true, suppressed: false, reduceMotion: false
    )
    XCTAssertTrue(buttons.allSatisfy {
      $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
        && $0.titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
    })

    // 展开面板抑制态不添加动画。
    animator.animateIfNeeded(
      words: ["测", "试"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: true, reduceMotion: false
    )
    XCTAssertTrue(buttons.allSatisfy {
      $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
        && $0.titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
    })
  }

  func testNewYKeyboardStylesAttachExpectedTransformsAndStagger() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<9).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 60, y: 0, width: 54, height: 40))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()
    let clearAll = {
      buttons.forEach { $0.layer.removeAllAnimations() }
    }

    // 1. 缩入（zoom）：1.30 -> 1.0 弹簧缩放。
    animator.animateIfNeeded(
      words: ["甲", "乙", "丙"], buttons: buttons, scrollView: scrollView,
      style: .zoom, stripVisible: true, suppressed: false, reduceMotion: false, now: 10.0
    )
    let zoomGroup = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let zoomScale = try XCTUnwrap(zoomGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.scale" } as? CASpringAnimation)
    XCTAssertEqual((zoomScale.fromValue as? CGFloat) ?? 0, 1.30, accuracy: 0.001)
    XCTAssertEqual((zoomScale.toValue as? CGFloat) ?? 0, 1.0, accuracy: 0.001)

    // 2. 翻牌（flip）：3D CATransform3D（m34 = -1/140，绕 X 轴旋转 1.428 rad）。
    clearAll()
    animator.animateIfNeeded(
      words: ["丁", "戊", "己"], buttons: buttons, scrollView: scrollView,
      style: .flip, stripVisible: true, suppressed: false, reduceMotion: false, now: 11.0
    )
    let flipGroup = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let flipTransform = try XCTUnwrap(flipGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform" } as? CASpringAnimation)
    let flipStart = try XCTUnwrap((flipTransform.fromValue as? NSValue)?.caTransform3DValue)
    let expectedFlip = CandidateStripTransitionAnimator.flipStartTransform(angleX: 1.427996660722633, perspectiveM34: -1.0 / 140.0)
    XCTAssertEqual(flipStart.m22, expectedFlip.m22, accuracy: 0.0001)
    XCTAssertEqual(flipStart.m23, expectedFlip.m23, accuracy: 0.0001)
    XCTAssertEqual(flipStart.m34, expectedFlip.m34, accuracy: 0.00001)

    // 3. 波浪（wave）：+0.55 × 高度，级联延迟 45ms 且封顶在第 6 步（索引 6、7、8 的 beginTime 相同）。
    clearAll()
    animator.animateIfNeeded(
      words: ["一", "二", "三", "四", "五", "六", "七", "八", "九"],
      buttons: buttons, scrollView: scrollView,
      style: .wave, stripVisible: true, suppressed: false, reduceMotion: false, now: 12.0
    )
    let wave0 = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let waveY = try XCTUnwrap(wave0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    XCTAssertEqual((waveY.fromValue as? CGFloat) ?? 0, 40 * 0.55, accuracy: 0.001)
    let wave1 = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let wave6 = try XCTUnwrap(buttons[6].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let wave8 = try XCTUnwrap(buttons[8].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(wave6.beginTime - wave1.beginTime, 5 * 0.045, accuracy: 0.01)
    XCTAssertEqual(wave8.beginTime, wave6.beginTime, accuracy: 0.01, "级联步数应封顶在 maxStaggerStep = 6")

    // 4. 扫入（sweep）：-8pt 自左向右轻扫 + 临界阻尼。
    clearAll()
    animator.animateIfNeeded(
      words: ["风", "云", "雨"], buttons: buttons, scrollView: scrollView,
      style: .sweep, stripVisible: true, suppressed: false, reduceMotion: false, now: 13.0
    )
    let sweepGroup = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let sweepX = try XCTUnwrap(sweepGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.x" } as? CASpringAnimation)
    XCTAssertEqual((sweepX.fromValue as? CGFloat) ?? 0, -8.0, accuracy: 0.001)

    // 5. 形变（morph）：前后帧尺寸/位置变化触发 FLIP transform；宽度比下限 0.2；同词仅发生横向位移时不淡出闪动。
    animator.reset(buttons: buttons)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 40, height: 40)
    buttons[1].frame = CGRect(x: 48, y: 0, width: 50, height: 40)
    animator.animateIfNeeded(
      words: ["你", "好"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false, reduceMotion: false, now: 14.0
    )
    // 首次出现无上一帧记录，应安全退化为 0 -> 1 弹簧淡入。
    let firstMorphGroup = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(firstMorphGroup.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath }, ["opacity"])
    let firstMorphOpacity = try XCTUnwrap(firstMorphGroup.animations?.first as? CASpringAnimation)
    XCTAssertEqual((firstMorphOpacity.fromValue as? Float) ?? -1, 0.0, accuracy: 0.001)

    clearAll()
    // 第二帧：槽位 0 变宽为长词（40 -> 200），槽位 1 仍为 "好" 但被向右挤开（x: 48 -> 208）。
    buttons[0].frame = CGRect(x: 0, y: 0, width: 200, height: 40)
    buttons[1].frame = CGRect(x: 208, y: 0, width: 50, height: 40)
    animator.animateIfNeeded(
      words: ["你好世界非常长", "好"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false, reduceMotion: false, now: 15.0
    )
    let morph0 = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let morph0Keys = Set(morph0.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath } ?? [])
    XCTAssertEqual(morph0Keys, ["opacity", "transform"])
    let morph0Opacity = try XCTUnwrap(morph0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } as? CASpringAnimation)
    XCTAssertEqual((morph0Opacity.fromValue as? Float) ?? -1, 0.35, accuracy: 0.001, "形变存在旧槽位时应从 0.35 起透避免发暗闪烁")
    let morph0TransformAnim = try XCTUnwrap(morph0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform" } as? CASpringAnimation)
    let morph0Start = try XCTUnwrap((morph0TransformAnim.fromValue as? NSValue)?.caTransform3DValue)
    // 旧内宽 = 40 - 18 = 22，新内宽 = 200 - 18 = 182，比值 ≈ 0.12 < 0.2，应钳位到 0.2；中心差 = 20 - 100 = -80。
    XCTAssertEqual(morph0Start.m11, 0.2, accuracy: 0.001, "形变 scaleX 应钳位到不低于 0.2")
    XCTAssertEqual(morph0Start.m41, -80, accuracy: 0.001, "形变 dx 应等于旧中心减去新中心")

    let morph1 = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let morph1Keys = morph1.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath } ?? []
    XCTAssertEqual(morph1Keys, ["transform"], "同词槽位仅水平平移时应只播形变位移而不闪黑淡入")

    // 6. 低电量模式自动将动画帧率封顶至 15–30fps。
    let lowPowerSpec = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .rise, reduceMotion: false))
    let lowPowerGroup = CandidateStripTransitionAnimator.makeAnimationGroup(
      spec: lowPowerSpec, delay: 0, layer: buttons[0].layer, lowPowerMode: true
    )
    XCTAssertEqual(lowPowerGroup.preferredFrameRateRange.minimum, 15)
    XCTAssertEqual(lowPowerGroup.preferredFrameRateRange.maximum, 30)
    XCTAssertEqual(lowPowerGroup.preferredFrameRateRange.preferred, 30)
  }

  /// 连续快速输入时，按 `clamp(dt / 0.30, 0.55, 1.0)` 动态加快 `response` 与 `stagger`，同时保留 100% 完整上升行程、`0 → 1` 淡入与从左到右级联波次。
  func testRapidTypingScalesResponseAndStaggerWithoutShrinkingTravelOrOpacity() throws {
    XCTAssertEqual(CandidateStripTransitionAnimator.cadenceScale(elapsed: nil), 1.0, accuracy: 0.0001)
    XCTAssertEqual(CandidateStripTransitionAnimator.cadenceScale(elapsed: 0.50), 1.0, accuracy: 0.0001)
    XCTAssertEqual(CandidateStripTransitionAnimator.cadenceScale(elapsed: 0.21), 0.70, accuracy: 0.0001)
    XCTAssertEqual(CandidateStripTransitionAnimator.cadenceScale(elapsed: 0.10), 0.55, accuracy: 0.0001)

    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<4).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 70, y: 0, width: 64, height: 40))
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    // 首键（t = 100.0）：无前次记录，使用 1.0× 基准参数（response = 0.32s，stagger = 22ms）。
    animator.animateIfNeeded(
      words: ["你", "年", "能", "内"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 100.0
    )
    let slow0 = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let slowY = try XCTUnwrap(slow0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)

    // 快速连打（t = 100.10，dt = 0.10s → cadenceScale = 0.55）：
    // 位移保持完整 +18pt（40 * 0.45），透明度保持 0 -> 1，stiffness 按 response*0.55 提高，且保留缩放后的级联延迟（22ms * 0.55 = 12.1ms）。
    animator.animateIfNeeded(
      words: ["你好", "年轻", "能力", "内容"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 100.10
    )
    let fast0 = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let fast1 = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let fast3 = try XCTUnwrap(buttons[3].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let fastY = try XCTUnwrap(fast0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    let fastOpacity = try XCTUnwrap(fast0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } as? CASpringAnimation)

    XCTAssertEqual((fastY.fromValue as? CGFloat) ?? 0, 40 * 0.45, accuracy: 0.001, "连打时上升行程不得砍半")
    XCTAssertEqual((fastOpacity.fromValue as? Float) ?? 1, 0.0, accuracy: 0.001, "连打时透明度仍应从 0 淡入")
    let expectedFastResponse: CGFloat = 0.32 * 0.55
    let expectedFastStiffness = pow((2 * CGFloat.pi) / expectedFastResponse, 2)
    XCTAssertEqual(fastY.stiffness, expectedFastStiffness, accuracy: 0.1)
    XCTAssertGreaterThan(fastY.stiffness, slowY.stiffness, "连打时弹簧刚度应随速度系数显著提高")
    XCTAssertEqual(fast3.beginTime - fast1.beginTime, 2 * 0.022 * 0.55, accuracy: 0.008, "连打时应保留同比加速后的级联波次而非清零")
  }

  /// 长词切短词时，第 5–9 个词块在 scrollView 重排前可能仍停留在旧的屏外坐标；所有非隐藏词块都应获得切换动画，不得只动前 4 个。
  func testAnimatorAnimatesAllNineCandidatesEvenWithStaleOffscreenFrames() {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<9).map { index -> UIButton in
      // 模拟上一轮宽词排版留下的旧坐标：前 4 个在 320pt 视口内，后 5 个在视口右侧以外。
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 90, y: 0, width: 84, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()
    let words = ["你", "拟", "泥", "逆", "尼", "妮", "腻", "匿", "呢"]

    animator.animateIfNeeded(
      words: words, buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false
    )

    for (index, button) in buttons.enumerated() {
      XCTAssertNotNil(
        button.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
        "第 \(index + 1) 个候选词（含气泡）应同步播放切换动画"
      )
      XCTAssertNil(
        button.titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
        "第 \(index + 1) 个候选词文字层不应叠加二次动画"
      )
    }
  }

  /// 滑行实时预览与抬手落词交接必须复用与常规候选完全一致的词块与选中框切换动画，词面变化时同步播同款过渡，词面未变时保持静止。
  func testGlidePreviewUsesSameSelectionPillAndWordTransitionAsNormalCandidates() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let pill = CandidateSelectionPillView()
    pill.apply(
      CandidateSelectionPillView.Style(
        backgroundColor: .white, cornerRadius: 9, borderWidth: 0, borderColor: nil,
        barColor: nil, barLayout: nil, barFontSize: 18
      ),
      traits: UITraitCollection(userInterfaceStyle: .light)
    )
    scrollView.addSubview(pill)
    let buttons = (0..<4).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 70, y: 0, width: 64, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()
    let clearAll = {
      buttons.forEach { $0.layer.removeAllAnimations() }
      pill.layer.removeAllAnimations()
    }

    animator.beginGlideStroke()
    // 1. 滑行首帧预览（rise 样式）：词块与选中框均挂载入场动画。
    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["那", "你", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, isGlidePreview: true,
      selectionPill: pill, selectedIndex: 0, reduceMotion: false, now: 1.0
    )
    XCTAssertTrue(buttons.allSatisfy { $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) != nil })
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "首帧预览选中框应同频入场")

    // 2. 滑行中途词面变化（rise 样式）：与常规候选一样生成旧词/旧选中框退场替身，并同步挂载入场动画。
    let prevRiseSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    clearAll()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 92, height: 42)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好", "你哈", "你还", "女孩"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, isGlidePreview: true,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevRiseSnapshot, reduceMotion: false, now: 1.2
    )
    XCTAssertTrue(buttons.allSatisfy { $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) != nil }, "滑行预览切换词面应与常规候选同样播放过渡动画")
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "滑行预览首词改变时选中框应同款联动入场")
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "滑行预览首词改变时旧选中框应同款退场")

    // 3. 滑行中途词面未变：词块与选中框均保持静止，不重复播动画。
    let unchangedSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    clearAll()
    animator.animateIfNeeded(
      words: ["你好", "你哈", "你还", "女孩"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, isGlidePreview: true,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: unchangedSnapshot, reduceMotion: false, now: 1.3
    )
    XCTAssertTrue(buttons.allSatisfy { $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil })
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey))

    // 4. 抬手落词交接（isGlidePreview 变回 false）：首词未变仅后排微调时首词与选中框静止；首词若变更则同样播放切换动画。
    let prevHandoffSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    clearAll()
    animator.animateIfNeeded(
      words: ["你好", "您", "您好", "尼好"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, isGlidePreview: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevHandoffSnapshot, reduceMotion: false, now: 1.4
    )
    XCTAssertNil(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "首词与末帧预览一致时不重播")
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "选中框首词与宽未变时不重播")
    XCTAssertNotNil(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "抬手后变化的后排词应正常过渡")

    let prevChangedHandoff = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    clearAll()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 118, height: 42)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好吗", "您", "您好", "尼好"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, isGlidePreview: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevChangedHandoff, reduceMotion: false, now: 1.5
    )
    XCTAssertNotNil(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey))
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "抬手首词变化时选中框应走同一套切换动画")

    // 5. 形变（morph）样式：滑行中途首词变宽时与常规候选一样平滑形变 frame 且不生成退场选中框替身。
    animator.reset(buttons: buttons, selectionPill: pill)
    clearAll()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 48, height: 42)
    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你", "年", "能", "拿"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false, isGlidePreview: true,
      selectionPill: pill, selectedIndex: 0, reduceMotion: false, now: 2.0
    )
    let prevMorphGlide = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    clearAll()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 130, height: 42)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好吗", "年", "能", "拿"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false, isGlidePreview: true,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevMorphGlide, reduceMotion: false, now: 2.1
    )
    XCTAssertNotNil(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "形变模式下首词变更应播 FLIP 过渡")
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "形变模式下选中框仅平滑形变 frame，不闪烁淡入")
    XCTAssertTrue(animator.activeSelectionPillExitGhosts.isEmpty)
    XCTAssertEqual(pill.frame, CGRect(x: 0, y: 0, width: 130, height: 42))
  }

    // MARK: - 独立选中框（selectionPill）全样式对齐 Y 键盘

  func testSelectionPillAlignsWithYKeyboardAcrossMorphFadeAndMotionStyles() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let pill = CandidateSelectionPillView()
    pill.apply(
      CandidateSelectionPillView.Style(
        backgroundColor: .white, cornerRadius: 9, borderWidth: 0, borderColor: nil,
        barColor: nil, barLayout: nil, barFontSize: 18
      ),
      traits: UITraitCollection(userInterfaceStyle: .light)
    )
    scrollView.addSubview(pill)
    let buttons = (0..<3).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 70, y: 0, width: 60, height: 40))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    // 1. 形变（morph）：首次出现仅用弹簧 opacity 淡入（不压扁圆角、无退场替身）；后续宽变平滑形变 frame 且不闪黑淡入。
    buttons[0].frame = CGRect(x: 0, y: 0, width: 48, height: 40)
    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你", "年"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousPillSnapshot: nil, reduceMotion: false, now: 1.0
    )
    let morphFirstPill = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(morphFirstPill.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath }, ["opacity"], "形变首次出现选中框应弹簧淡入")
    XCTAssertTrue(animator.activeExitGhosts.isEmpty, "形变模式绝不应生成旧选中框退场替身")

    let prevMorphSnapshot = animator.captureSelectionPillSnapshot(pill: pill, in: scrollView)
    pill.layer.removeAllAnimations()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 136, height: 40)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好世界", "年"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousPillSnapshot: prevMorphSnapshot, reduceMotion: false, now: 2.0
    )
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "形变更新选中框不得重新淡入闪烁或缩放压扁圆角")
    XCTAssertTrue(animator.activeSelectionPillExitGhosts.isEmpty, "形变更新选中框不生成旧框退场替身")
    XCTAssertEqual(animator.activeWordExitGhosts.count, 1, "形变更新时被替换的旧首词应生成 0.12s 淡出残影")
    XCTAssertEqual(pill.frame, CGRect(x: 0, y: 0, width: 136, height: 40), "形变后模型层应落在新词宽")

    // 2. 淡入（fade）：与 Y 键盘 dissolve 对齐，首次与后续首词切换均由旧选中框+旧词退场淡出、新选中框+新词同频弹簧淡入。
    animator.reset(buttons: buttons, selectionPill: pill)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 52, height: 40)
    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你", "好"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousPillSnapshot: nil, reduceMotion: false, now: 3.0
    )
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "淡入首次出现选中框应随候选栏淡入")

    // 首词更换（同宽）：旧选中框与旧首词各生成 1 个淡出残影，新选中框与新首词同步弹簧淡入。
    let prevFadeSameWidth = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    pill.layer.removeAllAnimations()
    animator.animateIfNeeded(
      words: ["拟", "好"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevFadeSameWidth, reduceMotion: false, now: 4.0
    )
    let fadePillAnim = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(fadePillAnim.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath }, ["opacity"])
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "淡入首词切换时旧选中框应淡出")
    XCTAssertEqual(animator.activeWordExitGhosts.count, 1, "淡入首词切换时被替换旧词应生成淡出残影")

    // 首词更换（异宽）：新旧选中框平滑交叉淡化，无半透明叠亮跳变。
    let prevFadeDiffWidth = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 120, height: 40)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好呀", "好"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevFadeDiffWidth, reduceMotion: false, now: 5.0
    )
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "淡入异宽切换时新选中框应随首词弹簧淡入")
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "淡入异宽切换时应生成旧选中框淡出替身")
    XCTAssertEqual(animator.activeWordExitGhosts.count, 1, "淡入异宽切换时仅被替换的首词应生成淡出残影")

    // 3. 上升（rise）等动态样式：旧选中框与变更旧词同步生成退场替身，新选中框与首词锁步入场；首词未变时选中框不重播。
    animator.reset(buttons: buttons, selectionPill: pill)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 56, height: 40)
    buttons[1].frame = CGRect(x: 62, y: 0, width: 56, height: 40)
    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["明", "天"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousPillSnapshot: nil, reduceMotion: false, now: 6.0
    )
    let risePill0 = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let risePillY = try XCTUnwrap(risePill0.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    XCTAssertEqual((risePillY.fromValue as? CGFloat) ?? 0, 40 * 0.45, accuracy: 0.001, "新选中框应与首词同步自下而上入场")

    let prevRiseSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    pill.layer.removeAllAnimations()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 96, height: 40)
    buttons[1].frame = CGRect(x: 102, y: 0, width: 56, height: 40)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["明天见", "好"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevRiseSnapshot, reduceMotion: false, now: 7.0
    )
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "上升样式首词更换时旧选中框应生成退场替身")
    XCTAssertEqual(animator.activeWordExitGhosts.count, 2, "上升样式中两个变化的旧词均应生成向上淡出残影")
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "上升样式首词更换时新选中框应同步入场")

    // 首词与选中框尺寸均未变，仅次词变更：选中框静止不闪动、不产生选中框替身，仅次词生成退场残影。
    let steadyRiseSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    pill.layer.removeAllAnimations()
    animator.animateIfNeeded(
      words: ["明天见", "呀"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: steadyRiseSnapshot, reduceMotion: false, now: 8.0
    )
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey), "首词未变时选中框不得重复播入场动画")
    XCTAssertTrue(animator.activeSelectionPillExitGhosts.isEmpty, "首词未变时不得生成旧选中框替身")
    XCTAssertEqual(animator.activeWordExitGhosts.count, 1, "仅次词变更时只为次词生成旧词退场残影")

    // 4. 退场终点变换验证（上升 -0.35h、下落 +0.35h、横移 max(-0.5w, -24)、弹出 0.90、缩入 1.14、翻牌 -75°、波浪 -0.20h）。
    let box = CGRect(x: 0, y: 0, width: 80, height: 40)
    let riseExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .rise, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(riseExit.m42, -14, accuracy: 0.001)
    let dropExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .drop, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(dropExit.m42, 14, accuracy: 0.001)
    let slideExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .slide, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(slideExit.m41, -24, accuracy: 0.001)
    let scaleExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .scale, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(scaleExit.m11, 0.90, accuracy: 0.001)
    let zoomExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .zoom, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(zoomExit.m11, 1.14, accuracy: 0.001)
    let flipExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .flip, reduceMotion: false)).exit, bounds: box
    )
    let expectedFlipExit = CandidateStripTransitionAnimator.flipStartTransform(
      angleX: -1.3089969389957472, perspectiveM34: -1.0 / 140.0
    )
    XCTAssertEqual(flipExit.m22, expectedFlipExit.m22, accuracy: 0.0001)
    XCTAssertEqual(flipExit.m23, expectedFlipExit.m23, accuracy: 0.0001)
    XCTAssertEqual(flipExit.m34, expectedFlipExit.m34, accuracy: 0.00001)
    let waveExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .wave, reduceMotion: false)).exit, bounds: box
    )
    XCTAssertEqual(waveExit.m42, -8, accuracy: 0.001)

    // 5. 关闭样式清理所有选中框动画与退场替身。
    animator.animateIfNeeded(
      words: ["结束", "啦"], buttons: buttons, scrollView: scrollView,
      style: .none, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, reduceMotion: false, now: 9.0
    )
    XCTAssertTrue(animator.activeExitGhosts.isEmpty)
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey))
  }

  /// 验证与 Y 键盘对齐的旧词退场残影、缩减列表尾词右扫、光学胶囊与首词纵向行程严格锁步及未变词水平平移。
  func testWordExitGhostsDroppedTrailingAndVerticalLockstepMatchYKeyboard() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 340, height: 42))
    let pill = CandidateSelectionPillView()
    pill.apply(
      CandidateSelectionPillView.Style(
        backgroundColor: .white, cornerRadius: 15, borderWidth: 0.5, borderColor: .separator,
        barColor: nil, barLayout: nil, barFontSize: 18
      ),
      traits: UITraitCollection(userInterfaceStyle: .light)
    )
    scrollView.addSubview(pill)
    let buttons = (0..<5).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 62, y: 0, width: 56, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    // 1. 按钮高度 42pt，但光学胶囊高度收窄为 30pt：上升动画中首词与选中框必须共享同一 42 * 0.45 = 18.9pt 纵向行程与同一 beginTime。
    pill.isHidden = false
    pill.frame = CGRect(x: 0, y: 4, width: 56, height: 30)
    animator.animateIfNeeded(
      words: ["你", "拟", "泥", "逆", "尼"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, reduceMotion: false, now: 20.0
    )
    let chip0Group = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let pillGroup = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    let chip0Y = try XCTUnwrap(chip0Group.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    let pillY = try XCTUnwrap(pillGroup.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "transform.translation.y" } as? CASpringAnimation)
    XCTAssertEqual((chip0Y.fromValue as? CGFloat) ?? 0, 42 * 0.45, accuracy: 0.001)
    XCTAssertEqual((pillY.fromValue as? CGFloat) ?? 0, 42 * 0.45, accuracy: 0.001, "光学收窄胶囊必须与 42pt 首词按钮锁定相同纵向行程")
    XCTAssertEqual(pillGroup.beginTime, chip0Group.beginTime, accuracy: 0.001, "选中框与首词必须共享同一基准时钟")

    // 2. 列表由 5 词缩短为 2 词，且首词变宽挤开未变的次词 "拟"：
    //    - 旧选中框生成 1 个退场替身；
    //    - 变化的首词 "你" + 被裁掉的 3 个尾词 "泥/逆/尼" 共生成 4 个旧词 UILabel 残影（未变的 "拟" 不生成残影）；
    //    - 未变但被右挤的次词 "拟" 仅播水平弹簧平移（transform.translation.x），不闪黑淡入。
    let prevSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    buttons.forEach { $0.layer.removeAllAnimations() }
    pill.layer.removeAllAnimations()
    buttons[0].frame = CGRect(x: 0, y: 0, width: 96, height: 42)
    buttons[0].setTitle("你好", for: .normal)
    buttons[1].frame = CGRect(x: 102, y: 0, width: 56, height: 42)
    buttons[1].setTitle("拟", for: .normal)
    for index in 2..<5 { buttons[index].isHidden = true }
    pill.frame = CGRect(x: 0, y: 4, width: 96, height: 30)

    animator.animateIfNeeded(
      words: ["你好", "拟"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevSnapshot, reduceMotion: false, now: 21.0
    )
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1)
    XCTAssertEqual(animator.activeWordExitGhosts.count, 4, "1 个变化首词 + 3 个缩减尾词应生成 4 个旧词残影，未变次词不生成残影")
    let ghostTexts = Set(animator.activeWordExitGhosts.compactMap { ($0 as? UILabel)?.text })
    XCTAssertEqual(ghostTexts, ["词0", "词2", "词3", "词4"])

    let shifted1Group = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) as? CAAnimationGroup)
    XCTAssertEqual(
      shifted1Group.animations?.compactMap { ($0 as? CAPropertyAnimation)?.keyPath },
      ["transform.translation.x"],
      "非形变样式中词面未变但被挤开位置的词块应平滑水平平移而非瞬移或闪烁"
    )
    let shifted1X = try XCTUnwrap(shifted1Group.animations?.first as? CASpringAnimation)
    // 旧 midX = 62 + 28 = 90，新 midX = 102 + 28 = 130，dx = -40。
    XCTAssertEqual((shifted1X.fromValue as? CGFloat) ?? 0, -40, accuracy: 0.001)

    // 3. 验证缩减尾词右扫退场矩阵（min(width * 0.6, 36)）。
    let trailingExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: .droppedTrailing,
      bounds: CGRect(x: 0, y: 0, width: 50, height: 22),
      referenceWidth: 80,
      referenceHeight: 42
    )
    XCTAssertEqual(trailingExit.m41, 36, accuracy: 0.001)
    let narrowTrailingExit = CandidateStripTransitionAnimator.exitEndTransform(
      for: .droppedTrailing,
      bounds: CGRect(x: 0, y: 0, width: 30, height: 22),
      referenceWidth: 40,
      referenceHeight: 42
    )
    XCTAssertEqual(narrowTrailingExit.m41, 24, accuracy: 0.001)
  }

  // MARK: - 键盘主控端到端接线

  func testKeyboardViewControllerTriggersAnimationAccordingToPreference() throws {
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    CandidateTransitionPreference.style = .slide

    let controller = KeyboardViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()

    let keyN = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 N" } as? UIButton)
    keyN.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let firstChip = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden } as? UIButton,
      "输入 N 后候选栏应出现候选词块"
    )
    let selectionPill = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden },
      "输入 N 后候选栏应显示独立的选中框浮层"
    )
    XCTAssertNotNil(
      firstChip.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "开启横移样式时首词文字应播放切换动画"
    )
    XCTAssertNotNil(
      selectionPill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "开启横移样式时独立选中框应与首词同步播放切换动画"
    )
    XCTAssertNil(
      firstChip.titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "首词文字层不应叠加重复动画导致与选中框错位"
    )

    // 切换为「形变」后连续输入（N -> I -> H，使首词由单字变为双字触发宽变）：选中框不闪烁重播 opacity，模型几何精准贴合 candidate-1。
    controller.viewWillDisappear(false)
    CandidateTransitionPreference.style = .morph
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    for letter in ["N", "I", "H", "A", "O"] {
      let key = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter)" } as? UIButton)
      key.sendActions(for: .primaryActionTriggered)
      controller.view.layoutIfNeeded()
    }
    let morphPill = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden }
    )
    let morphFirstChip = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidate-1" && !$0.isHidden } as? UIButton
    )
    let scrollView = try XCTUnwrap(morphPill.superview as? UIScrollView)
    XCTAssertNil(
      morphPill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "形变持续输入时选中框不应重播 opacity 闪烁动画"
    )
    XCTAssertEqual(
      morphPill.frame.width,
      morphFirstChip.convert(morphFirstChip.bounds, to: scrollView).width - 4.0,
      accuracy: 1.0,
      "形变后选中框最终宽度应对齐首词按钮（两侧各留 2pt 精修内缩）"
    )

    // 切换为「关闭」后重新出现，再输入新字母不应再挂载切换动画。
    controller.viewWillDisappear(false)
    CandidateTransitionPreference.style = .none
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    for view in descendants(controller.view) {
      view.layer.removeAnimation(forKey: CandidateStripTransitionAnimator.animationKey)
    }

    let keyW = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 W" } as? UIButton)
    keyW.sendActions(for: .primaryActionTriggered)
    controller.view.layoutIfNeeded()

    let activeChips = descendants(controller.view).compactMap { view -> UIButton? in
      guard let button = view as? UIButton, !button.isHidden,
            button.accessibilityIdentifier?.hasPrefix("candidate-") == true else { return nil }
      return button
    }
    XCTAssertFalse(activeChips.isEmpty)
    XCTAssertTrue(
      activeChips.allSatisfy {
        $0.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
          && $0.titleLabel?.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey) == nil
      },
      "样式切为关闭后不应挂载候选词切换动画"
    )
    XCTAssertNil(
      morphPill.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "样式切为关闭后独立选中框不应挂载切换动画"
    )
    controller.viewWillDisappear(false)
  }

  /// 验证与真机一致的 `UIWindowScene` + 异步输入 + 默认关释义配置下，首词宽度变化（如 `ni -> nih`：「你」→「你好」）
  /// 以及快速连打时，旧候选词与旧选中框残影均正常生成并存活播完退场动画，不会被同帧二次刷新或未提交的旧 `presentation` 误杀。
  func testKeyboardViewControllerPreservesWordAndPillExitGhostsAcrossWidthChangingKeystrokes() throws {
    enableAllInputSchemes()
    InputSchemePreference.scheme = .quanpin
    CandidateTransitionPreference.style = .rise

    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    let window: UIWindow = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let hostVC = UIViewController()
    window.rootViewController = hostVC
    window.makeKeyAndVisible()

    let controller = KeyboardViewController()
    controller.asynchronousInputEnabled = true
    hostVC.addChild(controller)
    controller.view.translatesAutoresizingMaskIntoConstraints = true
    controller.view.frame = CGRect(x: 0, y: 500, width: 390, height: KeyboardViewController.defaultKeyboardHeight)
    hostVC.view.addSubview(controller.view)
    controller.didMove(toParent: hostVC)
    window.layoutIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

    defer {
      controller.willMove(toParent: nil)
      controller.view.removeFromSuperview()
      controller.removeFromParent()
      window.isHidden = true
    }

    let keyN = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 N" } as? UIButton)
    let keyI = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 I" } as? UIButton)
    let keyH = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 H" } as? UIButton)
    let keyA = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 A" } as? UIButton)
    let keyO = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 O" } as? UIButton)

    // 1. N：首次展示候选，等待入场落稳。
    keyN.sendActions(for: .primaryActionTriggered)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))

    // 2. N -> I：后排候选换词，旧后排词应生成退场残影并在 40ms 时仍在播退场动画。
    keyI.sendActions(for: .primaryActionTriggered)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
    let ghostsAfterI = descendants(controller.view).compactMap {
      $0.accessibilityIdentifier == "candidateWordExitGhost" ? ($0 as? UILabel) : nil
    }
    XCTAssertGreaterThanOrEqual(ghostsAfterI.count, 4, "N -> I 切换时可见旧候选词应生成退场残影")
    XCTAssertTrue(ghostsAfterI.allSatisfy { !($0.text ?? "").isEmpty && ($0.layer.animationKeys()?.isEmpty == false) })

    // 等待 I 的退场残影播完、候选落稳。
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))

    // 3. I -> H：首词由单字「你」变为双字「你好」（宽度变化），全排旧词与旧选中框均必须保留退场残影且不打断新选中框入场。
    keyH.sendActions(for: .primaryActionTriggered)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
    let ghostsAfterH = descendants(controller.view).compactMap {
      $0.accessibilityIdentifier == "candidateWordExitGhost" ? ($0 as? UILabel) : nil
    }
    let pillGhostsAfterH = descendants(controller.view).filter {
      $0.accessibilityIdentifier == "candidateSelectionPillExitGhost"
    }
    let selectionPillAfterH = try XCTUnwrap(
      descendants(controller.view).first { $0.accessibilityIdentifier == "candidateSelectionPill" && !$0.isHidden }
    )
    XCTAssertGreaterThanOrEqual(ghostsAfterH.count, 5, "首词变宽（你 -> 你好）时旧词退场残影绝不能被二次刷新误杀")
    XCTAssertTrue(ghostsAfterH.contains { $0.text == "你" }, "被替换的旧首词「你」必须生成退场残影")
    XCTAssertEqual(pillGhostsAfterH.count, 1, "首词变宽时旧选中框必须保留退场替身")
    XCTAssertNotNil(
      selectionPillAfterH.layer.animation(forKey: CandidateStripTransitionAnimator.animationKey),
      "首词变宽时新选中框应保留上升入场动画而非被误判形变打断"
    )
    if scene != nil {
      XCTAssertTrue(
        ghostsAfterH.allSatisfy { ($0.layer.presentation()?.opacity ?? 0) > 0.05 },
        "40ms 时刻旧词退场残影在表现层应清晰可见"
      )
    }

    // 4. 快速连打 A -> O（100ms 间隔）：仍应生成旧词与旧选中框退场残影。
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
    keyA.sendActions(for: .primaryActionTriggered)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.10))
    keyO.sendActions(for: .primaryActionTriggered)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
    let ghostsAfterRapidO = descendants(controller.view).compactMap {
      $0.accessibilityIdentifier == "candidateWordExitGhost" ? ($0 as? UILabel) : nil
    }
    XCTAssertGreaterThanOrEqual(ghostsAfterRapidO.count, 3, "快速连打时已显形的旧候选词也应生成退场残影")
  }

  /// 验证同词二次刷新（如晚到释义/音标撑宽）不会误杀仍在播的旧词残影、清空候选仍播尾词退场，以及富文本残影保留分段颜色。
  func testSecondaryUnchangedRefreshPreservesExitGhostsEmptyListExitsAndPreservesAttributedColors() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let pill = CandidateSelectionPillView()
    pill.apply(
      CandidateSelectionPillView.Style(
        backgroundColor: .white, cornerRadius: 15, borderWidth: 0.5, borderColor: .separator,
        barColor: nil, barLayout: nil, barFontSize: 18
      ),
      traits: UITraitCollection(userInterfaceStyle: .light)
    )
    scrollView.addSubview(pill)
    let buttons = (0..<3).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 66, y: 0, width: 58, height: 42))
      button.setTitle("旧\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    pill.isHidden = false
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, reduceMotion: false, now: 30.0
    )

    // 1. 换词触发一轮退场残影。
    let prevSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 76, height: 42)
    buttons[0].setTitle("你好", for: .normal)
    buttons[1].frame = CGRect(x: 82, y: 0, width: 76, height: 42)
    buttons[1].setTitle("年轻", for: .normal)
    buttons[2].frame = CGRect(x: 164, y: 0, width: 76, height: 42)
    buttons[2].setTitle("能力", for: .normal)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好", "年轻", "能力"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevSnapshot, reduceMotion: false, now: 31.0
    )
    XCTAssertEqual(animator.activeWordExitGhosts.count, 3)
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1)

    // 2. 同词二次刷新（模拟晚到释义把首词再撑宽 10pt）：不得误杀刚刚生成的旧词与旧框残影。
    let midSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    buttons[0].frame = CGRect(x: 0, y: 0, width: 86, height: 42)
    buttons[1].frame = CGRect(x: 92, y: 0, width: 76, height: 42)
    buttons[2].frame = CGRect(x: 174, y: 0, width: 76, height: 42)
    pill.frame = buttons[0].frame
    animator.animateIfNeeded(
      words: ["你好", "年轻", "能力"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: midSnapshot, reduceMotion: false, now: 31.02
    )
    XCTAssertEqual(animator.activeWordExitGhosts.count, 3, "词面未变的二次刷新不得提前清除仍在退场的旧词残影")
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "词面未变的二次刷新不得提前清除仍在退场的旧选中框替身")

    // 3. 候选条仍可见但词表清空：所有可见旧词与旧选中框应按退场淡出而非直接瞬间 reset 消失。
    let beforeClearSnapshot = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    buttons.forEach { $0.isHidden = true }
    pill.isHidden = true
    animator.animateIfNeeded(
      words: [], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: nil, previousStripSnapshot: beforeClearSnapshot, reduceMotion: false, now: 32.0
    )
    XCTAssertEqual(animator.activeWordExitGhosts.count, 3, "候选条保持可见但词表清空时，旧词应播退场动画")
    XCTAssertEqual(animator.activeSelectionPillExitGhosts.count, 1, "候选条保持可见但词表清空时，旧选中框应播退场动画")

    // 4. 富文本残影克隆应保留分段前景色（例如主词强调色 + 次行释义次要色），不得被统一 textColor 覆盖。
    let attributed = NSMutableAttributedString(string: "你好\nhello")
    attributed.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: NSRange(location: 0, length: 2))
    attributed.addAttribute(.foregroundColor, value: UIColor.systemGray, range: NSRange(location: 3, length: 5))
    let wordSnapshot = CandidateWordSnapshot(
      index: 0,
      frameInScrollView: CGRect(x: 0, y: 0, width: 80, height: 36),
      referenceWidth: 80,
      referenceHeight: 42,
      visibleInViewport: true,
      scrollOffsetX: 0,
      opacity: 1,
      transform: CATransform3DIdentity,
      attributedText: attributed,
      text: attributed.string,
      font: .systemFont(ofSize: 18),
      textColor: .label,
      textAlignment: .center,
      numberOfLines: 2,
      lineBreakMode: .byTruncatingTail,
      adjustsFontSizeToFitWidth: false,
      minimumScaleFactor: 0,
      baselineAdjustment: .alignBaselines
    )
    let ghost = wordSnapshot.makeExitGhost(contentOffsetDeltaX: 0)
    let renderedAttr = try XCTUnwrap(ghost.attributedText)
    let glossColor = renderedAttr.attribute(.foregroundColor, at: 3, effectiveRange: nil) as? UIColor
    XCTAssertEqual(glossColor, UIColor.systemGray, "富文本残影中的释义分段颜色不应被全局 textColor 覆写")
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }
}
