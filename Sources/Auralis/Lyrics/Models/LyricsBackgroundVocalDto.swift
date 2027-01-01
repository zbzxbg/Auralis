import Foundation

/// 背景人声/副唱（AMLL 的 `ttm:role="x-bg"`）。
///
/// 与主词**时间重叠**，所以不能用「主词 (副唱)」这种顺序拼接来表达 ——
/// 那样会把"同时"退化成"先唱完主词再唱副唱"。
///
/// 本类型是仓库层的中转结构；渲染层用的是 `LyricBackgroundVocal`（MeloX 模型），
/// 由 `LyricLinesAdapter` 负责转换。
struct LyricsBackgroundVocalDto {
    /// 副唱片段。按顺序拼接即为完整文本（含原有的词间空格）。
    var syllables: [LyricsWordDto]
    /// 是否出现在主词之前（决定它渲染在主歌上方还是下方）。
    var isBeforePrimary: Bool
    /// 副唱**自己的**译文。AMLL 写法是 `x-bg` 内嵌 `x-translation`，或苹果侧轨
    /// `<text>` 内的 `x-bg`；渲染层把它画成副唱下面的小字。
    var translation: String? = nil
    /// 主译文的逐词时间（侧轨带计时时）。
    var translationSyllables: [LyricsWordDto] = []
    /// 副唱自己的罗马字/音译，来源是 `x-bg` 内的 `x-roman` 或苹果侧轨的 `<text>`。
    var romanization: String? = nil
    /// 侧轨里逐词计时的副唱罗马字；为空时按整行静态显示。
    var romanizationSyllables: [LyricsWordDto] = []
    /// 副唱的全部译文轨道（行内 + 侧轨、多语言全部保留）。
    var translations: [LyricsSubContentDto] = []
    /// 副唱的全部罗马字轨道（行内 + 侧轨、多语言全部保留）。
    var romanizations: [LyricsSubContentDto] = []

    var text: String {
        syllables.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isEmpty: Bool {
        text.isEmpty
    }
}
