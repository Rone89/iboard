import CoreGraphics
import Foundation
import XCTest

/// 滑行起滑触摸记录器的测试：关着时不写文件，开着时一笔一行、字段够离线回放用。
final class GlideStartTouchRecorderTests: XCTestCase {
  private var state: URL!
  private let recorder = GlideStartTouchRecorder()

  override func setUp() {
    super.setUp()
    state = FileManager.default.temporaryDirectory
      .appendingPathComponent("msime-glide-start-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: state)
    super.tearDown()
  }

  private var file: URL { state.appendingPathComponent(GlideStartTouchRecorder.fileName) }

  /// 手机 26 键的排法：30×40 的键、6pt 键距，第二行缩进半个键距，第三行缩进一个半。
  private var frames: [CGRect] {
    let rows: [(String, CGFloat)] = [("qwertyuiop", 0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)]
    var frames = [CGRect](repeating: .null, count: 26)
    for (row, (letters, indent)) in rows.enumerated() {
      for (column, letter) in letters.unicodeScalars.enumerated() {
        frames[Int(letter.value - UnicodeScalar("a").value)] = CGRect(x: (CGFloat(column) + indent) * 36, y: CGFloat(row) * 48, width: 30, height: 40)
      }
    }
    return frames
  }

  private func touch(curve: String = "smoothDecay", sinceTap: Double? = 20) -> GlideStartTouchRecorder.Touch {
    GlideStartTouchRecorder.Touch(curve: curve, grid: 26, downKey: 6, down: CGPoint(x: 177, y: 68), sinceTap: sinceTap,
                                  rapidTyping: true, startedInGap: false, frames: frames, semicolon: nil)
  }

  func testWritesNothingWhileDisabled() {
    recorder.configure(directory: state.path, enabled: false)
    var record = touch()
    record.outcome = "tap"
    recorder.record(record)
    XCTAssertFalse(recorder.isEnabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testWritesOneReplayableLinePerTouchOnlyItsOwnerCanRead() throws {
    recorder.configure(directory: state.path, enabled: true)
    XCTAssertTrue(recorder.isEnabled)

    var glide = touch()
    glide.addEvent(x: 180, y: 68, milliseconds: 16.6667, allowVertical: true)
    glide.addEvent(x: 214, y: 68, milliseconds: 33.3333, allowVertical: false)
    glide.markBegan()
    glide.outcome = "glide"
    glide.end = [240, 68, 120]
    glide.path = 63.5
    recorder.record(glide)

    var tap = touch(curve: "gatedDecay", sinceTap: nil)
    tap.outcome = "tap"
    recorder.record(tap)

    let lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n")
    XCTAssertEqual(lines.count, 2)
    let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
    XCTAssertEqual(first["kind"] as? String, "touch")
    XCTAssertEqual(first["v"] as? Int, 1)
    XCTAssertEqual(first["curve"] as? String, "smoothDecay")
    XCTAssertEqual(first["grid"] as? Int, 26)
    XCTAssertEqual(first["down_key"] as? Int, 6)
    XCTAssertEqual(first["since_tap"] as? Double, 20)
    XCTAssertEqual(first["rapid"] as? Bool, true)
    XCTAssertEqual(first["gap"] as? Bool, false)
    XCTAssertEqual((first["keys"] as? [Any])?.count, 26)
    XCTAssertEqual((first["down"] as? [Double])?.count, 2)
    let events = try XCTUnwrap(first["ev"] as? [Any])
    XCTAssertEqual(events.count, 3)
    XCTAssertEqual((events[2] as? [Double]).map { $0.map { ($0 * 100).rounded() / 100 } }, [214, 68, 33.33, 0])
    XCTAssertEqual(first["began"] as? Int, 2)
    XCTAssertEqual(first["end"] as? [Double], [240, 68, 120])
    XCTAssertEqual(first["path"] as? Double, 63.5)
    XCTAssertEqual(first["out"] as? String, "glide")
    XCTAssertNil(first["semi"])
    XCTAssertNil(first["truncated"])

    let second = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
    XCTAssertNil(second["since_tap"])
    XCTAssertNil(second["began"])
    XCTAssertNil(second["end"])

    let permissions = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
    XCTAssertEqual(permissions & 0o777, 0o600)
  }

  func testCapsEventsAndWritesZerosWhereTheGeometryIsNotAFiniteNumber() throws {
    var record = touch()
    for index in 0..<GlideStartTouchRecorder.eventLimit + 20 {
      record.addEvent(x: CGFloat(index), y: 68, milliseconds: Double(index), allowVertical: true)
    }
    // 第一个是按下，其余到上限为止。
    XCTAssertEqual(record.events.count, GlideStartTouchRecorder.eventLimit)
    XCTAssertTrue(record.isTruncated)
    record.outcome = "aborted"
    recorder.configure(directory: state.path, enabled: true)
    recorder.record(record)
    let line = try XCTUnwrap(String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").first)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    XCTAssertEqual(object["truncated"] as? Bool, true)

    let odd = GlideStartTouchRecorder.Touch(curve: "discrete", grid: 26, downKey: 0, down: CGPoint(x: CGFloat.nan, y: 5), sinceTap: nil,
                                            rapidTyping: false, startedInGap: false, frames: [], semicolon: nil)
    XCTAssertEqual(odd.events.first, [0, 5, 0, 1])
    XCTAssertTrue(JSONSerialization.isValidJSONObject(odd.object))
  }
}
