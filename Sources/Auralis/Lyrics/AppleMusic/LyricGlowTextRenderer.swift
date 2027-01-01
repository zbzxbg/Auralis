import CoreGraphics
import SwiftUI

// 移植自 MeloX `MeloX/Features/Player/Lyrics/Shared/LyricGlowTextRenderer.swift`（GPL-3.0）。
//
// 这是整套观感的核心渲染器
//
// 绘制模型：每个**字**是一个 layout run，渲染器对它做三件事——
// 1. 先画「未唱」副本（暗、可选模糊、按焦点进度补 opacity）
// 2. 再画「已唱」副本，但用一条**带羽化的线性渐变**裁出前沿之后的部分
// （前沿位置由 `LyricHighlightRevealProgress` 给出）
// 3. 光晕是从**同一个被裁剪的已唱副本**再模糊两份、以 plusLighter 叠加出来的，
// 所以光晕只出现在已唱的字上、贴着前沿走
//
// 这套东西**必须 iOS 18 起**（`TextRenderer` / `Text.Layout` / `GraphicsContext`），
// 因此整个类型带 `@available` 门禁；老系统走 UIKit 的降级实现。
//
// 绘制带时间轴的字形。
//
// 每个字形在「已唱」样式横向揭开的过程中保持自己的「未唱」样式。
// 长音使用逐字错开的强调包络：每个字形围绕自身中心膨胀、绽放、回落，
// 同时后续字形进入同一动画。所有变换过程中光晕与文字保持同一合成层。
@available(iOS 26.0, *)
struct LyricGlowTextRenderer: TextRenderer {
    struct Style: Equatable, Sendable {
        let glowRadius: CGFloat
        let glowOpacity: Double
        let glowsLongSyllablesOnly: Bool
        let longSyllableDetectionMode: LyricsLongSyllableDetectionMode
        let longSyllableDurationThreshold: TimeInterval
        let unplayedOpacity: Double
        let focusOpacityEndpoints: LyricFocusOpacityEndpoints?
        let maximumUnplayedBlurRadius: CGFloat
        let playedRise: CGFloat
        let maximumLongSyllableScale: CGFloat
        let longSyllableExpansionPadding: CGFloat
        let highlightGradientWidth: CGFloat
        let lineProgressionGradientFeather: CGFloat?
        let highlightGradientReduction: CGFloat
        let lineFinishProgressAnimationDuration: TimeInterval?
        let liftMode: LyricsLiftMode
        /// 主歌词字号；ruby 注音字号按 `LyricRubyMetrics` 从这里折算。
        let primaryFontSize: CGFloat

        fileprivate var drawsGlow: Bool {
            glowRadius > 0 && glowOpacity > 0
        }
    }

    struct LayoutConfiguration: Equatable, Sendable {
        let width: CGFloat?
        let centersLines: Bool
        /// 居右行（对唱另一端）：SwiftUI 侧按 `.leading` 排版，右对齐与超宽缩放都在这里完成。
        let trailsLines: Bool
        let trailingVisualOverflow: CGFloat

        init(
            width: CGFloat?,
            centersLines: Bool,
            trailsLines: Bool = false,
            trailingVisualOverflow: CGFloat = 0
        ) {
            self.width = width
            self.centersLines = centersLines
            self.trailsLines = trailsLines
            self.trailingVisualOverflow = trailingVisualOverflow
        }

        fileprivate var constrainedWidth: CGFloat? {
            guard let width, width.isFinite, width > 0 else { return nil }
            return width
        }
    }

    static let glowTailDuration: TimeInterval = 0.55

    var playbackTime: TimeInterval
    let style: Style
    let layoutConfiguration: LayoutConfiguration
    let appliesTimingEffects: Bool
    var timingEffectsStrength: Double
    let primaryColor: Color

