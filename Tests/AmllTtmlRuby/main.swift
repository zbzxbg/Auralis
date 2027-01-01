import Foundation

// MARK: - AMLL TTML 的 ruby 注音与实际 parser → mapper 回归
//
// 跑法（CI 里就是这条，见 `.github/workflows/tests.yml`）：
//   swiftc Sources/Auralis/Lyrics/Models/Amll/AmllTtmlDocument.swift \
//          Sources/Auralis/Lyrics/Models/Amll/AmllTtmlParser.swift \
//          Sources/Auralis/Lyrics/Models/Amll/AmllLyricsMapper.swift \
//          Sources/Auralis/Lyrics/Models/Amll/AmllRomanizationWords.swift \
//          Sources/Auralis/Lyrics/Models/LyricsError.swift \
//          Sources/Auralis/Lyrics/Models/LyricsWordDto.swift \
//          Sources/Auralis/Lyrics/Models/LyricsBackgroundVocalDto.swift \
//          Sources/Auralis/Lyrics/Models/LyricsLineDto.swift \
//          Sources/Auralis/Lyrics/Models/LyricsTranslationDto.swift \
//          Sources/Auralis/Lyrics/Models/LyricsRomanizationStatus.swift \
//          Sources/Auralis/Lyrics/Models/LyricsMatch.swift \
//          Sources/Auralis/Lyrics/Repositories/LyricsMarkers.swift \
//          Tests/AmllTtmlRuby/main.swift \
//          -o amll-ttml-ruby-tests
//   ./amll-ttml-ruby-tests
//
// 两种写法都要成立（细节见 `MEMORY_2026-10-16_EeveeSpotify-ng_AMLL-TTML-Gaps.md` §一·③）：
//
//   ① **AMLL 真正的写法** —— `tts:ruby` 属性（官方文档 https://amll.dev/guides/lyric/ttml
//      的「Ruby 注音」一节）：
//        <span tts:ruby="container">
//          <span tts:ruby="base">所</span>
//          <span tts:ruby="textContainer">
//            <span tts:ruby="text" begin="00:27.690" end="00:27.820">しょ</span>
//          </span>
//        </span>
//      正文（base）与注音**都没有 begin/end**，时间只挂在 `tts:ruby="text"` 上。
//      不特判的后果是**正文丢了**（容器被整段跳过），而 `plainText` 会把注音拼进来
//      ⇒ 屏幕上那一行变成「所しょ詮せん」。
//
//   ② HTML 风格 `<ruby>漢<rt>かん</rt></ruby>`（别的工具可能这么导出）—— `<rt>` 的读音
//      不能进正文。
//
// 顺带钉住"没有注音的行一个字节都不变"，免得跳过注音的判据写宽了、把正常文本也吃掉。

// 以下仅是其它平台依赖的测试外壳：实际 LyricsDto.swift 带 NaturalLanguage / Spotify
// 及显示层依赖，无法独立编译。保留 mapper 所需成员及其原始初始化顺序，不模拟映射逻辑。
// parser、mapper、LyricsLineDto / Word / BackgroundVocal / Translation、罗马化状态与
// AmllRomanizationWords 均编译生产文件；本地语言识别/日文分词不在这组断言的覆盖范围内。
struct LyricsDto {
    var lines: [LyricsLineDto]
    var timeSynced: Bool
    var romanization: LyricsRomanizationStatus
    var translation: LyricsTranslationDto? = nil
    var languageCode: String? = nil
    var officialRomanizedLines: [String] = []
    var officialRomanizedWordGroups: [[String]] = []
    var providerCredit: String = ""
}

func writeDebugLog(_ message: String) {}
// 生产代码里这三个入口都在 Tweak.x.swift；测试只编模型层文件，必须在这里补齐，
// 否则 AmllTtmlDocument/Parser/Mapper 里新增的一行日志就会让整组测试编不过。
func writeDetailedLog(_ message: String) {}
func writeErrorLog(_ message: String) {}

extension Array where Element == String {
    var romanizationLanguageCode: String? { nil }
    var canBeRomanized: Bool { false }
}

extension String {
    var localized: String { self }

    func japaneseRomajiChunks() -> [(range: NSRange, romaji: String)] { [] }
}

var failures = 0

func require(_ condition: Bool, _ message: String) {
    if condition {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message)")
    }
}

func requireEqual(_ actual: Int, _ expected: Int, _ message: String) {
    if actual == expected {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message) — got \(actual), expected \(expected)")
    }
}

func requireEqual(_ actual: String, _ expected: String, _ message: String) {
    if actual == expected {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message) — got \(actual), expected \(expected)")
    }
}

// MARK: - ① `tts:ruby`（AMLL 的真写法）

