import Foundation

/// 从剪贴板原始文本中提取出的高价值结构化片段（验证码、链接、邮箱、手机号）。
struct QuickPasteSmartItem: Equatable {
  enum Kind: Equatable {
    case otp
    case url
    case email
    case phone
  }

  let kind: Kind
  /// 点按胶囊时真正写入文本框的精简值（如纯验证码 `482916` 或纯 URL）。
  let pasteText: String
  /// 工具栏胶囊上展示的精简标签（如 `验证码 482916` 或域名）。
  let displayLabel: String
  /// 胶囊左侧使用的 SF Symbol 图标名。
  let iconSystemName: String
}

/// 离线剪贴板实体提取器：按「验证码 > URL > 邮箱 > 手机号」优先级提取高价值片段，
/// 严格控制上下文门限与字符长度上限，零网络访问、零额外剪贴板 XPC 读取。
enum QuickPasteSmartExtractor {
  private static let otpKeywords: [String] = [
    "验证码", "校验码", "动态码", "登录码", "确认码", "取件码", "安全码", "口令",
    "verification code", "security code", "passcode", "one-time", "otp",
    "auth code", "login code", "2fa", "code is", "code:",
  ]

  /// 仅在短信/通知长度区间内提取验证码，避免扫描整篇长文章。
  private static let maxOtpScanLength = 400
  private static let maxPhoneScanLength = 160

  static func extract(from rawText: String) -> QuickPasteSmartItem? {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let otp = extractOTP(from: trimmed) { return otp }
    if let url = extractURL(from: trimmed) { return url }
    if let email = extractEmail(from: trimmed) { return email }
    if let phone = extractPhone(from: trimmed) { return phone }
    return nil
  }

  // MARK: - 验证码

  private static func extractOTP(from text: String) -> QuickPasteSmartItem? {
    guard text.count <= maxOtpScanLength else { return nil }
    let lower = text.lowercased()
    guard let matchedKeyword = otpKeywords.first(where: { lower.contains($0) }) else {
      return nil
    }
    let nsText = text as NSString
    let fullRange = NSRange(location: 0, length: nsText.length)

    // 优先匹配紧跟在关键字后面的 4–8 位纯数字或含数字字母码。
    let directPattern = "(?:验证码|校验码|动态码|登录码|确认码|取件码|安全码|code|otp|passcode)[\\s:：为是\\(（\\[]*([A-Za-z0-9]{4,8})(?![A-Za-z0-9])"
    if let regex = try? NSRegularExpression(pattern: directPattern, options: [.caseInsensitive]),
       let match = regex.firstMatch(in: text, range: fullRange),
       match.numberOfRanges >= 2 {
      let codeRange = match.range(at: 1)
      let candidate = nsText.substring(with: codeRange)
      if isPlausibleOTP(candidate, fullText: nsText, matchRange: codeRange) {
        let prefix = matchedKeyword == "取件码" ? "取件码" : "验证码"
        return QuickPasteSmartItem(
          kind: .otp,
          pasteText: candidate,
          displayLabel: "\(prefix) \(candidate)",
          iconSystemName: "key.fill"
        )
      }
    }

    // 其次扫描整条短信中的独立 4–8 位纯数字（排除年份、手机号片段与金额）。
    let digitPattern = "(?<![0-9A-Za-z])([0-9]{4,8})(?![0-9A-Za-z])"
    if let regex = try? NSRegularExpression(pattern: digitPattern) {
      let matches = regex.matches(in: text, range: fullRange)
      var bestCode: String?
      var bestScore = Int.min
      for match in matches where match.numberOfRanges >= 2 {
        let range = match.range(at: 1)
        let candidate = nsText.substring(with: range)
        guard isPlausibleOTP(candidate, fullText: nsText, matchRange: range) else { continue }
        // 6 位验证码最常见，其次 4 位与 5/7/8 位。
        let score = candidate.count == 6 ? 30 : (candidate.count == 4 ? 20 : 10)
        if score > bestScore {
          bestScore = score
          bestCode = candidate
        }
      }
      if let bestCode {
        let prefix = matchedKeyword == "取件码" ? "取件码" : "验证码"
        return QuickPasteSmartItem(
          kind: .otp,
          pasteText: bestCode,
          displayLabel: "\(prefix) \(bestCode)",
          iconSystemName: "key.fill"
        )
      }
    }
    return nil
  }

