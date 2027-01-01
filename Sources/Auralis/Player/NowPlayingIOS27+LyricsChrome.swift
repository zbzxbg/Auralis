import Foundation
import MediaPlayer
import UIKit

// 「AM 听歌页」页内歌词：静置后底部按键组退场，缩略图、歌名艺人、歌词与署名留下。
//
// `LyricsChromeAutoHideState` 决定什么时候退场 / 回来；这里只负责三件 UIKit 的事：
// 记录参与淡出的视图及其原始 alpha、退场时盖一层只负责唤回的透明控制、把真实触摸
// 喂给状态机。歌词自动跟随滚动、播放进度和每拍重排都不算交互。
//
// 横屏两栏有自己的自建控件行，不参与这里的自动退场（保持常显）。

/// 只观察触摸、从不识别任何手势：不取消也不延迟原有控件的触摸。
final class NowPlayingIOS27LyricsTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {

    var onTouchesBegan: (() -> Void)?
    var onTouchesEnded: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        delegate = self
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouchesBegan?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouchesEnded?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouchesEnded?()
    }

    override func reset() {
        super.reset()
        onTouchesEnded?()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        canPrevent otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        canBePreventedBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }
}

/// 按键组退场时铺在整页最上面：这一下只负责唤回，不落到歌词行或任何按键上。
final class NowPlayingIOS27LyricsWakeControl: UIControl {

    var onWake: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        isAccessibilityElement = false
        addTarget(self, action: #selector(handleWake), for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @objc private func handleWake() {
        onWake?()
    }
}

@MainActor
extension NowPlayingIOS27 {

    // MARK: - 状态

    static let lyricsChromeWakeIdentifier = "auralis-ios27-lyrics-wake"
    static let lyricsChromeLikeButtonIdentifier = "Components.UI.AddToButton"

    static var lyricsChromeState = LyricsChromeAutoHideState(
        now: ProcessInfo.processInfo.systemUptime
    )
    private static weak var lyricsChromePage: UIView?
    private static var lyricsChromeObserver: NowPlayingIOS27LyricsTouchObserver?
    private static weak var lyricsChromeWake: NowPlayingIOS27LyricsWakeControl?
    /// 当前被我们淡出的视图及其淡出前的 alpha（收起歌词 / 离开页面时逐个写回）。
    private static var lyricsChromeFaded: [ObjectIdentifier: (view: UIView, alpha: CGFloat)] = [:]

    private static var lyricsChromeNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    // MARK: - 每拍入口

    /// 在 `layout(in:)` 之后调用：推进状态机的计时，并把动作落到页面上。
    @discardableResult
    static func reconcileLyricsChromeAutoHide(in page: UIView) -> Bool {
        let now = lyricsChromeNow
        if lyricsChromePage !== page {
            restoreLyricsChromeViews(animated: false)
            removeLyricsChromeWake()
            detachLyricsChromeObserver()
            lyricsChromePage = page
            lyricsChromeState = LyricsChromeAutoHideState(now: now)
        }

        let active = lyricsModeActive && lyricsModeRevealed && !isLandscapePage(page)
        if active {
            ensureLyricsChromeObserver(in: page)
        } else {
            detachLyricsChromeObserver()
        }

        let canHide = active && lyricsChromeCanAutoHide(in: page)
        let action = lyricsChromeState.tick(at: now, canHide: canHide)
        return applyLyricsChromeAction(action, in: page)
    }

    /// 收起歌词 / 离开页面 / 关开关：按键组立即回到可见，拆掉观察者与唤回层。
    static func resetLyricsChromeAutoHide() {
        _ = lyricsChromeState.reset(at: lyricsChromeNow)
        restoreLyricsChromeViews(animated: false)
        removeLyricsChromeWake()
        detachLyricsChromeObserver()
        lyricsChromePage = nil
    }

    /// 转到横屏两栏之前先把退场状态收干净：那一档的自建控件行要量原生行的位置，
    /// 行还停在 alpha 0 时量不到。
    static func prepareLyricsChromeForLayout(in page: UIView) {
        guard isLandscapePage(page) else { return }
        guard lyricsChromeState.isHidden
            || !lyricsChromeFaded.isEmpty
            || lyricsChromeWake != nil else { return }
        resetLyricsChromeAutoHide()
    }

    // MARK: - 什么时候可以退场

