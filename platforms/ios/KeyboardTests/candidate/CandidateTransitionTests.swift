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

    // 上升动画：首次出现时所有可见词块整块图层（选中气泡与文字同步）按属性分别挂载 candidate.opacity + candidate.transform.translation.y(>0)，且 titleLabel 不叠加二次动画。
    animator.animateIfNeeded(
      words: ["你", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 1.0
    )
    XCTAssertFalse(
      buttons[0].titleLabel.map { CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer) } ?? false,
      "文字图层不应叠加重复动画"
    )
    let riseMotion = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    let riseOpacity = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey) as? CASpringAnimation)
    let riseFromY = try XCTUnwrap(riseMotion.fromValue as? CGFloat)
    XCTAssertGreaterThan(riseFromY, 0)
    XCTAssertEqual(buttons[0].alpha, 1, "纯表现层动画不得修改模型层 alpha")
    XCTAssertEqual(buttons[0].transform, .identity, "纯表现层动画不得修改模型层 transform")
    XCTAssertFalse(CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: targetLayer(buttons[3])), "超出词数的槽位不应挂动画")

    // 清掉旧动画，验证仅发生变化的槽位才触发动画（槽位 0 保持 "你" 不动），且下落弹簧与上升严格镜像对等。
    clearAll()
    animator.animateIfNeeded(
      words: ["你", "拟", "泥"], buttons: buttons, scrollView: scrollView,
      style: .drop, stripVisible: true, suppressed: false, reduceMotion: false, now: 2.0
    )
    XCTAssertFalse(CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: targetLayer(buttons[0])), "词面未变的槽位 0 不应重播动画")
    let dropMotion = try XCTUnwrap(targetLayer(buttons[1]).animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    let dropOpacity = try XCTUnwrap(targetLayer(buttons[1]).animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey) as? CASpringAnimation)
    let dropFromY = try XCTUnwrap(dropMotion.fromValue as? CGFloat)
    XCTAssertEqual(dropFromY, -riseFromY, accuracy: 0.001, "下落位移起点应与上升镜像")
    XCTAssertEqual((dropMotion.toValue as? CGFloat) ?? 1, 0, accuracy: 0.001)
    XCTAssertEqual(dropMotion.stiffness, riseMotion.stiffness)
    XCTAssertEqual(dropMotion.damping, riseMotion.damping)
    XCTAssertEqual(dropMotion.mass, riseMotion.mass)
    XCTAssertEqual(dropMotion.initialVelocity, riseMotion.initialVelocity)
    XCTAssertEqual(dropMotion.duration, riseMotion.duration, accuracy: 0.001)
    XCTAssertEqual(dropOpacity.duration, riseOpacity.duration, accuracy: 0.001)

    // 横移与弹出动画分别使用 candidate.transform.translation.x 与 candidate.transform.scale。
    clearAll()
    animator.animateIfNeeded(
      words: ["明", "天", "见"], buttons: buttons, scrollView: scrollView,
      style: .slide, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let slideMotion = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey) as? CASpringAnimation)
    XCTAssertGreaterThan((slideMotion.fromValue as? CGFloat) ?? 0, 0)

    clearAll()
    animator.animateIfNeeded(
      words: ["好", "的", "呀"], buttons: buttons, scrollView: scrollView,
      style: .scale, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let scaleMotion = try XCTUnwrap(targetLayer(buttons[0]).animation(forKey: CandidateStripTransitionAnimator.scaleAnimationKey) as? CASpringAnimation)
    XCTAssertLessThan((scaleMotion.fromValue as? CGFloat) ?? 1, 1)

    // 淡入动画只含 candidate.opacity。
    clearAll()
    animator.animateIfNeeded(
      words: ["谢", "谢"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false, reduceMotion: false
    )
    let fadeCandidateKeys = (targetLayer(buttons[0]).animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(fadeCandidateKeys, [CandidateStripTransitionAnimator.opacityAnimationKey])

    // 关闭样式清除残留动画且不添加新动画。
    animator.animateIfNeeded(
      words: ["再", "见"], buttons: buttons, scrollView: scrollView,
      style: .none, stripVisible: true, suppressed: false, reduceMotion: false
    )
    XCTAssertTrue(buttons.allSatisfy {
      !CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer)
        && !($0.titleLabel.map { CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer) } ?? false)
    })

    // 展开面板抑制态不添加动画。
    animator.animateIfNeeded(
      words: ["测", "试"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: true, reduceMotion: false
    )
    XCTAssertTrue(buttons.allSatisfy {
      !CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer)
        && !($0.titleLabel.map { CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer) } ?? false)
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
    let zoomScale = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.scaleAnimationKey) as? CASpringAnimation)
    XCTAssertEqual((zoomScale.fromValue as? CGFloat) ?? 0, 1.30, accuracy: 0.001)
    XCTAssertEqual((zoomScale.toValue as? CGFloat) ?? 0, 1.0, accuracy: 0.001)

    // 2. 翻牌（flip）：3D CATransform3D（m34 = -1/140，绕 X 轴旋转 1.428 rad）。
    clearAll()
    animator.animateIfNeeded(
      words: ["丁", "戊", "己"], buttons: buttons, scrollView: scrollView,
      style: .flip, stripVisible: true, suppressed: false, reduceMotion: false, now: 11.0
    )
    let flipTransform = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.transformAnimationKey) as? CASpringAnimation)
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
    let waveY = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    XCTAssertEqual((waveY.fromValue as? CGFloat) ?? 0, 40 * 0.55, accuracy: 0.001)
    let wave1 = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    let wave6 = try XCTUnwrap(buttons[6].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    let wave8 = try XCTUnwrap(buttons[8].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    XCTAssertEqual(wave6.beginTime - wave1.beginTime, 5 * 0.045, accuracy: 0.01)
    XCTAssertEqual(wave8.beginTime, wave6.beginTime, accuracy: 0.01, "级联步数应封顶在 maxStaggerStep = 6")

    // 4. 扫入（sweep）：-8pt 自左向右轻扫 + 临界阻尼。
    clearAll()
    animator.animateIfNeeded(
      words: ["风", "云", "雨"], buttons: buttons, scrollView: scrollView,
      style: .sweep, stripVisible: true, suppressed: false, reduceMotion: false, now: 13.0
    )
    let sweepX = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey) as? CASpringAnimation)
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
    let firstMorphKeys = (buttons[0].layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(firstMorphKeys, [CandidateStripTransitionAnimator.opacityAnimationKey])
    let firstMorphOpacity = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey) as? CASpringAnimation)
    XCTAssertEqual((firstMorphOpacity.fromValue as? Float) ?? -1, 0.0, accuracy: 0.001)

    clearAll()
    // 第二帧：槽位 0 变宽为长词（40 -> 200），槽位 1 仍为 "好" 但被向右挤开（x: 48 -> 208）。
    buttons[0].frame = CGRect(x: 0, y: 0, width: 200, height: 40)
    buttons[1].frame = CGRect(x: 208, y: 0, width: 50, height: 40)
    animator.animateIfNeeded(
      words: ["你好世界非常长", "好"], buttons: buttons, scrollView: scrollView,
      style: .morph, stripVisible: true, suppressed: false, reduceMotion: false, now: 15.0
    )
    let morph0Keys = Set((buttons[0].layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    })
    XCTAssertEqual(
      morph0Keys,
      [CandidateStripTransitionAnimator.opacityAnimationKey, CandidateStripTransitionAnimator.transformAnimationKey]
    )
    let morph0Opacity = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey) as? CASpringAnimation)
    XCTAssertEqual((morph0Opacity.fromValue as? Float) ?? -1, 0.35, accuracy: 0.001, "形变存在旧槽位时应从 0.35 起透避免发暗闪烁")
    let morph0TransformAnim = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.transformAnimationKey) as? CASpringAnimation)
    let morph0Start = try XCTUnwrap((morph0TransformAnim.fromValue as? NSValue)?.caTransform3DValue)
    // 旧内宽 = 40 - 18 = 22，新内宽 = 200 - 18 = 182，比值 ≈ 0.12 < 0.2，应钳位到 0.2；中心差 = 20 - 100 = -80。
    XCTAssertEqual(morph0Start.m11, 0.2, accuracy: 0.001, "形变 scaleX 应钳位到不低于 0.2")
    XCTAssertEqual(morph0Start.m41, -80, accuracy: 0.001, "形变 dx 应等于旧中心减去新中心")

    let morph1Keys = (buttons[1].layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(morph1Keys, [CandidateStripTransitionAnimator.transformAnimationKey], "同词槽位仅水平平移时应只播形变位移而不闪黑淡入")

    // 6. 低电量模式自动将动画帧率封顶至 15–30fps（正常模式保持全帧率）。
    clearAll()
    let lowPowerSpec = try XCTUnwrap(CandidateStripTransitionAnimator.spec(for: .rise, reduceMotion: false))
    CandidateStripTransitionAnimator.attachPropertyAnimations(
      spec: lowPowerSpec, delay: 0, layer: buttons[0].layer, lowPowerMode: true
    )
    let lowPowerOpacity = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    XCTAssertEqual(lowPowerOpacity.preferredFrameRateRange.minimum, 15)
    XCTAssertEqual(lowPowerOpacity.preferredFrameRateRange.maximum, 30)
    XCTAssertEqual(lowPowerOpacity.preferredFrameRateRange.preferred, 30)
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
    let slowY = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)

    // 快速连打（t = 100.10，dt = 0.10s → cadenceScale = 0.55）：
    // 位移保持完整 +18pt（40 * 0.45），透明度保持 0 -> 1，stiffness 按 response*0.55 提高，且保留缩放后的级联延迟（22ms * 0.55 = 12.1ms）。
    animator.animateIfNeeded(
      words: ["你好", "年轻", "能力", "内容"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 100.10
    )
    let fast1 = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    let fast3 = try XCTUnwrap(buttons[3].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    let fastY = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    let fastOpacity = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey) as? CASpringAnimation)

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
    let morphFirstPillKeys = (pill.layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(morphFirstPillKeys, [CandidateStripTransitionAnimator.opacityAnimationKey], "形变首次出现选中框应弹簧淡入")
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
    XCTAssertNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey), "形变更新选中框不得重新淡入闪烁或缩放压扁圆角")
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
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey), "淡入首次出现选中框应随候选栏淡入")

    // 首词更换（同宽）：旧选中框与旧首词各生成 1 个淡出残影，新选中框与新首词同步弹簧淡入。
    let prevFadeSameWidth = animator.captureStripSnapshot(buttons: buttons, pill: pill, selectedIndex: 0, in: scrollView)
    pill.layer.removeAllAnimations()
    animator.animateIfNeeded(
      words: ["拟", "好"], buttons: buttons, scrollView: scrollView,
      style: .fade, stripVisible: true, suppressed: false,
      selectionPill: pill, selectedIndex: 0, previousStripSnapshot: prevFadeSameWidth, reduceMotion: false, now: 4.0
    )
    let fadePillKeys = (pill.layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(fadePillKeys, [CandidateStripTransitionAnimator.opacityAnimationKey])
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
    XCTAssertNotNil(pill.layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey), "淡入异宽切换时新选中框应随首词弹簧淡入")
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
    let risePillY = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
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
    let chip0Y = try XCTUnwrap(buttons[0].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    let pillY = try XCTUnwrap(pill.layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey) as? CASpringAnimation)
    XCTAssertEqual((chip0Y.fromValue as? CGFloat) ?? 0, 42 * 0.45, accuracy: 0.001)
    XCTAssertEqual((pillY.fromValue as? CGFloat) ?? 0, 42 * 0.45, accuracy: 0.001, "光学收窄胶囊必须与 42pt 首词按钮锁定相同纵向行程")
    XCTAssertEqual(pillY.beginTime, chip0Y.beginTime, accuracy: 0.001, "选中框与首词必须共享同一基准时钟")

    // 2. 列表由 5 词缩短为 2 词，且首词变宽挤开未变的次词 "拟"：
    //    - 旧选中框生成 1 个退场替身；
    //    - 变化的首词 "你" + 被裁掉的 3 个尾词 "泥/逆/尼" 共生成 4 个旧词 UILabel 残影（未变的 "拟" 不生成残影）；
    //    - 未变但被右挤的次词 "拟" 仅播水平弹簧平移（candidate.transform.translation.x），不闪黑淡入。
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

    let shifted1Keys = (buttons[1].layer.animationKeys() ?? []).filter {
      $0.hasPrefix(CandidateStripTransitionAnimator.animationKeyPrefix)
    }
    XCTAssertEqual(
      shifted1Keys,
      [CandidateStripTransitionAnimator.translationXAnimationKey],
      "非形变样式中词面未变但被挤开位置的词块应平滑水平平移而非瞬移或闪烁"
    )
    let shifted1X = try XCTUnwrap(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey) as? CASpringAnimation)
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

  // MARK: - Build 25 全链路对齐新增断言

  /// 验证连续高速输入中首词变宽挤开未变后排词时，后排词上尚未播完的 `"candidate.opacity"` 与 `"candidate.transform.translation.y"` 不会被横向平移冲掉。
  func testHorizontalShiftPreservesInFlightVerticalAndOpacitySprings() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<3).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 64, y: 0, width: 58, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    // 第一拍：全排上升入场，槽位 1（"年"）挂上 candidate.opacity 与 candidate.transform.translation.y。
    animator.animateIfNeeded(
      words: ["你", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 50.0
    )
    XCTAssertNotNil(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
    XCTAssertNotNil(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey))

    // 第二拍（50ms 后，槽位 1 动画仍在途，不调 removeAllAnimations）：槽位 0 变宽为 "你好"，槽位 1 仍为 "年" 但被向右挤开 36pt。
    buttons[0].frame = CGRect(x: 0, y: 0, width: 94, height: 42)
    buttons[1].frame = CGRect(x: 100, y: 0, width: 58, height: 42)
    buttons[2].frame = CGRect(x: 164, y: 0, width: 58, height: 42)
    animator.animateIfNeeded(
      words: ["你好", "年", "能"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 50.05
    )

    XCTAssertNotNil(
      buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey),
      "横向挤移不得取消未变词上正在进行的透明度入场弹簧"
    )
    XCTAssertNotNil(
      buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey),
      "横向挤移不得取消未变词上正在进行的纵向入场弹簧"
    )
    let shiftX = try XCTUnwrap(
      buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey) as? CASpringAnimation,
      "未变词被挤开时应独立挂载水平平移弹簧"
    )
    XCTAssertEqual((shiftX.fromValue as? CGFloat) ?? 0, -36, accuracy: 0.001)
  }

  /// 验证同一组字下晚到异步候选（`isLateRefresh: true`）走柔和透明度淡入，不触发突兀的纵向或 3D 翻牌重跳。
  func testLateAsyncCandidateRefreshFadesSmoothlyWithoutVerticalRebounce() throws {
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
    let buttons = (0..<4).map { index -> UIButton in
      let button = UIButton(frame: CGRect(x: CGFloat(index) * 66, y: 0, width: 60, height: 42))
      button.setTitle("词\(index)", for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()

    animator.animateIfNeeded(
      words: ["你好", "☁", "年轻"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 60.0
    )
    buttons.forEach { $0.layer.removeAllAnimations() }

    // 云候选晚到：槽位 1 由占位符 "☁" 替换为 "你好呀" 并撑宽挤开槽位 2（"年轻"）。
    buttons[1].frame = CGRect(x: 66, y: 0, width: 88, height: 42)
    buttons[2].frame = CGRect(x: 160, y: 0, width: 60, height: 42)
    animator.animateIfNeeded(
      words: ["你好", "你好呀", "年轻"], buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false,
      isLateRefresh: true, reduceMotion: false, now: 60.15
    )

    XCTAssertFalse(CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: buttons[0].layer), "未变首词保持静止")
    XCTAssertNotNil(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey), "晚到云候选应柔和淡入")
    XCTAssertNil(buttons[1].layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey), "晚到云候选不应再次纵向跳动")
    XCTAssertNotNil(buttons[2].layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey), "被晚到云候选挤开的邻词平滑横移")
    XCTAssertNil(buttons[2].layer.animation(forKey: CandidateStripTransitionAnimator.opacityAnimationKey))
  }

  /// 验证顶栏工具栏 ↔ 候选栏双向过渡控制器以及展开箭头 `"candidateToggle"` 弹簧高亮。
  func testTopStripModeTransitionControllerBidirectionalAndExpandHighlight() throws {
    let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
    let shortcutBar = UIStackView(frame: CGRect(x: 2, y: 0, width: 386, height: 44))
    shortcutBar.axis = .horizontal
    let toolButtons = (0..<3).map { idx -> UIButton in
      var config = UIButton.Configuration.plain()
      config.title = "T\(idx)"
      let btn = UIButton(configuration: config)
      btn.frame = CGRect(x: CGFloat(idx) * 44, y: 0, width: 40, height: 44)
      shortcutBar.addArrangedSubview(btn)
      return btn
    }
    let readingRow = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 44))
    let candidateContent = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
    let candidateScrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 340, height: 44))
    candidateContent.addSubview(candidateScrollView)
    container.addSubview(shortcutBar)
    container.addSubview(readingRow)
    container.addSubview(candidateContent)
    shortcutBar.layoutIfNeeded()

    let controller = TopStripModeTransitionController()

    // 初始空闲态：工具栏可见，候选区隐藏。
    controller.syncMode(
      showsCandidates: false,
      toolbarRowHidden: false,
      container: container,
      shortcutBar: shortcutBar,
      readingRow: readingRow,
      candidateContent: candidateContent,
      candidateScrollView: candidateScrollView,
      previousStripSnapshot: nil,
      style: .rise,
      reduceMotion: false,
      forceAnimate: true
    )
    XCTAssertFalse(shortcutBar.isHidden)
    XCTAssertTrue(candidateContent.isHidden)

    // 1. 工具栏 → 候选栏：模型显隐立即到位，且生成工具栏退场替身。
    controller.syncMode(
      showsCandidates: true,
      toolbarRowHidden: false,
      container: container,
      shortcutBar: shortcutBar,
      readingRow: readingRow,
      candidateContent: candidateContent,
      candidateScrollView: candidateScrollView,
      previousStripSnapshot: nil,
      style: .rise,
      reduceMotion: false,
      forceAnimate: true
    )
    XCTAssertTrue(shortcutBar.isHidden, "进入组字时工具栏模型态应立即隐藏不拦截点击")
    XCTAssertFalse(candidateContent.isHidden)
    XCTAssertEqual(controller.activeTransientGhosts.count, 3, "三个可见工具栏按钮应生成平滑退场替身")

    // 2. 候选栏 → 工具栏：旧候选词生成退场残影，工具栏按钮级联挂载 candidate.* 入场弹簧。
    let outgoingWord = CandidateWordSnapshot(
      index: 0,
      frameInScrollView: CGRect(x: 8, y: 4, width: 52, height: 36),
      referenceWidth: 52,
      referenceHeight: 42,
      visibleInViewport: true,
      scrollOffsetX: 0,
      opacity: 1,
      transform: CATransform3DIdentity,
      attributedText: nil,
      text: "你好",
      font: .systemFont(ofSize: 18),
      textColor: .label,
      textAlignment: .center,
      numberOfLines: 1,
      lineBreakMode: .byTruncatingTail,
      adjustsFontSizeToFitWidth: false,
      minimumScaleFactor: 0,
      baselineAdjustment: .alignBaselines
    )
    let outgoingSnapshot = CandidateStripSnapshot(pill: nil, words: [outgoingWord])
    controller.syncMode(
      showsCandidates: false,
      toolbarRowHidden: false,
      container: container,
      shortcutBar: shortcutBar,
      readingRow: readingRow,
      candidateContent: candidateContent,
      candidateScrollView: candidateScrollView,
      previousStripSnapshot: outgoingSnapshot,
      style: .rise,
      reduceMotion: false,
      forceAnimate: true
    )
    XCTAssertFalse(shortcutBar.isHidden)
    XCTAssertTrue(candidateContent.isHidden)
    XCTAssertEqual(controller.activeTransientGhosts.count, 1, "退出组字时旧候选词应在顶栏播退场残影")
    XCTAssertTrue(
      toolButtons.allSatisfy { CandidateStripTransitionAnimator.hasActiveCandidateAnimation(on: $0.layer) },
      "回到工具栏时各可见图标应挂载 candidate.* 入场弹簧"
    )

    // 3. 展开按钮按压高亮层挂载 `"candidateToggle"` 弹簧。
    let expandButton = UIButton(frame: CGRect(x: 0, y: 0, width: 40, height: 44))
    controller.installExpandButtonHighlightIfNeeded(on: expandButton)
    controller.setExpandButtonHighlighted(true, on: expandButton, tintColor: .secondaryLabel, animated: true, reduceMotion: false)
    let highlightLayer = try XCTUnwrap(expandButton.layer.sublayers?.first as? CAShapeLayer)
    XCTAssertNotNil(highlightLayer.animation(forKey: TopStripModeTransitionController.toggleHighlightAnimationKey))
  }

  /// 验证展开面板 `0.162s` 实景快收与代际守卫、过拉橡皮筋阻尼公式及九键左侧拼音栏浮现弹簧。
  func testCandidatePanelLiveCloseGenerationGuardRubberBandAndSideRail() throws {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    let panel = KeyboardCandidatePanelView(
      candidates: ["你", "好", "世", "界"],
      preedit: "ni'hao",
      showsHeader: false,
      display: { $0 },
      onSelect: { _ in },
      onClose: {}
    )
    panel.frame = host.bounds
    host.addSubview(panel)
    panel.layoutIfNeeded()

    let panelController = CandidatePanelTransitionController()
    var keyRestoreCalled = false
    panelController.closeLivePanel(panel, animated: true, reduceMotion: false) {
      keyRestoreCalled = true
    }
    XCTAssertTrue(keyRestoreCalled)
    XCTAssertTrue(panelController.isClosingPanel)
    XCTAssertFalse(panel.isUserInteractionEnabled, "实景收起期间面板立即停止拦截底层按键触摸")
    XCTAssertEqual(panel.accessibilityIdentifier, "closingCandidatePanel", "退场中面板改用 closing 标识以免阻塞同步查找")

    // 中途取消（例如立即重新展开另一面板）：代际递增并立即摘除正在退场的旧面板。
    let firstGen = panelController.closeGeneration
    panelController.cancelActiveClose()
    XCTAssertGreaterThan(panelController.closeGeneration, firstGen)
    XCTAssertFalse(panelController.isClosingPanel)
    XCTAssertNil(panel.superview)

    // 下拉过界橡皮筋阻尼验证：行程内线性 0...1，超出行程后按 20*d/(20 + 0.55*d) 收敛且不超上限。
    let mid = CandidatePanelTransitionController.interactivePullMetrics(translationY: 50, dragDistance: 100)
    XCTAssertEqual(mid.progress, 0.5, accuracy: 0.0001)
    XCTAssertEqual(mid.overdragOffsetY, 0, accuracy: 0.0001)

    let over = CandidatePanelTransitionController.interactivePullMetrics(translationY: 110, dragDistance: 100)
    XCTAssertEqual(over.progress, 1.0, accuracy: 0.0001)
    let expectedRubber: CGFloat = (20.0 * 10.0) / (20.0 + 0.55 * 10.0)
    XCTAssertEqual(over.overdragOffsetY, expectedRubber, accuracy: 0.001)

    // 九键左侧竖向拼音栏首次出现时挂载 +0.6h 上浮弹簧。
    let rail = UIScrollView(frame: CGRect(x: 0, y: 0, width: 58, height: 180))
    panelController.syncSideSpellingRail(carriesSpellings: true, scrollView: rail, reduceMotion: false, forceAnimate: true)
    let railY = try XCTUnwrap(rail.layer.animation(forKey: CandidatePanelTransitionController.sideRailTranslationYKey) as? CASpringAnimation)
    XCTAssertEqual((railY.fromValue as? CGFloat) ?? 0, 180 * 0.60, accuracy: 0.001)
    XCTAssertNotNil(rail.layer.animation(forKey: CandidatePanelTransitionController.sideRailOpacityKey))
  }

  /// 验证水平/垂直滚动边缘渐变遮罩阈值以及顶栏选拼音胶囊在窗口内的平滑弹簧跟随。
  func testScrollEdgeFadeMaskAndSpellingCapsuleTransition() throws {
    let scrollView = CandidateScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))

    // 1. 内容未超出视口时卸载 mask，零离屏合成开销。
    scrollView.contentSize = CGSize(width: 180, height: 40)
    scrollView.layoutSubviews()
    XCTAssertFalse(scrollView.edgeFadeMask.isAttached(to: scrollView))
    XCTAssertNil(scrollView.layer.mask)

    // 2. 内容超出视口且位于起点：仅右侧羽化（20pt / 200pt = 0.10）。
    scrollView.contentSize = CGSize(width: 420, height: 40)
    scrollView.contentOffset = .zero
    scrollView.layoutSubviews()
    XCTAssertTrue(scrollView.edgeFadeMask.isAttached(to: scrollView))
    XCTAssertFalse(scrollView.edgeFadeMask.showsStartFade)
    XCTAssertTrue(scrollView.edgeFadeMask.showsEndFade)
    XCTAssertEqual(scrollView.edgeFadeMask.appliedLocations, [0, 0, 0.9, 1.0])

    // 3. 滚至中段：左右双侧同时羽化。
    scrollView.contentOffset = CGPoint(x: 80, y: 0)
    scrollView.layoutSubviews()
    XCTAssertTrue(scrollView.edgeFadeMask.showsStartFade)
    XCTAssertTrue(scrollView.edgeFadeMask.showsEndFade)
    XCTAssertEqual(scrollView.edgeFadeMask.appliedLocations, [0, 0.1, 0.9, 1.0])

    // 4. 滚至末尾：仅左侧羽化。
    scrollView.contentOffset = CGPoint(x: 220, y: 0)
    scrollView.layoutSubviews()
    XCTAssertTrue(scrollView.edgeFadeMask.showsStartFade)
    XCTAssertFalse(scrollView.edgeFadeMask.showsEndFade)
    XCTAssertEqual(scrollView.edgeFadeMask.appliedLocations, [0, 0.1, 1.0, 1.0])

    // 5. 顶栏选拼音条在真实窗口中切换选中项时，浮层胶囊显形并平滑弹簧位移，同时选中按钮保持非 `.clear` 选中语义。
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
    let spellingBar = NineKeyStripSpellingBar(showsSeparators: true)
    spellingBar.frame = CGRect(x: 0, y: 0, width: 300, height: 32)
    window.addSubview(spellingBar)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    let items: [NineKeySpellingCyclePolicy.DisplayedItem] = [
      .init(title: "lo", raw: "lo", engineIndex: 0),
      .init(title: "kou", raw: "kou", engineIndex: 1),
      .init(title: "kong", raw: "kong", engineIndex: 2),
    ]
    spellingBar.update(items: items, selectedIndex: 0, skin: .current, palette: nil, canvasLoaded: false)
    spellingBar.layoutIfNeeded()
    spellingBar.update(items: items, selectedIndex: 1, skin: .current, palette: nil, canvasLoaded: false)

    let capsule = try XCTUnwrap(
      descendants(spellingBar).first { $0.accessibilityIdentifier == "nineKeyStripSpellingBar_selectionCapsule" }
    )
    XCTAssertFalse(capsule.isHidden, "在窗口中切换选拼音时浮层胶囊应启动弹簧位移过渡")
    let kouButton = try XCTUnwrap(
      descendants(spellingBar).compactMap { $0 as? UIButton }.first { $0.configuration?.title == "kou" }
    )
    XCTAssertTrue(kouButton.isSelected)
    XCTAssertNotEqual(kouButton.configuration?.background.backgroundColor, .clear)
  }

  /// 验证选择「上升」等垂直入场动画时，无论是刚上屏进入空闲工具栏后再次打首字母（如 `金鸡奖` 上屏后输入 `k`），
  /// 还是同帧触发 `viewDidLayoutSubviews` 二次布局刷新，所有候选词块首帧均直接从其最终水平落点正下方垂直上升，
  /// 绝不出现左端堆叠在 `x = 0` 再自左向右散开的斜向漂移。
  func testRiseStyleNeverDriftsHorizontallyFromIdleOrCollapsedPreLayoutFrames() throws {
    // 1. 动画器级防护：首拍若收到尚未展开的 `x = 0` 堆叠预布局矩形，次拍同词拿到真实排布矩形时绝不可挂上 `translation.x`。
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 356, height: 38))
    let words = ["开", "可", "靠", "看", "卡", "快", "考", "款"]
    let buttons = words.enumerated().map { _, word -> UIButton in
      let button = UIButton(frame: CGRect(x: 0, y: 0, width: 42, height: 34))
      button.setTitle(word, for: .normal)
      scrollView.addSubview(button)
      return button
    }
    let animator = CandidateStripTransitionAnimator()
    animator.animateIfNeeded(
      words: words, buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 80.0
    )
    for (index, button) in buttons.enumerated() {
      button.frame = CGRect(x: CGFloat(index) * 48, y: 0, width: 42, height: 34)
    }
    animator.animateIfNeeded(
      words: words, buttons: buttons, scrollView: scrollView,
      style: .rise, stripVisible: true, suppressed: false, reduceMotion: false, now: 80.008
    )
    for (index, button) in buttons.enumerated() {
      XCTAssertNotNil(
        button.layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey),
        "词块 \(index) 应保持纵向 `.rise` 上升弹簧"
      )
      XCTAssertNil(
        button.layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey),
        "同词完成水平排布后词块 \(index) 绝不能叠加自左向右的 `translation.x` 伪横移"
      )
    }

    // 2. 控制器端到端复现：空闲态 -> 输入 `k` -> 上屏无联想词回到空闲态 -> 再次输入 `k` + `viewDidLayoutSubviews` 同帧重入校验。
    enableAllInputSchemes()
    let savedScheme = InputSchemePreference.scheme
    let savedStyle = CandidateTransitionPreference.style
    InputSchemePreference.scheme = .quanpin
    CandidateTransitionPreference.style = .rise
    defer {
      InputSchemePreference.scheme = savedScheme
      CandidateTransitionPreference.style = savedStyle
    }

    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    let window: UIWindow = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    let hostVC = UIViewController()
    window.rootViewController = hostVC
    window.makeKeyAndVisible()

    let controller = KeyboardViewController()
    hostVC.addChild(controller)
    controller.view.translatesAutoresizingMaskIntoConstraints = true
    controller.view.frame = CGRect(x: 0, y: 520, width: 402, height: KeyboardViewController.defaultKeyboardHeight)
    hostVC.view.addSubview(controller.view)
    controller.didMove(toParent: hostVC)
    window.layoutIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

    defer {
      controller.willMove(toParent: nil)
      controller.view.removeFromSuperview()
      controller.removeFromParent()
      window.isHidden = true
    }

    func visibleCandidateButtons() -> [UIButton] {
      (1...9).compactMap { ordinal in
        descendants(controller.view).first {
          $0.accessibilityIdentifier == "candidate-\(ordinal)" && !$0.isHidden
        } as? UIButton
      }
    }

    func assertPureVerticalRiseOnAllVisibleChips(stage: String) throws {
      let chips = visibleCandidateButtons()
      XCTAssertGreaterThanOrEqual(chips.count, 5, "\(stage)：应至少展示 5 个可见候选词块")
      let stripScroll = try XCTUnwrap(
        descendants(controller.view).compactMap { $0 as? CandidateScrollView }.first { !$0.isHidden }
      )
      var previousMaxX: CGFloat?
      for (index, chip) in chips.enumerated() {
        let rect = chip.convert(chip.bounds, to: stripScroll)
        XCTAssertGreaterThan(rect.width, 20, "\(stage)：词块 \(index) 首帧即应具备真实宽度")
        if let prevMax = previousMaxX {
          XCTAssertGreaterThanOrEqual(
            rect.minX,
            prevMax - 0.5,
            "\(stage)：词块 \(index) 首帧水平落点必须排在前一词右侧，不得重叠堆在左侧"
          )
        }
        previousMaxX = rect.maxX
        XCTAssertNotNil(
          chip.layer.animation(forKey: CandidateStripTransitionAnimator.translationYAnimationKey),
          "\(stage)：词块 \(index) 必须挂载纵向 `.rise` 入场弹簧"
        )
        XCTAssertNil(
          chip.layer.animation(forKey: CandidateStripTransitionAnimator.translationXAnimationKey),
          "\(stage)：词块 \(index) 绝不能挂载水平 `translation.x` 位移弹簧"
        )
      }
    }

    func keyByLabel(_ letter: String) throws -> UIButton {
      try XCTUnwrap(descendants(controller.view).first { $0.accessibilityLabel == "字母 \(letter)" } as? UIButton)
    }

    // 阶段 A：初始空闲工具栏态按下 `K`，在 `layoutIfNeeded` 前后均必须无水平漂移。
    try keyByLabel("K").sendActions(for: .primaryActionTriggered)
    try assertPureVerticalRiseOnAllVisibleChips(stage: "初始空闲态输入 K（同步首拍）")
    controller.view.setNeedsLayout()
    window.layoutIfNeeded()
    try assertPureVerticalRiseOnAllVisibleChips(stage: "初始空闲态输入 K（viewDidLayoutSubviews 后）")

    // 落稳并上屏词组（模拟打完「金鸡奖」选词上屏，使候选滚动条收起、`bounds.width` 经历归零再展开）。
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
    let firstChip = try XCTUnwrap(visibleCandidateButtons().first)
    firstChip.sendActions(for: .primaryActionTriggered)
    if let closePrediction = descendants(controller.view).first(where: {
      $0.accessibilityLabel == "关闭联想" && !$0.isHidden
    }) as? UIButton {
      closePrediction.sendActions(for: .primaryActionTriggered)
    }
    controller.view.setNeedsLayout()
    window.layoutIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

    // 阶段 B：再次按下 `K`，紧接 `viewDidLayoutSubviews` 完整布局周期，断言所有候选从首帧起严格垂直上升。
    try keyByLabel("K").sendActions(for: .primaryActionTriggered)
    try assertPureVerticalRiseOnAllVisibleChips(stage: "上屏回空闲态后再次输入 K（同步首拍）")
    controller.view.setNeedsLayout()
    window.layoutIfNeeded()
    try assertPureVerticalRiseOnAllVisibleChips(stage: "上屏回空闲态后再次输入 K（viewDidLayoutSubviews 后）")
  }

  /// 回归测试：iOS 原生九键顶栏候选拼音在首选第 0 项（如 `[ j ] | k | l` 及超长溢出列表 `[ pin ] | qin | ...`）时，
  /// 左侧绝不误挂边缘羽化渐变遮罩，且首枚胶囊与左侧锁定气泡对齐保留 8pt 安全内边距，避开左上角圆角切边。
  func testNativeNineKeyTopSpellingBarPrimaryPillNeverClippedByStartEdgeFeathering() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
    let spellingBar = NineKeyStripSpellingBar(
      accessibilityIdentifier: "iosNativeNineKeyTopSpellingBar",
      itemIdentifierPrefix: "nativeNineKeySpelling_",
      showsSeparators: true
    )
    spellingBar.frame = CGRect(x: 0, y: 0, width: 386, height: 26)
    window.addSubview(spellingBar)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    let iboardSkin = KeyboardTheme.resolve(GlobalThemeCatalog.iboardId, document: [:])

    // 1. 短列表 `[ j ] | k | l`：不溢出视口，遮罩必须完全卸载（`layer.mask == nil`），且首枚胶囊左缘 >= 8pt。
    let shortItems: [NineKeySpellingCyclePolicy.DisplayedItem] = [
      .init(title: "j", raw: "J", engineIndex: 0),
      .init(title: "k", raw: "K", engineIndex: 1),
      .init(title: "l", raw: "L", engineIndex: 2),
    ]
    spellingBar.update(
      items: shortItems,
      selectedIndex: 0,
      readingPrefix: nil,
      skin: iboardSkin,
      palette: nil,
      canvasLoaded: false
    )
    spellingBar.layoutIfNeeded()
    spellingBar.scrollView.layoutSubviews()

    XCTAssertFalse(spellingBar.scrollView.edgeFadeMask.showsStartFade, "未滚动的短拼音列表不得开启左侧边缘羽化")
    XCTAssertFalse(spellingBar.scrollView.edgeFadeMask.showsEndFade)
    XCTAssertNil(spellingBar.scrollView.layer.mask, "未溢出的短拼音列表应完全卸载 mask")
    let firstButton = try XCTUnwrap(
      descendants(spellingBar).compactMap { $0 as? UIButton }.first { $0.configuration?.title == "j" }
    )
    let frameInBar = firstButton.convert(firstButton.bounds, to: spellingBar)
    XCTAssertGreaterThanOrEqual(frameInBar.minX, 8 - 0.5, "首枚候选拼音胶囊左缘应内收 8pt 以对齐候选词并避开顶角圆弧")

    // 2. 长溢出列表且选中第 0 项：右侧允许羽化提示更多项，但左侧 `showsStartFade` 必须为 false，不遮挡首选拼音。
    let longItems: [NineKeySpellingCyclePolicy.DisplayedItem] = [
      "pin", "qin", "qi", "si", "pi", "ri", "qing", "ping", "qiong", "shui", "shuo",
    ].enumerated().map { .init(title: $0.element, raw: $0.element, engineIndex: $0.offset) }
    spellingBar.update(
      items: longItems,
      selectedIndex: 0,
      readingPrefix: nil,
      skin: iboardSkin,
      palette: nil,
      canvasLoaded: false
    )
    spellingBar.layoutIfNeeded()
    spellingBar.scrollView.layoutSubviews()

    XCTAssertFalse(spellingBar.scrollView.edgeFadeMask.showsStartFade, "长拼音列表停在起点选中第 0 项时不得遮挡首选左缘")
    XCTAssertTrue(spellingBar.scrollView.edgeFadeMask.showsEndFade)
    XCTAssertEqual(spellingBar.scrollView.edgeFadeMask.appliedLocations.prefix(2), [0, 0])

    // 3. 即便外部滚动容器带非零 `contentInset.left` 且 `contentOffset == .zero`，只要总内容未超出视口也不得误挂载遮罩。
    let insetScroll = CandidateScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 26))
    insetScroll.edgeFadePreset = .compactSyllable
    insetScroll.contentInset = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 6)
    insetScroll.contentSize = CGSize(width: 120, height: 26)
    insetScroll.contentOffset = .zero
    insetScroll.layoutSubviews()
    XCTAssertFalse(insetScroll.edgeFadeMask.isAttached(to: insetScroll))
    XCTAssertFalse(insetScroll.edgeFadeMask.showsStartFade)
  }

  private func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }
}
