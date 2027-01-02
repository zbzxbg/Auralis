import Foundation
import QuartzCore
import UIKit

/// The editorial hero and ambient field layered over Spotify's stock Home feed.
///
/// The feed keeps its own data source and recycling; this layer only reserves room
/// for a featured card at the top by extending the scroll view's top content inset.
/// The hero is pinned in page coordinates and translated by the scroll offset, so it
/// behaves like part of the feed without being a foreign cell inside Spotify's
/// collection view. Everything is reversible: turning the option off removes the
/// view and restores the original inset, heading fonts and first responder state.
@MainActor
enum HomeEditorial {

    private static weak var attachedPage: UIView?
    private static weak var scrollView: UIScrollView?
    private static weak var overlay: HomeEditorialOverlayView?
    private static weak var primaryTile: UIView?
    private static var baseInsetTop: CGFloat = 0
    private static var appliedDelta: CGFloat = 0
    private static var anchoredY: CGFloat?
    private static var lastSignature = ""
    private static var lastHeadingScan: CFTimeInterval = 0
    private static var headingFonts: [ObjectIdentifier: (label: UILabel, font: UIFont, alpha: CGFloat)] = [:]
    private static let headingLabels = NSHashTable<UILabel>.weakObjects()
    private static var didLog = false

    // MARK: - Entry

    static func apply(to page: UIView) {
        guard UserDefaults.homeEditorial else {
            teardown()
            return
        }
        guard page.bounds.width > 1, page.bounds.height > 1 else { return }
        if let old = attachedPage, old !== page {
            teardown()
        }
        attachedPage = page

        guard let scroll = mainFeedScroll(in: page) else { return }
        let allTiles = shortcutTiles(in: scroll, page: page)
        let header = findHomeHeader(in: page)
        guard header != nil || !allTiles.isEmpty else { return }
        let headerBottom = header.map { $0.convert($0.bounds, to: page).maxY } ?? 0

        if scrollView !== scroll {
            detachFromScroll()
            scrollView = scroll
            baseInsetTop = scroll.contentInset.top
            appliedDelta = AMHomeEditorial.heroHeight + AMHomeEditorial.heroGap
            let wasAtTop = scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 2
            let oldOffset = scroll.contentOffset.y
            scroll.contentInset.top = baseInsetTop + appliedDelta
            if wasAtTop {
                scroll.contentOffset.y = -scroll.adjustedContentInset.top
            } else {
                scroll.contentOffset.y = oldOffset - appliedDelta
            }
        } else if abs(scroll.contentInset.top - (baseInsetTop + appliedDelta)) > 0.5 {
            // Spotify sometimes rewrites the inset after a refresh. Only repair the
            // top component; bottom insets belong to the mini player/tab bar.
            scroll.contentInset.top = baseInsetTop + appliedDelta
        }

        let visibleTiles = allTiles.filter {
            $0.frame.height > 30 && $0.frame.width > 100 && $0.frame.minY > headerBottom - 20
        }
        let anchorY: CGFloat
        if let anchoredY {
            anchorY = anchoredY
        } else if let first = visibleTiles.first {
            anchorY = first.frame.minY
            anchoredY = anchorY
        } else {
            anchorY = headerBottom + 14
            anchoredY = anchorY
        }
        let overlayFrame = CGRect(
            x: 0,
            y: 0,
            width: page.bounds.width,
            height: anchorY + AMHomeEditorial.heroHeight + AMHomeEditorial.heroHalo
        )
        let hero: HomeEditorialOverlayView
        if let existing = overlay, existing.superview === page {
            hero = existing
            if hero.anchorY != anchorY { hero.anchorY = anchorY }
            if hero.frame != overlayFrame { hero.frame = overlayFrame }
        } else {
            let fresh = HomeEditorialOverlayView(frame: overlayFrame)
            fresh.anchorY = anchorY
            placeOverlay(fresh, in: page, scroll: scroll, header: header)
            overlay = fresh
            hero = fresh
        }

        let firstTile = visibleTiles.first?.view
        primaryTile = firstTile
        let primaryImage = firstTile.flatMap { image(in: $0) }
        let primaryTitle = firstTile.flatMap { label(in: $0) }
            ?? "home_top_picks_fallback_title".localized
        let secondTile = visibleTiles.dropFirst().first?.view
        let secondaryImage = secondTile.flatMap { image(in: $0) }
        let secondaryTitle = secondTile.flatMap { label(in: $0) } ?? ""
        let signature = [
            primaryTitle,
            secondaryTitle,
            primaryImage.map { String(ObjectIdentifier($0).hashValue) } ?? "nil",
            secondaryImage.map { String(ObjectIdentifier($0).hashValue) } ?? "nil",
            "\(Int(overlayFrame.width))x\(Int(overlayFrame.height))",
        ].joined(separator: "|")
        if signature != lastSignature {
            lastSignature = signature
            let action = primaryTile.flatMap {
                NowPlayingIOS27.tapAction(for: $0, label: "home top picks")
            }
            hero.configure(
                primaryImage: primaryImage,
                primaryTitle: primaryTitle,
                secondaryImage: secondaryImage,
                secondaryTitle: secondaryTitle,
                onActivate: action
            )
        }

        let restOffset = -scroll.adjustedContentInset.top
        let travel = max(0, scroll.contentOffset.y - restOffset)
        hero.setScrollTravel(travel)

        let now = CACurrentMediaTime()
        if now - lastHeadingScan >= 0.5 {
            lastHeadingScan = now
            styleSectionHeadings(in: scroll, page: page, header: header, overlay: hero)
        }

        if !didLog {
            didLog = true
            writeDetailedLog(
                "[HomeEditorial] attached — hero y=\(Int(anchorY))"
                    + " \(Int(overlayFrame.width))×\(Int(overlayFrame.height)),"
                    + " tiles=\(allTiles.count), inset=\(Int(scroll.contentInset.top))"
            )
        }
    }