    /// 只让**焦点强度**参与 SwiftUI 动画；`playbackTime` 不进来。
    ///
    /// 这个值每帧都在换。以前它也在 `animatableData` 里，又在外层用
    /// `.transaction { $0.animation = nil }` 把整个动画都关掉来避免"拖影" ——
    /// 副作用是 `isFocused` 切换时 `timingEffectsStrength` 的过渡也一起被关掉，
    /// 换行没有从旧行淡出、新行淡入的动画。现在播放时间仍按新值逐帧直接重绘，
    /// 只有强度会被 `.animation(_:value:isFocused)` 插值。
    var animatableData: Double {
        get {
            timingEffectsStrength
        }
        set {
            timingEffectsStrength = newValue
        }
    }

    var displayPadding: EdgeInsets {
        let padding = style.glowRadius * Metrics.displayPaddingMultiplier
        let expansionPadding = max(style.longSyllableExpansionPadding, 0)
        return EdgeInsets(
            top: padding + max(style.playedRise, 0) + expansionPadding,
            leading: padding + expansionPadding,
            bottom: padding + expansionPadding,
            trailing:
                padding
                + expansionPadding
                + max(layoutConfiguration.trailingVisualOverflow, 0)
        )
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let effectsStrength = effectiveTimingEffectsStrength
        if layoutConfiguration.centersLines || layoutConfiguration.trailsLines {
            // TextRenderer 会先按 leading display padding 把绘制整体右移。
            // 居中的行与交给渲染器定位的居右行，坐标由 SwiftUI 布局直接给出，
            // 必须抵消这段只用于栅格化（光晕、长音膨胀）的偏移，
            // 否则居右行会被整体推出右边界。左对齐行保持原有内缩。
            context.translateBy(x: -displayPadding.leading, y: 0)
        }

        // 居右行（对唱另一端）：SwiftUI 侧按 `.leading` 排版并固定宽度，
        // 这里把每条视觉行的右沿贴到排版宽度的右端，整段按最宽行统一缩放。
        let trailingEdge: CGFloat? = layoutConfiguration.trailsLines
            ? (layoutConfiguration.constrainedWidth
                ?? layout.lazy.map { $0.typographicBounds.rect.maxX }.max())
            : nil
        let drawingScale = layoutConfiguration.trailsLines
            ? LyricLineFitting.drawingScale(
                for: layout,
                constrainedWidth: layoutConfiguration.constrainedWidth,
                trailingSafety: style.longSyllableExpansionPadding
            )
            : nil

        for line in layout {
            var lineContext = context
            if let trailingEdge {
                if let transform = LyricLineFitting.trailingDrawingTransform(
                    for: line,
                    scale: drawingScale ?? 1,
                    trailingEdge: trailingEdge
                ) {
                    lineContext.concatenate(transform)
                }
            } else if let transform = LyricLineFitting.drawingTransform(
                for: line,
                constrainedWidth: layoutConfiguration.constrainedWidth,
                centersLine: layoutConfiguration.centersLines,
                trailingSafety: style.longSyllableExpansionPadding
            ) {
                lineContext.addFilter(
                    .projectionTransform(ProjectionTransform(transform))
                )
            }

            let rubyUnits = rubyLayoutUnits(in: line)

            for run in line {
                let horizontalOffset =
                    run[LyricRubyPlacementTextAttribute.self]?
                        .horizontalOffset ?? 0
                var runContext = lineContext
                if horizontalOffset != 0 {
                    runContext.translateBy(
                        x: horizontalOffset,
                        y: 0
                    )
                }
                if effectsStrength > 0 {
                    draw(
                        run,
                        effectsStrength: effectsStrength,
                        in: &runContext
                    )
                } else {
                    runContext.draw(run)
                }
            }

            for unit in rubyUnits {
                drawRuby(unit, in: &lineContext)
            }
        }
    }

    // MARK: - Ruby 注音

