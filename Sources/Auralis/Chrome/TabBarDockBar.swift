import Foundation
import UIKit

/// 展开态自绘标签栏：玻璃胶囊、均分的图标按钮和跟随选中项的镜片。
/// 原生系统栏只留在视图树里当图标 / 选中 / 转发来源，画面与动画都由这一层负责。
@MainActor
final class DockExpandedBarView: UIView {

    private let glassView: UIVisualEffectView
    private let selectionLens = UIView()
    private var buttons: [DockTabButton] = []
    private var slots: [Int] = []
    private(set) var selectedSlot: Int?
    var onSelect: ((Int) -> Void)?

    private static let lensInsetX: CGFloat = 6
    private static let lensInsetY: CGFloat = 6

    override init(frame: CGRect) {
        self.glassView = GlassCapsule.makeGlassView(wantsInteractive: false).view
        super.init(frame: frame)
        clipsToBounds = false
        accessibilityIdentifier = "auralis-dock-expanded-bar"
        glassView.isUserInteractionEnabled = false
        glassView.accessibilityElementsHidden = true
        addSubview(glassView)

        selectionLens.isUserInteractionEnabled = false
        selectionLens.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        selectionLens.layer.cornerCurve = .continuous
        selectionLens.isHidden = true
        addSubview(selectionLens)
    }

    required init?(coder: NSCoder) { nil }

    func configure(items: [DockTabSnapshot], selectedSlot: Int?) {
        let newSlots = items.map(\.slot)
        if newSlots != slots {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = items.map { item in
                let button = DockTabButton(slot: item.slot)
                button.addTarget(self, action: #selector(buttonTapped(_:)), for: .touchUpInside)
                insertSubview(button, aboveSubview: selectionLens)
                return button
            }
            slots = newSlots
            setSelectedSlot(nil, animated: false)
        }
        for (button, item) in zip(buttons, items) {
            button.apply(image: item.image, title: item.title)
        }
        setSelectedSlot(selectedSlot, animated: false)
        setNeedsLayout()
    }

    func setSelectedSlot(_ slot: Int?, animated: Bool) {
        let changed = selectedSlot != slot
        selectedSlot = slot
        for button in buttons {
            button.setChosen(button.slot == slot, animated: animated && changed)
        }
        setNeedsLayout()
        if animated, changed, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: DockCollapseMetrics.pressDuration,
                delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.layoutLens()
            }
        } else {
            layoutLens()
        }
    }

    func itemCenter(ordinal: Int) -> CGPoint? {
        guard ordinal >= 0, ordinal < buttons.count else { return nil }
        let center = buttons[ordinal].center
        return CGPoint(x: frame.minX + center.x, y: frame.minY + center.y)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
        glassView.layer.cornerRadius = bounds.height / 2
        glassView.layer.cornerCurve = .continuous
        guard !buttons.isEmpty else {
            selectionLens.isHidden = true
            return
        }
        let itemWidth = bounds.width / CGFloat(buttons.count)
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(
                x: itemWidth * CGFloat(index),
                y: 0,
                width: itemWidth,
                height: bounds.height
            )
        }
        layoutLens()
    }

    private func layoutLens() {
        guard let selectedSlot, let index = slots.firstIndex(of: selectedSlot),
              index < buttons.count, buttons[index].frame.width > 0 else {
            selectionLens.isHidden = true
            return
        }
        selectionLens.isHidden = false
        let slotFrame = buttons[index].frame
        selectionLens.frame = CGRect(
            x: slotFrame.minX + Self.lensInsetX,
            y: Self.lensInsetY,
            width: max(0, slotFrame.width - Self.lensInsetX * 2),
            height: max(0, bounds.height - Self.lensInsetY * 2)
        )
        selectionLens.layer.cornerRadius = selectionLens.bounds.height / 2
    }

    @objc private func buttonTapped(_ sender: DockTabButton) {
        onSelect?(sender.slot)
    }
}

/// 展开栏里的一颗可点图标；按下缩放只作用在自绘层，松手后把槽位交给转发路径。
@MainActor
final class DockTabButton: UIControl {

    let slot: Int
    private let imageView = UIImageView()
    private var chosen = false

    init(slot: Int) {
        self.slot = slot
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "auralis-dock-tab-\(slot)"
        imageView.contentMode = .center
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        refreshTint()
    }

    required init?(coder: NSCoder) { nil }

    func apply(image: UIImage?, title: String?) {
        imageView.image = image
        accessibilityLabel = title?.isEmpty == false ? title : "Tab"
    }

    func setChosen(_ chosen: Bool, animated: Bool) {
        guard self.chosen != chosen else { return }
        self.chosen = chosen
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(
                with: imageView,
                duration: DockCollapseMetrics.pressDuration,
                options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]
            ) {
                self.refreshTint()
            }
        } else {
            refreshTint()
        }
    }

    private func refreshTint() {
        imageView.tintColor = chosen ? .systemBlue : UIColor.white.withAlphaComponent(0.92)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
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
