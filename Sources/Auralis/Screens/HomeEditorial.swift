import Foundation
import QuartzCore
import UIKit

/// The editorial carousel layered into Spotify's own Home feed.
///
/// The feed keeps its data source and recycling. The carousel is a real subview of the
/// feed scroll view, placed in the extra top inset the feed reserves for it: it scrolls
/// away with the page, participates in the scroll view's gesture hierarchy, and never
/// stays pinned over content. Each page is a control backed by one live shortcut tile.
/// Turning the option off removes the host, restores the original inset, heading fonts
/// and every view touched by the refinement.
@MainActor
enum HomeEditorial {

    struct Item {
        weak var tile: UIView?
        let title: String
        let image: UIImage?
        let palette: AmbientPalette
    }

    private static weak var attachedPage: UIView?
    private static weak var scrollView: UIScrollView?
    private static weak var overlay: HomeEditorialOverlayView?
    private static var baseInsetTop: CGFloat = 0
    private static var appliedDelta: CGFloat = 0
    private static var anchoredY: CGFloat?
    private static var lastSignature = ""
    private static var lastHeadingScan: CFTimeInterval = 0
    private static var headingFonts: [ObjectIdentifier: (label: UILabel, font: UIFont, alpha: CGFloat)] = [:]
    private static var didLog = false
    private static var refreshTask: Task<Void, Never>?
    private static var refreshAttempts = 0

    private static let maxPages = 5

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
        let compactTiles = allTiles.filter {
            $0.frame.height >= 40 && $0.frame.height <= 80
                && $0.frame.width >= 120 && $0.frame.width <= 400
                && $0.frame.minY > headerBottom - 20
        }

        if scrollView !== scroll {
            detachFromScroll()
            scrollView = scroll
            baseInsetTop = scroll.contentInset.top
            appliedDelta = AMHomeEditorial.heroHeight + AMHomeEditorial.heroGap
            let oldInsetTop = scroll.contentInset.top
            let oldAdjustedTop = scroll.adjustedContentInset.top
            let oldOffset = scroll.contentOffset.y
            let wasAtTop = oldOffset <= -oldAdjustedTop + 2
            let proposedAnchor = compactTiles.first?.frame.minY ?? (headerBottom + 14)
            anchoredY = proposedAnchor
            scroll.contentInset.top = oldInsetTop + appliedDelta
            if wasAtTop {
                scroll.contentOffset.y = -scroll.adjustedContentInset.top
            } else {
                scroll.contentOffset.y = oldOffset - appliedDelta
            }
            writeDetailedLog(
                "[HomeEditorial] attach scroll \(shortName(type(of: scroll))) frame \(frameText(scroll.frame))"
                    + " oldInset=\(Int(oldInsetTop)) oldAdjusted=\(Int(oldAdjustedTop)) oldOffset=\(Int(oldOffset))"
                    + " wasAtTop=\(wasAtTop) anchor=\(Int(proposedAnchor))"
                    + " newInset=\(Int(scroll.contentInset.top)) newAdjusted=\(Int(scroll.adjustedContentInset.top))"
                    + " newOffset=\(Int(scroll.contentOffset.y))"
            )
        } else if abs(scroll.contentInset.top - (baseInsetTop + appliedDelta)) > 0.5 {
            // Spotify sometimes rewrites the inset after a refresh. Only repair the
            // top component; bottom insets belong to the mini player/tab bar.
            scroll.contentInset.top = baseInsetTop + appliedDelta
        }

        let anchorY = anchoredY ?? (compactTiles.first?.frame.minY ?? headerBottom + 14)
        anchoredY = anchorY
        // The host lives in scroll content coordinates. The added inset is exactly its
        // height plus the gap, so `-appliedDelta` sits above the original content origin
        // and lands at the old top of the feed once the scroll rests at its new top.
        let originY = -appliedDelta
        let overlayFrame = CGRect(
            x: 0,
            y: originY,
            width: page.bounds.width,
            height: AMHomeEditorial.heroHeight + AMHomeEditorial.heroHalo
        )

        let items = editorialItems(from: compactTiles)
        let signature = items.map {
            "\($0.title)#\($0.image.map { String(ObjectIdentifier($0).hashValue) } ?? "nil")"
        }.joined(separator: "|") + "#\(Int(page.bounds.width))"