    /// 把同一行里同一音节拆出来的多个基字 run 合并定位；每个注音单元画一次。
    private func rubyLayoutUnits(
        in line: Text.Layout.Line
    ) -> [RubyLayoutUnit] {
        var order: [Int] = []
        var boundsByUnit: [Int: CGRect] = [:]
        var annotationByUnit: [Int: LyricRubyAnnotation] = [:]

        for run in line {
            guard let ruby = run[LyricRubyTextAttribute.self],
                  !ruby.fragments.isEmpty else { continue }
            var rect = run.typographicBounds.rect
            let horizontalOffset =
                run[LyricRubyPlacementTextAttribute.self]?.horizontalOffset ?? 0
            if horizontalOffset != 0 {
                rect = rect.offsetBy(dx: horizontalOffset, dy: 0)
            }
            guard rect.width.isFinite, rect.height.isFinite else { continue }
            if let existing = boundsByUnit[ruby.unitIndex] {
                boundsByUnit[ruby.unitIndex] = existing.union(rect)
            } else {
                boundsByUnit[ruby.unitIndex] = rect
                annotationByUnit[ruby.unitIndex] = LyricRubyAnnotation(
                    unitIndex: ruby.unitIndex,
                    fragments: ruby.fragments
                )
                order.append(ruby.unitIndex)
            }
        }

        return order.compactMap { unitIndex in
            guard let bounds = boundsByUnit[unitIndex],
                  let annotation = annotationByUnit[unitIndex] else { return nil }
            return RubyLayoutUnit(annotation: annotation, bounds: bounds)
        }
    }

    private func drawRuby(
        _ unit: RubyLayoutUnit,
        in context: inout GraphicsContext
    ) {
        let rubyFontSize = LyricRubyMetrics.fontSize(
            forPrimaryFontSize: style.primaryFontSize
        )
        guard rubyFontSize > 0 else { return }
        let fragments = unit.annotation.fragments.filter { !$0.text.isEmpty }
        guard !fragments.isEmpty else { return }

        let measureSize = CGSize(width: 10_000, height: 10_000)
        var laidOut: [(
            resolved: GraphicsContext.ResolvedText,
            width: CGFloat
        )] = []
        var totalWidth: CGFloat = 0
        for fragment in fragments {
            let opacity = rubyFragmentOpacity(for: fragment)
            let text = Text(fragment.text)
                .font(.system(size: rubyFontSize, weight: .medium))
                .foregroundStyle(primaryColor.opacity(opacity))
            let resolved = context.resolve(text)
            let measured = resolved.measure(in: measureSize)
            let width = measured.width.isFinite ? max(measured.width, 0) : 0
            laidOut.append((resolved: resolved, width: width))
            totalWidth += width
        }

        var cursorX = unit.bounds.midX - totalWidth / 2
        let baselineY = unit.bounds.minY - LyricRubyMetrics.bottomGap
        for item in laidOut {
            context.draw(
                item.resolved,
                at: CGPoint(x: cursorX + item.width / 2, y: baselineY),
                anchor: .bottom
            )
            cursorX += item.width
        }
    }

    /// 未唱到的读音跟随“未唱”透明度，唱到的分片变亮；
    /// 分片进行中按自己的起止时间线性过渡。
    private func rubyFragmentOpacity(
        for fragment: LyricRubyAnnotationFragment
    ) -> Double {
        let effectsStrength = effectiveTimingEffectsStrength
        guard effectsStrength > 0 else { return 1 }
        let upcomingOpacity: Double
        if let endpoints = style.focusOpacityEndpoints {
            upcomingOpacity = endpoints.relativeUpcomingOpacity(at: effectsStrength)
        } else {
            upcomingOpacity = 1
                - (1 - unitProgress(style.unplayedOpacity)) * effectsStrength
        }
        let progress = rubyFragmentProgress(for: fragment)
        return upcomingOpacity + (1 - upcomingOpacity) * progress
    }

    private func rubyFragmentProgress(
        for fragment: LyricRubyAnnotationFragment
    ) -> Double {
        guard playbackTime >= fragment.startTime else { return 0 }
        guard playbackTime < fragment.endTime else { return 1 }
        let duration = fragment.endTime - fragment.startTime
        guard duration > 0 else { return 1 }
        return unitProgress((playbackTime - fragment.startTime) / duration)
    }

