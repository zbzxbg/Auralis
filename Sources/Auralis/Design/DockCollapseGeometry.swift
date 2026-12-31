import CoreGraphics
import Foundation

/// 滚动收起标签栏的纯几何、阈值与动效参数。
///
/// 与 `LayoutGeometry` 一样不碰 UIKit：CI 可以把这份文件和 `Tests/DockCollapse` 直接编成
/// macOS 可执行文件，验证各种屏宽下三段式布局不越界、方向累积状态机不会来回抖。
enum DockCollapseMetrics {

    // MARK: 触发条件

    static let compactWidthLimit: CGFloat = 520
    static let minContentOverflow: CGFloat = 120
    static let minViewportHeightRatio: CGFloat = 0.45
    static let minTrackerDelta: CGFloat = 0.2
    static let maxTrackerDelta: CGFloat = 120
    static let topExpandDistance: CGFloat = 12
    static let collapseMinTopDistance: CGFloat = 28
    static let maxAnchorOffsetFromCenter: CGFloat = 44
    static let fullPlayerMinWidthRatio: CGFloat = 0.8
    static let fullPlayerMinHeightRatio: CGFloat = 0.6
    static let bottomBounceGuard: CGFloat = 8
    static let collapseAccumulatedDistance: CGFloat = 38
    static let expandAccumulatedDistance: CGFloat = -28
    static let toggleCooldown: Double = 0.22

    static let visibleAlphaThreshold: CGFloat = 0.05
    static let minMiniBarHeight: CGFloat = 36

    // MARK: 收起态布局

    static let compactCircleWidthLimit: CGFloat = 395
    static let compactCircleDiameter: CGFloat = 52
    static let regularCircleDiameter: CGFloat = 56
    static let compactCircleGap: CGFloat = 8
    static let regularCircleGap: CGFloat = 10
    static let horizontalInset: CGFloat = 21
    static let minSpanWidth: CGFloat = 200
    static let minInlineWidth: CGFloat = 140
    static let expandedBlockingTopInset: CGFloat = 8

    // MARK: 动效

    static let enterDuration: TimeInterval = 0.38
    static let exitDuration: TimeInterval = 0.24
    static let fadeDuration: TimeInterval = 0.22
    static let springDamping: CGFloat = 0.84
    static let springVelocity: CGFloat = 0.30
    static let pressDuration: TimeInterval = 0.16
    static let pressScale: CGFloat = 0.92
    /// Home / 搜索从展开态标签格的位置起飞时先缩到的比例。
    static let originScale: CGFloat = 0.72
    static let minimumPlayerOriginScale: CGFloat = 0.5
    static let visibleAlpha: CGFloat = 1
    static let expandedTabSlotCount: Int = 4
    static let slotCenterOffset: CGFloat = 0.5
    static let appearScale: CGFloat = 0.82
    /// 收起态播放器淡出时缩到的比例（展开时用）。
    static let playerExitScale: CGFloat = 0.90
    static let stateRefreshDelay: TimeInterval = 0.20
    static let selectionEchoTimeout: TimeInterval = 0.6
    static let panDisplayLinkGrace: TimeInterval = 0.18

    // MARK: 紧凑迷你条

    static let iconPointSize: CGFloat = 20
    static let titleSize: CGFloat = 14
    static let artistSize: CGFloat = 11
    static let titleHeight: CGFloat = 17
    static let artistHeight: CGFloat = 14
    static let textSpacing: CGFloat = 1
    static let densePlayerWidth: CGFloat = 200
    static let playerPaddingRegular: CGFloat = 12
    static let playerPaddingDense: CGFloat = 10
    static let playerArtworkRegular: CGFloat = 40
    static let playerArtworkDense: CGFloat = 34
    static let playerGapRegular: CGFloat = 10
    static let playerGapDense: CGFloat = 8
    static let playerPlaySide: CGFloat = 36
    static let artworkCorner: CGFloat = 7
    static let placeholderPointSize: CGFloat = 16
    static let artworkCacheLimit: Int = 24
    static let artworkResponseLimit: Int = 8 * 1024 * 1024
    static let nativeTapSearchDepth: Int = 12
    static let nativeTapAncestorDepth: Int = 2
}

/// 收起后三个控件的窗口坐标与底部拦截区域。
struct DockCollapseLayout: Equatable {
    let homeButton: CGRect
    let player: CGRect
    let searchButton: CGRect
    /// 收起态占据的底部整带（全宽到窗口底）：落在其中、又没命中三个控件的触摸由 overlay
    /// 吞掉，不能再落到透明但仍可点的 Spotify 原生标签项上。
    let blockingRegion: CGRect
}

enum DockCollapseGeometry {

    static func isCompact(width: CGFloat) -> Bool {
        width > .zero && width < DockCollapseMetrics.compactWidthLimit
    }

    static func circleDiameter(for width: CGFloat) -> CGFloat {
        width <= DockCollapseMetrics.compactCircleWidthLimit
            ? DockCollapseMetrics.compactCircleDiameter
            : DockCollapseMetrics.regularCircleDiameter
    }

    static func circleGap(for width: CGFloat) -> CGFloat {
        width <= DockCollapseMetrics.compactCircleWidthLimit
            ? DockCollapseMetrics.compactCircleGap
            : DockCollapseMetrics.regularCircleGap
    }

