import Foundation

/// iOS 键盘扩展主动分层 Jetsam 防护等级（与 Rust 侧 `msime_client_trim_memory(handle, level)` 一一对应）。
enum MemoryPressureLevel: UInt8, Comparable {
  case normal = 0
  /// 轻度裁剪（键盘收起或余量开始收紧）：清滑行预览缓存、评分备忘、九键英文滑行缓存、释义/英文纠错连接。
  case light = 1
  /// 中度裁剪（系统内存告警或余量逼近警戒线）：额外释放 ONNX KV-Cache、空闲词库句柄与按键预览池。
  case moderate = 2
  /// 紧急防护（临近 Jetsam 查杀阈值）：同步释放进程级闲置模型与 GlideBeam 外部引擎。
  case critical = 3

  static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// 基于 `phys_footprint` 与 `os_proc_available_memory()` 的分层 Jetsam 主动防护策略控制器。
///
/// 设计原则：
/// 1. 优先以系统给出的真实余量 `available` 判级（iPhone 18 Pro Max 等高上限机型余量充裕时不误触发）；
/// 2. 在模拟器或 `available == 0` 环境下回退到保守的绝对 `phys_footprint` 阈值；
/// 3. 内置冷却节流窗（默认 5 秒），防止在阈值附近连续上屏时反复抖动重建缓存；系统告警或键盘收起可无冷却直通。
final class MemoryPressureManager {
  private static let mib: UInt64 = 1024 * 1024

  /// 真机存在真实可用余量时的分级门槛。
  static let lightAvailableBytes: UInt64 = 36 * mib
  static let moderateAvailableBytes: UInt64 = 22 * mib
  static let criticalAvailableBytes: UInt64 = 12 * mib

  /// `available == 0` 时的保守绝对占用分级门槛。
  static let fallbackLightFootprintBytes: UInt64 = 38 * mib
  static let fallbackModerateFootprintBytes: UInt64 = 48 * mib
  static let fallbackCriticalFootprintBytes: UInt64 = 56 * mib

  /// 高上限真机即便余量大于 36 MiB，绝对占用超过此软上限时仍做轻/中度整理，避免缓存无界膨胀。
  static let highLimitSoftLightBytes: UInt64 = 96 * mib
  static let highLimitSoftModerateBytes: UInt64 = 124 * mib

  private let cooldownSeconds: TimeInterval
  private var lastProactiveTrimAt: TimeInterval = -1_000
  private var lastTrimLevel: MemoryPressureLevel = .normal

  init(cooldownSeconds: TimeInterval = 5.0) {
    self.cooldownSeconds = cooldownSeconds
  }

  /// 纯函数评估当前内存采样对应的压力等级。
  static func evaluate(footprintBytes: UInt64, availableBytes: UInt64) -> MemoryPressureLevel {
    if availableBytes > 0 {
      if availableBytes < criticalAvailableBytes { return .critical }
      if availableBytes < moderateAvailableBytes { return .moderate }
      if availableBytes < lightAvailableBytes { return .light }
      if footprintBytes >= highLimitSoftModerateBytes { return .moderate }
      if footprintBytes >= highLimitSoftLightBytes { return .light }
      return .normal
    }
    if footprintBytes >= fallbackCriticalFootprintBytes { return .critical }
    if footprintBytes >= fallbackModerateFootprintBytes { return .moderate }
    if footprintBytes >= fallbackLightFootprintBytes { return .light }
    return .normal
  }

  /// 空闲上屏后检查是否需要主动裁剪；命中冷却窗且压力未升级时返回 `nil` 避免抖动。
  func recommendedProactiveLevel(
    footprintBytes: UInt64,
    availableBytes: UInt64,
    now: TimeInterval
  ) -> MemoryPressureLevel? {
    let level = Self.evaluate(footprintBytes: footprintBytes, availableBytes: availableBytes)
    guard level > .normal else {
      lastTrimLevel = .normal
      return nil
    }
    let elapsed = now - lastProactiveTrimAt
    if elapsed < cooldownSeconds && level <= lastTrimLevel {
      return nil
    }
    lastProactiveTrimAt = now
    lastTrimLevel = level
    return level
  }

  /// 记录由系统内存告警或收起键盘触发的一次裁剪，更新冷却时间避免紧接着重复执行。
  func noteExternalTrim(level: MemoryPressureLevel, now: TimeInterval) {
    lastProactiveTrimAt = now
    lastTrimLevel = level
  }
}
