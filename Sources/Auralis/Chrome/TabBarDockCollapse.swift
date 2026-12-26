import Foundation
import UIKit
import MediaPlayer
import QuartzCore
import ObjectiveC.runtime
import Orion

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
    private static var didReportOpenFailure = false

    static var isCollapsed: Bool { collapsed }

    /// 只在有真系统玻璃的 iPhone 上启用；iPad 与旧系统保持原来的展开态。
    static var isSupported: Bool {
        GlassCapsule.hasSystemGlass && !UIDevice.current.isIpad
    }

    static var isEnabled: Bool {
        isSupported
            && GlassLayout.tabBarSystemGlassEnabled
            && UserDefaults.tabBarCollapseOnScroll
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

    static func handleScroll(_ scrollView: UIScrollView, offset: CGPoint) {
        guard isEnabled else { return }
        guard !(scrollView is UITextView) else { return }
        guard scrollView.isDragging || scrollView.isTracking || scrollView.isDecelerating else { return }
        guard let window = scrollView.window, DockCollapseGeometry.isCompact(width: window.bounds.width) else {
            if collapsed { expand(animated: false, reason: "not compact") }
            return
        }
        guard scrollView.contentSize.height > scrollView.bounds.height + DockCollapseMetrics.minContentOverflow else {
            return
        }
        guard scrollView.bounds.height >= window.bounds.height * DockCollapseMetrics.minViewportHeightRatio else {
            return
        }
        guard window.rootViewController?.presentedViewController == nil else {
            if collapsed { expand(animated: false, reason: "presented above") }
            return
        }
        guard let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              isAnchored(anchor, in: window),
              MiniBarGlassPlate.dockVisibleHost != nil else {
            if collapsed { expand(animated: false, reason: "dock unavailable") }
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
        guard !isEnabled else { return }
        expand(animated: false, reason: "switch off")
    }

    /// 蹭 `DeclutterChrome.reconcile` 既有的约 0.3s 节拍：只在收起期间做功课。
    /// 负责刷新歌名 / 播放态、重排改变的窗口尺寸、以及发现宿主失效时立刻还原。
    static func reconcile() {
        guard collapsed else { return }
        guard isEnabled, let window = activeWindow, let view = overlay else {
            expand(animated: false, reason: "conditions ended")
            return
        }
        guard window.rootViewController?.presentedViewController == nil,
              DockCollapseGeometry.isCompact(width: window.bounds.width),
              let anchor = TabBarSystemGlass.dockAnchorRect(in: window),
              !fullPlayerIsVisible(in: window),
              isAnchored(anchor, in: window),
              MiniBarGlassPlate.dockVisibleHost != nil,
              let layout = DockCollapseGeometry.layout(windowSize: window.bounds.size, anchor: anchor) else {
            expand(animated: false, reason: "conditions ended")
            return
        }
        if currentLayout != layout || view.superview !== window {
            view.frame = window.bounds
            view.apply(layout: layout)
            currentLayout = layout
            if view.superview !== window {
                window.addSubview(view)
                window.bringSubviewToFront(view)
            }
        }
        MiniBarGlassPlate.enforceDockHidden()
        TabBarSystemGlass.enforceDockCollapsedPresentation()

        guard let snapshot = currentSnapshot() else {
            expand(animated: false, reason: "no track metadata")
            return
        }
        updatePlayer(view, snapshot: snapshot)
    }

    // MARK: - 收起 / 展开

    private static func collapse(animated: Bool, reason: String) {
        guard isEnabled, !collapsed else { return }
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

        let view = overlay ?? makeOverlay()
        overlay = view
        activeWindow = window
        currentLayout = layout
        view.frame = window.bounds
        view.apply(layout: layout)
        updatePlayer(view, snapshot: snapshot)
        window.addSubview(view)
        window.bringSubviewToFront(view)

        collapsed = true
        lastToggleTime = CACurrentMediaTime()
        TabBarSystemGlass.setDockCollapsed(true, animated: animated)
        MiniBarGlassPlate.setDockHidden(true)

        if animated, !UIAccessibility.isReduceMotionEnabled {
            let scale = DockCollapseMetrics.appearScale
            view.alpha = 0
            view.homeButton.transform = CGAffineTransform(scaleX: scale, y: scale)
            view.searchButton.transform = CGAffineTransform(scaleX: scale, y: scale)
            view.isUserInteractionEnabled = true
            UIView.animate(
                withDuration: DockCollapseMetrics.enterDuration,
                delay: 0,
                usingSpringWithDamping: DockCollapseMetrics.springDamping,
                initialSpringVelocity: DockCollapseMetrics.springVelocity,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                view.alpha = 1
                view.homeButton.transform = .identity
                view.searchButton.transform = .identity
            }
        } else {
            view.alpha = 1
            view.homeButton.transform = .identity
            view.searchButton.transform = .identity
            view.isUserInteractionEnabled = true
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

        let closing = overlay
        closing?.isUserInteractionEnabled = false
        MiniBarGlassPlate.setDockHidden(false)
        TabBarSystemGlass.setDockCollapsed(false, animated: animated)

        guard let closing else {
            writeDebugLog("\(logPrefix) expanded (\(reason))")
            return
        }
        let finish: () -> Void = {
            closing.removeFromSuperview()
            if overlay === closing { overlay = nil }
        }
        if animated, !UIAccessibility.isReduceMotionEnabled,
           closing.alpha >= DockCollapseMetrics.visibleAlphaThreshold {
            let scale = DockCollapseMetrics.appearScale
            UIView.animate(
                withDuration: DockCollapseMetrics.exitDuration,
                delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                closing.alpha = 0
                closing.homeButton.transform = CGAffineTransform(scaleX: scale, y: scale)
                closing.searchButton.transform = CGAffineTransform(scaleX: scale, y: scale)
            } completion: { _ in
                finish()
            }
        } else {
            closing.alpha = 0
            finish()
        }
        writeDebugLog("\(logPrefix) expanded (\(reason))")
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
    /// 只认真正挂在窗口上的 NPV / NowPlaying 控制器，避免把别的 tab 里离屏的实例算进来。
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
                   view.window === window,
                   !view.isHidden,
                   view.alpha >= DockCollapseMetrics.visibleAlphaThreshold {
                    return true
                }
            }
            queue.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController { queue.append(presented) }
        }
        return false
    }

    private static func frameText(_ rect: CGRect) -> String {
        "\(Int(rect.origin.x)),\(Int(rect.origin.y)),\(Int(rect.width))x\(Int(rect.height))"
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
            TabBarDockCollapse.handleScroll(scrollView, offset: contentOffset)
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