        let host: HomeEditorialOverlayView
        if let existing = overlay, existing.superview === scroll {
            host = existing
            if existing.frame != overlayFrame { existing.frame = overlayFrame }
        } else {
            overlay?.removeFromSuperview()
            let fresh = HomeEditorialOverlayView(frame: overlayFrame)
            scroll.addSubview(fresh)
            overlay = fresh
            host = fresh
            lastSignature = ""
        }
        if scroll.subviews.last !== host {
            scroll.bringSubviewToFront(host)
        }

        if signature != lastSignature {
            lastSignature = signature
            refreshAttempts = 0
            let onActivate: (Item) -> Void = { item in
                activate(tile: item.tile, title: item.title)
            }
            host.configure(items: items, onActivate: onActivate)
            writeDetailedLog(
                "[HomeEditorial] configured \(items.count) page(s): "
                    + items.map { "\($0.title)[\($0.image == nil ? "no image" : "image")]" }.joined(separator: ", ")
            )
        }

        let now = CACurrentMediaTime()
        if now - lastHeadingScan >= 0.5 {
            lastHeadingScan = now
            styleSectionHeadings(in: scroll, page: page, header: header, overlay: host)
        }

        let wantedCount = min(maxPages, compactTiles.count)
        let incomplete = compactTiles.isEmpty
            || items.count < wantedCount
            || items.prefix(wantedCount).contains { $0.image == nil }
        if incomplete {
            scheduleRefresh(for: page)
        } else {
            refreshTask?.cancel()
            refreshTask = nil
            refreshAttempts = 0
        }

