import Foundation
import UIKit
import MediaPlayer
import QuartzCore
import ObjectiveC.runtime
import Orion

fileprivate enum DockScrollSampleSource {
    case offsetObserver
    case contentOffsetHook
    case panGesture
}

/// 滚动时把标签栏收成「Home 圆钮 + 紧凑迷你条 + 搜索圆钮」的调度器。
///
/// 展开态仍由 `TabBarSystemGlass` 与 `MiniBarGlassPlate` 负责；这里只在收起期间
/// 暂时隐藏两者，并显示独立的 `TabBarDockCollapsedView`。收起态的触摸由 overlay
/// 自己接管：圆钮转发到 Spotify 原生标签项，播放暂停复用既有的播放控制。
@MainActor
enum TabBarDockCollapse {

    private static let logPrefix = "[DockCollapse]"

    private static var collapsed = false
    private static weak var overlay: TabBarDockCollapsedView?
    private static weak var activeWindow: UIWindow?
    private static var currentLayout: DockCollapseLayout?
    private static var lastToggleTime: CFTimeInterval = 0
    private static var trackerKey: UInt8 = 0
    private static var panWatcherKey: UInt8 = 0
    private static var didReportOpenFailure = false
    private static weak var observedScrollView: UIScrollView?
    private static var scrollObservation: NSKeyValueObservation?
    private static var didLogFirstScrollSample = false
    private static var didLogFirstPanSample = false
    private static var didLogActiveCustomDock = false
    private static var reportedSkipReasons = Set<String>()
    private static var optimisticSelectionSlot: Int?
    private static var optimisticSelectionUntil: CFTimeInterval = 0

    static var isCollapsed: Bool { collapsed }

    /// 只在有真系统玻璃的 iPhone 上启用；iPad 与旧系统保持原来的展开态。
    static var isSupported: Bool {
        GlassCapsule.hasSystemGlass && !UIDevice.current.isIpad
    }

    static var isEnabled: Bool {
        isSupported
            && GlassLayout.tabBarSystemGlassEnabled
    }

    /// 收起动作只由滚动开关控制；关掉后仍保留自绘展开栏。
    static var isCollapseEnabled: Bool {
        isEnabled && UserDefaults.tabBarCollapseOnScroll
    }

