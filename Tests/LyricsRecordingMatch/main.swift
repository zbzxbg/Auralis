import Foundation

/// `LyricsMatch.sameRecording`（主名 + 版本描述词）与 `LyricsfileParser` 的断言程序。
///
/// 为什么要钉这两件事：
/// · `sameRecording` 是"这条候选能不能当这首歌的词"的判据。它多否决一类候选，
///   就意味着**少一个配错词的机会**，但也可能多挡掉一份本来能用的词 —— 两边的行为
///   都得写下来，改判据时才知道自己动了什么。
/// · Lyricsfile 是手写的 YAML 子集解析器（LRCLIB 的逐词时间只在这里）。缩进语义
///   （行条目的列由第一个 `- text:` 定、更深一层的 `- text:` 是词、时间键归缩进比它浅的
///   最近一个条目）读反一次，逐词高亮就会整首错位，而且不会报错。贴回 LRC 行那一层
///   （`wordTimings`）也在这里钉：词间空格要原样保留，词拼起来必须等于行正文。

var failures = 0

func require(_ condition: Bool, _ message: String) {
    if condition {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message)")
    }
}

// MARK: - sameRecording：主名

require(LyricsMatch.sameRecording("Our Memories", "Our Memories"), "identical titles are the same recording")
require(LyricsMatch.sameRecording("our memories", "Our Memories"), "case differences are the same recording")
require(LyricsMatch.sameRecording("Song (Explicit)", "Song"), "an explicit tag does not change the recording")
require(LyricsMatch.sameRecording("Song", "Song (2020 Remaster)"), "a dated remaster tag is packaging")
require(LyricsMatch.sameRecording("Song (feat. Guest)", "Song"), "a one-sided featuring credit still matches")
require(LyricsMatch.sameRecording("Song (from \"Some Movie\")", "Song (Deluxe)"),
        "release-only descriptors may differ on the two sides")

// MARK: - sameRecording：版本描述词

require(LyricsMatch.sameRecording("Our Memories (Instrumental)", "Our Memories") == false,
        "an instrumental query rejects the vocal record")
require(LyricsMatch.sameRecording("Our Memories", "Our Memories (Instrumental)") == false,
        "a plain query rejects the instrumental record")
require(LyricsMatch.sameRecording("Song - Live", "Song") == false, "a live tail is a different recording")
require(LyricsMatch.sameRecording("Song - Remastered 2011", "Song"),
        "a remaster tail is packaging, not a different recording")
require(LyricsMatch.sameRecording("Song - Part 1", "Song - Part 2") == false,
        "a numbered part is part of the title, not packaging")
require(LyricsMatch.sameRecording("ユリイカ English ver.", "ユリイカ") == false,
        "an unbracketed language tag is a different recording")
require(LyricsMatch.sameRecording("Song", "Song (Karaoke Version)") == false,
        "a karaoke record is a different recording")
require(LyricsMatch.sameRecording("Song (sped up)", "Song") == false, "a sped-up record is a different recording")
require(LyricsMatch.sameRecording("Song (Acoustic)", "Song") == false,
        "an acoustic version is a different recording")
require(LyricsMatch.sameRecording("Song (Instrumental)", "Song (Instrumental)"),
        "two instrumental records are the same recording")
require(LyricsMatch.sameRecording("晴天（伴奏）", "晴天") == false, "a CJK backing-track tag is a different recording")
require(LyricsMatch.sameRecording("Other Song", "Song") == false, "a different title is a different recording")

// MARK: - LyricsfileParser：形状

let record = #"""
version: '1.0'
metadata:
  title: Stand Out Fit In
  artist: ONE OK ROCK
  duration_ms: 215000
  instrumental: false
  language: en
lines:
- text: I know they don't like me that much
  start_ms: 14910
  end_ms: 18520
  words:
  - text: 'I '
    start_ms: 14910
  - text: 'know '
    start_ms: 15152
  - text: 'don''t '
    start_ms: 15583
  - text: much
    start_ms: 17490
- text: Guess that I don't dress how they want
  start_ms: 18680
  end_ms: 22448
  words:
  - text: 'Guess '
    start_ms: 18680
  - text: want
    start_ms: 21317