        if !didLog {
            didLog = true
            writeDetailedLog(
                "[HomeEditorial] attached — host contentY=\(Int(originY)) pageY=\(Int(anchorY))"
                    + " size=\(Int(overlayFrame.width))x\(Int(overlayFrame.height))"
                    + " adjustedTop=\(Int(scroll.adjustedContentInset.top)) offset=\(Int(scroll.contentOffset.y))"
                    + " tiles=\(allTiles.count) compact=\(compactTiles.count) inset=\(Int(scroll.contentInset.top))"
            )
        }
    }

    /// Restores every mutation. Safe to call repeatedly.
    static func teardown() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshAttempts = 0
        overlay?.removeFromSuperview()
        overlay = nil
        anchoredY = nil
        lastSignature = ""
        lastHeadingScan = 0
        detachFromScroll()
        restoreSectionHeadings()
        attachedPage = nil
        didLog = false
    }

    private static func detachFromScroll() {
        overlay?.removeFromSuperview()
        overlay = nil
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

    /// Covers artwork that arrives after the first layout pass without adding a timer.
    private static func scheduleRefresh(for page: UIView) {
        guard refreshTask == nil, refreshAttempts < 12 else { return }
        refreshAttempts += 1
        refreshTask = Task { @MainActor [weak page] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            refreshTask = nil
            guard let page, attachedPage === page else { return }
            apply(to: page)
        }
    }

    // MARK: - Items

    private static func editorialItems(from tiles: [(frame: CGRect, view: UIView)]) -> [Item] {
        var result: [Item] = []
        var seenTitles = Set<String>()
        for entry in tiles {
            let tile = entry.view
            guard let title = label(in: tile), seenTitles.insert(title).inserted else { continue }
            let art = image(in: tile)
            let palette = art.map { AmbientPalette.make(from: $0) }
                ?? AmbientPalette(
                    primary: AmbientPalette.warmFallback,
                    secondary: AmbientPalette.coolFallback,
                    tertiary: AmbientPalette.warmFallback
                )
            result.append(Item(tile: tile, title: title, image: art, palette: palette))
            if result.count >= maxPages { break }
        }
        if result.isEmpty {
            result.append(
                Item(
                    tile: nil,
                    title: "home_top_picks_fallback_title".localized,
                    image: nil,
                    palette: AmbientPalette(
                        primary: AmbientPalette.warmFallback,
                        secondary: AmbientPalette.coolFallback,
                        tertiary: AmbientPalette.warmFallback
                    )
                )
            )
        }
        return result
    }

    private static func activate(tile: UIView?, title: String) {
        guard let tile else {
            writeDetailedLog("[HomeEditorial] activate \"\(title)\" skipped — no backing tile")
            return
        }
        writeDetailedLog(
            "[HomeEditorial] activate \"\(title)\" tile=\(shortName(type(of: tile)))"
                + " isControl=\(tile is UIControl)"
        )
        if let action = NowPlayingIOS27.tapAction(for: tile, label: "home top picks") {
            action()
            return
        }
        if tile.accessibilityActivate() {
            writeDetailedLog("[HomeEditorial] activate \"\(title)\" used accessibilityActivate")
        } else {
            writeDetailedLog("[HomeEditorial] activate \"\(title)\" found no native target")
        }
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
               !(scroll is HomeEditorialPagerView),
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

    private static func shortName(_ type: AnyClass) -> String {
        NSStringFromClass(type)
    }

    private static func frameText(_ frame: CGRect) -> String {
        "\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width)),\(Int(frame.height))"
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
    }
}

/// Ambient wash plus the horizontal pager. The host is a subview of the feed scroll view,
/// so the outer vertical pan scrolls it away; the inner pager only handles horizontal pages.
@MainActor
final class HomeEditorialOverlayView: UIView {

    private let ambientLayer = CAGradientLayer()
    private let glowLayer = CAGradientLayer()
    private let pager = HomeEditorialPagerView(frame: .zero)
    private let pageControl = UIPageControl()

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

        addSubview(pager)

        pageControl.isUserInteractionEnabled = false
        pageControl.currentPageIndicatorTintColor = UIColor.white.withAlphaComponent(0.92)
        pageControl.pageIndicatorTintColor = UIColor.white.withAlphaComponent(0.28)
        pageControl.backgroundStyle = .minimal
        pageControl.hidesForSinglePage = true
        addSubview(pageControl)

        pager.onPageChanged = { [weak self] index in
            self?.pageControl.currentPage = index
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(items: [HomeEditorial.Item], onActivate: @escaping (HomeEditorial.Item) -> Void) {
        let palette = items.first?.palette ?? AmbientPalette(
            primary: AmbientPalette.warmFallback,
            secondary: AmbientPalette.coolFallback,
            tertiary: AmbientPalette.warmFallback
        )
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
        pageControl.numberOfPages = max(1, items.count)
        pageControl.currentPage = 0
        pageControl.isHidden = items.count <= 1
        pager.configure(items: items, onActivate: onActivate)
        setNeedsLayout()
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
            height: min(bounds.height, AMHomeEditorial.heroHeight + 150)
        )
        CATransaction.commit()
        let pagerFrame = CGRect(x: 0, y: 0, width: bounds.width, height: AMHomeEditorial.heroHeight)
        if pager.frame != pagerFrame { pager.frame = pagerFrame }
        pageControl.frame = CGRect(
            x: max(0, bounds.width - AMHomeEditorial.heroPadding - 78),
            y: 12,
            width: 64,
            height: 20
        )
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.05, pager.frame.contains(point) else { return nil }
        return pager.hitTest(convert(point, to: pager), with: event)
    }
}

/// Horizontal pager embedded above the feed content. Vertical drags belong to the outer feed.
@MainActor
final class HomeEditorialPagerView: UIScrollView {

    var onPageChanged: ((Int) -> Void)?

    private var pages: [HomeEditorialCardControl] = []
    private var currentIndex = 0
    private var lastLayoutWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        isPagingEnabled = true
        isDirectionalLockEnabled = true
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = false
        bounces = true
        scrollsToTop = false
        delaysContentTouches = false
        canCancelContentTouches = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(items: [HomeEditorial.Item], onActivate: @escaping (HomeEditorial.Item) -> Void) {
        for page in pages { page.removeFromSuperview() }
        pages.removeAll(keepingCapacity: true)
        for (index, item) in items.enumerated() {
            let next = items.count > 1 ? items[(index + 1) % items.count] : nil
            let page = HomeEditorialCardControl(frame: .zero)
            page.configure(
                palette: item.palette,
                primaryImage: item.image,
                primaryTitle: item.title,
                secondaryImage: next?.image,
                secondaryTitle: next?.title ?? "",
                onActivate: { onActivate(item) }
            )
            addSubview(page)
            pages.append(page)
        }
        if currentIndex >= pages.count { currentIndex = 0 }
        let multiple = pages.count > 1
        isScrollEnabled = multiple
        alwaysBounceHorizontal = multiple
        lastLayoutWidth = 0
        setNeedsLayout()
        layoutIfNeeded()
        onPageChanged?(currentIndex)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 1 else { return }
        let count = max(1, pages.count)
        let wanted = CGSize(width: width * CGFloat(count), height: bounds.height)
        if abs(contentSize.width - wanted.width) > 0.5 || abs(contentSize.height - wanted.height) > 0.5 {
            contentSize = wanted
        }
        let cardWidth = max(200, width - AMHomeEditorial.heroPadding * 2)
        for (index, page) in pages.enumerated() {
            let target = CGRect(
                x: CGFloat(index) * width + AMHomeEditorial.heroPadding,
                y: 0,
                width: cardWidth,
                height: bounds.height
            )
            if page.frame != target { page.frame = target }
        }
        if abs(lastLayoutWidth - width) > 0.5 {
            lastLayoutWidth = width
            let aligned = CGPoint(x: CGFloat(currentIndex) * width, y: 0)
            if contentOffset != aligned { contentOffset = aligned }
        } else if !isTracking, !isDragging, !isDecelerating, pages.count > 0 {
            let index = max(0, min(pages.count - 1, Int(round(contentOffset.x / width))))
            if index != currentIndex {
                currentIndex = index
                onPageChanged?(index)
            }
        }
    }
}

@MainActor
final class HomeEditorialCardControl: UIControl {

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
            UIColor.black.withAlphaComponent(0.24).cgColor,
            UIColor.black.withAlphaComponent(0.48).cgColor,
        ]
        layer.addSublayer(infoGradient)

        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = AMHomeEditorial.heroCornerRadius
        coverView.layer.cornerCurve = .continuous
        coverView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        addSubview(coverView)

        kickerLabel.textColor = UIColor.white.withAlphaComponent(0.78)
        kickerLabel.numberOfLines = 1
        addSubview(kickerLabel)

        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.76)
        subtitleLabel.numberOfLines = 2
        addSubview(subtitleLabel)

        secondaryCover.contentMode = .scaleAspectFill
        secondaryCover.clipsToBounds = true
        secondaryCover.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        secondaryCover.layer.cornerRadius = AMHomeEditorial.secondaryArtCornerRadius
        secondaryCover.layer.cornerCurve = .continuous
        secondaryCover.layer.borderWidth = 1
        secondaryCover.layer.borderColor = UIColor.white.withAlphaComponent(0.26).cgColor
        addSubview(secondaryCover)

        secondaryLabel.textColor = UIColor.white.withAlphaComponent(0.68)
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
            palette.primary.withAlphaComponent(0.98).cgColor,
            palette.tertiary.withAlphaComponent(0.90).cgColor,
            palette.secondary.withAlphaComponent(0.82).cgColor,
            UIColor.black.withAlphaComponent(0.92).cgColor,
        ]
        backgroundGradient.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: 0.48),
            NSNumber(value: 0.78),
            NSNumber(value: 1.0),
        ]
        coverView.image = primaryImage
        coverView.backgroundColor = palette.secondary.withAlphaComponent(0.42)
        secondaryCover.image = secondaryImage
        secondaryCover.isHidden = secondaryImage == nil
        titleLabel.text = primaryTitle
        kickerLabel.attributedText = NSAttributedString(
            string: "home_top_picks_kicker".localized,
            attributes: [
                .font: AuralisFontCenter.font(size: 11, weight: .semibold),
                .kern: 1.3,
            ]
        )
        subtitleLabel.text = "home_top_picks_subtitle".localized
        secondaryLabel.text = secondaryTitle
        secondaryLabel.isHidden = secondaryTitle.isEmpty
        accessibilityLabel = primaryTitle
        accessibilityHint = "home_top_picks_subtitle".localized
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }
        let coverW = min(coverWidth, w * 0.53)
        backgroundGradient.frame = bounds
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
        secondaryCover.layer.cornerRadius = AMHomeEditorial.secondaryArtCornerRadius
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
