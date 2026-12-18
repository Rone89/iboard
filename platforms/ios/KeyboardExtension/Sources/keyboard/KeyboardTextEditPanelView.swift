import UIKit

/// 原生文本编辑面板（对标 Gboard 文本编辑模式）：
/// 布局为左列（行首 / 行尾 / 撤销删除）、中区十字方向键（↑ ← → ↓，长按连发）与右列（粘贴 / 退格 / 返回键盘），
/// 严格适配当前 `KeyboardTheme` 配色与圆角规范。
final class KeyboardTextEditPanelView: UIView {
  enum Action {
    case moveLeft
    case moveRight
    case moveUp
    case moveDown
    case lineStart
    case lineEnd
    case backspace
    case paste
    case undoDelete
    case close
  }

  private let onAction: (Action) -> Void
  private let repeatDocumentIdentifier: () -> UUID?
  private var skin: KeyboardTheme
  private var actionButtons: [(button: UIButton, emphasized: Bool, primary: Bool)] = []
  private weak var undoButton: UIButton?
  private var repeatTimer: Timer?
  private var repeatingAction: Action?

  init(skin: KeyboardTheme, canUndoDelete: Bool,
       repeatDocumentIdentifier: @escaping () -> UUID?, onAction: @escaping (Action) -> Void) {
    self.skin = skin
    self.repeatDocumentIdentifier = repeatDocumentIdentifier
    self.onAction = onAction
    super.init(frame: .zero)
    accessibilityIdentifier = "keyboardTextEditPanel"
    backgroundColor = .clear
    buildLayout(canUndoDelete: canUndoDelete)
    apply(skin: skin)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  deinit {
    stopRepeat()
  }

  override func willMove(toSuperview newSuperview: UIView?) {
    if newSuperview == nil { stopRepeat() }
    super.willMove(toSuperview: newSuperview)
  }

  func updateUndoAvailable(_ available: Bool) {
    undoButton?.isEnabled = available
    undoButton?.alpha = available ? 1.0 : 0.42
  }

  func apply(skin: KeyboardTheme) {
    self.skin = skin
    for entry in actionButtons {
      let button = entry.button
      if entry.primary {
        button.backgroundColor = skin.accent
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
      } else {
        button.backgroundColor = entry.emphasized ? skin.keyBackground : skin.functionKeyBackground
        button.tintColor = skin.keyForeground
        button.setTitleColor(skin.keyForeground, for: .normal)
      }
      button.layer.borderWidth = 0.5
      button.layer.borderColor = skin.calloutBorder.resolvedColor(with: traitCollection).cgColor
    }
  }

  private func buildLayout(canUndoDelete: Bool) {
    let root = UIStackView()
    root.axis = .horizontal
    root.alignment = .fill
    root.distribution = .fill
    root.spacing = 8
    root.translatesAutoresizingMaskIntoConstraints = false
    addSubview(root)
    NSLayoutConstraint.activate([
      root.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
      root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
    ])

    // 左列：行首 / 行尾 / 撤销删除
    let leftCol = makeVerticalStack()
    let lineStartBtn = makeButton(title: "行首", symbol: "arrow.left.to.line", action: .lineStart, id: "textEditLineStart")
    let lineEndBtn = makeButton(title: "行尾", symbol: "arrow.right.to.line", action: .lineEnd, id: "textEditLineEnd")
    let undoBtn = makeButton(title: "撤销", symbol: "arrow.uturn.backward", action: .undoDelete, id: "textEditUndo")
    undoButton = undoBtn
    updateUndoAvailable(canUndoDelete)
    leftCol.addArrangedSubview(lineStartBtn)
    leftCol.addArrangedSubview(lineEndBtn)
    leftCol.addArrangedSubview(undoBtn)

    // 中区：十字方向键（↑ / ← → / ↓）
    let centerCol = makeVerticalStack()
    let upBtn = makeDirectionalButton(symbol: "chevron.up", accessibility: "上移一行", action: .moveUp, id: "textEditUp")
    let midRow = UIStackView()
    midRow.axis = .horizontal
    midRow.alignment = .fill
    midRow.distribution = .fillEqually
    midRow.spacing = 8
    let leftBtn = makeDirectionalButton(symbol: "chevron.left", accessibility: "左移一字", action: .moveLeft, id: "textEditLeft")
    let rightBtn = makeDirectionalButton(symbol: "chevron.right", accessibility: "右移一字", action: .moveRight, id: "textEditRight")
    midRow.addArrangedSubview(leftBtn)
    midRow.addArrangedSubview(rightBtn)
    let downBtn = makeDirectionalButton(symbol: "chevron.down", accessibility: "下移一行", action: .moveDown, id: "textEditDown")
    centerCol.addArrangedSubview(upBtn)
    centerCol.addArrangedSubview(midRow)
    centerCol.addArrangedSubview(downBtn)

    // 右列：粘贴 / 退格 / 返回键盘
    let rightCol = makeVerticalStack()
    let pasteBtn = makeButton(title: "粘贴", symbol: "doc.on.clipboard", action: .paste, id: "textEditPaste")
    let deleteBtn = makeButton(
      title: "退格",
      symbol: "delete.left",
      action: .backspace,
      id: "textEditBackspace",
      repeatable: true
    )
    let closeBtn = makeButton(
      title: "完成",
      symbol: "keyboard",
      action: .close,
      id: "textEditClose",
      primary: true
    )
    rightCol.addArrangedSubview(pasteBtn)
    rightCol.addArrangedSubview(deleteBtn)
    rightCol.addArrangedSubview(closeBtn)

    root.addArrangedSubview(leftCol)
    root.addArrangedSubview(centerCol)
    root.addArrangedSubview(rightCol)

    NSLayoutConstraint.activate([
      leftCol.widthAnchor.constraint(equalTo: rightCol.widthAnchor),
      centerCol.widthAnchor.constraint(equalTo: leftCol.widthAnchor, multiplier: 1.55),
    ])
  }

  private func makeVerticalStack() -> UIStackView {
    let stack = UIStackView()
    stack.axis = .vertical
    stack.alignment = .fill
    stack.distribution = .fillEqually
    stack.spacing = 8
    return stack
  }

  private func makeDirectionalButton(
    symbol: String,
    accessibility: String,
    action: Action,
    id: String
  ) -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = UIImage(
      systemName: symbol,
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
    )
    button.configuration = config
    button.accessibilityIdentifier = id
    button.accessibilityLabel = accessibility
    styleBase(button)
    wireRepeatable(button, action: action)
    actionButtons.append((button, true, false))
    return button
  }