"""#

let parsed = LyricsfileParser.lines(from: record)

require(parsed.count == 2, "both lyric lines are read")
require(parsed[0].text == "I know they don't like me that much", "a plain line scalar is read verbatim")
require(parsed[0].startMs == 14910, "the line start is the line's own, not a word's")
require(parsed[0].words.count == 4, "all four word entries are read")
require(parsed[0].words[0].text == "I ", "a quoted word keeps its trailing space")
require(parsed[0].words[2].text == "don't ", "'' unescapes to a single apostrophe")
require(parsed[0].words[3].startMs == 17490, "the last word takes its own start_ms")
require(parsed[1].startMs == 18680, "the second line starts where the file says")
require(parsed[1].words.count == 2, "the second line's words are not merged with the first's")

// 逐行配对的比较形态：大小写与连续空白不算差别。
require(LyricsfileParser.normalizedText("I know they don't  like me") == "i know they don't like me",
        "normalized line text collapses case and whitespace")

// 没有 `words:` 的文件不是逐词（解析器照读，采用与否由仓库层判）。
let wordless = LyricsfileParser.lines(from: """
lines:
- text: One line only
  start_ms: 1000
  end_ms: 2000
""")
require(wordless.count == 1 && wordless[0].words.isEmpty, "a wordless file parses to lines without words")
require(wordless[0].startMs == 1000, "a line without words still keeps its start")

// 空输入是"没有"，不是崩溃。
require(LyricsfileParser.lines(from: "").isEmpty, "an empty file parses to nothing")
require(LyricsfileParser.lines(from: "version: '1.0'\n").isEmpty, "a file without a lines: list parses to nothing")

// 标量形态：单引号 / 双引号 / 裸文本。
require(LyricsfileParser.scalar("'it''s'") == "it's", "single quotes escape with ''")
require(LyricsfileParser.scalar("\"a\\\"b\"") == "a\"b", "double quotes honour backslash escapes")
require(LyricsfileParser.scalar("  plain text  ") == "plain text", "bare scalars are trimmed")

// LRCLIB 服务端写法里行有 `end_ms`、词没有。
require(parsed[0].endMs == 18520, "the line's own end_ms is read")
require(parsed[0].words[0].endMs == nil, "a word without end_ms stays nil")

// MARK: - LyricsfileParser：规范里的缩进写法 + 词的 `end_ms`
//
// Lyricsfile 规范与示例把 `lines:` 的条目**缩进两格**（LRCLIB 服务端写在与它同一列），
// 两种都是合法 YAML。以前只认零缩进：规范写法的文件会被当成"没有行"，逐词静默消失。

let specStyled = #"""
version: '1.0'

metadata:
  title: 'Small Hours'
  artist: 'Example Artist'
  language: 'en'

lines:
  - text: 'Stay until the morning'
    start_ms: 4200
    end_ms: 6800
    words:
      - text: 'Stay '
        start_ms: 4200
        end_ms: 4800
      - text: 'until '
        start_ms: 4800
        end_ms: 5400
      - text: 'the '
        start_ms: 5400
        end_ms: 5750
      - text: 'morning'
        start_ms: 5750
        end_ms: 6800

plain: |
  Stay until the morning
"""#

let spec = LyricsfileParser.lines(from: specStyled)
require(spec.count == 1, "the spec's indented layout parses to one line (got \(spec.count))")
if let line = spec.first {
    require(line.text == "Stay until the morning", "the indented line text is read")
    require(line.startMs == 4200, "the line's start_ms is the line's own, not a word's")
    require(line.endMs == 6800, "the line's end_ms is read")
    require(line.words.count == 4, "all four indented word entries are read (got \(line.words.count))")
    require(line.words.map(\.text).joined() == line.text, "word texts join back to the line text, spaces intact")
    require(line.words[0].startMs == 4200 && line.words[0].endMs == 4800, "a word's own start_ms / end_ms are read")
    require(line.words[3].startMs == 5750 && line.words[3].endMs == 6800, "the last word's end_ms is read")
}

// 元数据里出现 `lines:` 字样（缩进里的）不算列表开始。
let decoy = LyricsfileParser.lines(from: """
metadata:
  title: lines:
lines:
- text: Real
  start_ms: 10