let rubyStyledTtml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:tts="http://www.w3.org/ns/ttml#styling" xml:lang="ja">
  <body dur="30s">
    <div>
      <p begin="20s" end="22s">
        <span tts:ruby="container"><span tts:ruby="base">所</span><span tts:ruby="textContainer"><span tts:ruby="text" begin="20.1s" end="20.4s">しょ</span></span></span><span tts:ruby="container"><span tts:ruby="base">詮</span><span tts:ruby="textContainer"><span tts:ruby="text" begin="20.4s" end="20.7s">せ</span><span tts:ruby="text" begin="20.7s" end="21s">ん</span></span></span>
      </p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(rubyStyledTtml)

    require(parsed.lines.count == 1, "tts:ruby — one lyric line parsed (got \(parsed.lines.count))")

    if parsed.lines.count == 1 {
        let line = parsed.lines[0]
        requireEqual(line.primaryText, "所詮", "tts:ruby — the line text is the base text, not the reading")
        requireEqual(line.plainText, "所詮", "tts:ruby — plain text excludes <rt>/tts:ruby=text")
        requireEqual(line.syllables.count, 2, "tts:ruby — two syllables, one per container")
        requireEqual(
            line.syllables.map(\.text).joined(),
            "所詮",
            "tts:ruby — syllable join matches the line text"
        )
        if line.syllables.count == 2 {
            requireEqual(line.syllables[0].startMs, 20100, "tts:ruby — first syllable starts at the annotation time")
            requireEqual(line.syllables[0].endMs, 20400, "tts:ruby — first syllable ends at the annotation time")
            requireEqual(line.syllables[1].startMs, 20400, "tts:ruby — second syllable starts at the second annotation")
            requireEqual(line.syllables[1].endMs, 21000, "tts:ruby — second syllable ends at the second annotation")
            requireEqual(line.syllables[0].rubyTags.count, 1, "tts:ruby — first base keeps one reading")
            requireEqual(line.syllables[0].rubyTags.first?.text ?? "", "しょ", "tts:ruby — reading text is preserved")
            requireEqual(line.syllables[0].rubyTags.first?.startMs ?? -1, 20100, "tts:ruby — reading start is preserved")
            require(line.syllables[1].rubyTags.map(\.text) == ["せ", "ん"], "tts:ruby — multiple readings per base survive")
            requireEqual(line.syllables[1].rubyTags.last?.endMs ?? -1, 21000, "tts:ruby — reading end is preserved")
        }
    }

    let dto = AmllLyricsMapper.makeDto(parsed)
    requireEqual(dto.lines.count, 1, "tts:ruby — 实际 mapper 保留该行")
    if dto.lines.count == 1 {
        requireEqual(dto.lines[0].content, "所詮", "tts:ruby — DTO 正文没有注音")
        requireEqual(dto.lines[0].words?.count ?? 0, 2, "tts:ruby — DTO 保留两个计时词")
        requireEqual(dto.lines[0].words?.map(\.text).joined() ?? "", "所詮", "tts:ruby — DTO 词与正文一致")
        require(dto.lines[0].words?[1].ruby?.map(\.text) == ["せ", "ん"], "tts:ruby — DTO keeps reading fragments")
    }
} catch {
    failures += 1
    print("  FAIL tts:ruby parsing threw \(error)")
}

// 注音**完全没有时间**时：不产生词条，正文仍然要留下（走 plainText 那条）。
let rubyUntimedTtml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:tts="http://www.w3.org/ns/ttml#styling" xml:lang="ja">
  <body>
    <div>
      <p begin="1s" end="3s">
        <span tts:ruby="container"><span tts:ruby="base">愛</span><span tts:ruby="textContainer"><span tts:ruby="text">あい</span></span></span>
      </p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(rubyUntimedTtml)
    require(parsed.lines.count == 1, "untimed ruby — the line survives (got \(parsed.lines.count))")
    if parsed.lines.count == 1 {
        requireEqual(parsed.lines[0].primaryText, "愛", "untimed ruby — the base text is kept")
        requireEqual(parsed.lines[0].syllables.count, 0, "untimed ruby — no syllable without a timestamp")
    }

    let dto = AmllLyricsMapper.makeDto(parsed)
    requireEqual(dto.lines.count, 1, "untimed ruby — 实际 mapper 保留该行")
    if dto.lines.count == 1 {
        requireEqual(dto.lines[0].content, "愛", "untimed ruby — DTO 保留完整正文")
        require(dto.lines[0].words == nil, "untimed ruby — DTO 没有伪造逐词数据")
    }
} catch {
    failures += 1
    print("  FAIL untimed ruby parsing threw \(error)")
}

// MARK: - ② HTML 风格 `<ruby>/<rt>`