    /// 以展开态玻璃胶囊的垂直中线为锚点，排出一行：
    /// 左 Home 圆钮、中间紧凑迷你条、右搜索圆钮；左右外沿与整行中轴等距。
    ///
    /// 三个控件**同高**：圆钮直径同时就是中间胶囊的高度（56pt，窄屏 52pt）。
    /// 中间胶囊是自绘的紧凑播放器，不再把 60pt 高的真实迷你条缩进这一行。
    static func layout(windowSize: CGSize, anchor: CGRect) -> DockCollapseLayout? {
        let width = windowSize.width
        let height = windowSize.height
        guard isCompact(width: width), height > .zero, anchor.width > .zero else { return nil }

        let diameter = circleDiameter(for: width)
        let gap = circleGap(for: width)
        let sideReserve = diameter + gap
        let inset = DockCollapseMetrics.horizontalInset
        let spanWidth = max(DockCollapseMetrics.minSpanWidth, width - inset * 2)
        let playerWidth = spanWidth - sideReserve * 2
        guard playerWidth >= DockCollapseMetrics.minInlineWidth else { return nil }

        let rowHeight = diameter
        let halfRow = rowHeight / 2
        let midY = min(max(anchor.midY, halfRow), height - halfRow)
        let rowY = midY - halfRow

        let home = CGRect(x: inset, y: rowY, width: diameter, height: rowHeight)
        let player = CGRect(x: inset + sideReserve, y: rowY, width: playerWidth, height: rowHeight)
        let search = CGRect(x: width - inset - diameter, y: rowY, width: diameter, height: rowHeight)
        let blocking = CGRect(x: .zero, y: rowY, width: width, height: max(.zero, height - rowY))
        return DockCollapseLayout(
            homeButton: home,
            player: player,
            searchButton: search,
            blockingRegion: blocking
        )
    }

    /// 自绘展开栏占住的底部整带：胶囊下方到窗口底都吞掉，避免触摸穿到透明的原生栏。
    static func expandedBlockingRegion(windowSize: CGSize, anchor: CGRect) -> CGRect {
        let top = min(max(.zero, anchor.minY - DockCollapseMetrics.expandedBlockingTopInset), windowSize.height)
        return CGRect(x: .zero, y: top, width: windowSize.width, height: max(.zero, windowSize.height - top))
    }

    /// 展开态标签栏里每一格的中心（窗口坐标）：胶囊宽度等分，Home / 搜索分别是前两格。
    /// 收起动画从这两个位置起飞，展开时再飞回去。
    static func expandedTabCenters(
        in anchor: CGRect,
        count: Int = DockCollapseMetrics.expandedTabSlotCount
    ) -> [CGPoint] {
        guard count > .zero, anchor.width > .zero else { return [] }
        let itemWidth = anchor.width / CGFloat(count)
        return (0..<count).map { index in
            CGPoint(
                x: anchor.minX + itemWidth * (CGFloat(index) + DockCollapseMetrics.slotCenterOffset),
                y: anchor.midY
            )
        }
    }
}

enum DockCollapseAction: Equatable {
    case none
    case collapse
    case expand
}

/// 单个滚动视图的方向累积状态。
///
/// 收起看的是"往列表深处连续滚了多少"，不是当前位置够不够低：手指一停、方向反转、
/// 到顶或到底回弹都会清掉累积量。这样短列表里一次轻扫不会把栏收走，底部橡皮筋也不会
/// 被误判成继续下滚。
struct DockCollapseTracker {
    var lastOffsetY: CGFloat?
    var accumulatedDeltaY: CGFloat = 0

    mutating func reset() {
        lastOffsetY = nil
        accumulatedDeltaY = 0
    }

    /// - Parameters:
    ///   - offsetY: 当前 `contentOffset.y`。
    ///   - relativeTopY: `offsetY + adjustedContentInset.top`，0 为列表真正顶部。
    ///   - maxOffsetY: `contentSize.height - bounds.height + adjustedContentInset.bottom`。
    ///   - isCollapsed: 当前是否已经收起。
    ///   - secondsSinceToggle: 距上次收/展的秒数；首次调用可传 `.greatestFiniteMagnitude`。
    mutating func handle(
        offsetY: CGFloat,
        relativeTopY: CGFloat,
        maxOffsetY: CGFloat,
        isCollapsed: Bool,
        secondsSinceToggle: Double
    ) -> DockCollapseAction {
        defer { lastOffsetY = offsetY }
        guard let previous = lastOffsetY else {
            accumulatedDeltaY = 0
            return .none
        }

        let delta = offsetY - previous
        guard abs(delta) >= DockCollapseMetrics.minTrackerDelta,
              abs(delta) <= DockCollapseMetrics.maxTrackerDelta else { return .none }

        if relativeTopY <= DockCollapseMetrics.topExpandDistance {
            accumulatedDeltaY = 0
            return isCollapsed ? .expand : .none
        }

        if offsetY > maxOffsetY - DockCollapseMetrics.bottomBounceGuard {
            return .none
        }

        if (delta > 0 && accumulatedDeltaY < 0) || (delta < 0 && accumulatedDeltaY > 0) {
            accumulatedDeltaY = 0
        }
        accumulatedDeltaY += delta

        guard secondsSinceToggle >= DockCollapseMetrics.toggleCooldown else { return .none }

        if !isCollapsed,
           accumulatedDeltaY >= DockCollapseMetrics.collapseAccumulatedDistance,
           relativeTopY > DockCollapseMetrics.collapseMinTopDistance {
            accumulatedDeltaY = 0
            return .collapse
        }
        if isCollapsed, accumulatedDeltaY <= DockCollapseMetrics.expandAccumulatedDistance {
            accumulatedDeltaY = 0
            return .expand
        }
        return .none
    }
}