    // MARK: - 前沿遮罩

    private func revealMask(
        for run: Text.Layout.Run,
        timing: LyricTimingTextAttribute
    ) -> RevealMask? {
        guard !timing.isWhitespace,
              playbackTime >= timing.startTime else {
            return nil
        }

        let bounds = run.typographicBounds.rect
        guard bounds.width.isFinite,
              bounds.width > 0 else {
            return nil
        }

        let progress = LyricHighlightRevealProgress.progress(
            playbackTime: playbackTime,
            timing: timing,
            detectionMode: style.longSyllableDetectionMode,
            durationThreshold: style.longSyllableDurationThreshold,
            lineFinishProgressAnimationDuration:
                style.lineFinishProgressAnimationDuration
        )
        let gradientWidth = style.highlightGradientWidth.isFinite
            ? max(style.highlightGradientWidth, 0.1)
            : Metrics.defaultHighlightGradientWidth
        let gradientReduction = style.highlightGradientReduction.isFinite
            ? min(max(style.highlightGradientReduction, 0), 1)
            : Metrics.defaultHighlightGradientReduction
        let featherWidth: CGFloat
        if let profileFeather = style.lineProgressionGradientFeather,
           profileFeather.isFinite,
           profileFeather > 0 {
            featherWidth = max(
                profileFeather,
                Metrics.minimumRevealFeatherWidth
            )
        } else {
            featherWidth = max(
                bounds.width * gradientWidth,
                Metrics.minimumRevealFeatherWidth
            )
        }
        let direction = run.layoutDirection
        let frontX: CGFloat
        if direction == .rightToLeft {
            frontX = bounds.maxX + featherWidth
                - (bounds.width + featherWidth) * CGFloat(progress)
        } else {
            frontX = bounds.minX - featherWidth
                + (bounds.width + featherWidth) * CGFloat(progress)
        }

        return RevealMask(
            frontX: frontX,
            featherWidth: featherWidth,
            gradient: highlightGradient(
                reduction: Double(gradientReduction),
                layoutDirection: direction
            ),
            layoutDirection: direction
        )
    }

    private func highlightGradient(
        reduction: Double,
        layoutDirection: LayoutDirection
    ) -> Gradient {
        let reduction = min(max(reduction, 0), 1)
        let stopCount = Metrics.highlightGradientStopCount
        let stops = (0...stopCount).map { index in
            let location = Double(index) / Double(stopCount)
            let distanceFromFront = layoutDirection == .rightToLeft
                ? 1 - location
                : location
            let remainingHighlight = 1 - distanceFromFront
            let opacity = remainingHighlight
                * (1 - reduction * distanceFromFront)

            return Gradient.Stop(
                color: .white.opacity(opacity),
                location: CGFloat(location)
            )
        }
        return Gradient(stops: stops)
    }

    // MARK: - 单 run 绘制

    private func draw(
        _ run: Text.Layout.Run,
        effectsStrength: Double,
        in context: inout GraphicsContext
    ) {
        guard let timing = run[LyricTimingTextAttribute.self] else {
            context.draw(run)
            return
        }

        let state = visualState(for: timing)
        let bounds = run.typographicBounds.rect
        var runContext = context
        applyLift(
            to: &runContext,
            progress: state.liftProgress,
            effectsStrength: effectsStrength
        )
        let expansionScale =
            1
            + (state.expansionScale - 1)
                * CGFloat(effectsStrength)
        let rawExpansionOffset = expansionOffset(
            layoutDirection: run.layoutDirection,
            bounds: bounds,
            emphasis: state.emphasis
        )
        let expansionOffset = CGSize(
            width: rawExpansionOffset.width * CGFloat(effectsStrength),
            height: rawExpansionOffset.height * CGFloat(effectsStrength)
        )
        if expansionScale != 1 || expansionOffset != .zero {
            applyExpansion(
                to: &runContext,
                scale: expansionScale,
                anchor: CGPoint(x: bounds.midX, y: bounds.midY),
                offset: expansionOffset
            )
        }

        drawUnplayed(
            run,
            blurRadius: state.unplayedBlurRadius * CGFloat(effectsStrength),
            effectsStrength: effectsStrength,
            in: &runContext
        )
        let revealMask = revealMask(for: run, timing: timing)
        guard let revealMask else { return }

        drawPlayed(
            run,
            revealMask: revealMask,
            glowStrength: state.glowStrength,
            in: &runContext
        )
    }

