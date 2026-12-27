import Foundation
import UIKit
import QuartzCore
import ObjectiveC.runtime
import Orion

fileprivate enum DockScrollSampleSource {
    case offsetObserver
    case contentOffsetHook
    case panGesture
}

/// A scroll view's KVO token and pan observer. The scroll view stays weak; the token is
/// invalidated and the pan target removed when the view leaves the window.
private final class DockScrollWatch {
    weak var scrollView: UIScrollView?
    var observation: NSKeyValueObservation?
    var panWatcher: DockScrollPanWatcher?
}

/// An ancestor whose clipping was relaxed while the mini bar sat translated below its slot.
private final class DockReleasedClip {
    weak var view: UIView?
    let original: Bool

    init(view: UIView, original: Bool) {
        self.view = view
        self.original = original
    }
}

/// 滚动时把标签栏收成「Home 圆钮 + 真实迷你条 + 搜索圆钮」的调度器。
///
/// 与上游 `GlassDockCollapse` 同一套机制：
/// · 展开态是真正的系统玻璃标签栏（`TabBarSystemGlass`），收起时才把它淡出；
/// · 中间不是另画的迷你播放器，而是把 Spotify 真实的迷你条收窄并平移下来，
///   所以封面、标题、播放键、点击打开播放页全部沿用原生视图与手势；
/// · 自绘的只有两端两枚圆钮。
/// 滚动输入同时对可见的滚动视图挂 KVO、pan 观察与上游同款 `setContentOffset` hook，
/// 三条路任意一条给出样本即可驱动同一状态机。
@MainActor
enum TabBarDockCollapse {

    private static let logPrefix = "[DockCollapse]"

    private static var collapsed = false
    private static weak var overlay: TabBarDockOverlayView?
    private static var currentLayout: DockCollapseLayout?
    private static var lastToggleTime: CFTimeInterval = 0
    private static var trackerKey: UInt8 = 0
    private static var panWatcherKey: UInt8 = 0
    private static var didLogFirstScrollSample = false
    private static var didLogFirstPanSample = false
    private static var reportedSkipReasons = Set<String>()
    private static var watches: [ObjectIdentifier: DockScrollWatch] = [:]

    private static weak var translatedHost: UIView?
    private static var savedHostZPosition: CGFloat = 0
    private static var releasedClips: [DockReleasedClip] = []

    static var isCollapsed: Bool { collapsed }

    /// 只在有真系统玻璃的 iPhone 上启用；iPad 与旧系统保持原来的展开态。
    static var isSupported: Bool {
        GlassCapsule.hasSystemGlass && !UIDevice.current.isIpad
    }

    static var isEnabled: Bool {
        isSupported
            && GlassLayout.tabBarSystemGlassEnabled
            && GlassLayout.miniBarGlassEnabled
    }

    /// 收起动作只由滚动开关控制；关掉后仍是原来的系统玻璃标签栏与迷你条。
    static var isCollapseEnabled: Bool {
        isEnabled && UserDefaults.tabBarCollapseOnScroll
    }

    private final class ScrollTrackerBox: NSObject {
        var tracker = DockCollapseTracker()
    }

    // MARK: - 滚动输入