let ttml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xmlns:itunes="http://itunes.apple.com/lyric-sync" xml:lang="ja">
  <body dur="10s">
    <div>
      <p begin="1s" end="3s" itunes:key="L1">
        <span begin="1s" end="2s"><ruby>漢<rt>かん</rt></ruby></span><span begin="2s" end="3s">字</span>
      </p>
      <p begin="4s" end="6s" itunes:key="L2">
        <span begin="4s" end="6s">読みなし</span>
      </p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(ttml)

    require(parsed.lines.count == 2, "html ruby — two lyric lines parsed (got \(parsed.lines.count))")

    if parsed.lines.count == 2 {
        let withRuby = parsed.lines[0]
        requireEqual(withRuby.primaryText, "漢字", "html ruby — the <rt> reading is not part of the line text")
        requireEqual(withRuby.plainText, "漢字", "html ruby — plain text also excludes <rt>")
        requireEqual(withRuby.syllables.map(\.text).joined(), "漢字", "html ruby — syllable join matches the line text")
        requireEqual(withRuby.syllables.count, 2, "html ruby — two timed syllables survive")

        let withoutRuby = parsed.lines[1]
        requireEqual(withoutRuby.primaryText, "読みなし", "a line without ruby is untouched")
    }

    let dto = AmllLyricsMapper.makeDto(parsed)
    requireEqual(dto.lines.count, 2, "html ruby — 实际 mapper 保留两行")
    if dto.lines.count == 2 {
        requireEqual(dto.lines[0].content, "漢字", "html ruby — DTO 正文没有 rt 注音")
        requireEqual(dto.lines[0].words?.count ?? 0, 2, "html ruby — DTO 的逐词高亮数据仍保留")
        requireEqual(dto.lines[1].content, "読みなし", "html ruby — 普通行经过 mapper 后仍不变")
    }
} catch {
    failures += 1
    print("  FAIL html ruby parsing threw \(error)")
}

// MARK: - ③ 副唱 DTO 的 `translation`（§A·24）

let background = LyricsBackgroundVocalDto(
    syllables: [
        LyricsWordDto(text: "秘密", startMs: 30_500, endMs: 31_500),
        LyricsWordDto(text: "だよ", startMs: 31_600, endMs: 32_500),
    ],
    isBeforePrimary: false,
    translation: "是秘密哦"
)
requireEqual(background.text, "秘密だよ", "bg dto — the text is the syllables joined")
requireEqual(
    background.translation ?? "",
    "是秘密哦",
    "bg dto — the background vocal's own translation survives the DTO"
)
requireEqual(
    LyricsBackgroundVocalDto(
        syllables: [LyricsWordDto(text: "x", startMs: 0)],
        isBeforePrimary: true
    ).translation ?? "",
    "",
    "bg dto — translation defaults to nil when absent"
)

// MARK: - ④ 实际 parser → mapper：完整正文、副唱与并行数组对齐

// 四行中恰好两行有两个主词，满足 mapper 的 50% 逐词覆盖率闸门。
// 这样混合正文的 words == nil 是该行覆盖不完整造成的，不是整首降级掩盖了错误。
let mapperTtml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xml:lang="en">
  <body>
    <div>
      <p begin="1s" end="4s">I <span begin="1.5s" end="2s">love</span>... you!<span ttm:role="x-translation" xml:lang="zh-Hans">我爱……你！</span></p>
      <p begin="5s" end="7s"><span ttm:role="x-bg"><span begin="5.1s" end="6s">Only </span><span begin="6s" end="6.9s">harmony</span><span ttm:role="x-translation">只有和声</span></span><span ttm:role="x-translation" xml:lang="zh-Hans">副唱行译文</span></p>
      <p begin="8s" end="10s"><span begin="8s" end="9s">Hello</span> <span begin="9s" end="10s">world</span><span ttm:role="x-bg" begin="8.25s" end="9.5s">Ooh!<span ttm:role="x-translation">哦！</span></span><span ttm:role="x-translation" xml:lang="zh-Hans">你好世界</span></p>
      <p begin="11s" end="13s"><span begin="11s" end="12s">Good</span> <span begin="12s" end="13s">night</span></p>
    </div>
  </body>