  private static func isPlausibleOTP(_ candidate: String, fullText: NSString, matchRange: NSRange) -> Bool {
    guard (4...8).contains(candidate.count),
          candidate.contains(where: { $0.isASCII && $0.isNumber }) else {
      return false
    }
    let afterLoc = matchRange.location + matchRange.length
    let nextChar: String = afterLoc < fullText.length
      ? fullText.substring(with: NSRange(location: afterLoc, length: 1))
      : ""
    let prevChar: String = matchRange.location > 0
      ? fullText.substring(with: NSRange(location: matchRange.location - 1, length: 1))
      : ""

    // 排除日期年份（如 `2026年` / `2026-`）与常见金额/时间修饰。
    if candidate.count == 4, let year = Int(candidate), (2000...2099).contains(year),
       nextChar == "年" || nextChar == "-" || nextChar == "/" {
      return false
    }
    if nextChar == "元" || nextChar == "块" || prevChar == "￥" || prevChar == "¥" || prevChar == "$" {
      return false
    }
    if nextChar == "分" || nextChar == "秒" || nextChar == "天" || nextChar == "月" {
      return false
    }
    return true
  }

  // MARK: - URL

  private static func extractURL(from text: String) -> QuickPasteSmartItem? {
    let pattern = "https?://[A-Za-z0-9._~:/?#\\[\\]@!$&'()*+,;=%-]+"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
      return nil
    }
    let nsText = text as NSString
    guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
      return nil
    }
    var raw = nsText.substring(with: match.range)
    let trailingPunctuation = CharacterSet(charactersIn: ".,;!?)]}'\"")
    while let last = raw.unicodeScalars.last, trailingPunctuation.contains(last) {
      raw.removeLast()
    }
    guard let parsed = URL(string: raw), let host = parsed.host, !host.isEmpty else {
      return nil
    }
    let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    let label = cleanHost.count > 16 ? String(cleanHost.prefix(15)) + "…" : cleanHost
    return QuickPasteSmartItem(
      kind: .url,
      pasteText: raw,
      displayLabel: label,
      iconSystemName: "link"
    )
  }

  // MARK: - Email

  private static func extractEmail(from text: String) -> QuickPasteSmartItem? {
    let pattern = "(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,})(?![A-Za-z0-9._%+-])"
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    let nsText = text as NSString
    guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
          match.numberOfRanges >= 2 else {
      return nil
    }
    let email = nsText.substring(with: match.range(at: 1))
    let label = email.count > 16 ? String(email.prefix(15)) + "…" : email
    return QuickPasteSmartItem(
      kind: .email,
      pasteText: email,
      displayLabel: label,
      iconSystemName: "envelope"
    )
  }

  // MARK: - 手机号

  private static func extractPhone(from text: String) -> QuickPasteSmartItem? {
    guard text.count <= maxPhoneScanLength else { return nil }
    let pattern = "(?<![0-9])(1[3-9][0-9])[\\s-]?([0-9]{4})[\\s-]?([0-9]{4})(?![0-9])"
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    let nsText = text as NSString
    guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
          match.numberOfRanges >= 4 else {
      return nil
    }
    let digits = nsText.substring(with: match.range(at: 1))
      + nsText.substring(with: match.range(at: 2))
      + nsText.substring(with: match.range(at: 3))
    guard digits.count == 11 else { return nil }
    return QuickPasteSmartItem(
      kind: .phone,
      pasteText: digits,
      displayLabel: digits,
      iconSystemName: "phone"
    )
  }
}