    private func visualState(
        for timing: LyricTimingTextAttribute
    ) -> RunVisualState {
        let rawProgress = playedProgress(for: timing)
        let emphasis = LyricLongToneEmphasis.state(
            playbackTime: playbackTime,
            timing: timing,
            detectionMode: style.longSyllableDetectionMode,
            durationThreshold: style.longSyllableDurationThreshold
        )
        let glowStrength: Double
        if style.drawsGlow, emphasis.isLongTone {
            glowStrength = emphasis.envelope * emphasis.glowAmount
        } else if style.drawsGlow,
                  !style.glowsLongSyllablesOnly,
                  rawProgress > 0 {
            glowStrength = ordinaryGlowStrength(
                for: timing,
                rawProgress: rawProgress
            )
        } else {
            glowStrength = 0
        }

        return RunVisualState(
            liftProgress: liftProgress(for: timing),
            expansionScale: 1
                + (max(style.maximumLongSyllableScale, 1) - 1)
                    * CGFloat(emphasis.envelope * emphasis.expansionAmount),
            emphasis: emphasis,
            unplayedBlurRadius: unplayedBlurRadius(for: timing),
            glowStrength: glowStrength
        )
    }

    private func liftProgress(
        for timing: LyricTimingTextAttribute
    ) -> Double {
        let liftStartTime = style.liftMode == .word
            ? timing.wordStartTime
            : timing.startTime
        let liftEndTime = style.liftMode == .word
            ? timing.wordEndTime
            : timing.endTime
        guard playbackTime > liftStartTime else { return 0 }

        let transitionEndTime = liftEndTime
            + Metrics.liftContinuationDuration
        let transitionDuration = transitionEndTime - liftStartTime
        guard transitionDuration > 0 else { return 1 }
        return smootherStep(
            (playbackTime - liftStartTime) / transitionDuration
        )
    }

    private func expansionOffset(
        layoutDirection: LayoutDirection,
        bounds: CGRect,
        emphasis: LyricLongToneEmphasis.State
    ) -> CGSize {
        emphasis.expansionOffset(
            layoutDirection: layoutDirection,
            glyphBounds: bounds
        )
    }

    private func drawUnplayed(
        _ run: Text.Layout.Run,
        blurRadius: CGFloat,
        effectsStrength: Double,
        in context: inout GraphicsContext
    ) {
        var unplayedContext = context
        if let focusOpacityEndpoints = style.focusOpacityEndpoints {
            // 在外层 opacity 之内，所以要按「绝对值」补偿，而不是再乘一次淡出。
            unplayedContext.opacity =
                focusOpacityEndpoints.relativeUpcomingOpacity(
                    at: effectsStrength
                )
        } else {
            let unplayedOpacity = min(max(style.unplayedOpacity, 0), 1)
            unplayedContext.opacity =
                1 - (1 - unplayedOpacity) * effectsStrength
        }
        if blurRadius > 0 {
            unplayedContext.addFilter(.blur(radius: blurRadius))
        }
        unplayedContext.draw(run)
    }

