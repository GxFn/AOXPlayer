import Foundation

// MARK: - Playback State

/// 播放器状态
public enum PlaybackState: Sendable {
    case idle
    case loading
    case playing
    case paused
    case finished
    case failed(String)

    public var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }
}