    private static func lyricsChromeCanAutoHide(in page: UIView) -> Bool {
        guard isEnabled,
              lyricsModeActive,
              lyricsModeRevealed,
              !isLandscapePage(page),
              page.window != nil,
              UIApplication.shared.applicationState == .active,
              !UIAccessibility.isVoiceOverRunning,
              !NowPlayingPodcastFallback.isActive else {
            return false
        }
        guard let container = NowPlayingLyricsPlate.lastContainer, container.window != nil else {
            return false
        }
        guard lyricsChromePlaybackIsRunning() else { return false }
        return !lyricsChromeCoveredByPresentedController(page)
    }

    private static func lyricsChromePlaybackIsRunning() -> Bool {
        let center = MPNowPlayingInfoCenter.default()
        if let rate = center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber {
            return rate.doubleValue > 0
        }
        return center.playbackState == .playing
    }

    /// 页面之上是否还盖着别的控制器（菜单、歌词偏移面板、人声面板、弹窗…）。
    private static func lyricsChromeCoveredByPresentedController(_ page: UIView) -> Bool {
        guard let root = page.window?.rootViewController else { return false }
        var top: UIViewController? = root
        var depth = 0
        while let presented = top?.presentedViewController, depth < 16 {
            if presented.isBeingDismissed { break }
            top = presented
            depth += 1
        }
        guard let top else { return false }
        guard let topView = top.viewIfLoaded else { return true }
        return !(topView === page || page.isDescendant(of: topView))
    }

    // MARK: - 触摸

    private static func ensureLyricsChromeObserver(in page: UIView) {
        if let observer = lyricsChromeObserver, observer.view === page { return }
        detachLyricsChromeObserver()
        let observer = NowPlayingIOS27LyricsTouchObserver(target: nil, action: nil)
        observer.onTouchesBegan = {
            onMainThreadSync { NowPlayingIOS27.lyricsChromeTouchBegan() }
        }
        observer.onTouchesEnded = {
            onMainThreadSync { NowPlayingIOS27.lyricsChromeTouchEnded() }
        }
        page.addGestureRecognizer(observer)
        lyricsChromeObserver = observer
    }

    private static func detachLyricsChromeObserver() {
        if let observer = lyricsChromeObserver {
            observer.view?.removeGestureRecognizer(observer)
        }
        lyricsChromeObserver = nil
    }

    private static func lyricsChromeTouchBegan() {
        guard lyricsChromePage?.window != nil || lastPage?.window != nil else { return }
        lyricsChromeState.touchBegan(at: lyricsChromeNow)
    }

    private static func lyricsChromeTouchEnded() {
        guard let page = lyricsChromePage ?? lastPage, page.window != nil else { return }
        let action = lyricsChromeState.touchEnded(at: lyricsChromeNow)
        _ = applyLyricsChromeAction(action, in: page)
    }

    private static func lyricsChromeWakeTapped(in page: UIView) {
        let action = lyricsChromeState.noteActivity(at: lyricsChromeNow)
        _ = applyLyricsChromeAction(action, in: page)
    }

    // MARK: - 唤回层

    private static func ensureLyricsChromeWake(in page: UIView) {
        let control: NowPlayingIOS27LyricsWakeControl
        if let existing = lyricsChromeWake, existing.superview === page {
            control = existing
        } else {
            lyricsChromeWake?.onWake = nil
            lyricsChromeWake?.removeFromSuperview()
            let fresh = NowPlayingIOS27LyricsWakeControl(frame: page.bounds)
            fresh.accessibilityIdentifier = lyricsChromeWakeIdentifier
            fresh.onWake = { [weak page] in
                guard let page else { return }
                onMainThreadSync { NowPlayingIOS27.lyricsChromeWakeTapped(in: page) }
            }
            page.addSubview(fresh)
            lyricsChromeWake = fresh
            control = fresh
        }
        if control.frame != page.bounds { control.frame = page.bounds }
        if page.subviews.last !== control { page.bringSubviewToFront(control) }
    }

    private static func removeLyricsChromeWake() {
        lyricsChromeWake?.onWake = nil
        lyricsChromeWake?.removeFromSuperview()
        lyricsChromeWake = nil
    }

    // MARK: - 淡出 / 写回

