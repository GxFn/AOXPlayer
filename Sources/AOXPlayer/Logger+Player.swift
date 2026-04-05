import OSLog

enum PlayerLogger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.bilidili"

    static let resourceLoader = Logger(subsystem: subsystem, category: "ResourceLoader")
    static let player = Logger(subsystem: subsystem, category: "Player")
    static let videoCache = Logger(subsystem: subsystem, category: "VideoCache")
    static let preloader = Logger(subsystem: subsystem, category: "Preloader")
}
