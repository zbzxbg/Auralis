import Foundation
import UIKit

/// 收起动画的起点（窗口坐标）：Home / 搜索来自展开态标签栏的格子中心，
/// 紧凑播放器来自原生迷你条的当前位置。展开时反向飞回这里。
struct DockCollapseTransition {
    let homeOrigin: CGPoint
    let searchOrigin: CGPoint
    let playerOrigin: CGRect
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

/// 紧凑播放器封面的小缓存（线程安全：下载回调在后台写入，UI 在主线程读取）。
private final class DockArtworkStore {
    static let shared = DockArtworkStore()
    let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = DockCollapseMetrics.artworkCacheLimit
        return cache
    }()
}

/// 收起态中间的紧凑播放器：封面、歌名/艺人、播放暂停。
///
/// 字号、封面与播放键都按 `DockCollapseMetrics` 的常规尺寸排版，不跟随原生迷你条的等比缩放；
/// 高度由布局给定，与两端圆钮相同。它只读播放器与 Now Playing 的快照，不接管播放管线：
/// 播放暂停转发给既有的 `WordByWordPlaybackControl`，整条点击交给原生迷你条自己的 tap 处理。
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
        isAccessibilityElement = false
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

/// 收起态只负责两枚圆钮、自绘紧凑播放器和触摸边界。
///
/// 中间的紧凑播放器按常规字号排版，不读取原生迷你条的内容；原生迷你条在收起期间
/// 由 `MiniBarGlassPlate.setDockHidden(true)` 暂时透明，仅作打开播放页时的点击来源。
/// · 圆钮命中自己的按钮，播放键命中 `DockCompactPlayerView` 里的播放按钮；
/// · 底带其余位置吞掉，避免穿透到已经淡出的原生标签项；
/// · 底带之外返回 nil，页面照常滚动。
@MainActor
final class TabBarDockOverlayView: UIView {

    let homeButton = DockCircleButton(symbolName: "house.fill", identifier: "auralis-dock-home")
    let searchButton = DockCircleButton(symbolName: "magnifyingglass", identifier: "auralis-dock-search")
    let playerView = DockCompactPlayerView()

    var onHome: (() -> Void)?
    var onSearch: (() -> Void)?

