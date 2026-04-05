import OSLog

extension Logger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.bilidili"

    /// 资源加载（VideoResourceLoader 使用）
    static let resourceLoader = Logger(subsystem: subsystem, category: "ResourceLoader")
}