    fileprivate static func handleScroll(
        _ scrollView: UIScrollView,
        offset: CGPoint,
        source: DockScrollSampleSource
    ) {
        if !didLogFirstScrollSample {
            didLogFirstScrollSample = true
            writeDebugLog(
                "\(logPrefix) first scroll sample from \(NSStringFromClass(type(of: scrollView)))"
                    + " y=\(Int(offset.y)) source=\(source) enabled=\(isCollapseEnabled)"
            )
        }
        if source == .panGesture, !didLogFirstPanSample {
            didLogFirstPanSample = true
            writeDebugLog(
                "\(logPrefix) pan sampling from \(NSStringFromClass(type(of: scrollView)))"
                    + " y=\(Int(offset.y)) dragging=\(scrollView.isDragging)"
            )
        }
        guard isCollapseEnabled else { return noteSkip("collapse disabled") }
        guard !(scrollView is UITextView) else { return }
        let panActive = (objc_getAssociatedObject(scrollView, &panWatcherKey) as? DockScrollPanWatcher)?
            .isPanActive ?? false
        let userDriven = source == .panGesture
            || scrollView.isDragging
            || scrollView.isTracking
            || scrollView.isDecelerating
            || panActive
        guard userDriven else {
            return noteSkip("not a user-driven scroll")
        }
        guard let window = scrollView.window, DockCollapseGeometry.isCompact(width: window.bounds.width) else {
            noteSkip("window is not compact")
            if collapsed { teardown(reason: "not compact") }
            return
        }
        guard scrollView.contentSize.height > scrollView.bounds.height + DockCollapseMetrics.minContentOverflow else {
            return noteSkip("content is too short")
        }
        guard scrollView.bounds.height >= window.bounds.height * DockCollapseMetrics.minViewportHeightRatio else {
            return noteSkip("viewport is a horizontal shelf or too short")
        }
        guard window.rootViewController?.presentedViewController == nil else {
            noteSkip("a controller is presented")
            if collapsed { teardown(reason: "presented above") }
            return
        }
        guard let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window) else {
            noteSkip("anchor unavailable")
            if collapsed { expand(animated: false, reason: "dock unavailable") }
            return
        }
        guard let host = MiniBarGlassPlate.visibleHost, host.window === window else {
            noteSkip("mini player unavailable")
            if collapsed { expand(animated: false, reason: "mini player unavailable") }
            return
        }

        let box: ScrollTrackerBox
        if let existing = objc_getAssociatedObject(scrollView, &trackerKey) as? ScrollTrackerBox {
            box = existing
        } else {
            let created = ScrollTrackerBox()
            objc_setAssociatedObject(scrollView, &trackerKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            box = created
        }

        let relativeTopY = offset.y + scrollView.adjustedContentInset.top
        let maxOffsetY = scrollView.contentSize.height
            - scrollView.bounds.height
            + scrollView.adjustedContentInset.bottom
        let now = CACurrentMediaTime()
        let elapsed = lastToggleTime == 0 ? Double.greatestFiniteMagnitude : now - lastToggleTime
        let action = box.tracker.handle(
            offsetY: offset.y,
            relativeTopY: relativeTopY,
            maxOffsetY: maxOffsetY,
            isCollapsed: collapsed,
            secondsSinceToggle: elapsed
        )
        switch action {
        case .collapse:
            collapse(animated: true, reason: "scroll")
        case .expand:
            expand(animated: true, reason: "scroll up")
        case .none:
            break
        }
    }

    // MARK: - 设置与节拍

    static func settingsDidChange() {
        guard isEnabled else {
            clearScrollWatches()
            teardown(reason: "switch off")
            return
        }
        if collapsed, !isCollapseEnabled {
            expand(animated: false, reason: "switch off")
        }
        reconcile()
    }

    /// 蹭 `DeclutterChrome.reconcile` 既有的约 0.3s 节拍：
    /// 展开态只需要保证观察挂好；收起态重排圆钮与真实迷你条，条件失效时立刻还原。
    static func reconcile() {
        guard isEnabled else {
            clearScrollWatches()
            teardown(reason: "disabled")
            return
        }
        refreshScrollWatches()

        guard collapsed else {
            if TabBarSystemGlass.isDockHidden {
                TabBarSystemGlass.setDockCollapsed(false, animated: false)
            }
            MiniBarGlassPlate.setDockInlineWidth(nil)
            if let host = translatedHost { restoreHostPresentation(host) }
            if let view = overlay, view.isActive {
                view.setActive(false, animated: false)
            }
            currentLayout = nil
            return
        }

        guard isCollapseEnabled else {
            expand(animated: false, reason: "switch off")
            return
        }
        guard let window = keyWindow() else {
            teardown(reason: "no key window")
            return
        }
        guard window.rootViewController?.presentedViewController == nil else {
            teardown(reason: "a controller is presented")
            return
        }
        guard !fullPlayerIsVisible(in: window) else {
            teardown(reason: "full player is visible")
            return
        }
        guard DockCollapseGeometry.isCompact(width: window.bounds.width) else {
            teardown(reason: "window is not compact")
            return
        }
        guard let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window) else {
            teardown(reason: "tab bar anchor unavailable")
            return
        }
        guard let host = MiniBarGlassPlate.visibleHost, host.window === window else {
            teardown(reason: "mini player unavailable")
            return
        }
        guard let layout = DockCollapseGeometry.layout(windowSize: window.bounds.size, anchor: anchor) else {
            teardown(reason: "layout unavailable")
            return
        }

