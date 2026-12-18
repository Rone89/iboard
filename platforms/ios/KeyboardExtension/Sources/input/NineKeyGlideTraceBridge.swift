import CoreGraphics
import Foundation
import QuartzCore

/// 键盘控制器与共享 `NineKeyGlideTraceRecorder` 之间的薄桥接，避免继续膨胀巨型控制器文件。
enum NineKeyGlideTraceBridge {
  static func toRecorderSamples(_ samples: [GlideTyping.Sample]) -> [NineKeyGlideTraceRecorder.TraceSample] {
    samples.map { NineKeyGlideTraceRecorder.TraceSample(x: $0.x, y: $0.y, milliseconds: $0.milliseconds) }
  }

  static func recordStroke(
    strokeId: UInt64?,
    frames: [CGRect],
    samples: [GlideTyping.Sample],
    landscape: Bool,
    digitsBefore: String,
    snapshot: MetasequoiaInputSnapshot,
    startedAt: CFTimeInterval,
    stageTiming: NineKeyGlideTraceRecorder.StageTiming? = nil
  ) -> UInt64? {
    guard let strokeId, NineKeyGlideTraceRecorder.shared.isEnabled else { return nil }
    let elapsedMs = max(0, (CACurrentMediaTime() - startedAt) * 1_000)
    NineKeyGlideTraceRecorder.shared.recordStroke(
      strokeId: strokeId,
      frames: frames,
      samples: toRecorderSamples(samples),
      landscape: landscape,
      hadPrefix: !digitsBefore.isEmpty,
      digitsBefore: digitsBefore,
      handled: snapshot.isHandled,
      digits: snapshot.editingText,
      reading: snapshot.nineKeyReading,
      spellings: snapshot.nineKeySpellings,
      candidates: snapshot.candidates,
      decodeMs: elapsedMs,
      stageTiming: stageTiming
    )
    return snapshot.isHandled && !snapshot.preedit.isEmpty ? strokeId : nil
  }

  static func recordDrop(
    reason: String,
    frames: [CGRect],
    samples: [GlideTyping.Sample],
    pathLength: CGFloat,
    landscape: Bool
  ) {
    guard NineKeyGlideTraceRecorder.shared.isEnabled,
          GlideTyping.isNineKeyFrames(frames) else { return }
    NineKeyGlideTraceRecorder.shared.recordDrop(
      reason: reason,
      frames: frames,
      samples: toRecorderSamples(samples),
      pathLength: pathLength,
      landscape: landscape
    )
  }
}
