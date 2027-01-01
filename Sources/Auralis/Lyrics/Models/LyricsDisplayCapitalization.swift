import Foundation

extension String {
    /// 把行首第一个字母大写；「xxx」这类以开括号/引号/空白/零宽字符开头的行会跳过
    /// 这些装饰/隐形前缀，大写其后的第一个字母，其余字母保持原样。
    /// 其它非字母开头（省略号、数字、♪ 等）整行原样返回，避免误大写续行。
    func capitalizingFirstLetterIfAlphabetic() -> String {
        let leadingDecorations: Set<Character> = [
            // 开括号 / 引号 / 装饰符号
            "「", "『", "（", "(", "【", "[", "《", "〈", "〖", "〔", "〘", "«", "‹", "｢",
            "\"", "'", "`", "・", "･",
            // 空白与零宽/隐形字符
            " ", "\u{3000}", "\u{00A0}", "\u{2007}", "\u{202F}",
            "\u{200B}", "\u{FEFF}", "\u{200C}", "\u{200D}", "\u{2060}"
        ]
        var index = startIndex
        while index < endIndex, leadingDecorations.contains(self[index]) {
            index = self.index(after: index)
        }
        guard index < endIndex, self[index].isLetter else { return self }
        let afterLetter = self.index(after: index)
        return String(self[..<index])
            + String(self[index]).uppercased()
            + String(self[afterLetter...])
    }
}

extension LyricsBackgroundVocalDto {
    /// 副唱的罗马字与主行罗马字走同一条显示约定：整行静态那份和侧轨逐词那份
    /// 都把第一个含字母的位置大写。装饰分组（括号、引号等）不消耗这次大写；
    /// 副唱原文与译文不在这一步改动。
    func capitalizingRomanizationForDisplay() -> LyricsBackgroundVocalDto {
        var result = self
        if let romanization = result.romanization {
            result.romanization = romanization.capitalizingFirstLetterIfAlphabetic()
        }
        result.romanizationSyllables = capitalizingFirstWordGroup(result.romanizationSyllables)
        result.romanizations = result.romanizations.map {
            $0.capitalizingRomanizationForDisplay()
        }
        return result
    }
}

extension LyricsSubContentDto {
    /// 一条罗马字轨道的显示归一：整行文本与逐词文本各只大写一次。
    func capitalizingRomanizationForDisplay() -> LyricsSubContentDto {
        var result = self
        result.text = result.text.capitalizingFirstLetterIfAlphabetic()
        result.words = capitalizingFirstWordGroup(result.words)
        return result
    }
}

/// 逐词罗马字只大写第一个真正含字母的分组；装饰分组（括号、引号等）
/// 不消耗这次大写，已处理过的分组保持不变（幂等）。
private func capitalizingFirstWordGroup(_ words: [LyricsWordDto]) -> [LyricsWordDto] {
    guard !words.isEmpty else { return words }
    var hasCapitalized = false
    return words.map { word in
        guard !hasCapitalized else { return word }
        var word = word
        word.text = word.text.capitalizingFirstLetterIfAlphabetic()
        if word.text.contains(where: { $0.isLetter }) {
            hasCapitalized = true
        }
        return word
    }
}