        let view = overlay ?? makeOverlay()
        overlay = view
        view.frame = window.bounds
        if view.superview !== window {
            window.addSubview(view)
            window.bringSubviewToFront(view)
        }
        view.apply(layout: layout, playerHost: host)

        if translatedHost !== host {
            if let previous = translatedHost { restoreHostPresentation(previous) }
            prepareHost(host, in: window)
        }
        if !TabBarSystemGlass.isDockHidden {
            TabBarSystemGlass.setDockCollapsed(true, animated: false)
        }
        MiniBarGlassPlate.setDockInlineWidth(layout.player.width)
        applyHostTransform(host, rowMidY: layout.player.midY, in: window)
        if !view.isActive {
            view.setActive(true, animated: false)
        }
        if currentLayout != layout { currentLayout = layout }
    }

    private static func noteSkip(_ reason: String) {
        guard reportedSkipReasons.insert(reason).inserted else { return }
        writeDebugLog("\(logPrefix) scroll sample skipped: \(reason)")
    }

    // MARK: - 观察当前窗口里的滚动视图

    private static func refreshScrollWatches() {
        guard let window = keyWindow() else {
            clearScrollWatches()
            return
        }

        // 弱引用已经失效或离开窗口的观察先摘掉。
        var staleIds: [ObjectIdentifier] = []
        for (id, watch) in watches {
            if watch.scrollView?.window != nil { continue }
            staleIds.append(id)
        }
        for id in staleIds {
            guard let watch = watches.removeValue(forKey: id) else { continue }
            if let scrollView = watch.scrollView, let watcher = watch.panWatcher {
                watcher.stop()
                scrollView.panGestureRecognizer.removeTarget(
                    watcher,
                    action: #selector(DockScrollPanWatcher.panStateDidChange(_:))
                )
                objc_setAssociatedObject(scrollView, &panWatcherKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            watch.observation?.invalidate()
        }

        var found: [ObjectIdentifier: UIScrollView] = [:]
        var visited = 0
        var stack: [(UIView, Int)] = [(window, 0)]
        while let (view, depth) = stack.popLast() {
            visited += 1
            if visited > 6000 { break }
            if let scroll = view as? UIScrollView, isEligibleScroll(scroll, in: window) {
                found[ObjectIdentifier(scroll)] = scroll
            }
            if depth < 40 {
                for sub in view.subviews where !sub.isHidden && sub.alpha > DockCollapseMetrics.visibleAlphaThreshold {
                    stack.append((sub, depth + 1))
                }
            }
        }

        for (id, scrollView) in found where watches[id] == nil {
            attach(scrollView, id: id)
        }
    }

    private static func isEligibleScroll(_ scroll: UIScrollView, in window: UIWindow) -> Bool {
        guard scroll.window === window, !(scroll is UITextView) else { return false }
        guard !scroll.isHidden, scroll.alpha >= DockCollapseMetrics.visibleAlphaThreshold else { return false }
        guard scroll.bounds.width > 120, scroll.bounds.height > 120 else { return false }
        let canScrollVertically = scroll.alwaysBounceVertical
            || scroll.contentSize.height > scroll.bounds.height + 1
        return canScrollVertically && scroll.isScrollEnabled
    }

    private static func attach(_ scrollView: UIScrollView, id: ObjectIdentifier) {
        let watch = DockScrollWatch()
        watch.scrollView = scrollView
        watch.observation = scrollView.observe(\.contentOffset, options: [.new]) { [weak scrollView] _, _ in
            guard let scrollView else { return }
            onMainThreadSync {
                TabBarDockCollapse.handleScroll(
                    scrollView,
                    offset: scrollView.contentOffset,
                    source: .offsetObserver
                )
            }
        }
        let watcher = DockScrollPanWatcher(scrollView: scrollView)
        watch.panWatcher = watcher
        objc_setAssociatedObject(scrollView, &panWatcherKey, watcher, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        scrollView.panGestureRecognizer.addTarget(
            watcher,
            action: #selector(DockScrollPanWatcher.panStateDidChange(_:))
        )
        watches[id] = watch
        writeDebugLog(
            "\(logPrefix) observing \(NSStringFromClass(type(of: scrollView)))"
                + " contentSize=\(Int(scrollView.contentSize.width))x\(Int(scrollView.contentSize.height))"
                + " bounds=\(Int(scrollView.bounds.width))x\(Int(scrollView.bounds.height))"
        )
    }

    private static func clearScrollWatches() {
        for (_, watch) in watches {
            watch.observation?.invalidate()
            if let scrollView = watch.scrollView, let watcher = watch.panWatcher {
                watcher.stop()
                scrollView.panGestureRecognizer.removeTarget(
                    watcher,
                    action: #selector(DockScrollPanWatcher.panStateDidChange(_:))
                )
                objc_setAssociatedObject(scrollView, &panWatcherKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
        }
        watches.removeAll()
    }

    // MARK: - 收起 / 展开

    private static func collapse(animated: Bool, reason: String) {
        guard isCollapseEnabled, !collapsed else { return }
        guard let window = keyWindow() else { return }
        guard window.rootViewController?.presentedViewController == nil else { return }
        guard !fullPlayerIsVisible(in: window) else { return }
        guard DockCollapseGeometry.isCompact(width: window.bounds.width),
              let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window),
              let layout = DockCollapseGeometry.layout(windowSize: window.bounds.size, anchor: anchor) else {
            return
        }
        guard let host = MiniBarGlassPlate.visibleHost,
              host.window === window,
              host.bounds.height >= DockCollapseMetrics.minMiniBarHeight else { return }

        let view = overlay ?? makeOverlay()
        overlay = view
        view.frame = window.bounds
        if view.superview !== window {
            window.addSubview(view)
            window.bringSubviewToFront(view)
        }
        view.apply(layout: layout, playerHost: host)

        if translatedHost !== host {
            if let previous = translatedHost { restoreHostPresentation(previous) }
            prepareHost(host, in: window)
        }
        let target = hostTransform(host, rowMidY: layout.player.midY, in: window)

        collapsed = true
        currentLayout = layout
        lastToggleTime = CACurrentMediaTime()

        TabBarSystemGlass.setDockCollapsed(true, animated: animated)
        view.setActive(true, animated: animated)

        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: DockCollapseMetrics.enterDuration,
                delay: 0,
                usingSpringWithDamping: DockCollapseMetrics.springDamping,
                initialSpringVelocity: DockCollapseMetrics.springVelocity,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                MiniBarGlassPlate.setDockInlineWidth(layout.player.width)
                if host.transform != target { host.transform = target }
            }
        } else {
            MiniBarGlassPlate.setDockInlineWidth(layout.player.width)
            if host.transform != target { host.transform = target }
        }
        writeDebugLog(
            "\(logPrefix) collapsed (\(reason)) — home \(frameText(layout.homeButton))"
                + " player \(frameText(layout.player)) search \(frameText(layout.searchButton))"
        )
    }

    private static func expand(animated: Bool, reason: String) {
        guard collapsed else { return }
        collapsed = false
        currentLayout = nil
        lastToggleTime = CACurrentMediaTime()

        let host = translatedHost
        overlay?.setActive(false, animated: animated)
        TabBarSystemGlass.setDockCollapsed(false, animated: animated)

        let restore = {
            MiniBarGlassPlate.setDockInlineWidth(nil)
            host?.transform = .identity
        }
        if animated, !UIAccessibility.isReduceMotionEnabled, let host, host.window != nil {
            UIView.animate(
                withDuration: DockCollapseMetrics.exitDuration,
                delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: restore
            ) { _ in
                if !collapsed, translatedHost === host {
                    restoreHostPresentation(host)
                }
            }
        } else {
            restore()
            if let host { restoreHostPresentation(host) }
        }
        writeDebugLog("\(logPrefix) expanded (\(reason))")
    }

    /// 撤下收起态、还原真实迷你条与系统玻璃标签栏；设置关闭、全屏播放页、模态页或几何失效时走这里。
    private static func teardown(reason: String) {
        let hadDock = collapsed || overlay != nil
        if collapsed {
            expand(animated: false, reason: reason)
        } else {
            MiniBarGlassPlate.setDockInlineWidth(nil)
            if let host = translatedHost { restoreHostPresentation(host) }
            TabBarSystemGlass.setDockCollapsed(false, animated: false)
            overlay?.setActive(false, animated: false)
        }
        if let view = overlay {
            view.removeFromSuperview()
            overlay = nil
        }
        currentLayout = nil
        if hadDock {
            writeDebugLog("\(logPrefix) collapsed dock removed (\(reason))")
        }
    }

    // MARK: - 真实迷你条的位移、层级与裁剪

    private static func prepareHost(_ host: UIView, in window: UIWindow) {
        translatedHost = host
        savedHostZPosition = host.layer.zPosition
        if host.layer.zPosition < 1 { host.layer.zPosition = 1 }

        // 收起态迷你条会下移到标签栏原来的中线；沿途祖先若裁剪，先放开再在还原时写回。
        var ancestor = host.superview
        var hops = 0
        while let parent = ancestor, !(parent is UIWindow), hops < 6 {
            if parent.clipsToBounds {
                let parentMaxY = parent.convert(parent.bounds, to: window).maxY
                let smallSlot = parent.bounds.height > 0 && parent.bounds.height <= 180
                if smallSlot || parentMaxY < window.bounds.maxY - 20 {
                    if !releasedClips.contains(where: { $0.view === parent }) {
                        releasedClips.append(DockReleasedClip(view: parent, original: true))
                        parent.clipsToBounds = false
                    }
                }
            }
            ancestor = parent.superview
            hops += 1
        }
    }

    private static func restoreHostPresentation(_ host: UIView) {
        host.transform = .identity
        host.layer.zPosition = savedHostZPosition
        for record in releasedClips { record.view?.clipsToBounds = record.original }
        releasedClips.removeAll()
        if translatedHost === host { translatedHost = nil }
    }

    private static func hostTransform(_ host: UIView, rowMidY: CGFloat, in window: UIWindow) -> CGAffineTransform {
        let baseMidY: CGFloat
        if let superview = host.superview {
            baseMidY = superview.convert(host.center, to: window).y
        } else {
            baseMidY = host.center.y
        }
        let deltaY = rowMidY - baseMidY
        guard abs(deltaY) < 240 else { return .identity }
        return CGAffineTransform(translationX: 0, y: deltaY)
    }

    private static func applyHostTransform(_ host: UIView, rowMidY: CGFloat, in window: UIWindow) {
        let target = hostTransform(host, rowMidY: rowMidY, in: window)
        if host.transform != target { host.transform = target }
    }

    // MARK: - 圆钮动作与视图

    private static func homeTapped() {
        expand(animated: true, reason: "home tapped")
        if !TabBarSystemGlass.selectDockTab(.home) {
            writeDebugLog("\(logPrefix) Home tab could not be resolved")
        }
    }

    private static func searchTapped() {
        expand(animated: true, reason: "search tapped")
        if !TabBarSystemGlass.selectDockTab(.search) {
            writeDebugLog("\(logPrefix) Search tab could not be resolved")
        }
    }

    private static func makeOverlay() -> TabBarDockOverlayView {
        let view = TabBarDockOverlayView(frame: .zero)
        view.configure(
            homeLabel: "tab_bar_dock_home".localized,
            searchLabel: "tab_bar_dock_search".localized
        )
        view.onHome = { homeTapped() }
        view.onSearch = { searchTapped() }
        return view
    }

    // MARK: - 窗口与守卫

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow)
    }

    /// 展开态玻璃胶囊必须仍在窗口水平中轴附近：侧边抽屉把主容器整体右移后，窗口级
    /// overlay 不会跟着移，这时保持收起会让圆钮与页面错位，直接展开回原生栏。
    private static func isAnchored(_ anchor: CGRect, in window: UIWindow) -> Bool {
        abs(anchor.midX - window.bounds.midX) <= DockCollapseMetrics.maxAnchorOffsetFromCenter
    }

    /// 全屏播放页可能以导航 push 的方式盖住标签栏，而底下的 TabBar 视图仍在窗口里。
    /// 预加载但被盖住的 NPV / NowPlaying 控制器同样会挂着窗口、hidden=false、alpha=1，
    /// 所以还要量它是否覆盖屏幕主体，并且窗口中心点的命中确实落在它的视图里。
    private static func fullPlayerIsVisible(in window: UIWindow) -> Bool {
        guard let root = window.rootViewController else { return false }
        var queue: [UIViewController] = [root]
        var visited = 0
        while !queue.isEmpty, visited < 256 {
            let controller = queue.removeFirst()
            visited += 1
            let name = NSStringFromClass(type(of: controller))
            if name.contains("NPVScrollViewController") || name.contains("NowPlayingViewController") {
                if let view = controller.viewIfLoaded,
                   isEffectivelyVisible(view, in: window) {
                    let frame = view.convert(view.bounds, to: window)
                    let coversScreen = frame.width >= window.bounds.width * DockCollapseMetrics.fullPlayerMinWidthRatio
                        && frame.height >= window.bounds.height * DockCollapseMetrics.fullPlayerMinHeightRatio
                    let probe = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
                    let hit = window.hitTest(probe, with: nil)
                    if coversScreen, let hit, hit.isDescendant(of: view) {
                        return true
                    }
                }
            }
            queue.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController { queue.append(presented) }
        }
        return false
    }

    private static func isEffectivelyVisible(_ view: UIView, in window: UIWindow) -> Bool {
        guard view.window === window else { return false }
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha < DockCollapseMetrics.visibleAlphaThreshold { return false }
            if node === window { return true }
            current = node.superview
        }
        return false
    }

    private static func frameText(_ rect: CGRect) -> String {
        "\(Int(rect.origin.x)),\(Int(rect.origin.y)),\(Int(rect.width))x\(Int(rect.height))"
    }
}