    /// Restores every mutation. Safe to call repeatedly.
    static func teardown() {
        overlay?.removeFromSuperview()
        overlay = nil
        primaryTile = nil
        anchoredY = nil
        lastSignature = ""
        lastHeadingScan = 0
        detachFromScroll()
        restoreSectionHeadings()
        attachedPage = nil
        didLog = false
    }

    private static func detachFromScroll() {
        if let scroll = scrollView, appliedDelta > 0 {
            let restored = max(0, scroll.contentInset.top - appliedDelta)
            if abs(scroll.contentInset.top - restored) > 0.5 {
                scroll.contentInset.top = restored
            }
        }
        scrollView = nil
        appliedDelta = 0
        baseInsetTop = 0
        anchoredY = nil
    }

    // MARK: - View lookup

    private static func findHomeHeader(in page: UIView) -> UIView? {
        if let header = auralisFindView(page, classNameContains: "HomeHeaderView") {
            return header
        }
        return nil
    }

    private static func mainFeedScroll(in page: UIView) -> UIScrollView? {
        var best: UIScrollView?
        var bestArea: CGFloat = 0
        var queue: [UIView] = [page]
        var visited = 0
        while !queue.isEmpty, visited < 1800 {
            let view = queue.removeFirst()
            visited += 1
            if let scroll = view as? UIScrollView, !(scroll is UITextView),
               scroll.bounds.width >= page.bounds.width * 0.78,
               scroll.bounds.height >= page.bounds.height * 0.45,
               scroll.isScrollEnabled,
               !scroll.isHidden, scroll.alpha > 0.05,
               scroll.window != nil {
                let area = scroll.bounds.width * scroll.bounds.height
                if area > bestArea {
                    bestArea = area
                    best = scroll
                }
            }
            queue.append(contentsOf: view.subviews)
        }
        return best
    }

    private static func shortcutTiles(in scroll: UIScrollView, page: UIView) -> [(frame: CGRect, view: UIView)] {
        var result: [(frame: CGRect, view: UIView)] = []
        var queue: [UIView] = [scroll]
        var visited = 0
        while !queue.isEmpty, visited < 4200 {
            let view = queue.removeFirst()
            visited += 1
            if view.accessibilityIdentifier == "Shortcut.Card.Home",
               !view.isHidden, view.alpha > 0.05, view.window != nil {
                let rect = view.convert(view.bounds, to: page)
                if rect.width > 1, rect.height > 1 {
                    result.append((frame: rect, view: view))
                }
            }
            queue.append(contentsOf: view.subviews)
        }
        return result.sorted {
            if abs($0.0.minY - $1.0.minY) < 4 { return $0.0.minX < $1.0.minX }
            return $0.0.minY < $1.0.minY
        }
    }