    private func drawPlayed(
        _ run: Text.Layout.Run,
        revealMask: RevealMask,
        glowStrength: Double,
        in context: inout GraphicsContext
    ) {
        context.drawLayer { layer in
            if glowStrength > 0 {
                drawGlow(
                    for: run,
                    revealMask: revealMask,
                    strength: glowStrength,
                    in: &layer
                )
            }

            var textContext = layer
            drawRevealed(
                run,
                revealMask: revealMask,
                in: &textContext
            )
        }
    }

    private func applyLift(
        to context: inout GraphicsContext,
        progress: Double,
        effectsStrength: Double
    ) {
        let verticalOffset = liftOffset(at: progress) * CGFloat(effectsStrength)
        guard verticalOffset != 0 else { return }
        context.addFilter(
            .projectionTransform(
                ProjectionTransform(
                    CGAffineTransform(
                        translationX: 0,
                        y: verticalOffset
                    )
                )
            )
        )
    }

    private func applyExpansion(
        to context: inout GraphicsContext,
        scale: CGFloat,
        anchor: CGPoint,
        offset: CGSize
    ) {
        let scale = max(scale, 1)
        guard scale != 1 || offset != .zero else { return }
        context.addFilter(
            .projectionTransform(
                ProjectionTransform(
                    CGAffineTransform(
                        a: scale,
                        b: 0,
                        c: 0,
                        d: scale,
                        tx: anchor.x * (1 - scale) + offset.width,
                        ty: anchor.y * (1 - scale) + offset.height
                    )
                )
            )
        )
    }

    private func liftOffset(
        at progress: Double
    ) -> CGFloat {
        -max(style.playedRise, 0) * CGFloat(unitProgress(progress))
    }

    /// 双层光晕：外层大半径低透明度、内层小半径满透明度，都用 plusLighter 叠加。
    private func drawGlow(
        for run: Text.Layout.Run,
        revealMask: RevealMask,
        strength: Double,
        in context: inout GraphicsContext
    ) {
        let baseOpacity = style.glowOpacity * strength

        drawGlowLayer(
            for: run,
            revealMask: revealMask,
            radius: style.glowRadius * Metrics.outerGlowRadiusMultiplier,
            opacity: min(baseOpacity * Metrics.outerGlowOpacityMultiplier, 1),
            in: &context
        )
        drawGlowLayer(
            for: run,
            revealMask: revealMask,
            radius: style.glowRadius * Metrics.innerGlowRadiusMultiplier,
            opacity: min(baseOpacity, 1),
            in: &context
        )
    }

    private func drawGlowLayer(
        for run: Text.Layout.Run,
        revealMask: RevealMask,
        radius: CGFloat,
        opacity: Double,
        in context: inout GraphicsContext
    ) {
        guard radius > 0, opacity > 0 else { return }

        var glowContext = context
        glowContext.opacity = opacity
        glowContext.blendMode = .plusLighter
        glowContext.addFilter(.blur(radius: radius))
        glowContext.drawLayer { layer in
            drawRevealed(
                run,
                revealMask: revealMask,
                in: &layer
            )
        }
    }

    /// 关键一步：用渐变遮罩裁出「已唱」部分再画字形。
    private func drawRevealed(
        _ run: Text.Layout.Run,
        revealMask: RevealMask,
        in context: inout GraphicsContext
    ) {
        let bounds = run.typographicBounds.rect
        guard bounds.width > 0, bounds.height > 0 else { return }

        let startPoint: CGPoint
        let endPoint: CGPoint

        if revealMask.layoutDirection == .rightToLeft {
            startPoint = CGPoint(
                x: revealMask.frontX - revealMask.featherWidth,
                y: bounds.midY
            )
            endPoint = CGPoint(
                x: revealMask.frontX,
                y: bounds.midY
            )
        } else {
            startPoint = CGPoint(
                x: revealMask.frontX,
                y: bounds.midY
            )
            endPoint = CGPoint(
                x: revealMask.frontX + revealMask.featherWidth,
                y: bounds.midY
            )
        }

        context.clipToLayer { maskContext in
            maskContext.fill(
                Path(bounds),
                with: .linearGradient(
                    revealMask.gradient,
                    startPoint: startPoint,
                    endPoint: endPoint
                )
            )
        }
        context.draw(run)
    }

