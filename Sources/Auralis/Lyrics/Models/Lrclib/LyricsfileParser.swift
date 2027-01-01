import Foundation

/// LRCLIB 记录的 `lyricsfile`：一份 YAML，`lines:` 下面是逐行条目，每行有
/// `start_ms` / 可选的 `end_ms` 与 `words:`（词各自的 `start_ms`，规范还允许词带可选的
/// `end_ms`；LRCLIB 线上目前只给行的 `end_ms`）。
///
/// 为什么手写而不上 YAML 库：只认 Lyricsfile 这一种形状，几十行就够；
/// 而且本文件必须**只依赖 Foundation**，才能进 `Tests/` 单独编译（本机没有 Swift 工具链，
/// CI 那一步是它打包之前唯一被真编译过的地方）。
///
/// 缩进**两种都认**：LRCLIB 服务端把 `lines:` 的条目写在与它**同一列**（零缩进），
/// Lyricsfile 规范的示例缩进两格 —— 都是合法 YAML。按第一次出现的 `- text:` 的列认行条目，
/// 比它深一层的 `- text:` 是那一行的词；时间键归"缩进比它浅的最近一个条目"，
/// 不看 `words:` 的先后。
enum LyricsfileParser {

    struct Word {
        var text: String
        var startMs: Int
        /// 规范里可选（`end_ms`）。
        var endMs: Int? = nil
    }

    struct Line {
        var text: String
        var startMs: Int
        /// 规范里可选（`end_ms`）。
        var endMs: Int? = nil
        var words: [Word] = []
    }

    /// 行文本的比较形态：去首尾空白、小写、连续空白压成一个。
    ///
    /// 逐行配对用它 —— 两边是同一份歌词的两份记录，差别只在大小写与空格。
    static func normalizedText(_ text: String) -> String {
        text
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    static func lines(from yaml: String) -> [Line] {
        var parsed: [Line] = []
        // `lines:` 自己的列；遇到它之前（元数据区）不看。
        var listIndent: Int?
        // 行条目的列：第一次出现的 `- text:` 定，之后同列的都是行条目。
        var lineItemIndent: Int?
        // 当前行那些词条目的列：比它深的时间键属于那个词，否则属于行。
        var wordItemIndent: Int?

        for rawLine in yaml.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let indent = indentation(of: rawLine)

            guard let listIndent else {
                // 顶层键才认（缩进里的 `title: lines:` 不算）。
                if trimmed == "lines:", indent == 0 { listIndent = indent }
                continue
            }
            // 与 `lines:` 同列（或更外层）的其它键 ⇒ 列表到此为止（`plain: |` 等）。
            if indent <= listIndent, !trimmed.hasPrefix("- ") { break }

            if trimmed.hasPrefix("- ") {
                let body = String(trimmed.dropFirst(2))
                let text = body.hasPrefix("text:") ? scalar(String(body.dropFirst("text:".count))) : nil
                if lineItemIndent == nil || indent == lineItemIndent {
                    // 歌词行条目
                    lineItemIndent = indent
                    wordItemIndent = nil
                    guard let text else { continue }
                    parsed.append(Line(text: text, startMs: 0))
                } else {
                    // 更深一层 ⇒ 上一个歌词行的词
                    guard let text, !parsed.isEmpty else { continue }
                    wordItemIndent = indent
                    parsed[parsed.count - 1].words.append(Word(text: text, startMs: 0))
                }
                continue
            }

            guard !parsed.isEmpty, let field = timeField(trimmed) else { continue }

            // 时间键归谁：缩进比它浅的**最近一个**条目 —— 行的键在行条目下一层，
            // 词的键在词条目下一层。按缩进判，键的顺序变了也不会串。
            let lineIndex = parsed.count - 1
            let belongsToWord = (wordItemIndent.map { $0 < indent } ?? false)
                && !parsed[lineIndex].words.isEmpty
            if belongsToWord {
                let wordIndex = parsed[lineIndex].words.count - 1
                if field.key == "start_ms" {
                    parsed[lineIndex].words[wordIndex].startMs = field.value
                } else {
                    parsed[lineIndex].words[wordIndex].endMs = field.value
                }
            } else if field.key == "start_ms" {
                parsed[lineIndex].startMs = field.value
            } else {
                parsed[lineIndex].endMs = field.value
            }
        }

        return parsed
    }

    /// 读一个 YAML 标量：单引号（`''` 表示一个撇号）、双引号（反斜杠转义，含 LRCLIB
    /// 生成器会写的 `\'`）、或裸文本。引号**外面**的空白去掉，引号**里面**的保留
    /// （词的尾随空格是原文的一部分）。
    static func scalar(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)