</tt>
"""

do {
    var parsed = try AmllTtmlParser.parse(mapperTtml)
    requireEqual(parsed.lines.count, 4, "parser→mapper — 四行都被解析，包括纯副唱")
    if parsed.lines.count == 4 {
        requireEqual(parsed.lines[0].plainText, "I love... you!", "混合正文 — parser 保留首尾未计时文本与标点")
        requireEqual(parsed.lines[0].primaryText, "I love... you!", "混合正文 — primaryText 使用完整正文")
        requireEqual(parsed.lines[0].syllables.count, 0, "混合正文 — 不完整的计时音节被清空")
        requireEqual(parsed.lines[1].primaryText, "", "纯副唱 — parser 主正文为空")
        requireEqual(parsed.lines[1].syllables.count, 0, "纯副唱 — 副唱音节不混入主词")
        requireEqual(parsed.lines[1].backgroundVocal?.text ?? "", "Only harmony", "纯副唱 — parser 保留副唱")
        requireEqual(parsed.lines[2].syllables.count, 2, "普通两词 — parser 保留 Hello world 逐词")
        requireEqual(parsed.lines[2].backgroundVocal?.syllables.count ?? 0, 1, "副唱容器计时 — parser 形成单 token")
    }

    let dto = AmllLyricsMapper.makeDto(parsed)
    requireEqual(dto.lines.count, 4, "parser→mapper — DTO 仍有四行，纯副唱未丢弃")
    require(dto.timeSynced, "parser→mapper — DTO 保持同步歌词")
    require(dto.translation?.lines == ["我爱……你！", "副唱行译文", "你好世界", ""], "parser→mapper — 译文按行对齐，缺译文留空")
    requireEqual(dto.translation?.languageCode ?? "", "zh", "parser→mapper — 使用真实译文 DTO 保存语言")
    if dto.lines.count == 4 {
        requireEqual(dto.lines[0].content, "I love... you!", "混合正文 — mapper 完整保留 I、love、尾文与标点")
        require(dto.lines[0].words == nil, "混合正文 — mapper 仅放弃不完整逐词数据")
        require(dto.lines[0].backgroundVocal == nil, "混合正文 — 没有其它行的副唱")

        let pureBackground = dto.lines[1]
        requireEqual(pureBackground.content, "", "纯副唱 — DTO 主正文仍为空")
        require(pureBackground.words == nil, "纯副唱 — DTO 不生成主词")
        requireEqual(pureBackground.backgroundVocal?.text ?? "", "Only harmony", "纯副唱 — DTO 副唱完整保留")
        requireEqual(pureBackground.backgroundVocal?.syllables.count ?? 0, 2, "纯副唱 — DTO 副唱保留两个计时词")
        requireEqual(pureBackground.backgroundVocal?.translation ?? "", "只有和声", "纯副唱 — 自己的译文与主行译文分开")
        require(!pureBackground.isBlankForDisplay, "纯副唱 — 真实 LyricsLineDto 不把它视为空行")

        let ordinary = dto.lines[2]
        requireEqual(ordinary.content, "Hello world", "普通两词 — mapper 不改变正文与词间空格")
        requireEqual(ordinary.words?.count ?? 0, 2, "普通两词 — DTO 仍有逐词数据，覆盖率闸门确实打开")
        require(ordinary.words?.map(\.text) == ["Hello ", "world"], "普通两词 — DTO 词拼回完整正文")
        require(ordinary.words?.map(\.startMs) == [8000, 9000], "普通两词 — 开始时间保持不变")
        require(ordinary.words?.map(\.endMs) == [9000, 10000], "普通两词 — 结束时间保持不变")
        requireEqual(ordinary.backgroundVocal?.text ?? "", "Ooh!", "副唱容器计时 — DTO 保留正文")
        requireEqual(ordinary.backgroundVocal?.syllables.count ?? 0, 1, "副唱容器计时 — DTO 保留单 token")
        require(ordinary.backgroundVocal?.syllables.first?.startMs == 8250, "副唱容器计时 — 使用自己的 begin 而非主行时间")
        require(ordinary.backgroundVocal?.syllables.first?.endMs == 9500, "副唱容器计时 — 使用自己的 end 而非主行时间")
        requireEqual(ordinary.backgroundVocal?.translation ?? "", "哦！", "副唱容器计时 — 自己的译文保留")
        requireEqual(dto.lines[3].words?.count ?? 0, 2, "普通第二行 — 逐词数据保留，保证 50% 覆盖率")
        require(dto.lines[3].backgroundVocal == nil, "普通第二行 — 副唱保持 nil")
    }

    // parser 会先剔除空行，故手工插入中间结构来实际触发 mapper 的 skip 分支。
    parsed.lines.insert(
        AmllTtmlLine(
            key: nil,
            offsetMs: 0,
            endMs: 500,
            syllables: [],
            plainText: " \n ",
            translation: "被跳过的行不应占译文位置",
            translationLanguage: "zh-Hans",
            romanization: nil,
            backgroundVocal: nil,
            agent: nil
        ),
        at: 0
    )
    let afterBlank = AmllLyricsMapper.makeDto(parsed)
    requireEqual(afterBlank.lines.count, 4, "首空行 — mapper 确实跳过手工插入的空行")
    require(afterBlank.lines.map(\.content) == dto.lines.map(\.content), "首空行 — 主正文顺序不变")
    require(afterBlank.lines.map(\.offsetMs) == dto.lines.map(\.offsetMs), "首空行 — 行开始时间不串位")
    require(afterBlank.lines.map(\.endOffsetMs) == dto.lines.map(\.endOffsetMs), "首空行 — 行结束时间不串位")
    require(afterBlank.lines.map { $0.words?.map(\.text) } == dto.lines.map { $0.words?.map(\.text) }, "首空行 — words 的内容与 nil 占位不串位")
    require(afterBlank.lines.map { $0.words?.map(\.startMs) } == dto.lines.map { $0.words?.map(\.startMs) }, "首空行 — words 开始时间不串位")
    require(afterBlank.lines.map { $0.words?.map(\.endMs) } == dto.lines.map { $0.words?.map(\.endMs) }, "首空行 — words 结束时间不串位")
    require(afterBlank.lines.map { $0.backgroundVocal?.text } == dto.lines.map { $0.backgroundVocal?.text }, "首空行 — 副唱内容与 nil 占位不串位")
    require(afterBlank.lines.map { $0.backgroundVocal?.syllables.map(\.startMs) } == dto.lines.map { $0.backgroundVocal?.syllables.map(\.startMs) }, "首空行 — 副唱开始时间不串位")
    require(afterBlank.lines.map { $0.backgroundVocal?.syllables.map(\.endMs) } == dto.lines.map { $0.backgroundVocal?.syllables.map(\.endMs) }, "首空行 — 副唱结束时间不串位")
    require(afterBlank.lines.map { $0.backgroundVocal?.translation } == dto.lines.map { $0.backgroundVocal?.translation }, "首空行 — 副唱自己的译文不串位")
    require(afterBlank.lines.map { $0.backgroundVocal?.isBeforePrimary } == dto.lines.map { $0.backgroundVocal?.isBeforePrimary }, "首空行 — 副唱位置不串位")
    require(afterBlank.translation?.lines == dto.translation?.lines, "首空行 — 译文与缺失占位不串位")
    require(afterBlank.translation?.languageCode == dto.translation?.languageCode, "首空行 — 译文语言不变")
} catch {
    failures += 1
    print("  FAIL parser→mapper — 解析抛错 \(error)")
}

// MARK: - ⑤ 标记、分段、元数据与苹果侧轨里的副唱辅助轨

let structureTtml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
    xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
    xmlns:amll="http://www.example.com/ns/amll" xml:lang="ja" itunes:timing="Word">
  <head>
    <metadata>
      <ttm:title>TTML Title</ttm:title>
      <ttm:agent type="person" xml:id="v1"><ttm:name type="full">Singer</ttm:name></ttm:agent>
      <amll:meta key="musicName" value="AMLL Title" />
      <amll:meta key="artists" value="Singer" />
      <amll:meta key="album" value="Album" />
      <amll:meta key="isrc" value="JPXXX0000001" />
      <amll:meta key="qqMusicId" value="qq-1" />
      <amll:meta key="appleMusicId" value="apple-1" />
      <amll:meta key="ttmlAuthorGithub" value="1001" />
      <amll:meta key="ttmlAuthorGithubLogin" value="writer" />
      <amll:meta key="customKey" value="custom" />
      <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
        <songwriters><songwriter>Writer A</songwriter><songwriter>Writer B</songwriter></songwriters>
        <translations>
          <translation xml:lang="zh-Hans"><text for="L1">主译文<span ttm:role="x-bg">和声译文</span></text></translation>
        </translations>
        <transliterations>
          <transliteration xml:lang="ja-Latn"><text for="L1"><span begin="1s" end="1.5s">a </span><span begin="1.5s" end="2s">i</span><span ttm:role="x-bg"><span begin="3s" end="4s">ooh</span></span></text></transliteration>
        </transliterations>
      </iTunesMetadata>
    </metadata>
  </head>
  <body>
    <div itunes:song-part="Verse">
      <p begin="1s" end="5s" itunes:key="L1" ttm:agent="v1"><span begin="1s" end="1.5s" amll:obscene="true">あ</span><span begin="1.5s" end="2s" amll:empty-beat="3">い</span><span ttm:role="x-bg"><span begin="3s" end="4s">Ooh</span></span></p>
    </div>
    <div itunes:songPart="Chorus">
      <p begin="6s" itunes:key="L2" ttm:agent="v1"><span begin="6s" end="7s">う</span><span ttm:role="x-bg"><span begin="6.2s" end="6.8s">ah</span><span ttm:role="x-roman">aa</span></span></p>
    </div>
    <div>
      <!-- L3 / L4 各给两个词：mapper 只在「≥50% 的行有 ≥2 个词」时才保留逐词
           （AmllLyricsMapper.wordLevelCoverage*），下面要在 DTO 上验 obscene / empty-beat，
           这两行要是只有一个词，整首的 words 会被那道闸丢光。 -->
      <p begin="8s" end="9s" itunes:key="L3"><span begin="8s" end="8.5s">え</span><span begin="8.5s" end="9s">ん</span></p>
      <p begin="10s" end="11s" itunes:key="L4"><span begin="10s" end="10.5s">お</span><span begin="10.5s" end="11s">ん</span></p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(structureTtml)
    requireEqual(parsed.title ?? "", "TTML Title", "metadata — ttm:title is read")
    requireEqual(parsed.artists ?? "", "Singer", "metadata — artists preserved")
    requireEqual(parsed.album ?? "", "Album", "metadata — album preserved")
    require(parsed.isrcs == ["JPXXX0000001"], "metadata — ISRC preserved")
    require(parsed.qqMusicIds == ["qq-1"], "metadata — QQ id preserved")
    require(parsed.appleMusicIds == ["apple-1"], "metadata — Apple id preserved")
    require(parsed.authorIds == ["1001"], "metadata — GitHub numeric id preserved")
    requireEqual(parsed.authorLogin ?? "", "writer", "metadata — author login preserved")
    require(parsed.songwriters == ["Writer A", "Writer B"], "metadata — songwriters preserved")
    require(parsed.rawProperties["customKey"] == ["custom"], "metadata — unknown AMLL meta preserved")
    requireEqual(parsed.timingMode ?? "", "Word", "metadata — declared timing mode preserved")

    requireEqual(parsed.lines.count, 4, "structure — four lines parsed")
    let first = parsed.lines[0]
    require(first.syllables[0].isObscene, "markers — amll:obscene reaches the syllable")
    require(first.syllables[0].emptyBeat == nil, "markers — absent empty-beat stays nil")
    require(first.syllables[1].emptyBeat == 3, "markers — amll:empty-beat reaches the syllable")
    requireEqual(first.songPart ?? "", "Verse", "sections — kebab song-part preserved")
    require(first.blockIndex == 1, "sections — first div is block 1")
    requireEqual(first.backgroundVocal?.romanization ?? "", "ooh", "sidecar — background romanization text read")
    require(first.backgroundVocal?.romanizationSyllables.map(\.text) == ["ooh"], "sidecar — background romanization keeps timed words")
    requireEqual(first.backgroundVocal?.translation ?? "", "和声译文", "sidecar — background translation read")
    requireEqual(parsed.lines[1].songPart ?? "", "Chorus", "sections — camel songPart accepted")
    require(parsed.lines[1].blockIndex == 2, "sections — second div is block 2")
    requireEqual(parsed.lines[1].backgroundVocal?.romanization ?? "", "aa", "inline — background romanization read from x-roman")
    requireEqual(parsed.lines[1].endMs ?? -1, 7_000, "timing — missing p end falls back to child end")
    require(parsed.lines[2].songPart == nil, "sections — unlabelled div has no songPart")
    require(parsed.lines[2].blockIndex == 3, "sections — unlabelled div keeps block index")

    UserDefaults.standard.set(true, forKey: "ngzhwm_japaneseRomanization")
    let dto = AmllLyricsMapper.makeDto(parsed)
    require(dto.lines[0].words?[0].isObscene == true, "markers — obscene reaches DTO")
    require(dto.lines[0].words?[1].emptyBeat == 3, "markers — emptyBeat reaches DTO")
    requireEqual(dto.lines[0].backgroundVocal?.translation ?? "", "和声译文", "sidecar — background translation reaches DTO")
    requireEqual(dto.lines[0].backgroundVocal?.romanization ?? "", "ooh", "sidecar — background romanization reaches DTO")
    require(dto.lines[0].backgroundVocal?.romanizationSyllables.map(\.text) == ["ooh"], "sidecar — timed background romanization reaches DTO")
    requireEqual(dto.lines[1].backgroundVocal?.romanization ?? "", "aa", "inline — background romanization reaches DTO")
    requireEqual(dto.lines[0].songPart ?? "", "Verse", "sections — DTO keeps songPart")
    require(dto.lines[0].blockIndex == 1, "sections — DTO keeps blockIndex")
} catch {
    failures += 1
    print("  FAIL structures — parse or map threw \(error)")
}

// MARK: - ⑤ AMLL rich structure：多语言/多来源辅助轨、逐词译文、副唱多轨、元数据数组

let richStructureTtml = """
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
    xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
    xmlns:amll="http://www.example.com/ns/amll" xml:lang="ja" itunes:timing="Word">
  <head>
    <metadata>
      <ttm:title>Song</ttm:title>
      <ttm:agent type="person" xml:id="v1"><ttm:name type="full">Singer</ttm:name></ttm:agent>
      <amll:meta key="musicName" value="Song RM" />
      <amll:meta key="musicName" value="Song RM" />
      <amll:meta key="artists" value="A" />
      <amll:meta key="artists" value="B" />
      <amll:meta key="artists" value="A" />
      <amll:meta key="album" value="X" />
      <amll:meta key="album" value="Y" />
      <amll:meta key="ttmlAuthorGithubLogin" value="alice" />
      <amll:meta key="ttmlAuthorGithubLogin" value="bob" />
      <amll:meta key="ttmlAuthorGithubLogin" value="alice" />
      <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
        <translations>
          <translation xml:lang="zh"><text for="L1">中文<span ttm:role="x-bg"><span begin="1.1s" end="1.4s">har </span><span begin="1.4s" end="1.8s">mony</span></span></text></translation>
          <translation xml:lang="en"><text for="L1">English</text></translation>
          <translation xml:lang="fr"><text for="L2"><span begin="3s" end="3.5s">bon </span><span begin="3.5s" end="4s">jour</span></text></translation>
        </translations>
        <transliterations>
          <transliteration xml:lang="ja-Latn"><text for="L1"><span begin="1s" end="1.5s">ka </span><span begin="1.5s" end="2s">na</span><span ttm:role="x-bg"><span begin="1.6s" end="1.9s">ooh </span><span begin="1.9s" end="2.1s">la</span></span></text></transliteration>
        </transliterations>
      </iTunesMetadata>
    </metadata>
  </head>
  <body>
    <div>
      <p begin="1s" end="2.5s" itunes:key="L1" ttm:agent="v1">
        <span begin="1s" end="1.2s">か</span><span begin="1.2s" end="1.5s">な</span>
        <span ttm:role="x-translation" xml:lang="zh-Hans">行内中文</span>
        <span ttm:role="x-translation" xml:lang="en">Inline English</span>
        <span ttm:role="x-roman">kana inline</span>
        <span ttm:role="x-bg"><span begin="1.6s" end="1.8s">(ooh </span><span begin="1.8s" end="2s">la)</span><span ttm:role="x-translation" xml:lang="zh">副唱中文</span><span ttm:role="x-translation" xml:lang="en">BG English</span><span ttm:role="x-roman">ooh inline</span><span ttm:role="x-roman" xml:lang="en-Latn">ooh inline en</span></span>
      </p>
      <p begin="3s" end="4s" itunes:key="L2"><span begin="3s" end="3.5s">あ</span><span begin="3.5s" end="4s">い</span></p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(richStructureTtml)
    require(parsed.titles == ["Song", "Song RM"], "rich metadata — all titles kept and deduplicated")
    require(parsed.artistNames == ["A", "B"], "rich metadata — artist array kept and deduplicated")
    requireEqual(parsed.artists ?? "", "A, B", "rich metadata — legacy artists stays joined")
    require(parsed.albumNames == ["X", "Y"], "rich metadata — album array kept and deduplicated")
    requireEqual(parsed.album ?? "", "X", "rich metadata — legacy album is the first value")
    require(parsed.authorLogins == ["alice", "bob"], "rich metadata — all author logins kept")
    requireEqual(parsed.authorLogin ?? "", "alice", "rich metadata — legacy author login is the first")
    requireEqual(parsed.agents["v1"]?.type ?? "", "person", "rich metadata — agent raw type preserved")
    require(parsed.lines.count == 2, "rich structure — two lines parsed (got \(parsed.lines.count))")
    guard parsed.lines.count == 2 else { throw LyricsError.decodingError }

    let first = parsed.lines[0]
    requireEqual(first.romanization ?? "", "ka na", "rich romanization — timed sidecar track wins over plain inline")
    require(first.romanizationSyllables.map { $0.text + ($0.endsWithSpace ? " " : "") } == ["ka ", "na"],
            "rich romanization — timed sidecar syllables keep their spacing flag")
    require(first.romanizations.map(\.text) == ["kana inline", "ka na"],
            "rich romanization — inline and sidecar tracks both survive")
    require(first.romanizations.last?.language == "ja-Latn",
            "rich romanization — track language preserved")
    require(first.romanizations.last?.syllables.map(\.text) == ["ka", "na"],
            "rich romanization — SubLyricContent keeps words")
    requireEqual(first.translations.map(\.text).joined(separator: "|"), "行内中文|Inline English|中文|English",
                 "rich translations — inline and sidecar in all languages kept")
    require(first.translations.map { $0.language ?? "" } == ["zh-Hans", "en", "zh", "en"],
            "rich translations — per-track language kept")
    requireEqual(first.translation ?? "", "行内中文", "rich translations — legacy primary keeps inline preference")

    let second = parsed.lines[1]
    requireEqual(second.translation ?? "", "bon jour", "rich translations — timed sidecar text preserved")
    require(second.translationSyllables.map(\.text) == ["bon", "jour"],
            "rich translations — primary translation keeps word timings")
    require(second.translationSyllables.map(\.endsWithSpace) == [true, false],
            "rich translations — timed translation spacing preserved")

    let background = first.backgroundVocal
    requireEqual(background?.romanization ?? "", "ooh la",
                 "rich bg — timed sidecar romanization is not blocked by inline x-roman")
    require(background?.romanizationSyllables.map(\.text) == ["ooh", "la"],
            "rich bg — timed sidecar romanization syllables attached")
    require(background?.romanizations.map(\.text) == ["ooh inline", "ooh inline en", "ooh la"],
            "rich bg — inline and sidecar romanization tracks all kept")
    require(background?.translations.map(\.text) == ["副唱中文", "BG English", "har mony"],
            "rich bg — inline and sidecar translations all kept")
    require(background?.translations.last?.syllables.map(\.text) == ["har", "mony"],
            "rich bg — timed sidecar translation keeps words")

    UserDefaults.standard.set(true, forKey: "ngzhwm_japaneseRomanization")
    let dto = AmllLyricsMapper.makeDto(parsed)
    require(dto.lines.count == 2, "rich DTO — both lines mapped")
    let dtoFirst = dto.lines[0]
    require(dtoFirst.translations.map(\.text).joined(separator: "|") == "行内中文|Inline English|中文|English",
            "rich DTO — all translation tracks reach DTO")
    require(dtoFirst.romanizations.map(\.text) == ["kana inline", "ka na"],
            "rich DTO — all romanization tracks reach DTO")
    require(dtoFirst.romanizations.last?.words.map(\.text) == ["ka ", "na"],
            "rich DTO — timed romanization words keep spaces")
    require(dto.lines[1].translationSyllables.map(\.text) == ["bon ", "jour"],
            "rich DTO — timed translation words reach DTO")
    require(dto.lines[1].translations.first?.words.map(\.text) == ["bon ", "jour"],
            "rich DTO — rich translation track keeps timed words")
    require(dtoFirst.backgroundVocal?.romanizations.map(\.text) == ["ooh inline", "ooh inline en", "ooh la"],
            "rich DTO — bg romanization tracks reach DTO")
    require(dtoFirst.backgroundVocal?.romanizations.last?.words.map(\.text) == ["ooh ", "la"],
            "rich DTO — timed bg romanization words keep spaces")
    require(dtoFirst.backgroundVocal?.romanizationSyllables.map(\.text) == ["ooh ", "la"],
            "rich DTO — legacy timed bg romanization also attached")
    require(dtoFirst.backgroundVocal?.translations.map(\.text) == ["副唱中文", "BG English", "har mony"],
            "rich DTO — bg translation tracks reach DTO")
    require(dtoFirst.backgroundVocal?.translations.last?.words.map(\.text) == ["har ", "mony"],
            "rich DTO — timed bg translation keeps words")
    requireEqual(dtoFirst.agent?.rawType ?? "", "person", "rich DTO — agent raw type preserved")
} catch {
    failures += 1
    print("  FAIL rich structure — parse or map threw \(error)")
}

