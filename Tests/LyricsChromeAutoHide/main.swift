import Foundation

// 页内歌词按键组自动退场的状态机（纯 Foundation，不需要设备）。
//
// 跑法：
//   swiftc Sources/Auralis/Player/LyricsChromeAutoHide.swift \
//          Tests/LyricsChromeAutoHide/main.swift \
//          -o /tmp/lyrics-chrome-auto-hide-tests && /tmp/lyrics-chrome-auto-hide-tests

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

// MARK: - 默认常量

require(LyricsChromeAutoHideState.defaultDelay == 5.0, "the idle window is five seconds")
require(
    LyricsChromeAutoHideState.defaultMaximumTickGap > 0
        && LyricsChromeAutoHideState.defaultMaximumTickGap < LyricsChromeAutoHideState.defaultDelay,
    "a suspended clock must be detected well before the idle window elapses"
)

// MARK: - 播放中静置到点才退场

var state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
require(!state.isHidden, "starts visible")
require(state.tick(at: 0, canHide: true) == .none, "the first eligible tick only starts the clock")
require(state.tick(at: 4.75, canHide: true) == .none, "still visible just before the idle window")
require(!state.isHidden, "not hidden before the deadline")
require(state.tick(at: 5, canHide: true) == .hide, "hides once the idle window elapses")
require(state.isHidden, "hidden after the hide action")
require(state.tick(at: 5.5, canHide: true) == .none, "hides only once, not on every tick")

// MARK: - 交互重置计时；自动滚动不参与（它不调用状态机）

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
_ = state.tick(at: 0, canHide: true)
require(state.noteActivity(at: 4) == .none, "activity while visible does not emit an action")
require(state.tick(at: 8.75, canHide: true) == .none, "activity pushed the deadline back")
require(state.tick(at: 9, canHide: true) == .hide, "hides five seconds after the last activity")

// MARK: - 按住不计时，松手重新给一整个窗口

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
_ = state.tick(at: 0, canHide: true)
state.touchBegan(at: 1)
require(state.tick(at: 10, canHide: true) == .none, "a held finger keeps the controls up")
require(!state.isHidden, "never hides while touching")
require(state.touchEnded(at: 10.5) == .none, "lifting a finger while visible emits nothing")
require(state.tick(at: 15.25, canHide: true) == .none, "the window restarts on lift")
require(state.tick(at: 15.5, canHide: true) == .hide, "hides five seconds after lift")

// MARK: - 暂停 / 不满足条件：立即唤回并停表，恢复后重新计时

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
_ = state.tick(at: 0, canHide: true)
require(state.tick(at: 5, canHide: true) == .hide, "hidden before pause")
require(state.tick(at: 5.5, canHide: false) == .show, "pause brings the controls back")
require(!state.isHidden, "visible after pause")
require(state.tick(at: 20, canHide: false) == .none, "stays visible while ineligible")
require(state.tick(at: 20.5, canHide: true) == .none, "becoming eligible only starts the clock")
require(state.tick(at: 25.25, canHide: true) == .none, "still visible before the resumed deadline")
require(state.tick(at: 25.5, canHide: true) == .hide, "hides again after a full window of playback")

// MARK: - 不满足条件时永远不退场

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
for step in 0...20 {
    require(state.tick(at: Double(step) * 0.5, canHide: false) == .none, "ineligible never hides")
}
require(!state.isHidden, "still visible after a long ineligible stretch")

// MARK: - 时钟被挂起（切后台 / 主线程停顿）后回来不立刻退场

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 1.5, now: 0)
require(state.tick(at: 0, canHide: true) == .none, "clock starts")
require(state.tick(at: 10, canHide: true) == .none, "a ten-second gap restarts instead of hiding")
require(!state.isHidden, "not hidden after resuming from a suspended clock")
for step in 1...9 {
    require(
        state.tick(at: 10.0 + Double(step) * 0.5, canHide: true) == .none,
        "still visible before the fresh deadline (step \(step))"
    )
}
require(state.tick(at: 15, canHide: true) == .hide, "hides after a full fresh window")

// MARK: - 隐藏中：一次触摸只负责唤回

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
_ = state.tick(at: 0, canHide: true)
require(state.tick(at: 5, canHide: true) == .hide, "hidden first")
state.touchBegan(at: 5.5)
require(state.isHidden, "touch down keeps it hidden until the gesture ends")
require(state.touchEnded(at: 6) == .show, "lifting the finger brings the controls back")
require(!state.isHidden, "visible after the wake touch")
require(state.tick(at: 10.75, canHide: true) == .none, "the wake touch restarts the window")
require(state.tick(at: 11, canHide: true) == .hide, "hides again five seconds after the wake touch")

// noteActivity（替身按钮的点击）同样能唤回并恢复计时
require(state.noteActivity(at: 12) == .show, "a forwarded tap wakes the hidden controls")
require(!state.isHidden, "visible after the forwarded tap")
require(state.tick(at: 16.75, canHide: true) == .none, "still visible before the new deadline")
require(state.tick(at: 17, canHide: true) == .hide, "hides again after the new deadline")

// 隐藏中时钟被挂起：回来先唤回，不保持隐藏
state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 1.5, now: 0)
for step in 0...5 {
    let action = state.tick(at: Double(step), canHide: true)
    if step < 5 {
        require(action == .none, "no early hide at tick \(step)")
    } else {
        require(action == .hide, "hides on the fifth second")
    }
}
require(state.tick(at: 10, canHide: true) == .show, "a suspended clock wakes the controls")
require(!state.isHidden, "visible after a suspended-clock resume")

// MARK: - 收起歌词：强制回到可见并清空计时

state = LyricsChromeAutoHideState(delay: 5, maximumTickGap: 100, now: 0)
_ = state.tick(at: 0, canHide: true)
require(state.tick(at: 5, canHide: true) == .hide, "hidden before reset")
require(state.reset(at: 10) == .show, "reset reports that controls were hidden")
require(!state.isHidden, "reset leaves the controls visible")
require(state.tick(at: 10.5, canHide: true) == .none, "reset clears the old deadline")
require(state.tick(at: 15.5, canHide: true) == .hide, "a full fresh window is required after reset")

print("lyrics chrome auto-hide: all assertions passed")