    private static func image(in tile: UIView) -> UIImage? {
        let holder = auralisFindView(tile, identifier: "Encore.ImageView")
        if let image = holder?.subviews.compactMap({ ($0 as? UIImageView)?.image }).first(where: { $0.size.width >= 24 }) {
            return image
        }
        var queue: [UIView] = [tile]
        var visited = 0
        while !queue.isEmpty, visited < 160 {
            let view = queue.removeFirst()
            visited += 1
            if let imageView = view as? UIImageView, let image = imageView.image,
               image.size.width >= 24 { return image }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    private static func label(in tile: UIView) -> String? {
        var queue: [UIView] = [tile]
        var visited = 0
        while !queue.isEmpty, visited < 160 {
            let view = queue.removeFirst()
            visited += 1
            if let label = view as? UILabel, let text = label.text,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            queue.append(contentsOf: view.subviews)
        }
        let fallback = tile.accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback?.isEmpty == false ? fallback : nil
    }

    private static func directChild(containing view: UIView, in root: UIView) -> UIView? {
        var current: UIView? = view
        var depth = 0
        while let node = current, node !== root, depth < 30 {
            if node.superview === root { return node }
            current = node.superview
            depth += 1
        }
        return nil
    }

    private static func placeOverlay(
        _ hero: UIView,
        in page: UIView,
        scroll: UIScrollView,
        header: UIView?
    ) {
        if let scrollTop = directChild(containing: scroll, in: page) {
            page.insertSubview(hero, aboveSubview: scrollTop)
        } else {
            page.addSubview(hero)
        }
        if let header, let headerTop = directChild(containing: header, in: page), headerTop !== hero {
            page.bringSubviewToFront(headerTop)
        }
    }

    // MARK: - Calmer section headings

    private static func styleSectionHeadings(
        in scroll: UIScrollView,
        page: UIView,
        header: UIView?,
        overlay: UIView
    ) {
        let font = AuralisFontCenter.font(size: AMHomeEditorial.sectionTitleSize, weight: .semibold)
        var queue: [UIView] = [scroll]
        var visited = 0
        while !queue.isEmpty, visited < 3600 {
            let view = queue.removeFirst()
            visited += 1
            if let label = view as? UILabel,
               let text = label.text, !text.isEmpty,
               !view.isDescendant(of: overlay),
               header.map({ !view.isDescendant(of: $0) }) ?? true,
               label.alpha > 0.05,
               let current = label.font,
               current.pointSize >= AMHomeEditorial.calmTitleFloor,
               current.pointSize <= AMHomeEditorial.calmTitleCeiling,
               !isInsideShortcutTile(view) {
                let key = ObjectIdentifier(label)
                if headingFonts[key] == nil {
                    headingLabels.add(label)
                    headingFonts[key] = (label, current, label.alpha)
                }
                if label.font.pointSize > AMHomeEditorial.sectionTitleSize + 0.5 {
                    label.font = font
                }
                if abs(label.alpha - AMHomeEditorial.headerDimAlpha) > 0.02 {
                    label.alpha = AMHomeEditorial.headerDimAlpha
                }
            }
            queue.append(contentsOf: view.subviews)
        }
    }

    private static func isInsideShortcutTile(_ view: UIView) -> Bool {
        var node: UIView? = view
        var depth = 0
        while let current = node, depth < 16 {
            if current.accessibilityIdentifier == "Shortcut.Card.Home" { return true }
            node = current.superview
            depth += 1
        }
        return false
    }

    private static func restoreSectionHeadings() {
        for entry in headingFonts.values {
            entry.label.font = entry.font
            entry.label.alpha = entry.alpha
        }
        headingFonts.removeAll()
        headingLabels.removeAllObjects()
    }
}

/// The floating card + ambient wash. It only hit-tests the card, never the feed.
@MainActor
final class HomeEditorialOverlayView: UIView {

    var anchorY: CGFloat = 0
    private let ambientLayer = CAGradientLayer()
    private let glowLayer = CAGradientLayer()
    private let card = HomeEditorialCardControl()
    private var palette = AmbientPalette(
        primary: AmbientPalette.warmFallback,
        secondary: AmbientPalette.coolFallback,
        tertiary: AmbientPalette.warmFallback
    )
    private var scrollTravel: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        isAccessibilityElement = false

        ambientLayer.startPoint = CGPoint(x: 0.15, y: 0)
        ambientLayer.endPoint = CGPoint(x: 0.85, y: 1)
        ambientLayer.colors = [
            AmbientPalette.warmFallback.withAlphaComponent(0.75).cgColor,
            AmbientPalette.coolFallback.withAlphaComponent(0.32).cgColor,
            UIColor.clear.cgColor,
        ]
        ambientLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 0.42), NSNumber(value: 1.0)]
        layer.addSublayer(ambientLayer)

