import UIKit

// MARK: - Global Video Player Manager

/// 全局视频播放器管理器（单例），所有页面共享同一播放器实例
@MainActor
public final class VideoPlayerManager {
    public static let shared = VideoPlayerManager()

    public let playerView = VideoPlayerView()
    private weak var currentParent: UIView?

    private init() {}

    /// 将播放器移动到指定视图中
    public func movePlayer(to parentView: UIView, frame: CGRect? = nil) {
        playerView.removeFromSuperview()
        parentView.addSubview(playerView)
        playerView.frame = frame ?? parentView.bounds
        currentParent = parentView
    }

    /// 从当前视图移除播放器
    public func removePlayerFromCurrentView() {
        playerView.removeFromSuperview()
        currentParent = nil
    }

    /// 暂停播放
    public func pause() {
        playerView.pause()
    }

    /// 恢复播放（若当前处于暂停状态）
    public func play() {
        playerView.play()
    }

    /// 恢复播放（仅当之前是暂停状态时）
    public func resumeIfPaused() {
        if case .paused = playerView.state {
            playerView.play()
        }
    }

    /// 停止播放
    public func stop() {
        playerView.stop()
        removePlayerFromCurrentView()
    }
}