        if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
            return String(value.dropFirst().dropLast())
                .replacingOccurrences(of: "''", with: "'")
        }

        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            var result = ""
            var iterator = value.dropFirst().dropLast().makeIterator()
            var escaped = false

            while let character = iterator.next() {
                if escaped {
                    switch character {
                    case "n": result.append("\n")
                    case "t": result.append("\t")
                    default: result.append(character)
                    }
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else {
                    result.append(character)
                }
            }

            if escaped {
                result.append("\\")
            }

            return result
        }

        return value
    }

    // MARK: - 贴回 LRC 行

    /// 把 Lyricsfile 的逐词时间贴到 `syncedLyrics` 解析出来的行上。
    ///
    /// 行时间以 `syncedLyrics` 为准：歌词页的滚动、跳转都是按它 seek 的，逐词必须跟着它走
    /// （Lyricsfile 的行起点常差几十到几百毫秒），所以每一行整体平移到 LRC 的行起点上。
    ///
    /// 逐行按顺序配对（两边行数常不一样：一边多一句前奏、一边少一句重复），配对用
    /// `normalizedText`（大小写 / 连续空白不算差别）。但**采用**要更严：词文本拼起来必须与
    /// 行正文**逐字相等** —— 渲染层的显示文本就是词拼出来的（`TimedLyricTextBuilder`），
    /// 不相等那一行的高亮必然错位，宁可留在行级（记进 `mismatched`）。
    ///
    /// ⚠️ 词文本**原样保留**：Lyricsfile 的词自带词间空格（`'There '` / `'he '`），规范要求
    /// 所有词拼起来等于行文本。以前每个词都 trim 一遍，拼出来成了 `Therehego,mybaby…`，
    /// 与行正文对不上（`AmllLyricsMapper` 文件头那条硬不变量）。
    ///
    /// 返回 `nil` = 这条记录没有逐词，或不到一半的行配上（整首退回行级，不拿半份逐词去猜）。
    static func wordTimings(
        fileLines: [Line],
        timedLines: [LyricsLineDto]
    ) -> (words: [[LyricsWordDto]], paired: Int, mismatched: Int)? {
        guard fileLines.contains(where: { !$0.words.isEmpty }) else { return nil }

        var pairs: [Int: Int] = [:]
        var timedIndex = 0
        var fileIndex = 0

        while timedIndex < timedLines.count, fileIndex < fileLines.count {
            let timedText = normalizedText(timedLines[timedIndex].content)
            let fileText = normalizedText(fileLines[fileIndex].text)

            if timedText == fileText {
                pairs[timedIndex] = fileIndex
                timedIndex += 1
                fileIndex += 1
            } else if timedIndex + 1 < timedLines.count,
                      normalizedText(timedLines[timedIndex + 1].content) == fileText {
                timedIndex += 1
            } else if fileIndex + 1 < fileLines.count,
                      timedText == normalizedText(fileLines[fileIndex + 1].text) {
                fileIndex += 1
            } else {
                // 两边措辞不同：都不配对，一起往后走。
                timedIndex += 1
                fileIndex += 1
            }
        }

        // 不到一半的行配上了 ⇒ 不采用（整首退回行级）。
        guard pairs.count * 2 >= timedLines.count else { return nil }

        var result: [[LyricsWordDto]] = []
        var mismatched = 0
        result.reserveCapacity(timedLines.count)

        for (index, line) in timedLines.enumerated() {
            guard let pairedIndex = pairs[index], !fileLines[pairedIndex].words.isEmpty else {
                result.append([])
                continue
            }

            let fileLine = fileLines[pairedIndex]
            let lineStartMs = line.offsetMs ?? 0
            let nextStartMs: Int? = index + 1 < timedLines.count
                ? timedLines[index + 1].offsetMs
                : nil
            // 行起点用 LRC 的，词之间的相对位置用 Lyricsfile 的。
            let shiftMs = lineStartMs - fileLine.words[0].startMs
            // 行结束：Lyricsfile 自己的 `end_ms`（可选）优先，但不越过下一行起点；
            // 没有就用「下一行起点」，末行再退回 4 秒。
            let authoredEndMs = fileLine.endMs.map { $0 + shiftMs }
            let lineEndMs = authoredEndMs.flatMap { end in nextStartMs.map { min(end, $0) } ?? end }
                ?? nextStartMs
                ?? line.endOffsetMs
                ?? lineStartMs + 4_000

            var words: [LyricsWordDto] = []
            for (wordIndex, word) in fileLine.words.enumerated() {
                guard !word.text.isEmpty else { continue }

                let startMs = word.startMs + shiftMs
                // 词自己的 `end_ms`（规范可选）→ 下一个词的起点 → 行结束。
                let endMs = word.endMs.map { $0 + shiftMs }
                    ?? (wordIndex + 1 < fileLine.words.count
                        ? fileLine.words[wordIndex + 1].startMs + shiftMs
                        : lineEndMs)
                words.append(LyricsWordDto(text: word.text, startMs: startMs, endMs: max(endMs, startMs)))
            }

            // 硬不变量：词拼起来 == 行正文（渲染层的显示文本就是词拼出来的）。
            guard words.map(\.text).joined() == line.content else {
                mismatched += 1
                result.append([])
                continue
            }
            result.append(words)
        }

        guard result.contains(where: { !$0.isEmpty }) else { return nil }
        return (result, pairs.count, mismatched)
    }

    // MARK: - 私有

    /// 一行的缩进宽度（空格 / 制表符各算一格）。
    private static func indentation(of line: String) -> Int {
        line.prefix(while: { $0 == " " || $0 == "\t" }).count
    }

    /// `start_ms: N` / `end_ms: N` 这种时间键 → (键, 值)；其它键、或值不是整数 ⇒ nil。
    private static func timeField(_ trimmed: String) -> (key: String, value: Int)? {
        for key in ["start_ms", "end_ms"] where trimmed.hasPrefix(key + ":") {
            let raw = String(trimmed.dropFirst(key.count + 1))
            guard let value = Int(scalar(raw)) else { continue }
            return (key, value)
        }
        return nil
    }
}
