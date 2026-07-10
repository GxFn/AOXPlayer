import UIKit
import XCTest
@testable import AOXPlayer

final class VideoPlayerManagerLeaseTests: XCTestCase {
    func testStalePageCannotControlOrDetachCurrentPagePlayer() async {
        await MainActor.run {
            let manager = VideoPlayerManager()
            let oldContainer = UIView()
            let currentContainer = UIView()
            let staleMoveTarget = UIView()

            let oldLease = manager.acquireLease(
                ownerID: UUID(),
                preferredForwardBufferSeconds: 5
            )
            XCTAssertTrue(manager.movePlayer(to: oldContainer, using: oldLease))

            let currentLease = manager.acquireLease(
                ownerID: UUID(),
                preferredForwardBufferSeconds: 3
            )
            XCTAssertTrue(manager.movePlayer(to: currentContainer, using: currentLease))

            // 模拟旧页面在新页面 appear 之后才收到 disappear，以及旧异步播放源随后返回。
            XCTAssertFalse(manager.movePlayer(to: staleMoveTarget, using: oldLease))
            XCTAssertFalse(manager.play(using: oldLease))
            XCTAssertFalse(manager.pause(using: oldLease))
            XCTAssertFalse(manager.resumeIfPaused(using: oldLease))
            XCTAssertFalse(manager.removePlayerFromCurrentView(using: oldLease))
            XCTAssertFalse(manager.releaseLease(oldLease))
            XCTAssertFalse(manager.stop(using: oldLease))

            var currentSuperview: UIView?
            XCTAssertTrue(manager.withPlayer(using: currentLease) { playerView in
                currentSuperview = playerView.superview
            })
            XCTAssertTrue(currentSuperview === currentContainer)
            XCTAssertTrue(manager.isCurrent(currentLease))
        }
    }

    func testEveryAcquireReappliesPageBufferConfigurationAndInvalidatesPriorGeneration() async {
        await MainActor.run {
            let manager = VideoPlayerManager()
            let ownerID = UUID()

            let firstLease = manager.acquireLease(
                ownerID: ownerID,
                preferredForwardBufferSeconds: 5
            )
            var firstBuffer: Double?
            XCTAssertTrue(manager.withPlayer(using: firstLease) { playerView in
                firstBuffer = playerView.preferredForwardBufferSeconds
            })
            XCTAssertEqual(firstBuffer, 5)

            // 同一个 Following 页面再次进入也必须产生新代次并重新应用 3 秒配置。
            let secondLease = manager.acquireLease(
                ownerID: ownerID,
                preferredForwardBufferSeconds: 3
            )
            var secondBuffer: Double?
            XCTAssertTrue(manager.withPlayer(using: secondLease) { playerView in
                secondBuffer = playerView.preferredForwardBufferSeconds
            })
            XCTAssertEqual(secondBuffer, 3)
            XCTAssertFalse(manager.isCurrent(firstLease))
            XCTAssertFalse(manager.withPlayer(using: firstLease) { _ in
                XCTFail("过期租约不得取得播放器引用")
            })
            XCTAssertTrue(manager.releaseLease(secondLease))
            XCTAssertFalse(manager.isCurrent(secondLease))
        }
    }

    func testInvalidBufferFallsBackToSafeDefault() async {
        await MainActor.run {
            let manager = VideoPlayerManager()
            let lease = manager.acquireLease(
                ownerID: UUID(),
                preferredForwardBufferSeconds: .nan
            )

            var configuredBuffer: Double?
            XCTAssertTrue(manager.withPlayer(using: lease) { playerView in
                configuredBuffer = playerView.preferredForwardBufferSeconds
            })
            XCTAssertEqual(configuredBuffer, 30)
        }
    }
}