    @discardableResult
    private static func applyLyricsChromeAction(
        _ action: LyricsChromeAutoHideState.Action,
        in page: UIView
    ) -> Bool {
        switch action {
        case .hide:
            fadeOutLyricsChrome(in: page, animated: true)
            ensureLyricsChromeWake(in: page)
            applyLyricsChromeGeometry(in: page, animated: true)
            writeDebugLog("[\(logTag)] lyrics chrome — controls hidden after idle")
            return true
        case .show:
            let hadWake = lyricsChromeWake != nil
            removeLyricsChromeWake()
            let changed = restoreLyricsChromeViews(animated: true)
            applyLyricsChromeGeometry(in: page, animated: true)
            writeDebugLog("[\(logTag)] lyrics chrome — controls back")
            return changed || hadWake
        case .none:
            break
        }
        guard lyricsChromeState.isHidden else {
            if lyricsChromeWake != nil {
                removeLyricsChromeWake()
                return true
            }
            return false
        }
        // 仍是隐藏态：布局每拍可能把自绘字形 / 新控件重新写成可见 —— 这里补按下去。
        ensureLyricsChromeWake(in: page)
        return reassertLyricsChromeHidden(in: page)
    }

    /// 首次退场：记下每个候选视图当前的 alpha，再一起淡到 0。
    @discardableResult
    private static func fadeOutLyricsChrome(in page: UIView, animated: Bool) -> Bool {
        let targets = registerLyricsChromeCandidates(in: page)
        let views = lyricsChromeFaded.values.map { $0.view }
        guard !views.isEmpty else { return false }
        var changed = !targets.isEmpty
        for view in views where view.alpha != 0 { changed = true }
        guard changed else { return false }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: AMMotion.fadeOut,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
            ) {
                for view in views { view.alpha = 0 }
            }
        } else {
            for view in views { view.alpha = 0 }
        }
        return true
    }

    /// 隐藏期间每拍的幂等复查：只记新出现的视图，已记下的一律保持 alpha 0（不做动画）。
    @discardableResult
    private static func reassertLyricsChromeHidden(in page: UIView) -> Bool {
        _ = registerLyricsChromeCandidates(in: page)
        var changed = false
        for entry in lyricsChromeFaded.values where entry.view.alpha != 0 {
            entry.view.alpha = 0
            changed = true
        }
        return changed
    }

    /// 候选视图里新出现的、当前确实可见的那些登记进淡出表，返回这一拍新登记的视图。
    @discardableResult
    private static func registerLyricsChromeCandidates(in page: UIView) -> [UIView] {
        var newly: [UIView] = []
        for view in lyricsChromeCandidateViews(in: page) {
            let key = ObjectIdentifier(view)
            guard lyricsChromeFaded[key] == nil else { continue }
            let base = view.alpha
            guard base > 0.01 else { continue }
            lyricsChromeFaded[key] = (view: view, alpha: base)
            newly.append(view)
        }
        return newly
    }

    /// 写回所有被淡出的视图；幂等，表空时什么都不做。
    @discardableResult
    private static func restoreLyricsChromeViews(animated: Bool) -> Bool {
        guard !lyricsChromeFaded.isEmpty else { return false }
        let entries = Array(lyricsChromeFaded.values)
        lyricsChromeFaded.removeAll()
        var changed = false
        for entry in entries where entry.view.alpha != entry.alpha { changed = true }
        guard changed else { return false }
        let apply = {
            for entry in entries { entry.view.alpha = entry.alpha }
        }
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: AMMotion.fadeIn,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                animations: apply
            )
        } else {
            apply()
        }
        return true
    }

    /// 按键组都藏起来之后仍留在页面上的控件：底排里除标题行之外的所有行、
    /// 收藏键、我们自绘的工具行字形与替身、循环徽标、卡拉OK键、音量行。
    private static func lyricsChromeCandidateViews(in page: UIView) -> [UIView] {
        var views: [UIView] = []
        func add(_ view: UIView?) {
            guard let view else { return }
            guard view === page || view.isDescendant(of: page) else { return }
            guard !views.contains(where: { $0 === view }) else { return }
            views.append(view)
        }

        let storedStack: UIView? = {
            guard let stack = bottomStack, stack === page || stack.isDescendant(of: page) else {
                return nil
            }
            return stack
        }()
        let storedTitle: UIView? = {
            guard let title = titleRow, title === page || title.isDescendant(of: page) else {
                return nil
            }
            return title
        }()
        if let stack = storedStack ?? bottomStackView(in: page),
           let title = storedTitle ?? titleRowView(in: page) {
            for row in stack.subviews {
                if row === title || title.isDescendant(of: row) || row.isDescendant(of: title) {
                    continue
                }
                add(row)
            }
        }
        add(visibleView(identifier: lyricsChromeLikeButtonIdentifier, in: page))
        for glyph in footerGlyphs.allObjects { add(glyph) }
        add(footerRelay)
        add(repeatPill)
        add(repeatRelay)
        add(NowPlayingKaraokeButton.chromeView)
        add(NowPlayingPageOverlay.volumeRowView)
        add(movedConnectHolder)
        return views
    }
}
