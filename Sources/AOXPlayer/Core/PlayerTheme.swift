import UIKit

/// Player 主题配置，允许宿主 App 定制外观
public enum PlayerTheme {
    /// 主色调，默认系统粉色（宿主 App 可覆盖）
    public nonisolated(unsafe) static var tintColor: UIColor = .systemPink
}
