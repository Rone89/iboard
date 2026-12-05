import Foundation

/// 文档里保留真实按键；接受共享引擎给出的纠错时，只替换光标前这一词。
enum EnglishSuggestionPolicy {
  struct Replacement: Equatable {
    let deleteCount: Int
    let insert: String
  }

  /// 单个字符规范化为 ASCII 英文字母或词内撇号；非英文字母返回 `nil`。
  private static func normalizedWordCharacter(_ character: Character) -> Character? {
    if character == "'" || (character.isASCII && character.isLetter) {
      return character
    }
    if character.unicodeScalars.count == 1,
       let scalar = character.unicodeScalars.first,
       ((0xFF21...0xFF3A).contains(scalar.value) || (0xFF41...0xFF5A).contains(scalar.value)),
       let ascii = UnicodeScalar(scalar.value - 0xFEE0) {
      return Character(String(ascii))
    }
    return nil
  }

  /// 从光标向前读字母及词内撇号，全角字母规范成 ASCII；汉字、假名等是边界。
  static func currentWord(before context: String) -> String {
    var letters: [Character] = []
    for character in context.reversed() {
      guard let normalized = normalizedWordCharacter(character) else { break }
      letters.append(normalized)
    }
    return String(letters.reversed())
  }

  /// 从光标前文本提取紧邻当前词之前的前 1、2 个英文词；跨标点或非单空格边界即停止，不跨句误串联。
  static func precedingWords(before context: String) -> (prev: String?, prev2: String?) {
    var chars = Array(context)
    // 先剥离光标处正在输入的当前词。
    while let last = chars.last, normalizedWordCharacter(last) != nil {
      chars.removeLast()
    }
    guard let prev = popWordPrecededBySingleSpace(&chars) else {
      return (nil, nil)
    }
    let prev2 = popWordPrecededBySingleSpace(&chars)
    return (prev, prev2)
  }

  /// 光标正处在“英文词 + 单个空格”之后的下一词预测边界。
  static func isAtNextWordBoundary(before context: String) -> Bool {
    guard currentWord(before: context).isEmpty,
          context.hasSuffix(" "),
          !context.hasSuffix("  ") else { return false }
    return precedingWords(before: context).prev != nil
  }

  private static func popWordPrecededBySingleSpace(_ chars: inout [Character]) -> String? {
    guard chars.last == " " else { return nil }
    chars.removeLast()
    // 连续双空格或标点后的空格不视作词间延续边界。
    guard let beforeSpace = chars.last, normalizedWordCharacter(beforeSpace) != nil else {
      return nil
    }
    var letters: [Character] = []
    while let last = chars.last, let normalized = normalizedWordCharacter(last) {
      letters.append(normalized)
      chars.removeLast()
    }
    let word = String(letters.reversed())
    return word.isEmpty ? nil : word
  }

  static func replacement(typed: String, candidate: String, startedCapitalized: Bool) -> Replacement? {
    guard !candidate.isEmpty else { return nil }
    var word = candidate
    if startedCapitalized, let first = word.first {
      word = first.uppercased() + word.dropFirst()
    }
    guard word != typed else { return nil }
    return Replacement(deleteCount: typed.count, insert: word)
  }
}

/// 跟踪当前正在输入的英文词逐键归一化落点偏移 `(dx, dy)`；光标漂移或词长失配时自动失效，不发生错位。
struct EnglishTouchBuffer {
  private var word: String = ""
  private var touches: [(Float, Float)?] = []

  mutating func append(character: String, normalizedOffset: (Float, Float)?) {
    guard character.count == 1 else {
      clear()
      return
    }
    word.append(character)
    touches.append(normalizedOffset)
    if touches.count > 64 {
      clear()
    }
  }

  mutating func popLast() {
    guard !word.isEmpty else { return }
    word.removeLast()
    if !touches.isEmpty {
      touches.removeLast()
    }
  }

  mutating func clear() {
    word.removeAll(keepingCapacity: true)
    touches.removeAll(keepingCapacity: true)
  }

  /// 仅当缓冲内容与光标前当前词大小写不敏感完全匹配时返回触点序列，否则返回空数组。
  func touchesMatching(word current: String) -> [(Float, Float)?] {
    guard !current.isEmpty,
          touches.count == current.count,
          word.caseInsensitiveCompare(current) == .orderedSame else {
      return []
    }
    return touches
  }
}
