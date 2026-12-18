import Foundation

/// 误上屏退格自动回滚最近一次引擎自动学习的状态跟踪器。
///
/// 当中文组字完整上屏（候选点选、空格、确认或带字面标点上屏）后，若用户紧接着在
/// 同一输入框内、有效时间窗口（15 秒）内按退格（轻点、长按连删或左滑删词）删到刚上屏的词，
/// 返回应传给 `session.undoLastLearning(expectedText:)` 的引擎原文并一次性消费，
/// 防止误触上屏的临时整句或错词（如「着不去」）永久污染用户词库与词频。
struct CommitLearningUndoTracker: Equatable {
  struct PendingUndo: Equatable {
    /// 实际写入输入框的词面（已含简繁转换，不含紧随其后的字面标点）。
    let committedWordInDocument: String
    /// 若本次上屏同时附带了字面标点（如按「，」结束组字），允许先删标点而不误回滚。
    var trailingLiteral: String
    /// 引擎侧原始 `snapshot.commitText`，供 `undoLastLearning(expectedText:)` 核对。
    let engineCommittedText: String
    let document: UUID?
    let recordedAt: TimeInterval
  }

  /// 超过该间隔后的退格视为修改历史正文，不再回滚自动学习。
  static let expirationInterval: TimeInterval = 15.0

  private(set) var pending: PendingUndo?

  /// 记录一次中文完整上屏，等待检测紧随其后的退格回删。
  mutating func record(
    committedWordInDocument: String,
    trailingLiteral: String = "",
    engineCommittedText: String,
    document: UUID?,
    now: TimeInterval
  ) {
    guard !committedWordInDocument.isEmpty, !engineCommittedText.isEmpty else {
      pending = nil
      return
    }
    pending = PendingUndo(
      committedWordInDocument: committedWordInDocument,
      trailingLiteral: trailingLiteral,
      engineCommittedText: engineCommittedText,
      document: document,
      recordedAt: now
    )
  }

  /// 在无组字状态下执行退格前调用：
  /// - 单字退格仅删去刚附带的字面标点（如把「这不去，」删成「这不去」）时保留记录并返回 `nil`；
  /// - 退格直接删到刚上屏的词面且处于同一输入框与有效时间窗口内时，一次性消费并返回 `engineCommittedText`；
  /// - 其余情况（换框、超时、光标已移走）清空记录并返回 `nil`。
  mutating func consumeBeforeBackspace(
    beforeCursor: @autoclosure () -> String?,
    document: UUID?,
    now: TimeInterval,
    deletesWholeChunk: Bool = false
  ) -> String? {
    guard var current = pending else { return nil }
    guard current.document == document,
          now - current.recordedAt <= Self.expirationInterval,
          let beforeCursor = beforeCursor(),
          !beforeCursor.isEmpty else {
      pending = nil
      return nil
    }
    if !current.trailingLiteral.isEmpty {
      let withTrailing = current.committedWordInDocument + current.trailingLiteral
      if beforeCursor.hasSuffix(withTrailing) {
        if deletesWholeChunk {
          pending = nil
          return current.engineCommittedText
        }
        current.trailingLiteral.removeLast()
        pending = current
        return nil
      }
      current.trailingLiteral = ""
    }
    pending = nil
    guard beforeCursor.hasSuffix(current.committedWordInDocument) else {
      return nil
    }
    return current.engineCommittedText
  }

  /// 新组字开始、切换中英文或明确失效时清空。
  mutating func clear() {
    pending = nil
  }

  mutating func clearIfDocumentChanged(_ document: UUID?) {
    if let current = pending, current.document != document {
      pending = nil
    }
  }
}
