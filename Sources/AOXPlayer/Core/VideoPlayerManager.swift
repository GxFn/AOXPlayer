import UIKit

// MARK: - Player Lease

/// 共享播放器的一次页面会话租约。
///
/// `ownerID` 标识页面实例，`generation` 标识该页面第几次进入前台。即使同一个页面重新进入，旧租约
/// 也会失效，因而迟到的 disappear、异步播放源回调都不能操作后来取得播放器的页面。
public struct VideoPlayerLease: Hashable, Sendable {
    fileprivate let ownerID: UUID
    fileprivate let generation: UInt64
}

// MARK: - Global Video Player Manager

/// 全局视频播放器管理器（单例），所有页面共享同一播放器实例。
///
/// 页面不能直接持有 `VideoPlayerView`，必须先取得租约，并让每次操作都经过当前租约校验。这样页面切换
/// 的生命周期顺序即使交错（新页面先 appear，旧页面随后 disappear），旧页面也无法暂停或移除新页面的播放器。
@MainActor
public final class VideoPlayerManager {
    public static let shared = VideoPlayerManager()

    private let playerView: VideoPlayerView
    private weak var currentParent: UIView?
    private var currentLease: VideoPlayerLease?
    private var leaseGeneration: UInt64 = 0

    /// 生产环境使用 `shared`。保留 internal 注入入口供包内竞态测试隔离单例状态。
    init(playerView: VideoPlayerView = VideoPlayerView()) {
        self.playerView = playerView
    }

    /// 为一次页面前台会话取得播放器租约，并原子地让之前的租约失效。
    ///
    /// 取得新租约时只暂停并摘除旧挂载，保留 AVPlayer 以便新页面快速换源；真正停止和释放底层 item
    /// 由显式 `stop(using:)` 负责。
    public func acquireLease(
        ownerID: UUID,
        preferredForwardBufferSeconds: Double
    ) -> VideoPlayerLease {
        leaseGeneration &+= 1
        let lease = VideoPlayerLease(ownerID: ownerID, generation: leaseGeneration)

        if let previousLease = currentLease {
            PlayerLogger.player.info(
                "共享播放器所有权切换: previousGeneration=\(previousLease.generation), nextGeneration=\(lease.generation)"
            )
        } else {
            PlayerLogger.player.debug("共享播放器首次取得租约: generation=\(lease.generation)")
        }

        playerView.pause()
        playerView.removeFromSuperview()
        currentParent = nil
        currentLease = lease

        if preferredForwardBufferSeconds.isFinite, preferredForwardBufferSeconds >= 0 {
            playerView.preferredForwardBufferSeconds = preferredForwardBufferSeconds
        } else {
            playerView.preferredForwardBufferSeconds = 30
            PlayerLogger.player.error(
                "共享播放器收到无效缓冲配置，已回退 30 秒: generation=\(lease.generation), value=\(preferredForwardBufferSeconds)"
            )
        }
        PlayerLogger.player.info(
            "共享播放器租约已生效: generation=\(lease.generation), forwardBuffer=\(self.playerView.preferredForwardBufferSeconds)s"
        )
        return lease
    }

    /// 同步访问当前播放器。闭包执行期间处于 MainActor，不会穿插另一笔租约变更。
    /// 调用方不得把闭包参数保存到闭包之外。
    @discardableResult
    public func withPlayer(
        using lease: VideoPlayerLease,
        _ action: (VideoPlayerView) -> Void
    ) -> Bool {
        guard validate(lease, operation: "withPlayer") else { return false }
        action(playerView)
        return true
    }

    /// 判断租约是否仍是当前共享播放器所有者。
    public func isCurrent(_ lease: VideoPlayerLease) -> Bool {
        currentLease == lease
    }

    /// 将播放器移动到指定视图中
    @discardableResult
    public func movePlayer(
        to parentView: UIView,
        frame: CGRect? = nil,
        using lease: VideoPlayerLease
    ) -> Bool {
        guard validate(lease, operation: "move") else { return false }
        playerView.removeFromSuperview()
        parentView.addSubview(playerView)
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playerView.frame = frame ?? parentView.bounds
        currentParent = parentView
        return true
    }

    /// 从当前视图移除播放器
    @discardableResult
    public func removePlayerFromCurrentView(using lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "remove") else { return false }
        playerView.removeFromSuperview()
        currentParent = nil
        return true
    }

    /// 暂停播放
    @discardableResult
    public func pause(using lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "pause") else { return false }
        playerView.pause()
        return true
    }

    /// 播放或设置自动起播意图。
    @discardableResult
    public func play(using lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "play") else { return false }
        playerView.play()
        return true
    }

    /// 恢复播放（仅当之前是暂停状态时）
    @discardableResult
    public func resumeIfPaused(using lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "resumeIfPaused") else { return false }
        if case .paused = playerView.state {
            playerView.play()
        }
        return true
    }

    /// 停止播放并结束当前租约。
    @discardableResult
    public func stop(using lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "stop") else { return false }
        playerView.stop()
        playerView.removeFromSuperview()
        currentParent = nil
        currentLease = nil
        PlayerLogger.player.info("共享播放器已停止并结束租约: generation=\(lease.generation)")
        return true
    }

    /// 页面会话结束时释放租约。旧页面迟到调用会被拒绝，不会影响当前页面。
    @discardableResult
    public func releaseLease(_ lease: VideoPlayerLease) -> Bool {
        guard validate(lease, operation: "release") else { return false }
        playerView.pause()
        playerView.removeFromSuperview()
        currentParent = nil
        currentLease = nil
        PlayerLogger.player.info("共享播放器租约已释放: generation=\(lease.generation)")
        return true
    }

    private func validate(_ lease: VideoPlayerLease, operation: String) -> Bool {
        guard currentLease == lease else {
            PlayerLogger.player.warning(
                "拒绝过期播放器租约操作: operation=\(operation), staleGeneration=\(lease.generation), currentGeneration=\(self.currentLease?.generation ?? 0)"
            )
            return false
        }
        return true
    }
}
