import Foundation
import UIKit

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

/// 收起态只负责两枚圆钮和触摸边界。
///
/// 中间的紧凑播放器不是另画的副本，而是被移动到同一行的真实迷你条，所以封面、歌名、
/// 进度、播放键与点击打开播放页都沿用 Spotify 自己的视图和手势。
/// · 圆钮命中自己的按钮；
/// · 中间那一段把命中转给真实迷你条宿主；
/// · 底带其余位置吞掉，避免穿透到已经淡出的原生标签项；
/// · 底带之外返回 nil，页面照常滚动。
@MainActor
final class TabBarDockOverlayView: UIView {

    let homeButton = DockCircleButton(symbolName: "house.fill", identifier: "auralis-dock-home")
    let searchButton = DockCircleButton(symbolName: "magnifyingglass", identifier: "auralis-dock-search")

    var onHome: (() -> Void)?
    var onSearch: (() -> Void)?

    private weak var playerHost: UIView?
    private var playerRegion: CGRect = .zero
    private var blockingRegion: CGRect = .zero
    private(set) var isActive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        addSubview(homeButton)
        addSubview(searchButton)
        homeButton.isHidden = true
        searchButton.isHidden = true
        homeButton.alpha = 0
        searchButton.alpha = 0
        homeButton.isUserInteractionEnabled = false
        searchButton.isUserInteractionEnabled = false
        homeButton.addTarget(self, action: #selector(homeTapped), for: .touchUpInside)
        searchButton.addTarget(self, action: #selector(searchTapped), for: .touchUpInside)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    func configure(homeLabel: String, searchLabel: String) {
        homeButton.accessibilityLabel = homeLabel
        searchButton.accessibilityLabel = searchLabel
    }

    func apply(layout: DockCollapseLayout, playerHost: UIView?) {
        homeButton.frame = layout.homeButton
        searchButton.frame = layout.searchButton
        playerRegion = layout.player
        blockingRegion = layout.blockingRegion
        self.playerHost = playerHost
    }

    /// 显示/撤下圆钮；`animated` 只在已有可见圆钮时走缩放淡入淡出。
    func setActive(_ active: Bool, animated: Bool) {
        guard isActive != active else { return }
        isActive = active
        let buttons = [homeButton, searchButton]
        if active {
            isHidden = false
            alpha = 1
            if animated, !UIAccessibility.isReduceMotionEnabled {
                for button in buttons {
                    button.isHidden = false
                    button.isUserInteractionEnabled = true
                    button.alpha = 0
                    button.transform = CGAffineTransform(
                        scaleX: DockCollapseMetrics.appearScale,
                        y: DockCollapseMetrics.appearScale
                    )
                }
                UIView.animate(
                    withDuration: DockCollapseMetrics.enterDuration,
                    delay: 0,
                    usingSpringWithDamping: DockCollapseMetrics.springDamping,
                    initialSpringVelocity: DockCollapseMetrics.springVelocity,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    for button in buttons {
                        button.alpha = 1
                        button.transform = .identity
                    }
                }
            } else {
                for button in buttons {
                    button.isHidden = false
                    button.isUserInteractionEnabled = true
                    button.alpha = 1
                    button.transform = .identity
                }
            }
            return
        }

        let finish = {
            guard !self.isActive else { return }
            self.isHidden = true
            self.alpha = 0
            for button in buttons {
                button.isHidden = true
                button.isUserInteractionEnabled = false
                button.alpha = 0
                button.transform = .identity
            }
        }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            for button in buttons { button.isUserInteractionEnabled = false }
            UIView.animate(
                withDuration: DockCollapseMetrics.exitDuration,
                delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                for button in buttons {
                    button.alpha = 0
                    button.transform = CGAffineTransform(
                        scaleX: DockCollapseMetrics.appearScale,
                        y: DockCollapseMetrics.appearScale
                    )
                }
            } completion: { _ in
                finish()
            }
        } else {
            finish()
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isActive, isUserInteractionEnabled, !isHidden,
              alpha >= DockCollapseMetrics.visibleAlphaThreshold else { return nil }

        for button in [homeButton, searchButton] where !button.isHidden && button.alpha > 0 {
            let local = convert(point, to: button)
            if button.point(inside: local, with: event) {
                return button.hitTest(local, with: event) ?? button
            }
        }

        if playerRegion.contains(point), let host = playerHost, host.window != nil {
            let local = convert(point, to: host)
            if let hit = host.hitTest(local, with: event) {
                return hit
            }
            return host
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