/// 挂在滚动视图自带 pan 手势上的只读采样器，不改手势状态、delegate 或触摸分发。
private final class DockScrollPanWatcher: NSObject {
    private weak var scrollView: UIScrollView?
    private(set) var isPanActive = false
    private var displayLink: CADisplayLink?
    private var lastActivityTime: CFTimeInterval = 0

    init(scrollView: UIScrollView) {
        self.scrollView = scrollView
        super.init()
    }

    deinit {
        displayLink?.invalidate()
    }

    @objc func panStateDidChange(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            isPanActive = true
        case .ended, .cancelled, .failed:
            isPanActive = false
        default:
            return
        }
        lastActivityTime = CACurrentMediaTime()
        startDisplayLink()
        sample()
    }

    /// pan 的回调在不同 UIKit 版本上不保证每帧都送；拖拽期间用 display link 按帧读
    /// `contentOffset`，松手后再跟一小段减速，采样不依赖 `isDragging` 或 KVO 的时序。
    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayTick() {
        guard let scrollView else {
            stopDisplayLink()
            return
        }
        let active = isPanActive
            || scrollView.isDragging
            || scrollView.isTracking
            || scrollView.isDecelerating
        if !active, CACurrentMediaTime() - lastActivityTime > DockCollapseMetrics.panDisplayLinkGrace {
            stopDisplayLink()
            return
        }
        sample()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// 观察被摘除时同时停掉逐帧采样，避免手势没有正常结束而留下常驻 display link。
    func stop() {
        isPanActive = false
        stopDisplayLink()
    }

    private func sample() {
        guard let scrollView else { return }
        onMainThreadSync {
            TabBarDockCollapse.handleScroll(
                scrollView,
                offset: scrollView.contentOffset,
                source: .panGesture
            )
        }
    }
}

// MARK: - 滚动挂点

struct TabBarDockScrollGroup: HookGroup {}

class TabBarDockScrollHook: ClassHook<UIScrollView> {
    typealias Group = TabBarDockScrollGroup
    static let targetName = "UIScrollView"

    func setContentOffset(_ contentOffset: CGPoint) {
        orig.setContentOffset(contentOffset)
        let scrollView = self.target
        onMainThreadSync {
            TabBarDockCollapse.handleScroll(
                scrollView,
                offset: contentOffset,
                source: .contentOffsetHook
            )
        }
    }
}

func activateTabBarDockCollapse() {
    guard GlassCapsule.hasSystemGlass else {
        writeDebugLog("[DockCollapse] skipped — no system glass on this iOS")
        return
    }
    TabBarDockScrollGroup().activate()
    writeDebugLog("[DockCollapse] scroll hook installed on UIScrollView")
}
