import SwiftUI

// 移植自 MeloX `MeloX/Features/Player/Lyrics/Shared/LyricLineFitting.swift`（GPL-3.0）。
//
// 单行超宽时的缩放修正：让过长的行缩到可用宽度内，而不是溢出被裁掉。
//
// 标注 iOS 18 而不是技术上够用的 17：唯一调用方是同样 18+ 的
// `LyricGlowTextRenderer`，统一门槛可以少一层嵌套判断。
@available(iOS 26.0, *)
enum LyricLineFitting {
    static func validWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite, width > 0 else {
            return nil
        }
        return width
    }

    static func drawingTransform(
        for line: Text.Layout.Line,
        constrainedWidth: CGFloat?,
        centersLine: Bool,
        trailingSafety: CGFloat
    ) -> CGAffineTransform? {
        guard let width = validWidth(constrainedWidth) else {
            return nil
        }

        let bounds = line.typographicBounds.rect
        guard bounds.width.isFinite,
              bounds.width > 0,
              bounds.minX.isFinite,
              bounds.midY.isFinite else {
            return nil
        }

        let availableWidth = max(
            width - max(trailingSafety, 0),
            1
        )
        let scale = min(
            max(availableWidth / bounds.width, 0),
            1
        )
        // 没超宽就不参与平移：行首字形的左侧留白由字体排版给出，
        // 按 bounds.minX 把它推到 0 会让首字贴在绘制区左沿，膨胀时越出容器。
        guard scale < 1 else { return nil }
        let translationX: CGFloat
        if centersLine {
            // SwiftUI 已经把居中行摆好了。再按渲染器宽度居中一次会把对齐
            // 应用两遍、整行右移。这里保留原生中心，只在过宽时围绕它缩放。
            translationX = bounds.midX * (1 - scale)
        } else {
            translationX = -bounds.minX * scale
        }
        let translationY = bounds.midY * (1 - scale)
        return CGAffineTransform(
            a: scale,
            b: 0,
            c: 0,
            d: scale,
            tx: translationX,
            ty: translationY
        )
    }

    /// 整段共用的缩放系数：按最宽的视觉行算一次，折行后的短行不再各自缩小。
    static func drawingScale(
        for layout: Text.Layout,
        constrainedWidth: CGFloat?,
        trailingSafety: CGFloat
    ) -> CGFloat? {
        guard let width = validWidth(constrainedWidth) else {
            return nil
        }

        var widest: CGFloat = 0
        for line in layout {
            // 折行时前一条视觉行会带着断点前的空格。空格没有墨迹，
            // 不能算进"最宽的一行"，否则整段会被无谓地缩小。
            let lineWidth = visibleContentBounds(of: line)?.width
                ?? line.typographicBounds.rect.width
            if lineWidth.isFinite {
                widest = max(widest, lineWidth)
            }
        }
        guard widest > 0 else { return nil }

        let availableWidth = max(width - max(trailingSafety, 0), 1)
        return min(max(availableWidth / widest, 0), 1)
    }

    /// 居右行（对唱另一端）：把每条视觉行的右沿贴到同一条 `trailingEdge` 上，
    /// 超宽时围绕这条边线缩放。SwiftUI 侧这些行按 `.leading` 排版、固定排版宽度，
    /// 对齐由这里完成，避免与渲染器的 `displayPadding` 叠加后越出右边界。
    static func trailingDrawingTransform(
        for line: Text.Layout.Line,
        scale: CGFloat,
        trailingEdge: CGFloat
    ) -> CGAffineTransform? {
        let fullBounds = line.typographicBounds.rect
        // 贴右边看的是最后一个可见字形，而不是排版宽度：折行留下的尾随空格
        // 也占 advance，拿 bounds.maxX 对齐会让多行句子的前几行比后一行缩进去。
        let bounds = visibleContentBounds(of: line) ?? fullBounds
        guard bounds.width.isFinite,
              bounds.width > 0,
              bounds.maxX.isFinite,
              fullBounds.midY.isFinite,
              trailingEdge.isFinite,
              scale.isFinite else {
            return nil
        }

        let resolvedScale = min(max(scale, 0), 1)
        let translationX = trailingEdge - bounds.maxX * resolvedScale
        let translationY = fullBounds.midY * (1 - resolvedScale)
        guard abs(resolvedScale - 1) > 0.0001
                || abs(translationX) > 0.001
                || abs(translationY) > 0.001 else {
            return nil
        }
        return CGAffineTransform(
            a: resolvedScale,
            b: 0,
            c: 0,
            d: resolvedScale,
            tx: translationX,
            ty: translationY
        )
    }

    /// 一行里真正有字形的那部分外框：跳过空白 run（空格、制表符、断行前后的缩进）。
    /// 没有计时属性的 run 一律按可见处理。
    private static func visibleContentBounds(of line: Text.Layout.Line) -> CGRect? {
        var union: CGRect?
        for run in line {
            if run[LyricTimingTextAttribute.self]?.isWhitespace == true { continue }
            let rect = run.typographicBounds.rect
            guard rect.minX.isFinite,
                  rect.minY.isFinite,
                  rect.width.isFinite,
                  rect.height.isFinite,
                  rect.width > 0,
                  rect.height > 0 else { continue }
            if let current = union {
                union = current.union(rect)
            } else {
                union = rect
            }
        }
        return union
    }
}
