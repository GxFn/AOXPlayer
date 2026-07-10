import UIKit

/// Player 主题配置，允许宿主 App 定制外观
public enum PlayerTheme {
    /// 主色调，默认系统粉色（宿主 App 可覆盖）
    /// App 启动配置和控件读取都发生在主线程，显式隔离可避免并发改写全局 UI 状态。
    @MainActor public static var tintColor: UIColor = .systemPink
}
