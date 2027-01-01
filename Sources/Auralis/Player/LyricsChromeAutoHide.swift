import Foundation

// 「AM 听歌页」页内歌词：播放中静置一段时间后按键组退场，任何触摸让它回来。
//
// 纯逻辑，不碰 UIKit、不持有定时器：时间由调用方传入，每一拍由现有
// `DeclutterChrome` 复查节拍驱动。UI 那一侧见 `NowPlayingIOS27+LyricsChrome.swift`。
struct LyricsChromeAutoHideState: Equatable {

    enum Action: Equatable {
        case none
        case hide
        case show
    }

    /// 播放中连续多久没有触摸就退场。
    static let defaultDelay: TimeInterval = 5.0
    /// 相邻两拍隔得比这还久，说明时钟中途被挂起过（切后台、主线程停顿），
    /// 从这一拍重新计时，而不是一回来就立刻把按键收走。
    static let defaultMaximumTickGap: TimeInterval = 1.5

    let delay: TimeInterval
    let maximumTickGap: TimeInterval

    private(set) var isHidden: Bool
    private var lastActivity: TimeInterval
    private var isTouching: Bool
    private var wasEligible: Bool
    private var lastTick: TimeInterval?

    init(
        delay: TimeInterval = Self.defaultDelay,
        maximumTickGap: TimeInterval = Self.defaultMaximumTickGap,
        now: TimeInterval
    ) {
        self.delay = delay
        self.maximumTickGap = maximumTickGap
        isHidden = false
        lastActivity = now
        isTouching = false
        wasEligible = false
        lastTick = nil
    }

    /// 手指按下：按住期间不计时。
    mutating func touchBegan(at now: TimeInterval) {
        isTouching = true
        lastActivity = now
    }

    /// 手指抬起：重新给一整个静置窗口；退场状态下这一下只负责唤回。
    mutating func touchEnded(at now: TimeInterval) -> Action {
        isTouching = false
        lastActivity = now
        guard isHidden else { return .none }
        isHidden = false
        return .show
    }

    /// 一次不经过触摸的交互（点击替身按钮、切换歌词模式等）：重置计时，隐藏中则唤回。
    mutating func noteActivity(at now: TimeInterval) -> Action {
        lastActivity = now
        guard isHidden else { return .none }
        isHidden = false
        isTouching = false
        return .show
    }

    /// 每一拍的复查。`canHide` 为假（暂停、VoiceOver、被面板盖住、页面不在前台…）
    /// 时保持可见，并在条件恢复后的第一拍重新计时。
    mutating func tick(at now: TimeInterval, canHide: Bool) -> Action {
        if let lastTick, now - lastTick > maximumTickGap {
            lastActivity = now
            wasEligible = false
            self.lastTick = now
            if isHidden {
                isHidden = false
                isTouching = false
                return .show
            }
        } else {
            lastTick = now
        }

        guard canHide else {
            wasEligible = false
            lastActivity = now
            guard isHidden else { return .none }
            isHidden = false
            isTouching = false
            return .show
        }

        if !wasEligible {
            wasEligible = true
            lastActivity = now
        }

        guard !isHidden, !isTouching else { return .none }
        guard now - lastActivity >= delay else { return .none }
        isHidden = true
        return .hide
    }

    /// 收起歌词 / 离开页面：回到可见并清掉所有计时状态。
    mutating func reset(at now: TimeInterval) -> Action {
        let wasHidden = isHidden
        isHidden = false
        isTouching = false
        wasEligible = false
        lastActivity = now
        lastTick = nil
        return wasHidden ? .show : .none
    }
}
