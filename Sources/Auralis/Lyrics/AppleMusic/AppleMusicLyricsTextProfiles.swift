import Foundation

// 移植自 MeloX（GPL-3.0）：
// MeloX/Core/Lyrics/AppleMusicLyricsTypographyProfile.swift
// MeloX/Core/Lyrics/AppleMusicLyricsSupplementalTextProfile.swift
// 另加本项目自己的分档（见下）。
//
// 字号以 30pt 正文 / 20pt 补充文字为基准：这是本项目播放器与全屏歌词层使用的量级。
// MeloX 的 36pt / 段间距 39 / 行距 25 是为**整屏深色画布**调出来的 ——
// 一屏只显示约 5 行、且整页都是歌词。本项目有两个比它小得多的容器
// （全屏歌词页约 700pt 高、内嵌预览约 200pt 高），所以基准档取 30pt，
// 36pt 留给「大」预设；内嵌预览卡片单独用更小、更紧的一档。
//
// MARK: - 主歌词字号的「仿 Apple Music 原值」（保留备查）
//
// Apple Music 主歌词的字号。
//
// MeloX 说明：Music 26.6 的 UIKit 规格里存的是 48pt 源字号，但它的文本容器几何
// 与「直接给 `SynchronizedLyricText` 设 48pt」并不等价，实际渲染基线更接近
// `.largeTitle`，所以取 36pt。
//
// 本项目不直接使用这个值（见文件头说明），保留它是为了注明出处。
struct AppleMusicLyricsTypographyProfile: Equatable, Sendable {
    let primaryFontSize: Double

    static let iOS26_6 = Self(
        primaryFontSize: 36
    )
}

// MARK: - 译文 / 音译排版
//
// Apple Music 音译层与译文层的排版常量（iOS 26.6 实现，非公开 API）。
struct AppleMusicLyricsSupplementalTextProfile: Equatable, Sendable {
    let transliterationSpacing: Double
    let transliterationMinimumWordSpacing: Double
    let translationSpacing: Double
    let translationBottomPadding: Double
    let hiddenVerticalOffset: Double

    static let iOS26_6 = Self(
        transliterationSpacing: 5,
        transliterationMinimumWordSpacing: 5,
        translationSpacing: 7,
        translationBottomPadding: 4,
        hiddenVerticalOffset: -20
    )
}

// MARK: - 本项目实际使用的分档
//
// 按容器尺度分档的歌词排版。
//
// 「仿 Apple Music」的部分是**运动**（填充前沿、长音强调、焦点弹簧、级联）；
// 排版按容器分档：播放器与全屏正文 30pt，补充文字 20pt，预览卡片单独收紧。
//
// 注意这里是 `struct` 而不是 `enum`：它带存储属性、用成员逐一初始化器构造，
// 写成 `enum` 会同时报"存储属性不允许"和"没有 Self(...) 初始化器"两个错。
struct LyricsTypographyScale {

    /// 主歌词字号
    let primaryFontSize: CGFloat
    /// 译文/罗马音字号
    let supplementalFontSize: CGFloat
    /// 视觉行之间的间距
    let lineSpacing: CGFloat
    /// **同一行歌词折行之后，两行之间**的间距。
    ///
    /// 有个感觉就是现在主语言换行的中间空隙有点大了——
    /// 原因很直接：`SynchronizedLyricText` 里那句 `.lineSpacing(typography.lineSpacing)` 用的是
    /// **块间距**（`.player` 档 26pt），而 26 是"上一句到下一句"的距离（kumone 的
    /// `LazyVStack(spacing: 26)`）。一行**自己折成两行**时也吃这个值 ⇒ 折行看起来像"空了一整句"。
    ///
    /// 现在分开：本字段 = **折行**的行距（Apple Music 的正文是紧排的，约 0.25×字号）；
    /// `lineSpacing` 仍然只管**块与块**（`AppleMusicLyricsPage` 的 `LazyVStack(spacing:)` 用）。
    let wrappedLineSpacing: CGFloat
    /// 同一行的原文与译文之间
    let supplementalSpacing: CGFloat

    /// 全屏歌词页：正文 30pt、补充文字 20pt（约 0.67 倍）。
    ///
    /// 30pt 与播放器档一致，是这套分档的基准。窄容器里较长的英文句子会折行，
    /// 折行由 `TimedLyricTextBuilder` 按 `constrainedWidth` 处理，
    /// 超宽时再由渲染器统一缩放；折行间距用紧排的 `wrappedLineSpacing`。
    static let fullscreen = Self(
        primaryFontSize: 30,
        supplementalFontSize: 20,
        lineSpacing: 15,
        wrappedLineSpacing: 5,
        supplementalSpacing: 4
    )