  private func makeButton(
    title: String,
    symbol: String,
    action: Action,
    id: String,
    repeatable: Bool = false,
    primary: Bool = false
  ) -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = UIImage(
      systemName: symbol,
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    )
    config.imagePadding = 4
    config.attributedTitle = AttributedString(
      title,
      attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 13, weight: .medium)])
    )
    button.configuration = config
    button.accessibilityIdentifier = id
    button.accessibilityLabel = title
    styleBase(button)
    if repeatable {
      wireRepeatable(button, action: action)
    } else {
      button.addAction(UIAction { [weak self] _ in self?.onAction(action) }, for: .primaryActionTriggered)
    }
    actionButtons.append((button, false, primary))
    return button
  }

  private func styleBase(_ button: UIButton) {
    button.layer.cornerRadius = 10
    button.layer.cornerCurve = .continuous
    button.clipsToBounds = true
  }

  private func wireRepeatable(_ button: UIButton, action: Action) {
    button.addAction(UIAction { [weak self] _ in
      self?.startRepeat(action: action)
    }, for: .touchDown)
    let stop: UIAction = UIAction { [weak self] _ in self?.stopRepeat() }
    button.addAction(stop, for: .touchUpInside)
    button.addAction(stop, for: .touchUpOutside)
    button.addAction(stop, for: .touchCancel)
    button.addAction(stop, for: .touchDragExit)
  }

  private func startRepeat(action: Action) {
    stopRepeat()
    let origin = repeatDocumentIdentifier()
    repeatingAction = action
    onAction(action)
    guard let origin, repeatDocumentIdentifier() == origin else { stopRepeat(); return }
    repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.34, repeats: false) { [weak self] _ in
      guard let self, let active = self.repeatingAction else { return }
      guard self.repeatDocumentIdentifier() == origin else { self.stopRepeat(); return }
      self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.085, repeats: true) { [weak self] _ in
        guard let self else { return }
        guard self.repeatDocumentIdentifier() == origin else { self.stopRepeat(); return }
        self.onAction(active)
      }
    }
  }

  private func stopRepeat() {
    repeatTimer?.invalidate()
    repeatTimer = nil
    repeatingAction = nil
  }
}