""")
require(decoy.count == 1 && decoy[0].text == "Real", "only the top-level lines: key opens the list")

// MARK: - LyricsfileParser：贴回 LRC 行
//
// 硬不变量：`words` 拼起来必须**逐字**等于行正文（渲染层的显示文本就是词拼出来的）。
// 以前每个词都 trim 一遍，`'There '` 变成 `There`，拼出来成了 `Therehego,mybaby…`。
//
// 夹具取自 LRCLIB 线上一条 hasWordSync 记录的第一行（服务端写法：零缩进、词无 end_ms）。

let live = LyricsfileParser.lines(from: #"""
lines:
- text: There he go, my baby never answers in the room
  start_ms: 5910
  end_ms: 10210
  words:
  - text: 'There '
    start_ms: 5910
  - text: 'he '
    start_ms: 6190
  - text: 'go, '
    start_ms: 6470
  - text: 'my '
    start_ms: 6830
  - text: 'baby '
    start_ms: 7150
  - text: 'never '
    start_ms: 7790
  - text: 'answers '
    start_ms: 8610
  - text: 'in '
    start_ms: 9330
  - text: 'the '
    start_ms: 9630
  - text: 'room'
    start_ms: 9950
"""#)

let liveText = "There he go, my baby never answers in the room"
let adopted = LyricsfileParser.wordTimings(
    fileLines: live,
    timedLines: [LyricsLineDto(content: liveText, offsetMs: 6_000)]
)
require(adopted != nil, "a word-synced record yields word timings")
if let adopted, let first = adopted.words.first {
    require(first.count == 10, "every word entry becomes a word (got \(first.count))")
    require(first.map(\.text).joined() == liveText,
            "word texts join back to the line text — spaces kept, nothing trimmed")
    require(first[0].text == "There " && first[0].endMs == first[1].startMs,
            "a word keeps its trailing space and ends where the next word starts")
    // 整行平移到 LRC 的行起点：5910 → 6000，偏移 +90。
    require(first[0].startMs == 6_000, "the first word is shifted onto the LRC line start")
    require(first[9].endMs == 10_300, "the last word ends at the Lyricsfile line end (10210) shifted by +90")
}

// 上面那份 `record` 夹具的词是**故意只列了几个**的：拼起来不等于行正文 ⇒ 一律不采用。
let abbreviated = [LyricsLineDto(content: "I know they don't like me that much", offsetMs: 15_000)]
require(LyricsfileParser.wordTimings(fileLines: parsed, timedLines: abbreviated) == nil,
        "words that do not rebuild the line text are never adopted")

// 一首里只有一行对得上：那一行用逐词，其它行留在行级（不许带着错位的词）。
let mixed = LyricsfileParser.wordTimings(
    fileLines: [live[0], parsed[1]],
    timedLines: [
        LyricsLineDto(content: liveText, offsetMs: 6_000),
        LyricsLineDto(content: "Guess that I don't dress how they want", offsetMs: 18_700)
    ]
)
require(mixed != nil, "one adoptable line is enough to keep the record")
if let mixed {
    require(mixed.words.count == 2 && mixed.words[0].count == 10, "the good line adopts its words")
    require(mixed.words[1].isEmpty, "a line whose words do not rebuild its text keeps line-level timing")
    require(mixed.paired == 2 && mixed.mismatched == 1, "pairing and text mismatch are counted separately")
}

// 词自己的 `end_ms`（规范可选）优先于"下一个词的起点"。
let specTimed = [LyricsLineDto(content: "Stay until the morning", offsetMs: 4_300)]
if let specAdopted = LyricsfileParser.wordTimings(fileLines: spec, timedLines: specTimed)?.words.first,
   specAdopted.count == 4 {
    // 4200 → 4300，偏移 +100。
    require(specAdopted[0].startMs == 4_300 && specAdopted[0].endMs == 4_900,
            "a word's own end_ms wins over the next word's start")
    require(specAdopted[3].endMs == 6_900, "the last word ends at its own end_ms")
} else {
    failures += 1
    print("  FAIL the spec-style record should adopt four words")
}

// 两边措辞全对不上 ⇒ 整份不要（nil），不拿半份逐词去猜。
let foreign = [LyricsLineDto(content: "Completely different words here", offsetMs: 6_000)]
require(LyricsfileParser.wordTimings(fileLines: live, timedLines: foreign) == nil,
        "a record whose lines never pair yields nothing")
// 没有 `words:` 的记录不是逐词。
require(LyricsfileParser.wordTimings(fileLines: wordless, timedLines: [LyricsLineDto(content: "One line only", offsetMs: 1_000)]) == nil,
        "a wordless Lyricsfile yields nothing")

// MARK: - 结果

if failures == 0 {
    print("LyricsRecordingMatch: all assertions passed")
} else {
    print("LyricsRecordingMatch: \(failures) assertion(s) FAILED")
    exit(1)
}
