import CoreGraphics
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError("FAIL: \(message)") }
}

func nearlyEqual(_ a: CGFloat, _ b: CGFloat, tolerance: CGFloat = 0.001) -> Bool {
    abs(a - b) <= tolerance
}

// MARK: - 几何

let compactWidths: [CGFloat] = [320, 375, 390, 393, 414, 430, 480, 519]
for width in compactWidths {
    let height: CGFloat = width <= 375 ? 667 : 896
    let window = CGSize(width: width, height: height)
    let anchor = CGRect(x: 27, y: height - 96, width: min(360, width - 42), height: 60)
    guard let layout = DockCollapseGeometry.layout(windowSize: window, anchor: anchor) else {
        fatalError("FAIL: compact width \(width) produced no layout")
    }
    let expectedDiameter = DockCollapseGeometry.circleDiameter(for: width)
    let expectedGap = DockCollapseGeometry.circleGap(for: width)
    let home = layout.homeButton
    let player = layout.player
    let search = layout.searchButton

    expect(home.minX >= 0 && search.maxX <= width, "\(width): side buttons leave the window")
    expect(player.minX >= 0 && player.maxX <= width, "\(width): inline player leaves the window")
    expect(nearlyEqual(home.width, expectedDiameter), "\(width): home diameter")
    expect(nearlyEqual(home.height, expectedDiameter), "\(width): home height")
    expect(nearlyEqual(search.width, expectedDiameter), "\(width): search diameter")
    expect(nearlyEqual(player.height, expectedDiameter), "\(width): player height matches the circle diameter")
    expect(nearlyEqual(home.height, player.height), "\(width): home and player share one height")
    expect(nearlyEqual(search.height, player.height), "\(width): search and player share one height")
    expect(nearlyEqual(home.minY, player.minY), "\(width): home and player share a top edge")
    expect(nearlyEqual(search.minY, player.minY), "\(width): search and player share a top edge")
    expect(nearlyEqual(player.maxY, search.maxY), "\(width): player and search share a bottom edge")
    expect(home.maxX < player.minX, "\(width): home overlaps player")
    expect(player.maxX < search.minX, "\(width): player overlaps search")
    expect(nearlyEqual(player.minX - home.maxX, expectedGap), "\(width): left gap")
    expect(nearlyEqual(search.minX - player.maxX, expectedGap), "\(width): right gap")
    expect(nearlyEqual(home.minX, width - search.maxX), "\(width): row is not horizontally symmetric")
    expect(nearlyEqual(home.midY, player.midY), "\(width): home is not centered on the row")
    expect(nearlyEqual(search.midY, player.midY), "\(width): search is not centered on the row")
    expect(home.minY >= 0 && player.minY >= 0 && search.maxY <= height, "\(width): row leaves vertically")
    expect(player.width >= DockCollapseMetrics.minInlineWidth, "\(width): player became too narrow")
    expect(layout.blockingRegion.contains(home.origin), "\(width): blocking band does not cover home")
    expect(layout.blockingRegion.contains(CGPoint(x: search.maxX - 1, y: search.maxY - 1)),
           "\(width): blocking band does not cover search")
    expect(layout.blockingRegion.contains(player.origin), "\(width): blocking band does not cover player")
    expect(layout.blockingRegion.contains(CGPoint(x: player.midX, y: player.maxY - 1)),
           "\(width): blocking band does not cover the bottom edge")
}

expect(DockCollapseGeometry.circleDiameter(for: 395) == 52, "395 uses the compact circle")
expect(DockCollapseGeometry.circleDiameter(for: 414) == 56, "414 uses the regular circle")
expect(DockCollapseGeometry.circleGap(for: 393) == 8, "393 uses the compact gap")
expect(DockCollapseGeometry.circleGap(for: 430) == 10, "430 uses the regular gap")

let regularWindow = CGSize(width: 414, height: 896)
let regularAnchor = CGRect(x: 27, y: 780, width: 360, height: 60)
let slotCenters = DockCollapseGeometry.expandedTabCenters(in: regularAnchor, count: 4)
expect(slotCenters.count == 4, "four expanded tab slots")
expect(nearlyEqual(slotCenters[0].x, 72), "Home starts under the first expanded slot")
expect(nearlyEqual(slotCenters[1].x, 162), "Search starts under the second expanded slot")
expect(nearlyEqual(slotCenters[2].x, 252), "third expanded slot")
expect(nearlyEqual(slotCenters[3].x, 342), "fourth expanded slot")
expect(slotCenters.allSatisfy { nearlyEqual($0.y, regularAnchor.midY) },
       "expanded slot centers share the capsule midY")
expect(DockCollapseGeometry.expandedTabCenters(in: regularAnchor, count: 0).isEmpty,
       "zero slot count has no centers")
expect(DockCollapseGeometry.expandedTabCenters(
    in: CGRect(x: 0, y: 0, width: 0, height: 60),
    count: 4
).isEmpty, "zero-width capsule has no slot centers")
guard let regular = DockCollapseGeometry.layout(windowSize: regularWindow, anchor: regularAnchor) else {
    fatalError("FAIL: regular compact layout missing")
}
expect(nearlyEqual(regular.homeButton.midY, regularAnchor.midY), "anchor midY should center the row")
expect(nearlyEqual(regular.player.midX, 414 / 2), "player should sit on the window center")

let expandedBlock = DockCollapseGeometry.expandedBlockingRegion(windowSize: regularWindow, anchor: regularAnchor)
expect(nearlyEqual(expandedBlock.minY, regularAnchor.minY - DockCollapseMetrics.expandedBlockingTopInset),
       "expanded dock blocking band starts just above the capsule")
