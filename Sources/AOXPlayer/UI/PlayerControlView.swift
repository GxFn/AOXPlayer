import UIKit
import SnapKit

// MARK: - Player Control View

/// 播放器控制条（进度条、播放/暂停、时间）
public final class PlayerControlView: UIView {

    public let playButton = UIButton(type: .system)
    public let progressSlider = UISlider()
    public let currentTimeLabel = UILabel()
    public let durationLabel = UILabel()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        backgroundColor = UIColor.black.withAlphaComponent(0.3)

        playButton.tintColor = .white
        playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)

        progressSlider.minimumTrackTintColor = PlayerTheme.tintColor
        progressSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        // 使用小圆点替代默认的巨大 thumb
        let thumbSize: CGFloat = 12
        let thumbImage = Self.circleImage(size: thumbSize, color: PlayerTheme.tintColor)
        progressSlider.setThumbImage(thumbImage, for: .normal)
        progressSlider.setThumbImage(thumbImage, for: .highlighted)

        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        currentTimeLabel.textColor = .white
        currentTimeLabel.text = "00:00"

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        durationLabel.textColor = .white
        durationLabel.text = "00:00"

        addSubview(playButton)
        addSubview(currentTimeLabel)
        addSubview(progressSlider)
        addSubview(durationLabel)

        playButton.snp.makeConstraints { make in
            make.left.equalToSuperview().offset(12)
            make.centerY.equalToSuperview()
            make.size.equalTo(CGSize(width: 32, height: 32))
        }

        currentTimeLabel.snp.makeConstraints { make in
            make.left.equalTo(playButton.snp.right).offset(8)
            make.centerY.equalToSuperview()
        }

        durationLabel.snp.makeConstraints { make in
            make.right.equalToSuperview().offset(-12)
            make.centerY.equalToSuperview()
        }

        progressSlider.snp.makeConstraints { make in
            make.left.equalTo(currentTimeLabel.snp.right).offset(8)
            make.right.equalTo(durationLabel.snp.left).offset(-8)
            make.centerY.equalToSuperview()
        }
    }

    public func updatePlayButton(isPlaying: Bool) {
        let imageName = isPlaying ? "pause.fill" : "play.fill"
        playButton.setImage(UIImage(systemName: imageName), for: .normal)
    }

    // MARK: - Helpers

    private static func circleImage(size: CGFloat, color: UIColor) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return renderer.image { ctx in
            color.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: size, height: size))
        }
    }
}
