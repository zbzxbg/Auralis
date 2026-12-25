import Foundation

/// SpicyLyrics 音节（`Syllable`）数据的拼接规则。
///
/// 单独一个文件，是为了**能被 CI 直接测**（`Tests/SpicyLyricsJsonMapping`）：
/// 规则住在 `SpicyLyricsRepository` 里的话，那边带 Orion/UIKit 依赖，进不了 CI。
///
/// ##`IsPartOfWord` 是**前瞻**的（本仓库曾把方向搞反）
///
/// 它标在**前一个**音节上，含义是「**下一个**音节接着同一个词、中间不加空格」。
/// 也就是说：判断第 i 个音节前面要不要空格，看的是**第 i-1 个**音节的
/// `IsPartOfWord`，而不是它自己的。
///
/// 从官方 v1 API 取回的真实数据（`apple_music` / `spicy_lyrics` 两个源都一样）：
/// ```
/// [("long", false), ("e", true),   ("nough", false)]                 → "long enough"
/// [("how", false),  ("I'm", false), ("feel", true), ("in'", false)]  → "how I'm feelin'"
/// [("Ooh-", true),  ("ooh,", false)]                                 → "Ooh-ooh,"
/// [("We're", false), ("no", false), ("strangers", false)]            → "We're no strangers"
/// ```
/// 按「看它自己那一位」的读法（本仓库之前的实现）会拼出
/// `"longe nough"` / `"I'mfeel in'"` / `"Ooh- ooh,"` —— 7 首曲目、423 条有音节的
/// 歌词行里，**153 行**（36%）与官方规则不一致。同一个坑上游也踩过并修好了
/// （`KaraokeLyricsDto.plainText` 的注释写着 "since the flag is forward-looking"）。
enum SpicySyllableText {

    /// A provider-supplied time in seconds, converted to a bounded
    /// millisecond offset. Spicy is third-party JSON: NaN, infinity, a
    /// negative clock or a value past `Int` must not trap in `Int(_:)`.
    static func safeMs(fromSeconds seconds: Double?) -> Int? {
        guard let seconds, seconds.isFinite else { return nil }
        let ms = seconds * 1000.0
        guard ms.isFinite else { return nil }
        return Int(max(0.0, min(ms, Double(Int32.max))))
    }

