import AVFoundation

/// 全 App 唯一的播放 AudioSession 配置入口。
///
/// actor 保证 App 启动与首个播放器并发激活时仍按顺序执行；统一使用 moviePlayback，
/// 避免不同页面反复覆盖 mode。每次激活都记录 reason 和结果，便于定位真机无声问题。
public actor PlaybackAudioSessionCoordinator {
    public static let shared = PlaybackAudioSessionCoordinator()

    private var categoryConfigured = false

    private init() {}

    @discardableResult
    public func activate(reason: String) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            if !categoryConfigured {
                try session.setCategory(.playback, mode: .moviePlayback)
                categoryConfigured = true
            }
            try session.setActive(true)
            PlayerLogger.player.info(
                "播放 AudioSession 已激活: reason=\(reason), mode=moviePlayback, categoryConfigured=\(self.categoryConfigured)"
            )
            return true
        } catch {
            PlayerLogger.player.error(
                "播放 AudioSession 激活失败: reason=\(reason), errorType=\(String(describing: type(of: error))), message=\(error.localizedDescription)"
            )
            return false
        }
    }
}