    private func unplayedBlurRadius(
        for timing: LyricTimingTextAttribute
    ) -> CGFloat {
        guard style.maximumUnplayedBlurRadius > 0,
              playbackTime < timing.startTime else {
            return 0
        }

        let leadTime = timing.startTime - playbackTime
        let distance = smootherStep(
            leadTime / Metrics.unplayedBlurLeadDuration
        )
        let blurFraction = Metrics.minimumUnplayedBlurFraction
            + (1 - Metrics.minimumUnplayedBlurFraction) * distance
        return style.maximumUnplayedBlurRadius * CGFloat(blurFraction)
    }

    private func playedProgress(
        for timing: LyricTimingTextAttribute
    ) -> Double {
        guard playbackTime >= timing.startTime else { return 0 }
        guard playbackTime < timing.endTime else { return 1 }

        let duration = timing.endTime - timing.startTime
        guard duration > 0 else { return 1 }
        return unitProgress((playbackTime - timing.startTime) / duration)
    }

    /// 普通字形的光晕：按 progress 的 24% 起亮、中途正弦呼吸到峰值、
    /// 结束后固定 0.55 秒尾部衰减。
    private func ordinaryGlowStrength(
        for timing: LyricTimingTextAttribute,
        rawProgress: Double
    ) -> Double {
        if playbackTime <= timing.endTime {
            let attack = smootherStep(
                rawProgress / Metrics.glowAttackProgress
            )
            let breath = Metrics.minimumGlowStrength
                + (1 - Metrics.minimumGlowStrength) * sin(.pi * rawProgress)
            return attack
                * breath
                * Metrics.ordinaryGlowStrengthMultiplier
        }

        let tailProgress = (playbackTime - timing.endTime)
            / Self.glowTailDuration
        guard tailProgress < 1 else { return 0 }
        return (1 - smootherStep(tailProgress))
            * Metrics.minimumGlowStrength
            * Metrics.ordinaryGlowStrengthMultiplier
    }

    private func smootherStep(_ value: Double) -> Double {
        let progress = unitProgress(value)
        return progress * progress * progress
            * (progress * (progress * 6 - 15) + 10)
    }

    private func unitProgress(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    private var effectiveTimingEffectsStrength: Double {
        guard appliesTimingEffects else { return 0 }
        return unitProgress(timingEffectsStrength)
    }
}

@available(iOS 26.0, *)
private extension LyricGlowTextRenderer {
    struct RubyLayoutUnit {
        let annotation: LyricRubyAnnotation
        let bounds: CGRect
    }

    struct RevealMask {
        let frontX: CGFloat
        let featherWidth: CGFloat
        let gradient: Gradient
        let layoutDirection: LayoutDirection
    }

    struct RunVisualState {
        let liftProgress: Double
        let expansionScale: CGFloat
        let emphasis: LyricLongToneEmphasis.State
        let unplayedBlurRadius: CGFloat
        let glowStrength: Double
    }

    enum Metrics {
        static let displayPaddingMultiplier: CGFloat = 6
        static let unplayedBlurLeadDuration: TimeInterval = 2.4
        static let minimumUnplayedBlurFraction = 0.12
        static let glowAttackProgress = 0.24
        static let minimumGlowStrength = 0.82
        static let ordinaryGlowStrengthMultiplier = 0.55
        static let liftContinuationDuration: TimeInterval = 0.32
        static let outerGlowRadiusMultiplier: CGFloat = 1
        static let outerGlowOpacityMultiplier = 0.55
        static let innerGlowRadiusMultiplier: CGFloat = 0.35
        static let defaultHighlightGradientWidth: CGFloat = 0.7
        static let defaultHighlightGradientReduction: CGFloat = 0.65
        static let highlightGradientStopCount = 8
        static let minimumRevealFeatherWidth: CGFloat = 2
    }
}