    /// Rebuild the forward-looking word-boundary flags from `lineText`.
    ///
    /// Some Spicy records report every timed unit as a whole word
    /// (`IsPartOfWord == false` throughout), even though the line's own text
    /// knows where the spaces are. Align the units against that text and mark
    /// a unit as continuing the word when the next character is not
    /// whitespace. If fewer than half of the units can be aligned (another
    /// script or wording), return nil so the provider's flags are kept.
    private static func repairedFlags(
        units rawUnits: [String],
        original: [Bool],
        lineText: String?
    ) -> [Bool]? {
        guard let lineText, !lineText.isEmpty else { return nil }
        var flags = original
        var cursor = lineText.startIndex
        var matched = 0
        var usable = 0

        for index in rawUnits.indices {
            let unit = rawUnits[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !unit.isEmpty else { continue }
            usable += 1
            while cursor < lineText.endIndex, lineText[cursor].isWhitespace {
                cursor = lineText.index(after: cursor)
            }
            guard cursor < lineText.endIndex else { break }
            let range = lineText.range(
                of: unit,
                options: [.caseInsensitive, .anchored],
                range: cursor..<lineText.endIndex
            ) ?? lineText.range(
                of: unit,
                options: [.caseInsensitive],
                range: cursor..<lineText.endIndex
            )
            guard let range else { continue }
            matched += 1
            cursor = range.upperBound
            flags[index] = cursor < lineText.endIndex && !lineText[cursor].isWhitespace
        }

        guard usable > 0, matched * 2 >= usable else { return nil }
        if let last = rawUnits.indices.last(where: {
            !rawUnits[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            flags[last] = false
        }
        return flags
    }

    /// 整行文本 —— Spotify 那一行显示的就是它。
    static func joined(_ syllables: [SLObjPackValue], lineText: String? = nil) -> String {
        let rawPieces = syllables.map { $0["Text"]?.stringValue ?? "" }
        let originals = syllables.map { $0["IsPartOfWord"]?.boolValue ?? false }
        let repaired = repairedFlags(units: rawPieces, original: originals, lineText: lineText)
        let flags = repaired ?? originals
        var text = ""
        var previousIsPartOfWord = false
        for (index, syllable) in syllables.enumerated() {
            guard let rawPiece = syllable["Text"]?.stringValue else { continue }
            let piece = repaired == nil
                ? rawPiece
                : rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !previousIsPartOfWord {
                text += " "
            }
            text += piece
            previousIsPartOfWord = flags[index]
        }
        return text
    }

    /// 逐词（逐字高亮）那一份：每个**非空白**音节一个词；空白音节（`" "` / `"　"`）
    /// 不参与高亮，但仍要参与前瞻状态的推进。
    ///
    /// ⚠️ 词与词之间的空格前缀**必须**用与 `joined` 同一套判据，否则逐字高亮的位置
    /// 会跟整行文本对不上（一个字错位，整行高亮就跟着错）。
    static func words(_ syllables: [SLObjPackValue], lineText: String? = nil) -> [LyricsWordDto] {
        let rawPieces = syllables.map { $0["Text"]?.stringValue ?? "" }
        let originals = syllables.map { $0["IsPartOfWord"]?.boolValue ?? false }
        let repaired = repairedFlags(units: rawPieces, original: originals, lineText: lineText)
        let flags = repaired ?? originals
        var words: [LyricsWordDto] = []
        var previousIsPartOfWord = false
        for (index, syllable) in syllables.enumerated() {
            guard let rawPiece = syllable["Text"]?.stringValue else { continue }
            let piece = repaired == nil
                ? rawPiece
                : rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
            let isBlank = piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !isBlank {
                let start = safeMs(fromSeconds: syllable["StartTime"]?.doubleValue)
                let end = safeMs(fromSeconds: syllable["EndTime"]?.doubleValue)
                let needsSpace = !words.isEmpty && !previousIsPartOfWord
                words.append(
                    LyricsWordDto(
                        text: needsSpace ? " " + piece : piece,
                        startMs: start ?? 0,
                        endMs: end
                    )
                )
            }
            previousIsPartOfWord = flags[index]
        }
        return words
    }

    // MARK: - 官方转写（`TransliteratedText`）

    /// 整行转写。与 `joined` 同一套**前瞻**拼写规则，只是读 `TransliteratedIsPartOfWord`
    /// —— 罗马字可以按与原文不同的位置断词（日文原文没有空格、罗马字有），
    /// 所以分写必须跟着转写那位走，不能复用 `IsPartOfWord`。
    ///
    /// 任何一个非空白音节缺转写就返回 nil：宁可整行退回本地转换，也不把半行当官方那份。
    static func romanization(_ syllables: [SLObjPackValue], lineText: String? = nil) -> String? {
        let originals = syllables.map { transliterationContinues(after: $0) }
        let units = syllables.map { transliteration(of: $0) ?? "" }
        let repaired = repairedFlags(units: units, original: originals, lineText: lineText)
        let flags = repaired ?? originals
        var text = ""
        var previousContinues = false
        for (index, syllable) in syllables.enumerated() {
            guard let piece = syllable["Text"]?.stringValue else { continue }
            let isBlank = piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !isBlank {
                guard let transliteration = transliteration(of: syllable) else { return nil }
                if !text.isEmpty && !previousContinues {
                    text += " "
                }
                text += repaired == nil
                    ? transliteration
                    : transliteration.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            previousContinues = flags[index]
        }
        return text.isEmpty ? nil : text
    }

    /// 逐词转写：每个**非空白**音节一组，组数与 `words(_:)` 一一对应。
    ///
    /// 前导空格落在「新词」上（判据同上，只看前一个音节的 `TransliteratedIsPartOfWord`）。
    /// 缺任一非空白音节的转写 ⇒ nil（组数再对也不采用半份）。
    static func romanizationWords(_ syllables: [SLObjPackValue], lineText: String? = nil) -> [String]? {
        let originals = syllables.map { transliterationContinues(after: $0) }
        let units = syllables.map { transliteration(of: $0) ?? "" }
        let repaired = repairedFlags(units: units, original: originals, lineText: lineText)
        let flags = repaired ?? originals
        var groups: [String] = []
        var previousContinues = false
        for (index, syllable) in syllables.enumerated() {
            guard let piece = syllable["Text"]?.stringValue else { continue }
            let isBlank = piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !isBlank {
                guard let transliteration = transliteration(of: syllable) else { return nil }
                let needsSpace = !groups.isEmpty && !previousContinues
                let resolved = repaired == nil
                    ? transliteration
                    : transliteration.trimmingCharacters(in: .whitespacesAndNewlines)
                groups.append((needsSpace ? " " : "") + resolved)
            }
            previousContinues = flags[index]
        }
        return groups.isEmpty ? nil : groups
    }

    /// 一个音节的转写；空串与缺字段都算「没有」。
    private static func transliteration(of syllable: SLObjPackValue) -> String? {
        guard let value = syllable["TransliteratedText"]?.stringValue, !value.isEmpty else {
            return nil
        }
        return value
    }

    /// 这一位是不是「下一个音节的转写接着同一个词」。
    ///
    /// `TransliteratedIsPartOfWord` 只在与 `TransliteratedText` 同时出现时才有意义；
    /// 缺字段时退回 `IsPartOfWord`（最接近的近似，且与原文那一行的分写一致）。
    private static func transliterationContinues(after syllable: SLObjPackValue) -> Bool {
        if let flag = syllable["TransliteratedIsPartOfWord"]?.boolValue { return flag }
        return syllable["IsPartOfWord"]?.boolValue ?? false
    }
}