        glowLayer.type = .radial
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        glowLayer.endPoint = CGPoint(x: 1, y: 1)
        glowLayer.colors = [
            UIColor.white.withAlphaComponent(0.16).cgColor,
            UIColor.clear.cgColor,
        ]
        glowLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 1.0)]
        layer.addSublayer(glowLayer)

        addSubview(card)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        primaryImage: UIImage?,
        primaryTitle: String,
        secondaryImage: UIImage?,
        secondaryTitle: String,
        onActivate: (() -> Void)?
    ) {
        if let primaryImage {
            palette = AmbientPalette.make(from: primaryImage)
        }
        ambientLayer.colors = [
            palette.primary.withAlphaComponent(0.86).cgColor,
            palette.secondary.withAlphaComponent(0.58).cgColor,
            palette.tertiary.withAlphaComponent(0.18).cgColor,
            UIColor.clear.cgColor,
        ]
        ambientLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: 0.30),
            NSNumber(value: 0.64),
            NSNumber(value: 1.0),
        ]
        glowLayer.colors = [
            palette.secondary.withAlphaComponent(0.42).cgColor,
            palette.primary.withAlphaComponent(0.14).cgColor,
            UIColor.clear.cgColor,
        ]
        card.configure(
            palette: palette,
            primaryImage: primaryImage,
            primaryTitle: primaryTitle,
            secondaryImage: secondaryImage,
            secondaryTitle: secondaryTitle,
            onActivate: onActivate
        )
        setNeedsLayout()
    }

    func setScrollTravel(_ travel: CGFloat) {
        scrollTravel = max(0, travel)
        let fade = max(0, 1 - scrollTravel / (AMHomeEditorial.heroHeight * 1.15))
        ambientLayer.opacity = Float(fade)
        glowLayer.opacity = Float(fade)
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ambientLayer.frame = bounds
        glowLayer.frame = CGRect(
            x: bounds.width * 0.18,
            y: 0,
            width: bounds.width * 1.12,
            height: min(bounds.height, anchorY + AMHomeEditorial.heroHeight + 60)
        )
        CATransaction.commit()
        let cardWidth = max(200, bounds.width - AMHomeEditorial.heroPadding * 2)
        card.frame = CGRect(
            x: AMHomeEditorial.heroPadding,
            y: anchorY - scrollTravel,
            width: cardWidth,
            height: AMHomeEditorial.heroHeight
        )
        card.isHidden = scrollTravel >= AMHomeEditorial.heroHeight + AMHomeEditorial.heroGap
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !card.isHidden, card.alpha > 0.05 else { return nil }
        return card.hitTest(convert(point, to: card), with: event)
    }
}

@MainActor
private final class HomeEditorialCardControl: UIControl {

    private let backgroundGradient = CAGradientLayer()
    private let infoGradient = CAGradientLayer()
    private let coverView = UIImageView()
    private let kickerLabel = UILabel()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let secondaryCover = UIImageView()
    private let secondaryLabel = UILabel()
    private var onActivate: (() -> Void)?
    private let coverWidth: CGFloat = 170

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = AMHomeEditorial.heroCornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        backgroundColor = .black
        accessibilityTraits = .button

        backgroundGradient.startPoint = CGPoint(x: 0, y: 0)
        backgroundGradient.endPoint = CGPoint(x: 1, y: 1)
        layer.addSublayer(backgroundGradient)
        infoGradient.startPoint = CGPoint(x: 0.5, y: 0)
        infoGradient.endPoint = CGPoint(x: 0.5, y: 1)
        infoGradient.colors = [
            UIColor.black.withAlphaComponent(0.02).cgColor,
            UIColor.black.withAlphaComponent(0.34).cgColor,
            UIColor.black.withAlphaComponent(0.58).cgColor,
        ]
        layer.addSublayer(infoGradient)

        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerCurve = .continuous
        addSubview(coverView)

        kickerLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        kickerLabel.numberOfLines = 1
        addSubview(kickerLabel)

        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        subtitleLabel.numberOfLines = 2
        addSubview(subtitleLabel)

        secondaryCover.contentMode = .scaleAspectFill
        secondaryCover.clipsToBounds = true
        secondaryCover.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        secondaryCover.layer.cornerRadius = 16
        secondaryCover.layer.cornerCurve = .continuous
        secondaryCover.layer.borderWidth = 1
        secondaryCover.layer.borderColor = UIColor.white.withAlphaComponent(0.26).cgColor
        addSubview(secondaryCover)

        secondaryLabel.textColor = UIColor.white.withAlphaComponent(0.64)
        secondaryLabel.numberOfLines = 1
        secondaryLabel.lineBreakMode = .byTruncatingTail
        addSubview(secondaryLabel)

        addTarget(self, action: #selector(touchDown), for: [.touchDown, .touchDragEnter])
        addTarget(self, action: #selector(touchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        addTarget(self, action: #selector(activate), for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        palette: AmbientPalette,
        primaryImage: UIImage?,
        primaryTitle: String,
        secondaryImage: UIImage?,
        secondaryTitle: String,
        onActivate: (() -> Void)?
    ) {
        self.onActivate = onActivate
        backgroundGradient.colors = [
            palette.primary.withAlphaComponent(0.95).cgColor,
            palette.tertiary.withAlphaComponent(0.88).cgColor,
            UIColor.black.cgColor,
        ]
        backgroundGradient.locations = [NSNumber(value: 0.0), NSNumber(value: 0.54), NSNumber(value: 1.0)]
        coverView.image = primaryImage
        secondaryCover.image = secondaryImage
        titleLabel.text = primaryTitle
        kickerLabel.attributedText = NSAttributedString(
            string: "home_top_picks_kicker".localized,
            attributes: [
                .font: AuralisFontCenter.font(size: 11, weight: .semibold),
                .kern: 1.3,
            ]
        )
        subtitleLabel.text = "home_top_picks_subtitle".localized
        secondaryLabel.text = secondaryTitle.isEmpty ? "home_for_you_title".localized : secondaryTitle
        secondaryLabel.isHidden = secondaryImage == nil
        accessibilityLabel = primaryTitle
        accessibilityHint = "home_top_picks_subtitle".localized
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        let coverW = min(coverWidth, w * 0.53)
        coverView.frame = CGRect(x: 0, y: 0, width: coverW, height: h)
        coverView.layer.cornerRadius = AMHomeEditorial.heroCornerRadius
        infoGradient.frame = CGRect(x: coverW - 24, y: 0, width: w - coverW + 24, height: h)
        let textX = coverW + 12
        let textW = max(60, w - textX - 14)
        kickerLabel.frame = CGRect(x: textX, y: 20, width: textW, height: 16)
        titleLabel.font = AuralisFontCenter.scaledFont(size: 24, weight: .bold, textStyle: .title2)
        titleLabel.frame = CGRect(x: textX, y: 39, width: textW, height: 62)
        subtitleLabel.font = AuralisFontCenter.font(size: 13, weight: .medium)
        subtitleLabel.frame = CGRect(x: textX, y: 102, width: textW, height: 34)

        let side = min(76, max(56, w * 0.20))
        secondaryCover.frame = CGRect(x: w - side - 14, y: h - side - 14, width: side, height: side)
        secondaryCover.layer.cornerRadius = 16
        secondaryLabel.font = AuralisFontCenter.font(size: 11, weight: .medium)
        secondaryLabel.frame = CGRect(
            x: textX,
            y: h - 32,
            width: max(30, secondaryCover.frame.minX - textX - 8),
            height: 16
        )
    }

    @objc private func touchDown() {
        UIView.animate(
            withDuration: AMRefinedMotion.respondDuration,
            delay: 0,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.transform = CGAffineTransform(scaleX: AMRefinedMotion.pressScale, y: AMRefinedMotion.pressScale)
        }
    }

    @objc private func touchUp() {
        UIView.animate(
            withDuration: AMRefinedMotion.pressDuration,
            delay: 0,
            usingSpringWithDamping: AMRefinedMotion.pressDamping,
            initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.transform = .identity
        }
    }

    @objc private func activate() {
        onActivate?()
    }
}
