import CoreGraphics
import Foundation

// TTML `tts:ruby` 注音：基字上方的小号读音。
//
// 数据由 `AmllTtmlParser` 解析（`LyricSyllable.ruby`），这里只定义排版与绘制共用的
// 纯数据类型和尺寸常量。读音**不参与正文折行**：它作为叠加层画在基字上方，
// 由 `LyricGlowTextRenderer` 在已经排好的基字 run 坐标里定位。

/// 注音里的一个计时片段（对应一个 `tts:ruby="text"` 节点）。
struct LyricRubyAnnotationFragment: Hashable, Sendable {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
}

/// 挂在一个音节上的完整读音。`unitIndex` 是该音节在这一行音节数组里的下标，
/// 渲染器据此把同一音节的多个基字 run 合并成一个定位单位。
struct LyricRubyAnnotation: Hashable, Sendable {
    let unitIndex: Int
    let fragments: [LyricRubyAnnotationFragment]
}

/// 注音的字号与留白。字号取正文的一半（与 AMLL 的 ruby 层比例一致），
/// 留白用于在正文上方预留读音高度，避免它压到上一行或折行后的前一行。
enum LyricRubyMetrics {
    static let fontSizeScale: CGFloat = 0.5
    static let lineHeight: CGFloat = 1.2
    /// 读音底沿与基字顶沿之间的间距。
    static let bottomGap: CGFloat = 2

    static func fontSize(forPrimaryFontSize size: CGFloat) -> CGFloat {
        guard size.isFinite, size > 0 else { return 0 }
        return size * fontSizeScale
    }

    static func headroom(forRubyFontSize size: CGFloat) -> CGFloat {
        guard size.isFinite, size > 0 else { return 0 }
        return size * lineHeight + bottomGap
    }

    static func headroom(forPrimaryFontSize size: CGFloat) -> CGFloat {
        headroom(forRubyFontSize: fontSize(forPrimaryFontSize: size))
    }
}
