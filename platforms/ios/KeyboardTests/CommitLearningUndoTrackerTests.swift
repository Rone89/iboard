import XCTest

final class CommitLearningUndoTrackerTests: XCTestCase {
  func testImmediateBackspaceTriggersOneShotUndoWithEngineText() {
    var tracker = CommitLearningUndoTracker()
    let doc = UUID()
    tracker.record(
      committedWordInDocument: "這不去",
      engineCommittedText: "这不去",
      document: doc,
      now: 100.0
    )

    let undone = tracker.consumeBeforeBackspace(
      beforeCursor: "明天這不去",
      document: doc,
      now: 101.2
    )
    XCTAssertEqual(undone, "这不去", "简繁转换场景应以文档词面校验后缀，并向引擎回传简体原文")
    XCTAssertNil(
      tracker.consumeBeforeBackspace(beforeCursor: "明天這不", document: doc, now: 101.5),
      "撤销记录只能消费一次"
    )
  }

  func testTrailingPunctuationDeletePreservesUndoUntilWordIsDeleted() {
    var tracker = CommitLearningUndoTracker()
    let doc = UUID()
    tracker.record(
      committedWordInDocument: "着不去",
      trailingLiteral: "，",
      engineCommittedText: "着不去",
      document: doc,
      now: 50.0
    )

    // 首次单字退格只删去「，」，不误回滚「着不去」的学习。
    XCTAssertNil(
      tracker.consumeBeforeBackspace(beforeCursor: "着不去，", document: doc, now: 50.5)
    )
    // 紧接着再删到「着不去」本身时触发回滚。
    XCTAssertEqual(
      tracker.consumeBeforeBackspace(beforeCursor: "着不去", document: doc, now: 50.9),
      "着不去"
    )
  }

  func testSwipeWholeChunkDeleteRollsBackEvenWithTrailingPunctuation() {
    var tracker = CommitLearningUndoTracker()
    let doc = UUID()
    tracker.record(
      committedWordInDocument: "着不去",
      trailingLiteral: "，",
      engineCommittedText: "着不去",
      document: doc,
      now: 10.0
    )

    XCTAssertEqual(
      tracker.consumeBeforeBackspace(
        beforeCursor: "着不去，",
        document: doc,
        now: 10.6,
        deletesWholeChunk: true
      ),
      "着不去"
    )
    XCTAssertNil(tracker.pending)
  }

  func testRejectsExpiredDocumentChangeOrMovedCaret() {
    let docA = UUID()
    let docB = UUID()

    var expired = CommitLearningUndoTracker()
    expired.record(committedWordInDocument: "着不去", engineCommittedText: "着不去", document: docA, now: 10.0)
    XCTAssertNil(expired.consumeBeforeBackspace(beforeCursor: "着不去", document: docA, now: 30.0))

    var switched = CommitLearningUndoTracker()
    switched.record(committedWordInDocument: "着不去", engineCommittedText: "着不去", document: docA, now: 10.0)
    XCTAssertNil(switched.consumeBeforeBackspace(beforeCursor: "着不去", document: docB, now: 11.0))

    var moved = CommitLearningUndoTracker()
    moved.record(committedWordInDocument: "着不去", engineCommittedText: "着不去", document: docA, now: 10.0)
    XCTAssertNil(moved.consumeBeforeBackspace(beforeCursor: "着不去别的内容", document: docA, now: 11.0))
  }
}