    private struct PlayerSnapshot {
        let title: String
        let artist: String
        let artworkURL: URL?
        let isPlaying: Bool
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
            teardown(reason: "not compact")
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
            teardown(reason: "presented above")
            return
        }
        guard let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window) else {
            noteSkip("anchor unavailable")
            teardown(reason: "dock unavailable")
            return
        }
        guard MiniBarGlassPlate.dockVisibleHost != nil else {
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
            teardown(reason: "switch off")
            return
        }
        if collapsed, !isCollapseEnabled {
            expand(animated: false, reason: "switch off")
            return
        }
        reconcile()
    }

    /// 蹭 `DeclutterChrome.reconcile` 既有的约 0.3s 节拍：展开态刷新自绘栏的图标 / 选中项，
    /// 收起态另外刷新歌名 / 播放态并重排窗口尺寸；条件失效时撤下自绘栏、还原原生玻璃。
    static func reconcile() {
        refreshScrollObservation()
        guard isEnabled else {
            teardown(reason: "disabled")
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
        guard let anchor = TabBarSystemGlass.dockAnchorRect(in: window) else {
            teardown(reason: "tab bar anchor unavailable")
            return
        }
        guard isAnchored(anchor, in: window) else {
            teardown(reason: "tab bar anchor moved off-center")
            return
        }
        let items = TabBarSystemGlass.dockTabSnapshots()
        guard !items.isEmpty else {
            teardown(reason: "no tab items")
            return
        }

        let view = overlay ?? makeOverlay()
        overlay = view
        activeWindow = window
        view.frame = window.bounds
        if view.superview !== window {
            window.addSubview(view)
            window.bringSubviewToFront(view)
        }
        if !TabBarSystemGlass.isDockHidden {
            TabBarSystemGlass.setDockCollapsed(true, animated: false)
        }
        if !didLogActiveCustomDock {
            didLogActiveCustomDock = true
            writeDebugLog(
                "\(logPrefix) custom dock active — expanded bar \(frameText(anchor))"
                    + " items=\(items.count) slots=\(items.map(\.slot))"
            )
        }
        view.updateContent(items: items, selectedSlot: effectiveSelectedSlot())

        if collapsed {
            if let layout = DockCollapseGeometry.layout(windowSize: window.bounds.size, anchor: anchor),
               MiniBarGlassPlate.dockVisibleHost != nil {
                if currentLayout != layout {
                    view.apply(layout: layout)
                    currentLayout = layout
                }
                MiniBarGlassPlate.enforceDockHidden()
                TabBarSystemGlass.enforceDockCollapsedPresentation()

                if let snapshot = currentSnapshot() {
                    updatePlayer(view, snapshot: snapshot)
                    return
                }
                expand(animated: false, reason: "no track metadata")
            } else {
                expand(animated: false, reason: "mini player unavailable")
            }
        }
        let blocking = DockCollapseGeometry.expandedBlockingRegion(
            windowSize: window.bounds.size,
            anchor: anchor
        )
        view.applyExpanded(anchor: anchor, blocking: blocking)
        currentLayout = nil
    }

    private static func effectiveSelectedSlot() -> Int? {
        let now = CACurrentMediaTime()
        if let pending = optimisticSelectionSlot {
            if now < optimisticSelectionUntil, TabBarSystemGlass.selectedDockSlot != pending {
                return pending
            }
            optimisticSelectionSlot = nil
        }
        let slot = TabBarSystemGlass.selectedDockSlot
        return slot >= 0 ? slot : nil
    }

    private static func noteSkip(_ reason: String) {
        guard reportedSkipReasons.insert(reason).inserted else { return }
        writeDebugLog("\(logPrefix) scroll sample skipped: \(reason)")
    }

    // MARK: - 跟踪当前页面的主滚动视图

    /// 每个节拍重新挑一次当前页面可见面积最大的纵向滚动视图，页面切换后观察自动搬过去。
    /// 拖拽样本由滚动视图自己的 pan 手势逐次驱动，不依赖 `setContentOffset` 被调用，
    /// 也不依赖回调时 `isDragging` 已经翻转；KVO 的 `contentOffset` 负责减速段与兜底。
    private static func refreshScrollObservation() {
        guard isEnabled, let window = keyWindow() else {
            scrollObservation = nil
            observedScrollView = nil
            return
        }
        guard let best = bestScrollView(in: window) else {
            scrollObservation = nil
            observedScrollView = nil
            return
        }
        observe(best)
    }

    private static func observe(_ scrollView: UIScrollView) {
        guard observedScrollView !== scrollView || scrollObservation == nil else { return }
        observedScrollView = scrollView
        scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak scrollView] _, _ in
            guard let scrollView else { return }
            onMainThreadSync {
                TabBarDockCollapse.handleScroll(
                    scrollView,
                    offset: scrollView.contentOffset,
                    source: .offsetObserver
                )
            }
        }
        installPanWatcher(on: scrollView)
        writeDebugLog(
            "\(logPrefix) observing \(NSStringFromClass(type(of: scrollView)))"
                + " contentSize=\(Int(scrollView.contentSize.width))x\(Int(scrollView.contentSize.height))"
                + " bounds=\(Int(scrollView.bounds.width))x\(Int(scrollView.bounds.height))"
        )
    }

    /// UIScrollView 的 pan 手势在每次拖拽更新时都会回调所有 target。挂一个只读观察者，
    /// 直接拿当前 `contentOffset` 喂给状态机：UIKit 在 iOS 27 上不经过
    /// `setContentOffset(_:)`，KVO 回调也可能早于 `isDragging` 变真。
    private static func installPanWatcher(on scrollView: UIScrollView) {
        guard objc_getAssociatedObject(scrollView, &panWatcherKey) == nil else { return }
        let watcher = DockScrollPanWatcher(scrollView: scrollView)
        objc_setAssociatedObject(scrollView, &panWatcherKey, watcher, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        scrollView.panGestureRecognizer.addTarget(watcher, action: #selector(DockScrollPanWatcher.panStateDidChange(_:)))
    }

    private static func bestScrollView(in window: UIWindow) -> UIScrollView? {
        var best: (view: UIScrollView, area: CGFloat)?
        var visited = 0
        var stack: [(UIView, Int)] = [(window, 0)]
        while let (view, depth) = stack.popLast() {
            visited += 1
            if visited > 6000 { break }
            if let scroll = view as? UIScrollView, isEligibleMainScroll(scroll) {
                let area = scroll.bounds.width * min(scroll.bounds.height, 900)
                if best == nil || area > best!.area { best = (scroll, area) }
            }
            if depth < 40 {
                for sub in view.subviews where !sub.isHidden && sub.alpha > DockCollapseMetrics.visibleAlphaThreshold {
                    stack.append((sub, depth + 1))
                }
            }
        }
        return best?.view
    }

    private static func isEligibleMainScroll(_ scroll: UIScrollView) -> Bool {
        guard scroll.window != nil, !scroll.isHidden,
              scroll.alpha >= DockCollapseMetrics.visibleAlphaThreshold else { return false }
        guard scroll.bounds.width > 120, scroll.bounds.height > 120 else { return false }
        return scroll.alwaysBounceVertical || scroll.contentSize.height > scroll.bounds.height + 1
    }

    // MARK: - 收起 / 展开

    private static func collapse(animated: Bool, reason: String) {
        guard isCollapseEnabled, !collapsed else { return }
        guard let window = keyWindow() else { return }
        guard window.rootViewController?.presentedViewController == nil else { return }
        guard !fullPlayerIsVisible(in: window),
              let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window),
              let layout = DockCollapseGeometry.layout(windowSize: window.bounds.size, anchor: anchor) else {
            return
        }
        guard let host = MiniBarGlassPlate.dockVisibleHost, host.window === window else { return }
        guard let snapshot = currentSnapshot() else { return }
        let items = TabBarSystemGlass.dockTabSnapshots()
        guard !items.isEmpty else { return }

        let view = overlay ?? makeOverlay()
        overlay = view
        activeWindow = window
        currentLayout = layout
        view.frame = window.bounds
        if view.superview !== window {
            window.addSubview(view)
            window.bringSubviewToFront(view)
        }
        view.applyExpanded(
            anchor: anchor,
            blocking: DockCollapseGeometry.expandedBlockingRegion(windowSize: window.bounds.size, anchor: anchor)
        )
        view.apply(layout: layout)
        view.updateContent(items: items, selectedSlot: effectiveSelectedSlot())
        updatePlayer(view, snapshot: snapshot)
        view.layoutIfNeeded()
        let nativeMiniFrame = host.convert(host.bounds, to: window)

        collapsed = true
        lastToggleTime = CACurrentMediaTime()
        TabBarSystemGlass.setDockCollapsed(true, animated: animated)
        MiniBarGlassPlate.setDockHidden(true)
        view.collapse(animated: animated, nativeMiniFrame: nativeMiniFrame)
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
        MiniBarGlassPlate.setDockHidden(false)
        overlay?.expand(animated: animated)
        writeDebugLog("\(logPrefix) expanded (\(reason))")
    }

    /// 撤下自绘栏并恢复原生系统玻璃；设置关闭、全屏播放页、模态页或几何失效时走这里。
    private static func teardown(reason: String) {
        let hadDock = overlay != nil || collapsed
        collapsed = false
        currentLayout = nil
        optimisticSelectionSlot = nil
        MiniBarGlassPlate.setDockHidden(false)
        TabBarSystemGlass.setDockCollapsed(false, animated: false)
        if let view = overlay {
            view.dismiss()
            view.removeFromSuperview()
            overlay = nil
        }
        activeWindow = nil
        if hadDock {
            lastToggleTime = CACurrentMediaTime()
            didLogActiveCustomDock = false
            writeDebugLog("\(logPrefix) custom dock removed (\(reason))")
        }
    }

    // MARK: - 收起态动作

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

    private static func expandedTabTapped(_ slot: Int) {
        guard !collapsed, let view = overlay else { return }
        view.setSelectedSlot(slot)
        optimisticSelectionSlot = slot
        optimisticSelectionUntil = CACurrentMediaTime() + DockCollapseMetrics.selectionEchoTimeout
        if !TabBarSystemGlass.selectDockSlot(slot) {
            writeDebugLog("\(logPrefix) expanded tab #\(slot) could not be forwarded")
        }
    }

    private static func openPlayer() {
        guard let host = MiniBarGlassPlate.dockSourceHost else { return }
        if TabBarSystemGlass.simulateNativeTap(in: host) { return }
        guard !didReportOpenFailure else { return }
        didReportOpenFailure = true
        writeDebugLog("\(logPrefix) compact player tap found no native tap handler on the mini bar")
    }

    private static func togglePlayback() {
        guard collapsed, let view = overlay else { return }
        let target = !view.playerView.isPlaying
        guard WordByWordPlaybackControl.togglePlayPause() else { return }
        view.playerView.setPlaying(
            target,
            playLabel: "tab_bar_dock_play".localized,
            pauseLabel: "tab_bar_dock_pause".localized
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + DockCollapseMetrics.stateRefreshDelay) {
            onMainThreadSync {
                guard collapsed else { return }
                reconcile()
            }
        }
    }

    // MARK: - 视图与快照

    private static func makeOverlay() -> TabBarDockCollapsedView {
        let view = TabBarDockCollapsedView(frame: .zero)
        view.configureButtons(
            homeLabel: "tab_bar_dock_home".localized,
            searchLabel: "tab_bar_dock_search".localized
        )
        view.onHome = { homeTapped() }
        view.onSearch = { searchTapped() }
        view.onSelectTab = { slot in expandedTabTapped(slot) }
        view.playerView.onOpen = { openPlayer() }
        view.playerView.onPlayPause = { togglePlayback() }
        return view
    }

    private static func updatePlayer(_ view: TabBarDockCollapsedView, snapshot: PlayerSnapshot) {
        view.playerView.configure(
            title: snapshot.title,
            artist: snapshot.artist,
            artworkURL: snapshot.artworkURL,
            isPlaying: snapshot.isPlaying,
            playLabel: "tab_bar_dock_play".localized,
            pauseLabel: "tab_bar_dock_pause".localized
        )
    }

    private static func currentSnapshot() -> PlayerSnapshot? {
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let track = statefulPlayer?.currentTrack()
        let rawTitle = track?.string(ifResponding: "trackTitle")
            ?? (info?[MPMediaItemPropertyTitle] as? String)
        guard let title = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        let rawArtist = track?.string(ifResponding: "artistTitle")
            ?? track?.string(ifResponding: "artistName")
            ?? (info?[MPMediaItemPropertyArtist] as? String)
        let artist = rawArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let isPlaying: Bool
        if let rate = info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber {
            isPlaying = rate.doubleValue > 0
        } else {
            isPlaying = MPNowPlayingInfoCenter.default().playbackState == .playing
        }
        return PlayerSnapshot(
            title: title,
            artist: artist,
            artworkURL: track.flatMap { LyricsArtworkResolver.artworkURL(for: $0) },
            isPlaying: isPlaying
        )
    }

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

/// 挂在 UIScrollView 自带 pan 手势上的只读采样器，不改手势状态、delegate 或触摸分发。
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