// MARK: - ⑥ AMLL 官方边界：只有副唱的行内译文、背景括号清理、换行空白归一

let onlyBackgroundTranslationTtml = """
<tt xmlns="http://www.w3.org/ns/ttml"
    xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
    xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
  <body>
    <div>
      <p begin="0s" end="1s" itunes:key="L1">Main Lyric
        <span ttm:role="x-bg">(Bg Lyric)</span>
        <span ttm:role="x-translation" xml:lang="en">
          <span ttm:role="x-bg">Only Bg Translation</span>
        </span>
        <span ttm:role="x-roman" xml:lang="ja-Latn">
          <span ttm:role="x-bg">only bg roman</span>
        </span>
      </p>
      <p begin="2s" end="3s" itunes:key="L2">Second
        <span ttm:role="x-bg">(With
          background)</span>
      </p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(onlyBackgroundTranslationTtml)
    require(parsed.lines.count == 2, "inline bg-only aux — two lines parsed")
    if parsed.lines.count == 2 {
        let first = parsed.lines[0]
        require(first.translation == nil, "inline bg-only translation — not treated as main translation")
        require(first.romanization == nil, "inline bg-only romanization — not treated as main romanization")
        require(first.translations.isEmpty && first.romanizations.isEmpty,
                "inline bg-only aux — main auxiliary arrays stay empty")
        let background = first.backgroundVocal
        requireEqual(background?.text ?? "", "Bg Lyric", "background text strips surrounding parentheses")
        require(background?.syllables.map(\.text) == ["Bg Lyric"],
                "background word text strips surrounding parentheses")
        requireEqual(background?.translation ?? "", "Only Bg Translation",
                     "only-background inline translation attaches to background vocal")
        requireEqual(background?.romanization ?? "", "only bg roman",
                     "only-background inline romanization attaches to background vocal")
        require(background?.translations.last?.text == "Only Bg Translation"
                    && background?.translations.last?.language == "en",
                "background translation keeps text and inherited language")
        require(background?.romanizations.last?.text == "only bg roman"
                    && background?.romanizations.last?.language == "ja-Latn",
                "background romanization keeps text and inherited language")

        let second = parsed.lines[1]
        requireEqual(second.backgroundVocal?.text ?? "", "With background",
                     "background text collapses newline indentation and strips parentheses")
        require(second.backgroundVocal?.syllables.map(\.text) == ["With background"],
                "background fallback syllable uses normalized text")
    }
} catch {
    failures += 1
    print("  FAIL inline bg-only aux boundary threw \(error)")
}

// MARK: - ⑦ 重复句缺译文：只从原文相同的已译行补位

let repeatedTranslationGapTtml = """
<tt xmlns="http://www.w3.org/ns/ttml"
    xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
    xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
    xml:lang="ja" itunes:timing="Word">
  <body>
    <div>
      <p begin="1s" end="2s" itunes:key="L1"><span begin="1s" end="1.5s">それって</span><span begin="1.5s" end="2s">つまり</span><span ttm:role="x-translation" xml:lang="zh-CN">那也就是说</span></p>
      <p begin="3s" end="4s" itunes:key="L2"><span begin="3s" end="4s">別の行</span><span ttm:role="x-translation" xml:lang="zh-CN">别的行</span></p>
      <p begin="5s" end="6s" itunes:key="L3"><span begin="5s" end="5.5s">それって</span><span begin="5.5s" end="6s">つまり</span></p>
      <p begin="7s" end="8s" itunes:key="L4"><span begin="7s" end="8s">唯一一行</span></p>
    </div>
  </body>
</tt>
"""

do {
    let parsed = try AmllTtmlParser.parse(repeatedTranslationGapTtml)
    require(parsed.lines.count == 4, "translation gap — four lines parsed (got \(parsed.lines.count))")
    require(parsed.lines[2].translation == nil, "translation gap — source really has no translation on the repeat")
    let dto = AmllLyricsMapper.makeDto(parsed)
    require(dto.translation?.lines == ["那也就是说", "别的行", "那也就是说", ""],
            "translation gap — an untranslated repeat inherits the identical line's translation only")
    require(dto.lines[3].content == "唯一一行" && dto.lines[3].translations.isEmpty
                && dto.translation?.lines[3] == "",
            "translation gap — a unique untranslated line stays without one")
} catch {
    failures += 1
    print("  FAIL translation gap threw \(error)")
}

if failures == 0 {
    print("AmllTtmlRuby: all assertions passed")
} else {
    print("AmllTtmlRuby: \(failures) failure(s)")
    exit(1)
}
