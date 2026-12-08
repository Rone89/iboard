import Foundation

/// 独立编译用的占位：工程里 `KeyboardPosture` 由键盘扩展的别的文件提供，起滑判定用不到它。
enum KeyboardPosture { case portrait, landscapeLeft, landscapeRight }
extension KeyboardPosture { var glideWireValue: String { "" } }
