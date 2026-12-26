import Foundation
import UIKit

/// 紧凑播放器封面的小缓存（线程安全：下载回调在后台写入，UI 在主线程读取）。
private final class DockArtworkStore {
    static let shared = DockArtworkStore()
    let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = DockCollapseMetrics.artworkCacheLimit
        return cache
    }()
}

/// 收起态两端的圆形玻璃按钮。
@MainActor
final class DockCircleButton: UIControl {

    private let glassView: UIVisualEffectView
    private let iconView: UIImageView

    init(symbolName: String, identifier: String) {
        let glass = GlassCapsule.makeGlassView(wantsInteractive: true)
        self.glassView = glass.view
        let configuration = UIImage.SymbolConfiguration(
            pointSize: DockCollapseMetrics.iconPointSize,
            weight: .semibold
        )
        self.iconView = UIImageView(image: UIImage(systemName: symbolName, withConfiguration: configuration))
        super.init(frame: .zero)

        clipsToBounds = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = identifier

        glassView.isUserInteractionEnabled = false
        glassView.accessibilityElementsHidden = true
        addSubview(glassView)

        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        iconView.tintColor = .white
        addSubview(iconView)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
        glassView.layer.cornerRadius = bounds.height / 2
        glassView.layer.cornerCurve = .continuous
        iconView.frame = bounds
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let target = isHighlighted
                ? CGAffineTransform(scaleX: DockCollapseMetrics.pressScale, y: DockCollapseMetrics.pressScale)
                : .identity
            if UIAccessibility.isReduceMotionEnabled {
                transform = target
            } else {
                UIView.animate(
                    withDuration: DockCollapseMetrics.pressDuration,
                    delay: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.transform = target
                }
            }
        }
    }
}

/// 收起态中间的紧凑播放器：封面、歌名/艺人、播放暂停。
///
/// 它只读播放器与 Now Playing 的快照，不接管播放管线：播放暂停转发给既有的
/// `WordByWordPlaybackControl`，整条点击交给原生迷你条自己的 tap 处理。
@MainActor
final class DockCompactPlayerView: UIControl {

    private let glassView: UIVisualEffectView
    private let artworkView = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()
    private let playButton = UIButton(type: .custom)

    private var artworkURL: URL?
    private var artworkTask: URLSessionDataTask?
    private(set) var isPlaying = false

    var onOpen: (() -> Void)?
    var onPlayPause: (() -> Void)?