    /// **「歌词进播放器」那一层自己的档**。
    ///
    /// 为什么不能沿用上面两档：这一层既不是"200pt 高的小卡片"（`.preview`），
    /// 也不是"整屏接管"（`.fullscreen`）——它是**中段一整块**。用 `.preview` 的结果就是那个"挤"：块间距只有 10pt，
    /// 一屏能塞 7–8 行，看上去像一份文档；而 kumone**一屏只有 4 块**，
    /// 中间留着大片呼吸。
    ///
    /// 正文 30pt、补充文字 20pt，与全屏档同一量级（约 0.67 倍）。
    /// 容器更宽更矮，块与块之间留 26pt，折行用 6pt 紧排。
    static let player = Self(
        primaryFontSize: 30,
        supplementalFontSize: 20,
        lineSpacing: 26,
        // 折行用紧行距（≈0.27×字号）。26 只留给"块与块"（见 `wrappedLineSpacing`）。
        wrappedLineSpacing: 6,
        supplementalSpacing: 6
    )

    /// 内嵌「预览歌词」卡片：容器约 200pt 高、且更窄，比全屏再小一档。
    ///
    /// 20pt 时 "Twenty racks a table cut from ebony" ≈ 339pt，
    /// 能塞进预览的 342pt 容器（不折行）。再大就开始折。
    static let preview = Self(
        primaryFontSize: 20,
        supplementalFontSize: 14,
        lineSpacing: 10,
        wrappedLineSpacing: 3,
        supplementalSpacing: 3
    )

    /// 横屏两栏的右栏：**又宽又矮**（896×414 上是 ≈440×372，扣掉两侧 20pt 内边距后可用宽 ≈400）。
    ///
    /// 正文与竖屏同为 30pt、补充文字 20pt；块距按**高度**收紧为 18
    /// （页面按 `lineSpacing + max(lineSpacing×0.6, 4)` 用 ⇒ 28.8pt），折行 6。
    ///
    /// 右栏可用宽约 400pt：30pt 下较长的英文句子比 24pt 更容易折行，
    /// 折行后由紧排的 `wrappedLineSpacing` 与渲染器统一缩放收住；
    /// 多子行（对唱 + 歌手名 + 副唱 + 译文 + 罗马字）的块只保证"当前这段在屏上"。
    ///
    /// 用户那两档倍率照旧乘在上面（`applyingUserScale`），放大字号的人不会被这一档锁死。
    static let landscape = Self(
        primaryFontSize: 30,
        supplementalFontSize: 20,
        lineSpacing: 18,
        wrappedLineSpacing: 6,
        supplementalSpacing: 5
    )

    /// 按系数派生一档，用于副唱（背景人声）这种"同一行里更小的一层"。
    ///
    /// 行距**不缩放**：它是绝对值（pt），跟着字号等比缩会算出 4~5pt 这种
    /// 明显过小的值；小字号本身不需要那么大的行距，沿用父级即可。
    func scaled(
        primaryBy primaryFactor: Double,
        supplementalBy supplementalFactor: Double
    ) -> Self {
        Self(
            primaryFontSize: primaryFontSize * CGFloat(primaryFactor),
            supplementalFontSize: supplementalFontSize * CGFloat(supplementalFactor),
            lineSpacing: lineSpacing,
            wrappedLineSpacing: wrappedLineSpacing,
            supplementalSpacing: supplementalSpacing
        )
    }

    /// 用户在「歌词 → 文字」里调的两档倍率：字号与行距。
    ///
    /// 用倍率而不是绝对值：`fullscreen` / `player` 两档的字号是各自按容器宽度量出来的，
    /// 倍率让两档保持同一比例；直接改某一档的绝对值会让「全屏 ↔ 播放器」换档时跳一下。
    ///
    /// 行距只缩 `lineSpacing`（块与块）与 `wrappedLineSpacing`（同一句折行），
    /// 译文/罗马音那一层的间距跟着字号走 —— 它是"同一行里的补充文字"，量级跟着正文。
    func applyingUserScale(text textScale: Double, spacing spacingScale: Double) -> Self {
        Self(
            primaryFontSize: primaryFontSize * CGFloat(textScale),
            supplementalFontSize: supplementalFontSize * CGFloat(textScale),
            lineSpacing: lineSpacing * CGFloat(spacingScale),
            wrappedLineSpacing: wrappedLineSpacing * CGFloat(spacingScale),
            supplementalSpacing: supplementalSpacing * CGFloat(textScale)
        )
    }
}

/// 播放器里的歌词现在是不是**横屏右栏**那一档（要换 `.landscape` 排版）。
///
/// 为什么用全局而不是参数：`AppleMusicLyricsOverlayView.pageTypography` 在 SwiftUI 的
/// `body` 里按需读，而宿主 `update` 在"布局参数没变"时会提前 return —— 推入的参数会停在
/// 旧值（`provider` 那个坑同源）。`body` 每帧都会重新求值（时间轴时钟），读全局天然最新。
///
/// 由 `NowPlayingIOS27` 每一拍写入（它是唯一知道"这一页现在是横屏两栏"的地方）。
var lyricsUsesLandscapeDensity = false