expect(expandedBlock.width == regularWindow.width, "expanded dock blocking band spans the window")
expect(nearlyEqual(expandedBlock.maxY, regularWindow.height), "expanded dock blocking band reaches the bottom")
expect(!expandedBlock.contains(CGPoint(x: 200, y: regularAnchor.minY - 20)),
       "content above the expanded dock stays touchable")

guard let bottomClamped = DockCollapseGeometry.layout(
    windowSize: CGSize(width: 414, height: 896),
    anchor: CGRect(x: 27, y: 890, width: 360, height: 60)
) else { fatalError("FAIL: bottom-clamped layout missing") }
expect(bottomClamped.player.maxY <= 896, "a low anchor must clamp inside the window")
expect(nearlyEqual(bottomClamped.homeButton.midY, bottomClamped.player.midY), "clamped row must stay aligned")

expect(DockCollapseGeometry.layout(windowSize: CGSize(width: 520, height: 896), anchor: regularAnchor) == nil,
       "520 is not compact")
expect(DockCollapseGeometry.layout(windowSize: CGSize(width: 768, height: 1024), anchor: regularAnchor) == nil,
       "iPad width must not collapse")
expect(DockCollapseGeometry.layout(windowSize: CGSize(width: 414, height: 0), anchor: regularAnchor) == nil,
       "zero height has no layout")
expect(DockCollapseGeometry.layout(
    windowSize: regularWindow,
    anchor: CGRect(x: 0, y: 700, width: 0, height: 60)
) == nil, "zero-width anchor has no layout")

// MARK: - 方向累积状态机

func handle(
    _ tracker: inout DockCollapseTracker,
    y: CGFloat,
    topInset: CGFloat = 0,
    maxOffset: CGFloat = 1000,
    collapsed: Bool = false,
    elapsed: Double = .greatestFiniteMagnitude
) -> DockCollapseAction {
    tracker.handle(
        offsetY: y,
        relativeTopY: y + topInset,
        maxOffsetY: maxOffset,
        isCollapsed: collapsed,
        secondsSinceToggle: elapsed
    )
}

do {
    var tracker = DockCollapseTracker()
    expect(handle(&tracker, y: 100) == .none, "first sample only primes the tracker")
    expect(handle(&tracker, y: 110) == .none, "+10 is below the collapse threshold")
    expect(handle(&tracker, y: 125) == .none, "+25 is below the collapse threshold")
    expect(handle(&tracker, y: 145) == .collapse, "+45 accumulated should collapse")
    expect(handle(&tracker, y: 145, collapsed: true) == .none, "zero delta does nothing")
    expect(handle(&tracker, y: 140, collapsed: true) == .none, "-5 is below the expand threshold")
    expect(handle(&tracker, y: 125, collapsed: true) == .none, "-20 is below the expand threshold")
    expect(handle(&tracker, y: 110, collapsed: true) == .expand, "-35 accumulated should expand")
}

do {
    var tracker = DockCollapseTracker()
    _ = handle(&tracker, y: 100)
    expect(handle(&tracker, y: 125, elapsed: 0.05) == .none, "cooldown holds the collapse")
    expect(tracker.accumulatedDeltaY == 25, "movement during cooldown is still accumulated")
    expect(handle(&tracker, y: 139, elapsed: 0.30) == .collapse, "accumulation survives the cooldown")
}

do {
    var tracker = DockCollapseTracker()
    _ = handle(&tracker, y: 100)
    _ = handle(&tracker, y: 120)
    _ = handle(&tracker, y: 115)
    expect(tracker.accumulatedDeltaY < 0, "reversal restarts accumulation in the new direction")
    expect(handle(&tracker, y: 130) == .none, "a fresh +15 after reversal must not collapse")
    expect(tracker.accumulatedDeltaY > 0, "new direction has its own accumulation")

    var tiny = DockCollapseTracker()
    _ = handle(&tiny, y: 100)
    expect(handle(&tiny, y: 100.1) == .none, "sub-threshold jitter is ignored")
    expect(handle(&tiny, y: 130) == .none, "ignored jitter must not add to the next delta")
    expect(handle(&tiny, y: 170) == .collapse, "normal +40 still collapses")
}

do {
    var collapsed = DockCollapseTracker()
    _ = handle(&collapsed, y: 100, collapsed: true)
    expect(handle(&collapsed, y: 10, collapsed: true) == .expand, "near the top always expands")

    var fresh = DockCollapseTracker()
    _ = handle(&fresh, y: 5)
    expect(fresh.accumulatedDeltaY == 0, "near-top priming never accumulates")
    expect(handle(&fresh, y: -5) == .none, "rubber-band overscroll at the top never collapses")
}

do {
    var bottom = DockCollapseTracker()
    _ = handle(&bottom, y: 985)
    expect(handle(&bottom, y: 995) == .none, "bottom rubber band is ignored")
    expect(bottom.accumulatedDeltaY == 0, "bottom bounce must not accumulate")
    expect(handle(&bottom, y: 999) == .none, "continued bounce stays ignored")
    expect(handle(&bottom, y: 900) == .none, "leaving the bottom guard is still below expand distance")

    var huge = DockCollapseTracker()
    _ = handle(&huge, y: 100)
    expect(handle(&huge, y: 400) == .none, "a single jump larger than 120pt is ignored")
    expect(huge.accumulatedDeltaY == 0, "large jumps must not accumulate")
}

print("DockCollapse: all checks passed")
