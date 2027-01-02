import Foundation
import Orion
import UIKit
import ObjectiveC.runtime

// Search page appearance: Browse category cards get their own tinted glass surface,
// promotional carousels on the Browse feed are folded away, and the results list
// carries a colour wash sampled from its first artwork.
//
// All three hooks stay installed and read their switches on every pass, so the
// settings page can turn them on or off without restarting Spotify. Every styler
// keeps enough original state to undo its own changes when a switch is off or a
// cell is reused for another kind of content.

struct AuralisSearchCardsGroup: HookGroup {}
struct AuralisSearchSectionsGroup: HookGroup {}
struct AuralisSearchResultsGroup: HookGroup {}

private var auralisSearchCardStateKey: UInt8 = 0
private var auralisSearchCollapsedStateKey: UInt8 = 0
private var auralisSearchWashStateKey: UInt8 = 0
private var auralisSearchOffsetAppliedKey: UInt8 = 0

private enum AuralisSearchConstants {
    static let categoryCardID = "Components.UI.CategoryCardBrowse"
    static let browseListID = "BrowsePage.ContentScrollView"
    static let autocompleteListID = "AutocompleteSERPViewController"
    static let autocompleteRowID = "Components.UI.AutocompleteRowSearch"
    static let resultsListID = "search.results"
    static let filterResultsID = "FilterSERPViewController"

    static let cardCornerRadius: CGFloat = 18
    static let cardPressScale: CGFloat = 0.96
    static let washHeight: CGFloat = 460
    static let minimumArtworkSide: CGFloat = 40
    static let sectionScanLimit = 36
}

// MARK: - Category card surface

private final class AuralisSearchCardPlateView: UIView {

    private let sheen = CAGradientLayer()

    override class var layerClass: AnyClass { CAGradientLayer.self }

    private var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.75
        layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor

        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)

        sheen.startPoint = CGPoint(x: 0, y: 0)
        sheen.endPoint = CGPoint(x: 0.85, y: 1)
        sheen.colors = [
            UIColor.white.withAlphaComponent(0.22).cgColor,
            UIColor.white.withAlphaComponent(0.035).cgColor,
            UIColor.black.withAlphaComponent(0.12).cgColor,
        ]
        sheen.locations = [NSNumber(value: 0.0), NSNumber(value: 0.48), NSNumber(value: 1.0)]
        layer.addSublayer(sheen)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setTint(_ color: UIColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = [color.cgColor, AuralisSearchCardStyler.darker(color).cgColor]
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheen.frame = bounds
        CATransaction.commit()
    }
}

private final class AuralisSearchCardDecoration {
    let plate = AuralisSearchCardPlateView(frame: .zero)
    weak var content: UIView?
    var lastColor: UIColor?
    var hiddenLayers: [(layer: CALayer, wasHidden: Bool)] = []
    let boxRadius: CGFloat
    let boxMasks: Bool
    let boxCurve: CALayerCornerCurve
    let contentRadius: CGFloat
    let contentMasks: Bool
    let contentCurve: CALayerCornerCurve

    init(box: UIView, content: UIView) {
        self.content = content
        boxRadius = box.layer.cornerRadius
        boxMasks = box.layer.masksToBounds
        boxCurve = box.layer.cornerCurve
        contentRadius = content.layer.cornerRadius
        contentMasks = content.layer.masksToBounds
        contentCurve = content.layer.cornerCurve
        plate.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
}

private enum AuralisSearchCardStyler {

    static weak var lastBox: UIView?