    private var blockingRegion: CGRect = .zero
    private(set) var isActive = false
    private var collapseTransition: DockCollapseTransition?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        addSubview(homeButton)
        addSubview(searchButton)
        addSubview(playerView)
        for control in [homeButton, searchButton, playerView] as [UIView] {
            control.isHidden = true
            control.alpha = 0
            control.isUserInteractionEnabled = false
        }
        homeButton.addTarget(self, action: #selector(homeTapped), for: .touchUpInside)
        searchButton.addTarget(self, action: #selector(searchTapped), for: .touchUpInside)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    func configure(homeLabel: String, searchLabel: String) {
        homeButton.accessibilityLabel = homeLabel
        searchButton.accessibilityLabel = searchLabel
    }

    func apply(layout: DockCollapseLayout) {
        homeButton.frame = layout.homeButton
        playerView.frame = layout.player
        searchButton.frame = layout.searchButton
        blockingRegion = layout.blockingRegion
    }

    /// 显示/撤下收起态控件。动画用 FLIP：控件先摆到展开态里对应的位置（缩放后的
    /// 源几何）再弹到最终位置；展开时按原路飞回去。开启「减少动态效果」时只做透明度淡入淡出。
    func setActive(_ active: Bool, animated: Bool, transition: DockCollapseTransition? = nil) {
        guard isActive != active else { return }
        isActive = active
        let controls = [homeButton, searchButton, playerView] as [UIView]
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if active {
            if let transition { collapseTransition = transition }
            if animated {
                for control in controls { control.layer.removeAllAnimations() }
            }
            isHidden = false
            alpha = DockCollapseMetrics.visibleAlpha
            if animated, !reduceMotion {
                for control in controls {
                    control.isHidden = false
                    control.isUserInteractionEnabled = true
                    control.alpha = .zero
                }
                homeButton.transform = originTransform(
                    from: collapseTransition?.homeOrigin,
                    for: homeButton,
                    scale: DockCollapseMetrics.originScale
                )
                searchButton.transform = originTransform(
                    from: collapseTransition?.searchOrigin,
                    for: searchButton,
                    scale: DockCollapseMetrics.originScale
                )
                playerView.transform = playerOriginTransform(collapseTransition?.playerOrigin)
                UIView.animate(
                    withDuration: DockCollapseMetrics.enterDuration,
                    delay: .zero,
                    usingSpringWithDamping: DockCollapseMetrics.springDamping,
                    initialSpringVelocity: DockCollapseMetrics.springVelocity,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    for control in controls {
                        control.alpha = DockCollapseMetrics.visibleAlpha
                        control.transform = .identity
                    }
                }
            } else if animated {
                // 减少动态效果：不缩放、不位移，只把新旧两套控件交叉淡化。
                for control in controls {
                    control.isHidden = false
                    control.isUserInteractionEnabled = true
                    control.alpha = .zero
                    control.transform = .identity
                }
                UIView.animate(
                    withDuration: DockCollapseMetrics.fadeDuration,
                    delay: .zero,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    for control in controls {
                        control.alpha = DockCollapseMetrics.visibleAlpha
                    }
                }
            } else {
                for control in controls {
                    control.isHidden = false
                    control.alpha = DockCollapseMetrics.visibleAlpha
                    control.transform = .identity
                }
                homeButton.isUserInteractionEnabled = true
                searchButton.isUserInteractionEnabled = true
                playerView.isUserInteractionEnabled = true
            }
            return
        }

        let finish = {
            guard !self.isActive else { return }
            self.isHidden = true
            self.alpha = .zero
            for control in controls {
                control.layer.removeAllAnimations()
                control.isHidden = true
                control.isUserInteractionEnabled = false
                control.alpha = .zero
                control.transform = .identity
            }
        }
        if animated {
            for control in controls { control.layer.removeAllAnimations() }
            for control in controls { control.isUserInteractionEnabled = false }
            if reduceMotion {
                UIView.animate(
                    withDuration: DockCollapseMetrics.fadeDuration,
                    delay: .zero,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    for control in controls {
                        control.alpha = .zero
                    }
                } completion: { _ in
                    finish()
                }
            } else {
                let transition = collapseTransition
                UIView.animate(
                    withDuration: DockCollapseMetrics.exitDuration,
                    delay: .zero,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.homeButton.alpha = .zero
                    self.homeButton.transform = self.originTransform(
                        from: transition?.homeOrigin,
                        for: self.homeButton,
                        scale: DockCollapseMetrics.originScale
                    )
                    self.searchButton.alpha = .zero
                    self.searchButton.transform = self.originTransform(
                        from: transition?.searchOrigin,
                        for: self.searchButton,
                        scale: DockCollapseMetrics.originScale
                    )
                    self.playerView.alpha = .zero
                    self.playerView.transform = self.playerOriginTransform(
                        transition?.playerOrigin
                    )
                } completion: { _ in
                    finish()
                }
            }
        } else {
            finish()
        }
    }

    /// 绕控件自身最终位置缩放，再把中心移到展开态里的源位置。
    private func originTransform(
        from origin: CGPoint?,
        for control: UIView,
        scale: CGFloat
    ) -> CGAffineTransform {
        guard let origin else {
            return CGAffineTransform(scaleX: scale, y: scale)
        }
        return CGAffineTransform(
            translationX: origin.x - control.center.x,
            y: origin.y - control.center.y
        ).scaledBy(x: scale, y: scale)
    }

    /// 紧凑播放器从原生迷你条的矩形缩放到最终的大小与位置。
    private func playerOriginTransform(_ origin: CGRect?) -> CGAffineTransform {
        let finalBounds = playerView.bounds
        guard let origin,
              !origin.isEmpty,
              !finalBounds.isEmpty else {
            return CGAffineTransform(
                scaleX: DockCollapseMetrics.appearScale,
                y: DockCollapseMetrics.playerExitScale
            )
        }
        let scaleX = max(
            origin.width / finalBounds.width,
            DockCollapseMetrics.minimumPlayerOriginScale
        )
        let scaleY = max(
            origin.height / finalBounds.height,
            DockCollapseMetrics.minimumPlayerOriginScale
        )
        return CGAffineTransform(
            translationX: origin.midX - playerView.center.x,
            y: origin.midY - playerView.center.y
        ).scaledBy(x: scaleX, y: scaleY)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isActive, isUserInteractionEnabled, !isHidden,
              alpha >= DockCollapseMetrics.visibleAlphaThreshold else { return nil }

        for button in [homeButton, searchButton] where !button.isHidden && button.isUserInteractionEnabled {
            let local = convert(point, to: button)
            if button.point(inside: local, with: event) {
                return button.hitTest(local, with: event) ?? button
            }
        }

        if !playerView.isHidden, playerView.isUserInteractionEnabled {
            let local = convert(point, to: playerView)
            if playerView.point(inside: local, with: event),
               let hit = playerView.hitTest(local, with: event) {
                return hit
            }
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