    override init(frame: CGRect) {
        self.glassView = GlassCapsule.makeGlassView(wantsInteractive: false).view
        super.init(frame: frame)

        clipsToBounds = false
        accessibilityIdentifier = "auralis-dock-compact-player"

        glassView.isUserInteractionEnabled = false
        glassView.clipsToBounds = true
        glassView.accessibilityElementsHidden = true
        addSubview(glassView)

        artworkView.clipsToBounds = true
        artworkView.layer.cornerRadius = DockCollapseMetrics.artworkCorner
        artworkView.layer.cornerCurve = .continuous
        artworkView.isUserInteractionEnabled = false
        addSubview(artworkView)

        titleLabel.font = .systemFont(ofSize: DockCollapseMetrics.titleSize, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isUserInteractionEnabled = false
        addSubview(titleLabel)

        artistLabel.font = .systemFont(ofSize: DockCollapseMetrics.artistSize, weight: .regular)
        artistLabel.textColor = UIColor.white.withAlphaComponent(0.66)
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.isUserInteractionEnabled = false
        addSubview(artistLabel)

        playButton.tintColor = .white
        playButton.isAccessibilityElement = true
        playButton.accessibilityTraits = .button
        playButton.accessibilityIdentifier = "auralis-dock-play"
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        addSubview(playButton)

        addTarget(self, action: #selector(openTapped), for: .touchUpInside)
        showArtworkPlaceholder()
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        title: String,
        artist: String,
        artworkURL: URL?,
        isPlaying: Bool,
        playLabel: String,
        pauseLabel: String
    ) {
        if titleLabel.text != title { titleLabel.text = title }
        if artistLabel.text != artist { artistLabel.text = artist }
        accessibilityLabel = artist.isEmpty ? title : "\(title) — \(artist)"

        setPlaying(isPlaying, playLabel: playLabel, pauseLabel: pauseLabel)

        guard artworkURL != self.artworkURL else { return }
        self.artworkURL = artworkURL
        artworkTask?.cancel()
        artworkTask = nil
        guard let artworkURL else {
            showArtworkPlaceholder()
            return
        }
        if let cached = DockArtworkStore.shared.cache.object(forKey: artworkURL as NSURL) {
            showArtwork(cached)
            return
        }
        showArtworkPlaceholder()
        let task = URLSession.shared.dataTask(with: artworkURL) { [weak self] data, _, _ in
            guard let data, data.count <= DockCollapseMetrics.artworkResponseLimit,
                  let image = UIImage(data: data) else { return }
            DockArtworkStore.shared.cache.setObject(image, forKey: artworkURL as NSURL)
            onMainThreadSync {
                guard let self, self.artworkURL == artworkURL else { return }
                self.showArtwork(image)
            }
        }
        artworkTask = task
        task.resume()
    }

    func setPlaying(_ isPlaying: Bool, playLabel: String, pauseLabel: String) {
        self.isPlaying = isPlaying
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        let configuration = UIImage.SymbolConfiguration(
            pointSize: DockCollapseMetrics.iconPointSize - 4,
            weight: .semibold
        )
        playButton.setImage(UIImage(systemName: symbol, withConfiguration: configuration), for: .normal)
        playButton.accessibilityLabel = isPlaying ? pauseLabel : playLabel
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
        glassView.layer.cornerRadius = bounds.height / 2
        glassView.layer.cornerCurve = .continuous

        let dense = bounds.width < DockCollapseMetrics.densePlayerWidth
        let padding = dense
            ? DockCollapseMetrics.playerPaddingDense
            : DockCollapseMetrics.playerPaddingRegular
        let artworkSide = dense
            ? DockCollapseMetrics.playerArtworkDense
            : DockCollapseMetrics.playerArtworkRegular
        let gap = dense ? DockCollapseMetrics.playerGapDense : DockCollapseMetrics.playerGapRegular
        let playSide = DockCollapseMetrics.playerPlaySide

        artworkView.frame = CGRect(
            x: padding,
            y: (bounds.height - artworkSide) / 2,
            width: artworkSide,
            height: artworkSide
        )
        playButton.frame = CGRect(
            x: bounds.width - padding - playSide,
            y: (bounds.height - playSide) / 2,
            width: playSide,
            height: playSide
        )

        let textX = artworkView.frame.maxX + gap
        let textWidth = max(CGFloat.zero, playButton.frame.minX - gap - textX)
        if dense {
            artistLabel.isHidden = true
            titleLabel.numberOfLines = 1
            titleLabel.frame = CGRect(
                x: textX,
                y: (bounds.height - DockCollapseMetrics.titleHeight) / 2,
                width: textWidth,
                height: DockCollapseMetrics.titleHeight
            )
        } else {
            artistLabel.isHidden = false
            let total = DockCollapseMetrics.titleHeight
                + DockCollapseMetrics.textSpacing
                + DockCollapseMetrics.artistHeight
            let top = (bounds.height - total) / 2
            titleLabel.numberOfLines = 1
            titleLabel.frame = CGRect(
                x: textX,
                y: top,
                width: textWidth,
                height: DockCollapseMetrics.titleHeight
            )
            artistLabel.frame = CGRect(
                x: textX,
                y: top + DockCollapseMetrics.titleHeight + DockCollapseMetrics.textSpacing,
                width: textWidth,
                height: DockCollapseMetrics.artistHeight
            )
        }
    }

    private func showArtworkPlaceholder() {
        artworkView.contentMode = .center
        artworkView.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        artworkView.tintColor = UIColor.white.withAlphaComponent(0.72)
        let configuration = UIImage.SymbolConfiguration(
            pointSize: DockCollapseMetrics.placeholderPointSize,
            weight: .medium
        )
        artworkView.image = UIImage(systemName: "music.note", withConfiguration: configuration)
    }

    private func showArtwork(_ image: UIImage) {
        artworkView.backgroundColor = .clear
        artworkView.contentMode = .scaleAspectFill
        artworkView.tintColor = nil
        artworkView.image = image
    }

    @objc private func playTapped() {
        onPlayPause?()
    }

    @objc private func openTapped() {
        onOpen?()
    }
}

/// 收起态整体：两枚圆钮 + 紧凑迷你条。
///
/// 铺满整个窗口但只在底部那一条带里接管触摸：
/// · 命中圆钮 / 迷你条 / 播放键 ⇒ 各自处理；
/// · 落在底带其余位置（含三段之间的缝）⇒ 返回 overlay 自身吞掉，不能穿透到下面的隐形标签项；
/// · 底带之外一律返回 nil，页面照常滚动与点击。
@MainActor
final class TabBarDockCollapsedView: UIView {

    let homeButton = DockCircleButton(symbolName: "house.fill", identifier: "auralis-dock-home")
    let searchButton = DockCircleButton(symbolName: "magnifyingglass", identifier: "auralis-dock-search")
    let playerView = DockCompactPlayerView()

    var onHome: (() -> Void)?
    var onSearch: (() -> Void)?

    private var blockingRegion: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        addSubview(playerView)
        addSubview(homeButton)
        addSubview(searchButton)

        homeButton.addTarget(self, action: #selector(homeTapped), for: .touchUpInside)
        searchButton.addTarget(self, action: #selector(searchTapped), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { nil }

    func apply(layout: DockCollapseLayout) {
        homeButton.frame = layout.homeButton
        playerView.frame = layout.player
        searchButton.frame = layout.searchButton
        blockingRegion = layout.blockingRegion
        setNeedsLayout()
    }

    func configureButtons(homeLabel: String, searchLabel: String) {
        homeButton.accessibilityLabel = homeLabel
        searchButton.accessibilityLabel = searchLabel
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden,
              alpha >= DockCollapseMetrics.visibleAlphaThreshold else { return nil }
        if let hit = super.hitTest(point, with: event), hit !== self {
            return hit
        }
        return blockingRegion.contains(point) ? self : nil
    }

    @objc private func homeTapped() {
        onHome?()
    }

    @objc private func searchTapped() {
        onSearch?()
    }
}