    static func darker(_ color: UIColor) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 1
        if color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) {
            return UIColor(
                hue: hue,
                saturation: min(1, saturation * 1.02),
                brightness: max(0.08, brightness * 0.56),
                alpha: alpha
            )
        }
        var white: CGFloat = 0
        if color.getWhite(&white, alpha: &alpha) {
            return UIColor(white: max(0.06, white * 0.56), alpha: alpha)
        }
        return color
    }

    static func isCategoryBox(_ box: UIView) -> Bool {
        box.superview?.accessibilityIdentifier == AuralisSearchConstants.categoryCardID
    }

    static func isHighlighted(_ box: UIView) -> Bool {
        guard box.responds(to: Selector(("isHighlighted"))) else { return false }
        return (box.value(forKey: "highlighted") as? Bool) ?? false
    }

    private static func contentView(of box: UIView) -> UIView? {
        for sub in box.subviews where sub.clipsToBounds {
            let width = box.bounds.width
            let height = box.bounds.height
            if width > 1, height > 1,
               abs(sub.bounds.width - width) < 1,
               abs(sub.bounds.height - height) < 1 {
                return sub
            }
        }
        return box.subviews.first { $0.bounds.width > 1 }
    }

    private static func fillLayers(of box: UIView) -> [CAShapeLayer] {
        var result: [CAShapeLayer] = []
        for case let layer as CAShapeLayer in box.layer.sublayers ?? [] {
            // Views own their ordinary backing layers; the card's animated fill is a
            // shape layer with no view delegate.
            if layer.delegate is UIView { continue }
            if layer.fillColor != nil { result.append(layer) }
        }
        return result
    }

    static func apply(to box: UIView) {
        let existing = objc_getAssociatedObject(box, &auralisSearchCardStateKey) as? AuralisSearchCardDecoration
        guard UserDefaults.searchGlassCards, isCategoryBox(box) else {
            if let existing { restore(box, existing) }
            return
        }
        guard box.bounds.width > 1, box.bounds.height > 1 else { return }
        guard let content = contentView(of: box) else { return }
        let fills = fillLayers(of: box)
        guard !fills.isEmpty else { return }

        let state: AuralisSearchCardDecoration
        if let existing {
            state = existing
        } else {
            state = AuralisSearchCardDecoration(box: box, content: content)
            objc_setAssociatedObject(box, &auralisSearchCardStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        lastBox = box

        if let primary = fills.first(where: { ($0.fillColor?.alpha ?? 0) > 0.01 }),
           let cgColor = primary.fillColor {
            let color = UIColor(cgColor: cgColor)
            if !isHighlighted(box), color.cgColor.alpha > 0.01 {
                if state.lastColor == nil || !(state.lastColor?.isEqual(color) ?? false) {
                    state.lastColor = color
                    state.plate.setTint(color)
                }
            }
        }
        guard state.lastColor != nil else { return }

        for layer in fills {
            if state.hiddenLayers.contains(where: { $0.layer === layer }) {
                if !layer.isHidden { layer.isHidden = true }
            } else if !layer.isHidden {
                state.hiddenLayers.append((layer: layer, wasHidden: false))
                layer.isHidden = true
            }
        }

        if state.plate.superview !== content {
            content.insertSubview(state.plate, at: 0)
        }
        if !CGRectEqualToRect(state.plate.frame, content.bounds) {
            state.plate.frame = content.bounds
        }
        let radius = AuralisSearchConstants.cardCornerRadius
        for layer in [box.layer, content.layer, state.plate.layer] {
            if layer.cornerRadius != radius { layer.cornerRadius = radius }
            if layer.cornerCurve != .continuous { layer.cornerCurve = .continuous }
        }
        if !box.layer.masksToBounds { box.layer.masksToBounds = true }
        if !content.layer.masksToBounds { content.layer.masksToBounds = true }
    }

    private static func restore(_ box: UIView, _ state: AuralisSearchCardDecoration) {
        state.plate.removeFromSuperview()
        for item in state.hiddenLayers {
            item.layer.isHidden = item.wasHidden
        }
        state.hiddenLayers.removeAll()
        box.layer.cornerRadius = state.boxRadius
        box.layer.masksToBounds = state.boxMasks
        box.layer.cornerCurve = state.boxCurve
        if let content = state.content {
            content.layer.cornerRadius = state.contentRadius
            content.layer.masksToBounds = state.contentMasks
            content.layer.cornerCurve = state.contentCurve
        }
        box.transform = .identity
        objc_setAssociatedObject(box, &auralisSearchCardStateKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if lastBox === box { lastBox = nil }
    }

    static func refreshVisible() {
        guard let box = lastBox else { return }
        apply(to: box)
    }
}

class AuralisSearchCategoryCardHook: ClassHook<UIView> {
    typealias Group = AuralisSearchCardsGroup
    static let targetName = "_TtCE16Encore_LayoutKitO16EncoreFoundation6Encore3Box"

    func layoutSubviews() {
        orig.layoutSubviews()
        AuralisSearchCardStyler.apply(to: target)
    }

    func setHighlighted(_ highlighted: Bool) {
        let wasHighlighted = AuralisSearchCardStyler.isHighlighted(target)
        orig.setHighlighted(highlighted)
        guard wasHighlighted != highlighted else { return }
        guard AuralisSearchCardStyler.isCategoryBox(target) else { return }
        guard UserDefaults.searchGlassCards else {
            target.transform = .identity
            return
        }
        let scale = AuralisSearchConstants.cardPressScale
        let box = target
        UIView.animate(
            withDuration: highlighted ? 0.14 : 0.24,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .allowAnimatedContent]
        ) {
            box.transform = highlighted
                ? CGAffineTransform(scaleX: scale, y: scale)
                : .identity
        }
    }
}

// MARK: - Browse feed section collapse

private final class AuralisSearchCollapsedState {
    let contentWasHidden: Bool
    let originalClips: Bool
    var naturalHeight: CGFloat = 0

    init(cell: UICollectionViewCell) {
        contentWasHidden = cell.contentView.isHidden
        originalClips = cell.clipsToBounds
    }
}

private enum AuralisSearchSectionLayout {

    private static weak var lastList: UICollectionView?
    private static weak var measuredList: UICollectionView?
    private static var gap: CGFloat = 0
    private static var reconcileScheduled = false

    static func enclosingList(of view: UIView) -> UICollectionView? {
        var node: UIView? = view.superview
        var depth = 0
        while let current = node, depth < 10 {
            if let list = current as? UICollectionView { return list }
            node = current.superview
            depth += 1
        }
        return nil
    }

    private static func isBrowseCell(_ cell: UICollectionViewCell) -> Bool {
        if let list = enclosingList(of: cell) {
            return list.accessibilityIdentifier == AuralisSearchConstants.browseListID
        }
        let name = NSStringFromClass(type(of: cell.contentView))
        return name.contains("Browse_BrowsePageImpl") || name.contains("BrowseStructure")
    }

    private static func containsCategoryCard(_ cell: UICollectionViewCell) -> Bool {
        var queue: [UIView] = [cell.contentView]
        var visited = 0
        while !queue.isEmpty, visited < 180 {
            let view = queue.removeFirst()
            visited += 1
            if view.accessibilityIdentifier == AuralisSearchConstants.categoryCardID { return true }
            queue.append(contentsOf: view.subviews)
        }
        return false
    }

    /// Restores a folded cell when it should be visible again, and reports whether
    /// the cell should currently be folded.
    static func shouldCollapse(_ cell: UICollectionViewCell) -> Bool {
        guard UserDefaults.searchHideExtras, isBrowseCell(cell) else {
            restore(cell)
            return false
        }
        // Leave a cell alone until its content has been built: at the very first
        // sizing pass there is no reliable way to tell a card from a placeholder.
        guard !cell.contentView.subviews.isEmpty else {
            restore(cell)
            return false
        }
        if containsCategoryCard(cell) {
            restore(cell)
            return false
        }
        return true
    }

    static func collapse(_ cell: UICollectionViewCell, measured: CGFloat) {
        let state: AuralisSearchCollapsedState
        if let existing = objc_getAssociatedObject(cell, &auralisSearchCollapsedStateKey) as? AuralisSearchCollapsedState {
            state = existing
        } else {
            state = AuralisSearchCollapsedState(cell: cell)
            objc_setAssociatedObject(cell, &auralisSearchCollapsedStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        if state.naturalHeight < 1 {
            state.naturalHeight = max(measured, 1)
        }
        applyCollapsed(cell, state)
        if lastList == nil { lastList = enclosingList(of: cell) }
        scheduleReconcile()
    }

    private static func applyCollapsed(_ cell: UICollectionViewCell, _ state: AuralisSearchCollapsedState) {
        let content = cell.contentView
        if !cell.clipsToBounds { cell.clipsToBounds = true }
        let width = cell.bounds.width > 1 ? cell.bounds.width : content.bounds.width
        if width > 1 {
            let wanted = CGRect(x: 0, y: 0, width: width, height: state.naturalHeight)
            if !CGRectEqualToRect(content.frame, wanted) { content.frame = wanted }
        }
        if !content.isHidden { content.isHidden = true }
    }

    static func restore(_ cell: UICollectionViewCell) {
        guard let state = objc_getAssociatedObject(cell, &auralisSearchCollapsedStateKey) as? AuralisSearchCollapsedState else {
            return
        }
        cell.contentView.isHidden = state.contentWasHidden
        cell.clipsToBounds = state.originalClips
        objc_setAssociatedObject(cell, &auralisSearchCollapsedStateKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if let list = enclosingList(of: cell) { lastList = list }
        scheduleReconcile()
    }

    static func reassert(on cell: UICollectionViewCell) {
        guard let state = objc_getAssociatedObject(cell, &auralisSearchCollapsedStateKey) as? AuralisSearchCollapsedState else {
            return
        }
        // A reused cell can receive its final card content after the first sizing
        // pass. Once the category card is present, give the cell its height back.
        guard UserDefaults.searchHideExtras, isBrowseCell(cell), !containsCategoryCard(cell) else {
            restore(cell)
            if let list = lastList { list.collectionViewLayout.invalidateLayout() }
            return
        }
        applyCollapsed(cell, state)
    }

    private static func measureGap(in list: UICollectionView) -> CGFloat {
        var sawCollapsed = false
        var inspected = 0
        for section in 0..<list.numberOfSections {
            let items = list.numberOfItems(inSection: section)
            for item in 0..<items {
                inspected += 1
                if inspected > AuralisSearchConstants.sectionScanLimit { return 0 }
                let path = IndexPath(item: item, section: section)
                guard let attributes = list.layoutAttributesForItem(at: path) else { continue }
                if attributes.frame.height < 1 {
                    sawCollapsed = true
                    continue
                }
                guard sawCollapsed else { return 0 }
                return min(160, max(0, attributes.frame.minY))
            }
        }
        return 0
    }

    static func applyOffset(to cell: UICollectionViewCell) {
        guard UserDefaults.searchHideExtras,
              let list = enclosingList(of: cell),
              list.accessibilityIdentifier == AuralisSearchConstants.browseListID else {
            clearOffset(on: cell)
            return
        }
        lastList = list
        if measuredList !== list { scheduleReconcile() }
        let wanted = gap > 0.5
            ? CGAffineTransform(translationX: 0, y: -gap)
            : CGAffineTransform.identity
        if cell.transform != wanted {
            cell.transform = wanted
        }
        if gap > 0.5 {
            objc_setAssociatedObject(cell, &auralisSearchOffsetAppliedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            objc_setAssociatedObject(cell, &auralisSearchOffsetAppliedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    private static func clearOffset(on cell: UICollectionViewCell) {
        guard objc_getAssociatedObject(cell, &auralisSearchOffsetAppliedKey) != nil else { return }
        cell.transform = .identity
        objc_setAssociatedObject(cell, &auralisSearchOffsetAppliedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private static func reconcile(_ list: UICollectionView) {
        guard UserDefaults.searchHideExtras,
              list.accessibilityIdentifier == AuralisSearchConstants.browseListID else {
            setGap(0, in: lastList)
            return
        }
        lastList = list
        measuredList = list
        let wanted = measureGap(in: list)
        let changed = abs(wanted - gap) > 0.5
        if changed { gap = wanted }
        if changed || gap > 0.5 {
            for cell in list.visibleCells { applyOffset(to: cell) }
        }
    }

    private static func setGap(_ value: CGFloat, in list: UICollectionView?) {
        gap = value
        measuredList = list
        guard let list else { return }
        for cell in list.visibleCells { clearOffset(on: cell) }
    }

    private static func scheduleReconcile() {
        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        DispatchQueue.main.async {
            reconcileScheduled = false
            if let list = lastList { reconcile(list) }
        }
    }

    static func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { refresh() }
            return
        }
        if let list = lastList {
            if !UserDefaults.searchHideExtras { setGap(0, in: list) }
            list.collectionViewLayout.invalidateLayout()
        }
        scheduleReconcile()
    }
}

class AuralisSearchBrowseCellHook: ClassHook<UICollectionViewCell> {
    typealias Group = AuralisSearchSectionsGroup
    static let targetName = "_TtC12Element_List18CollectionViewCell"

    func preferredLayoutAttributesFittingAttributes(
        _ attributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        // Restore before asking Spotify to measure: a hidden content view measures
        // as zero and would otherwise keep the cell folded after its switch is off.
        let collapse = AuralisSearchSectionLayout.shouldCollapse(target)
        let result = orig.preferredLayoutAttributesFittingAttributes(attributes)
        guard collapse else { return result }
        AuralisSearchSectionLayout.collapse(target, measured: result.size.height)
        result.size = CGSize(width: result.size.width, height: 0)
        return result
    }

    func applyLayoutAttributes(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        orig.applyLayoutAttributes(layoutAttributes)
        AuralisSearchSectionLayout.applyOffset(to: target)
    }

    func layoutSubviews() {
        orig.layoutSubviews()
        AuralisSearchSectionLayout.reassert(on: target)
        AuralisSearchSectionLayout.applyOffset(to: target)
    }

    func prepareForReuse() {
        AuralisSearchSectionLayout.restore(target)
        orig.prepareForReuse()
    }
}

// MARK: - Search results artwork wash

private final class AuralisSearchResultWashView: UIView {

    override class var layerClass: AnyClass { CAGradientLayer.self }

    private var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        gradient.locations = [NSNumber(value: 0.0), NSNumber(value: 0.42), NSNumber(value: 1.0)]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.height > 1 else { return }
        gradient.endPoint = CGPoint(x: 0.5, y: AuralisSearchConstants.washHeight / bounds.height)
    }

    func setWashColor(_ color: UIColor, animated: Bool) {
        let colors = [
            color.cgColor,
            color.withAlphaComponent(0.34).cgColor,
            color.withAlphaComponent(0).cgColor,
        ]
        let old = gradient.colors
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.colors = colors
        CATransaction.commit()
        guard animated, let old, !UIAccessibility.isReduceMotionEnabled else { return }
        let fade = CABasicAnimation(keyPath: "colors")
        fade.fromValue = old
        fade.toValue = colors
        fade.duration = AMMotion.crossfade
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        gradient.add(fade, forKey: "auralis.search.wash.colours")
    }
}

private final class AuralisSearchWashState {
    weak var list: UICollectionView?
    weak var row: UICollectionViewCell?
    var resultPath: IndexPath?
    let wash = AuralisSearchResultWashView(frame: .zero)
    var displayedImage: UIImage?
    var currentColor: UIColor?
    var generation: Int = 0
    var probes: Int = 0
    var probeScheduled = false
}

private enum AuralisSearchResultWash {

    private static weak var lastList: UICollectionView?
    private static let maximumProbes = 6

    private static func isAutocomplete(_ list: UICollectionView) -> Bool {
        list.superview?.accessibilityIdentifier == AuralisSearchConstants.autocompleteListID
    }

    private static func hasResults(_ list: UICollectionView) -> Bool {
        if isAutocomplete(list) { return list.numberOfSections > 0 }
        let identifier = list.accessibilityIdentifier
        let filter = list.superview?.accessibilityIdentifier == AuralisSearchConstants.filterResultsID
        let named = identifier == AuralisSearchConstants.resultsListID || filter
        return named && list.numberOfSections > 0 && list.numberOfItems(inSection: 0) > 0
    }

    private static func containsSuggestion(_ cell: UICollectionViewCell) -> Bool {
        var queue: [UIView] = [cell.contentView]
        var visited = 0
        while !queue.isEmpty, visited < 120 {
            let view = queue.removeFirst()
            visited += 1
            if view.accessibilityIdentifier == AuralisSearchConstants.autocompleteRowID { return true }
            queue.append(contentsOf: view.subviews)
        }
        return false
    }

    private static func topResult(in list: UICollectionView) -> (IndexPath, UICollectionViewCell)? {
        guard let state = objc_getAssociatedObject(list, &auralisSearchWashStateKey) as? AuralisSearchWashState else {
            if isAutocomplete(list) { return scanTopResult(in: list, state: nil) }
            let path = IndexPath(item: 0, section: 0)
            guard let cell = list.cellForItem(at: path) else { return nil }
            return (path, cell)
        }
        if isAutocomplete(list) { return scanTopResult(in: list, state: state) }
        let path = IndexPath(item: 0, section: 0)
        guard let cell = list.cellForItem(at: path) else { return nil }
        return (path, cell)
    }

    private static func scanTopResult(
        in list: UICollectionView,
        state: AuralisSearchWashState?
    ) -> (IndexPath, UICollectionViewCell)? {
        for section in 0..<list.numberOfSections {
            let items = list.numberOfItems(inSection: section)
            for item in 0..<items {
                let path = IndexPath(item: item, section: section)
                if let state, state.resultPath == path, let row = state.row,
                   list.cellForItem(at: path) === row {
                    return (path, row)
                }
                guard let cell = list.cellForItem(at: path) else { continue }
                if !containsSuggestion(cell) { return (path, cell) }
            }
        }
        return nil
    }

    private static func largestArtwork(in cell: UICollectionViewCell) -> UIImage? {
        var best: UIImage?
        var bestArea: CGFloat = 0
        var queue: [UIView] = [cell.contentView]
        var visited = 0
        while !queue.isEmpty, visited < 170 {
            let view = queue.removeFirst()
            visited += 1
            queue.append(contentsOf: view.subviews)
            guard let imageView = view as? UIImageView, let image = imageView.image else { continue }
            if image.isSymbolImage { continue }
            let width = image.size.width
            let height = image.size.height
            guard width >= AuralisSearchConstants.minimumArtworkSide,
                  height >= AuralisSearchConstants.minimumArtworkSide else { continue }
            let area = width * height
            if area > bestArea {
                bestArea = area
                best = image
            }
        }
        return best
    }

    private static func stateFor(_ list: UICollectionView) -> AuralisSearchWashState {
        if let state = objc_getAssociatedObject(list, &auralisSearchWashStateKey) as? AuralisSearchWashState {
            state.list = list
            return state
        }
        let state = AuralisSearchWashState()
        state.list = list
        state.wash.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        objc_setAssociatedObject(list, &auralisSearchWashStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    private static func clear(_ list: UICollectionView) {
        guard let state = objc_getAssociatedObject(list, &auralisSearchWashStateKey) as? AuralisSearchWashState else { return }
        if list.backgroundView === state.wash { list.backgroundView = nil }
        state.row = nil
        state.resultPath = nil
        state.displayedImage = nil
        state.currentColor = nil
        state.generation += 1
        state.probes = 0
        state.probeScheduled = false
    }

    private static func apply(_ image: UIImage, to state: AuralisSearchWashState, list: UICollectionView) {
        guard list.backgroundView == nil || list.backgroundView === state.wash else { return }
        guard let seed = CoverPalette.seed(of: image) else { return }
        let rgb = CoverPalette.fieldColour(seed: seed, lightness: 0.46) ?? seed
        let color = rgb.uiColor
        state.displayedImage = image
        state.currentColor = color
        if list.backgroundView !== state.wash {
            state.wash.frame = list.bounds
            list.backgroundView = state.wash
        }
        state.wash.setWashColor(color, animated: state.wash.window != nil)
    }

    private static func scheduleProbe(for state: AuralisSearchWashState, list: UICollectionView) {
        guard !state.probeScheduled, state.probes < maximumProbes else { return }
        state.probeScheduled = true
        let generation = state.generation
        let delay = 0.10 + 0.10 * Double(state.probes)
        state.probes += 1
        weak var weakList = list
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let list = weakList else { return }
            guard let live = objc_getAssociatedObject(list, &auralisSearchWashStateKey) as? AuralisSearchWashState,
                  live === state else { return }
            state.probeScheduled = false
            guard generation == state.generation else { return }
            refresh(list)
        }
    }

    static func refresh(_ list: UICollectionView) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { refresh(list) }
            return
        }
        lastList = list
        guard UserDefaults.searchResultWash else {
            clear(list)
            return
        }
        guard hasResults(list), let (path, row) = topResult(in: list) else {
            clear(list)
            return
        }
        let state = stateFor(list)
        if state.row !== row || state.resultPath != path {
            state.generation += 1
            state.row = row
            state.resultPath = path
            state.displayedImage = nil
            state.probes = 0
            state.probeScheduled = false
        }
        if let image = largestArtwork(in: row) {
            if image !== state.displayedImage || list.backgroundView !== state.wash {
                apply(image, to: state, list: list)
            }
        } else if state.displayedImage == nil {
            if state.probes < maximumProbes {
                scheduleProbe(for: state, list: list)
            } else if list.backgroundView === state.wash {
                list.backgroundView = nil
            }
        }
    }

    static func refreshVisible() {
        guard let list = lastList else { return }
        list.setNeedsLayout()
    }
}

class AuralisSearchResultsListHook: ClassHook<UICollectionView> {
    typealias Group = AuralisSearchResultsGroup
    static let targetName = "_TtC18Search_FeatureImpl29TouchCancellingCollectionView"

    func layoutSubviews() {
        orig.layoutSubviews()
        AuralisSearchResultWash.refresh(target)
    }
}

// MARK: - Settings refresh and activation

enum AuralisSearchRedesign {

    /// Called by the settings page after any of the three switches changes.
    static func refresh() {
        AuralisSearchCardStyler.refreshVisible()
        AuralisSearchSectionLayout.refresh()
        AuralisSearchResultWash.refreshVisible()
    }
}

func activateSearchRedesign() {
    var installed: [String] = []
    let cardTarget = AuralisSearchCategoryCardHook.targetName
    if NSClassFromString(cardTarget) != nil {
        AuralisSearchCardsGroup().activate()
        installed.append("cards")
    } else {
        writeDetailedLog("[SearchRedesign] card target missing: \(cardTarget)")
    }
    let sectionTarget = AuralisSearchBrowseCellHook.targetName
    if NSClassFromString(sectionTarget) != nil {
        AuralisSearchSectionsGroup().activate()
        installed.append("sections")
    } else {
        writeDetailedLog("[SearchRedesign] section target missing: \(sectionTarget)")
    }
    let resultsTarget = AuralisSearchResultsListHook.targetName
    if NSClassFromString(resultsTarget) != nil {
        AuralisSearchResultsGroup().activate()
        installed.append("results")
    } else {
        writeDetailedLog("[SearchRedesign] results target missing: \(resultsTarget)")
    }
    writeDetailedLog("[SearchRedesign] on — hooks=[\(installed.joined(separator: ", "))]")
}
