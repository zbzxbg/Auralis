import Foundation

// MARK: - AMLL 歌词解析
//
// 把 TTML 正文解析成与项目既有模型对齐的中间结构（LyricsDto / LyricsLineDto / LyricsWordDto）。
//
// ── 转换规则
// <p begin/end itunes:key> → LyricsLineDto（offsetMs = p.begin，行级时间以此为准）
// <p> 内有序的计时 <span> → LyricsWordDto（startMs/endMs）
// <p> 内 span 之间的空白文本节点 → 并入前一个词的 text（承载英文词间空格）
// <p> 内其它正文 → 完整保留；计时词无法覆盖正文时整行退回行级
// ttm:role="x-translation" → 抽走，成为 LyricsTranslationDto.lines[行索引]
// ttm:role="x-roman" → 抽走，成为行级官方罗马音
// ttm:role="x-bg" → 抽成**独立的背景人声子树**（见下）
// iTunesMetadata 的 <text for="L1"> → 侧挂翻译/音译，按 itunes:key 关联
// 音译侧轨里每个 span 的 begin/end → 罗马音那一行的逐词组（不丢，见 AmllTtmlLine.romanizationSyllables）
// body dur / 末行 end → 交给 repository 做身份复核
// tts:ruby="text" → 每个基字上的 rubyTags（读音文本与分片时间）
// amll:obscene / amll:empty-beat → 词条标记
// itunes:song-part 与 div/p 区块 → songPart / blockIndex
//
// ── x-bg（背景人声）的处理
// 背景人声在 TTML 里是嵌在同一个 <p> 内的独立计时子树，和主词时间重叠（对唱/和声）。
// 解析层把它单独取出来（`AmllTtmlBackgroundVocal`：文本、音节、是否有自己的翻译、
// 出现在主词之前还是之后），**不**并进主行文本 —— 合并会把"同时演唱"退化成
// "先唱完主歌再唱副唱"，而且主行的 `content == words 拼接` 不变量也会被打破。
// 渲染层（`SynchronizedLyricText`）把它画成主行上方/下方的一小行，时间轴独立。
// 同一 <p> 里的 x-translation 只取 <p> 直接子级的那个（背景人声内部的翻译优先级更低）。

struct AmllTtmlRubyTag: Equatable {
    var text: String
    var startMs: Int
    var endMs: Int
}

struct AmllTtmlSyllable: Equatable {
    var text: String
    var startMs: Int
    var endMs: Int
    /// `tts:ruby="text"` 的分片读音，一个基字可以挂多片。
    var rubyTags: [AmllTtmlRubyTag] = []
    /// `amll:obscene="true"`：该词含需要遮盖的不雅文字。
    var isObscene: Bool = false
    /// `amll:empty-beat`：词前留出的空拍数，供打轴/排版使用。
    var emptyBeat: Int? = nil
    /// 词后是否应跟一个空格（AMLL `Syllable.endsWithSpace`）。
    ///
    /// 正文 `text` 自身不含词间空白；需要拼接整行时按此标志补空格，
    /// 避免多空格或换行缩进被拼进词文本。
    var endsWithSpace: Bool = false
}

/// 一条译文或音译轨道（AMLL `SubLyricContent`）：语言、完整文本、可选的逐词时间。
struct AmllTtmlSubContent: Equatable {
    var language: String?
    var text: String
    var syllables: [AmllTtmlSyllable] = []
}

struct AmllTtmlBackgroundVocal {
    var text: String
    var syllables: [AmllTtmlSyllable]
    var translation: String?
    var translationSyllables: [AmllTtmlSyllable] = []
    var romanization: String?
    var romanizationSyllables: [AmllTtmlSyllable]
    /// 副唱的全部译文轨道（行内 + 侧轨，保留语言与逐词时间）。
    var translations: [AmllTtmlSubContent] = []
    /// 副唱的全部罗马字轨道（行内 + 侧轨，保留语言与逐词时间）。
    var romanizations: [AmllTtmlSubContent] = []
    /// true = 背景人声出现在主词之前（用于决定拼到行首还是行尾）。
    var isBeforePrimary: Bool
}

/// TTML 里的歌手声明（`<ttm:agent xml:id="v1" type="person"><ttm:name>…`）。
///
/// 行上的 `ttm:agent="v1"` 只是**引用**，名字与"个人 / 合唱"在 `<head>` 里那张表里 ——
/// 所以只读行属性的话，`AmllTtmlLine.agent` 永远只有一串 id（v1 / v2），
/// 不知道是谁、也不知道谁跟谁对唱。
struct AmllTtmlAgent {
    var identifier: String
    var displayName: String
    var isGroup: Bool
    var isOther: Bool
    /// 声明里的原始 `type`（`person` / `group` / `other` 或其它字符串）。
    var type: String? = nil
}

struct AmllTtmlLine {
    var key: String?
    /// 行级时间（毫秒），来自 <p begin>。
    var offsetMs: Int
    var endMs: Int?
    /// 主词（含空白词），排除 x-translation / x-roman / x-bg。
    var syllables: [AmllTtmlSyllable]
    /// 独立提取的完整主词正文，是计时词覆盖校验与行级降级的基准。
    var plainText: String
    var translation: String?
    var translationLanguage: String?
    /// 主译文的逐词时间（侧轨带计时时）。
    var translationSyllables: [AmllTtmlSyllable] = []
    /// 全部译文轨道（行内 + 侧轨、多语言全部保留）。
    var translations: [AmllTtmlSubContent] = []
    /// 官方行级罗马音/音译。
    var romanization: String?
    /// 官方罗马音**逐片**（侧轨 `<text for="L1"><span begin end>`），与主词时间同源。
    ///
    /// 侧轨的每个 span 自带 begin/end，时间与主词的 span 一一对应；用它贴逐词组是
    /// 精确映射，不需要再拿本地读音去猜（见 `AmllRomanizationWords.timedGroups`）。
    /// 行内 `x-roman`（整行一条、没有时间）时为空。
    var romanizationSyllables: [AmllTtmlSyllable] = []
    /// 全部罗马字/音译轨道（行内 + 侧轨、多语言全部保留）。
    var romanizations: [AmllTtmlSubContent] = []
    var backgroundVocal: AmllTtmlBackgroundVocal?
    var agent: String?
    /// 这一行是否排到对唱的另一端。由 AMLL 的逐行状态机算出，不挂在歌手声明上。
    var isFlipped: Bool = false
    /// 最近的 `itunes:song-part` / `itunes:songPart` 分段名。
    var songPart: String? = nil
    /// 所属 div 或直属 p 的递增区块号。
    var blockIndex: Int? = nil

    /// 完整主词正文（已 trim），不能由可能不完整的计时词反推。
    var primaryText: String {
        plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct AmllTtmlResult {
    var lines: [AmllTtmlLine]
    /// <tt xml:lang>
    var language: String?
    /// <body dur>（毫秒）。注意这是「最后一个歌词时间戳」，不等于音频时长。
    var declaredDurationMs: Int?
    /// 所有行的最大 end（毫秒），用于身份复核。
    var lastLineEndMs: Int?
    var title: String?
    var artists: String?
    var album: String?
    /// `ttm:title` 与 `amll:meta musicName` 的全部去重取值。
    var titles: [String] = []
    /// 全部去重后的艺术家取值。
    var artistNames: [String] = []
    /// 全部去重后的专辑取值。
    var albumNames: [String] = []
    /// <amll:meta key="spotifyId"> 全部取值，用于校验「这个文件确实登记了本曲的 Spotify ID」。
    var spotifyIds: [String]
    var ncmMusicIds: [String]
    var qqMusicIds: [String]
    var appleMusicIds: [String]
    var isrcs: [String]
    var authorIds: [String]
    var authorLogin: String?
    /// 全部去重后的歌词作者 GitHub 用户名。
    var authorLogins: [String] = []
    var songwriters: [String]
    var timingMode: String?
    var rawProperties: [String: [String]]
    /// `<ttm:agent>` 声明表：id → 名字 / group / other。
    ///
    /// 空表时各行的分边仍按 AMLL 状态机计算，只是拿不到显示名与类型。
    var agents: [String: AmllTtmlAgent] = [:]

    /// 是否含主行或副唱的官方罗马音/音译。
    var hasRomanization: Bool {
        lines.contains {
            !($0.romanization ?? "").isEmpty
                || !$0.romanizations.isEmpty
                || !($0.backgroundVocal?.romanization ?? "").isEmpty
                || !($0.backgroundVocal?.romanizationSyllables.isEmpty ?? true)
                || !($0.backgroundVocal?.romanizations.isEmpty ?? true)
        }
    }
}

enum AmllTtmlParser {

    /// 解析 TTML 正文。输入为空、XML 非法、或没有任何有效歌词行时抛错。
    ///
    /// - Parameter translationLanguage: 用户想看的译文语言（`zh` / `en` / `ja`…，空 = 自动）。
    ///   TTML 允许同一行挂**多种语言**的翻译（`<translation xml:lang="zh-Hans">` +
    ///   `<translation xml:lang="en">`，或同一 `<p>` 里多个 `x-translation` span），
    ///   以前这里**写死**按「简中 → 其他中文 → 英文 → 其他」挑一个，其余语言直接丢掉。
    ///   现在指定语言时先在候选里找它；**找不到就退回原来那套优先级** ——
    ///   文件里没有这门语言时，显示"别的语言"比显示空白好（与 Musixmatch 那条
    ///   "服务端要不到就退默认"的口径一致）。
    static func parse(_ source: String, translationLanguage: String? = nil) throws -> AmllTtmlResult {
        guard !source.isEmpty else { throw LyricsError.decodingError }
        guard let root = AmllTtmlDocument.parse(source) else {
            writeDetailedLog("[AMLL] XMLParser failed — malformed TTML")
            throw LyricsError.decodingError
        }

        let preferredTranslationLanguage = normalizedLanguagePreference(translationLanguage)
        let metadata = parseMetadata(in: root)
        let agents = parseAgents(in: root)
        let sidecarTranslations = parseSidecar(named: "translation", in: root)
        let sidecarTransliterations = parseSidecar(named: "transliteration", in: root)
        let sections = parseSections(in: root)

        let paragraphNodes = root.descendants { $0.localName == "p" }
        guard !paragraphNodes.isEmpty else {
            writeDetailedLog("[AMLL] no <p> element in TTML")
            throw LyricsError.noSuchSong
        }

        var parsed: [AmllTtmlLine] = []
        var skippedTrackParagraphs = 0
        for node in paragraphNodes {
            // （Q6 清点第 ③ 条）：**整轨的译文/罗马音不能当主歌词**。
            //
            // TTML 允许把译文放在**另一个 `<div>`** 里，那时每一个 `<p>` 自己就带
            // `ttm:role="x-translation"` / `"x-roman"`；而这里原本把文档里**所有** `<p>`
            // 摊平、按时间排序后当主歌词 ⇒ 那种文档会被**重复一遍**（原文轨 + 译文轨交替出现）。
            // 译文/罗马音的收集本来就走 `parseLine` 里的 role 扫描与 `<iTunesMetadata>` 旁挂，
            // 不依赖这一条 —— 所以这里跳过它们不会丢译文。
            if node.hasRole("x-translation") || node.hasRole("x-roman") {
                skippedTrackParagraphs += 1
                continue
            }
            guard var line = parseLine(
                node,
                translations: sidecarTranslations,
                transliterations: sidecarTransliterations,
                translationLanguage: preferredTranslationLanguage
            ) else { continue }
            if let section = sections[ObjectIdentifier(node)] {
                line.songPart = section.songPart
                line.blockIndex = section.blockIndex
            }
            // 纯副唱行也要保留，与 mapper 的保留规则一致。
            guard !line.primaryText.isEmpty || line.backgroundVocal != nil else { continue }
            if !line.primaryText.isEmpty,
               LyricsMarkerFilter.isNonLyricLine(line.primaryText) { continue }
            parsed.append(line)
        }
        if skippedTrackParagraphs > 0 {
            writeDetailedLog(
                "[AMLL] skipped \(skippedTrackParagraphs) <p> node(s) from a translation/romanization track"
            )
        }

        guard !parsed.isEmpty else {
            writeDetailedLog("[AMLL] TTML parsed but no usable lyric line (paragraphs=\(paragraphNodes.count))")
            throw LyricsError.noSuchSong
        }

        assignDuetSides(&parsed, agents: agents)
        let sorted = parsed.sorted { $0.offsetMs < $1.offsetMs }
        let lastEnd = sorted.compactMap { $0.endMs }.max()
        let declaredTiming = root.attribute("timing")
        let timingMode: String
        if declaredTiming == "Word" || declaredTiming == "Line" {
            timingMode = declaredTiming ?? ""
        } else {
            let hasWordTiming = parsed.contains {
                $0.syllables.count > 1 || ($0.backgroundVocal?.syllables.count ?? 0) > 1
            }
            timingMode = hasWordTiming ? "Word" : "Line"
        }

        return AmllTtmlResult(
            lines: sorted,
            language: root.attribute("lang"),
            declaredDurationMs: root.descendants { $0.localName == "body" }
                .first
                .flatMap { parseTimeMs($0.attribute("dur")) },
            lastLineEndMs: lastEnd,
            title: metadata.title,
            artists: metadata.artists,
            album: metadata.album,
            titles: metadata.titles,
            artistNames: metadata.artistNames,
            albumNames: metadata.albumNames,
            spotifyIds: metadata.spotifyIds,
            ncmMusicIds: metadata.ncmMusicIds,
            qqMusicIds: metadata.qqMusicIds,
            appleMusicIds: metadata.appleMusicIds,
            isrcs: metadata.isrcs,
            authorIds: metadata.authorIds,
            authorLogin: metadata.authorLogin,
            authorLogins: metadata.authorLogins,
            songwriters: metadata.songwriters,
            timingMode: timingMode,
            rawProperties: metadata.rawProperties,
            agents: agents
        )
    }

    // MARK: - 歌手声明（ttm:agent）

    /// 解析 `<ttm:agent>` 声明表。这里只保存歌手元数据；左右分边是逐行的，
    /// 由 `assignDuetSides` 按 AMLL 的演唱者交替状态机计算。
    private static func parseAgents(in root: AmllTtmlNode) -> [String: AmllTtmlAgent] {
        var declarations: [(
            identifier: String,
            name: String?,
            isGroup: Bool,
            isOther: Bool,
            type: String?
        )] = []

        for node in root.descendants(where: { $0.localName == "agent" }) {
            let identifier = (node.attribute("id") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty,
                  !declarations.contains(where: { $0.identifier == identifier }) else { continue }

            let rawType = node.attribute("type")?.lowercased() ?? ""
            let declaredType = node.attribute("type")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = node.descendants(where: { $0.localName == "name" })
                .first?
                .text()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            declarations.append((
                identifier: identifier,
                name: (name?.isEmpty ?? true) ? nil : name,
                isGroup: rawType == "group",
                isOther: rawType == "other",
                type: (declaredType?.isEmpty ?? true) ? nil : declaredType
            ))
        }

        guard !declarations.isEmpty else { return [:] }

        var result: [String: AmllTtmlAgent] = [:]
        for declaration in declarations {
            result[declaration.identifier] = AmllTtmlAgent(
                identifier: declaration.identifier,
                displayName: declaration.name ?? declaration.identifier,
                isGroup: declaration.isGroup,
                isOther: declaration.isOther,
                type: declaration.type
            )
        }

        let groupCount = declarations.filter { $0.isGroup }.count
        let otherCount = declarations.filter { $0.isOther }.count
        writeDetailedLog(
            "[AMLL] agent declarations: \(declarations.count) "
                + "(group \(groupCount), other \(otherCount))"
        )
        return result
    }

    /// AMLL 的 Apple Music 风格分边：按实际歌词行的演唱者变化逐行交替。
    ///
    /// - 缺省 agent（没有、或 `ttm:agent=""`）视为 `v1`，未声明的 agent 仍是普通个人声部；
    /// - `group` 行永远在主侧，且不更新上一位非 group 歌手；
    /// - 首位非 group 是 `other` 时直接在对唱侧，否则在主侧；
    /// - 同一位保持上次侧别，换一位就翻转。
    private static func assignDuetSides(
        _ lines: inout [AmllTtmlLine],
        agents: [String: AmllTtmlAgent]
    ) {
        var lastPersonAgentId: String?
        var lastPersonIsDuet = false

        for index in lines.indices {
            // 空的 `ttm:agent=""` 按 AMLL 的 `line.agentId || v1` 视为缺省歌手，
            // 不另算一位（否则它会把后面真正的 v1 行翻到对唱侧）。
            let declared = lines[index].agent?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let agentId = declared.flatMap { $0.isEmpty ? nil : $0 } ?? "v1"
            let agent = agents[agentId]
            let isGroup = agent?.isGroup ?? false
            let isOther = agent?.isOther ?? false
            let currentIsDuet: Bool

            if isGroup {
                currentIsDuet = false
            } else if lastPersonAgentId == nil {
                currentIsDuet = isOther
                lastPersonAgentId = agentId
                lastPersonIsDuet = currentIsDuet
            } else if lastPersonAgentId == agentId {
                currentIsDuet = lastPersonIsDuet
            } else {
                currentIsDuet = !lastPersonIsDuet
                lastPersonAgentId = agentId
                lastPersonIsDuet = currentIsDuet
            }
            lines[index].isFlipped = currentIsDuet
        }
    }

    private struct LineSection {
        var songPart: String?
        var blockIndex: Int?
    }

    /// `<body>` 直属的 `<div>` / `<p>` 各占一个递增区块；div 名下的 p 继承
    /// `itunes:song-part`（或 `songPart`）。
    private static func parseSections(
        in root: AmllTtmlNode
    ) -> [ObjectIdentifier: LineSection] {
        guard let body = root.descendants(where: { $0.localName == "body" }).first else {
            return [:]
        }
        var result: [ObjectIdentifier: LineSection] = [:]
        var currentBlockIndex = 0

        for element in body.children {
            if element.localName == "div" {
                currentBlockIndex += 1
                let rawPart = element.attribute("song-part") ?? element.attribute("songPart")
                let songPart = normalized(rawPart)
                for paragraph in element.descendants(where: { $0.localName == "p" }) {
                    result[ObjectIdentifier(paragraph)] = LineSection(
                        songPart: songPart,
                        blockIndex: currentBlockIndex
                    )
                }
            } else if element.localName == "p" {
                currentBlockIndex += 1
                result[ObjectIdentifier(element)] = LineSection(
                    songPart: nil,
                    blockIndex: currentBlockIndex
                )
            }
        }
        return result
    }

    // MARK: - 元数据

    private struct Metadata {
        var title: String?
        var titles: [String] = []
        var artists: String?
        var artistNames: [String] = []
        var album: String?
        var albumNames: [String] = []
        var spotifyIds: [String] = []
        var ncmMusicIds: [String] = []
        var qqMusicIds: [String] = []
        var appleMusicIds: [String] = []
        var isrcs: [String] = []
        var authorIds: [String] = []
        var authorLogin: String?
        var authorLogins: [String] = []
        var songwriters: [String] = []
        var rawProperties: [String: [String]] = [:]
    }

    private static func parseMetadata(in root: AmllTtmlNode) -> Metadata {
        var metadata = Metadata()
        var artistValues: [String] = []
        var albumValues: [String] = []
        var titleValues: [String] = []
        var authorLoginValues: [String] = []

        if let titleNode = root.descendants(where: { $0.localName == "title" }).first {
            if let title = normalized(titleNode.text()) {
                titleValues.append(title)
            }
        }

        for node in root.descendants(where: { $0.localName == "meta" }) {
            guard let key = node.attribute("key"),
                  let value = node.attribute("value")?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }

            switch key {
            case "musicName": titleValues.append(value)
            case "artists": artistValues.append(value)
            case "album": albumValues.append(value)
            case "spotifyId": metadata.spotifyIds.append(value)
            case "ncmMusicId": metadata.ncmMusicIds.append(value)
            case "qqMusicId": metadata.qqMusicIds.append(value)
            case "appleMusicId": metadata.appleMusicIds.append(value)
            case "isrc": metadata.isrcs.append(value)
            case "ttmlAuthorGithub": metadata.authorIds.append(value)
            case "ttmlAuthorGithubLogin": authorLoginValues.append(value)
            default: metadata.rawProperties[key, default: []].append(value)
            }
        }

        metadata.titles = deduplicated(titleValues)
        metadata.title = metadata.titles.first
        metadata.artistNames = deduplicated(artistValues)
        metadata.artists = metadata.artistNames.isEmpty
            ? nil
            : metadata.artistNames.joined(separator: ", ")
        metadata.albumNames = deduplicated(albumValues)
        metadata.album = metadata.albumNames.first
        metadata.authorLogins = deduplicated(authorLoginValues)
        metadata.authorLogin = metadata.authorLogins.first
        metadata.spotifyIds = deduplicated(metadata.spotifyIds)
        metadata.ncmMusicIds = deduplicated(metadata.ncmMusicIds)
        metadata.qqMusicIds = deduplicated(metadata.qqMusicIds)
        metadata.appleMusicIds = deduplicated(metadata.appleMusicIds)
        metadata.isrcs = deduplicated(metadata.isrcs)
        metadata.authorIds = deduplicated(metadata.authorIds)
        metadata.songwriters = deduplicated(
            root.descendants { $0.localName == "songwriter" }
                .compactMap { normalized($0.text()) }
        )
        for key in Array(metadata.rawProperties.keys) {
            if let values = metadata.rawProperties[key] {
                metadata.rawProperties[key] = deduplicated(values)
            }
        }
        return metadata
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    /// `<text for="L1">` 里的一条侧轨：整行文本 + 它的逐片计时。
    ///
    /// 译文与罗马字侧轨都可带逐片计时；`syllables` 为空时调用方退回整行文本那条路。
    struct SidecarTrack {
        var language: String?
        var text: String
        var syllables: [AmllTtmlSyllable]
        /// `<text>` 内嵌 `ttm:role="x-bg"` 的副唱译文/罗马字。
        var backgroundText: String? = nil
        var backgroundSyllables: [AmllTtmlSyllable] = []
    }

    /// 解析 <iTunesMetadata> 下的侧挂翻译/音译：`<text for="L1">…</text>`。
    /// 同一 key 可能有多语言，全部收下，取值时按语言优先级挑。
    ///
    /// （Apple Music 官方 TTML 那条线）：苹果的写法有**两种**——
    /// ① `<translation xml:lang="zh-Hans"><text for="L1">你好</text></translation>`
    /// （AMLL 与大多数文件用的是这种，`for` 在 `<text>` 上）；
    /// ② `<translation xml:lang="zh-Hans" for="L1">你好</translation>`
    /// （`for` 在**容器自己**身上，没有 `<text>` 子节点）。
    /// 只认 ① 的话，② 那种文件里译文会整首丢失（"官方 TTML 有译文却看不到"）。
    /// 现在：一个容器里**没收到任何 `<text for>`** 时，才退回读容器自己的 `for` + 正文。
    private static func parseSidecar(
        named containerName: String,
        in root: AmllTtmlNode
    ) -> [String: [SidecarTrack]] {
        var result: [String: [SidecarTrack]] = [:]

        for container in root.descendants(where: { $0.localName == containerName }) {
            let inheritedLanguage = container.attribute("lang")
            var collectedFromTextNodes = false

            for textNode in container.descendants(where: { $0.localName == "text" }) {
                guard let key = textNode.attribute("for") else { continue }
                let syllables = parseTimedSpans(in: textNode)
                let raw = textNode.text(
                    excludingRoles: ["x-bg"],
                    ignoringFormattingWhitespace: !syllables.isEmpty
                )
                let text = collapsedWhitespace(raw)
                let background = parseSidecarBackground(in: textNode)
                guard !text.isEmpty || background.text != nil else { continue }
                result[key, default: []].append(
                    SidecarTrack(
                        language: textNode.attribute("lang") ?? inheritedLanguage,
                        text: text,
                        syllables: syllables,
                        backgroundText: background.text,
                        backgroundSyllables: background.syllables
                    )
                )
                collectedFromTextNodes = true
            }

            // ② `for` 在容器上、正文直接是子文本节点。
            guard !collectedFromTextNodes, let key = container.attribute("for") else { continue }
            let raw = collapsedWhitespace(container.text(excludingRoles: ["x-bg"]))
            guard !raw.isEmpty else { continue }
            result[key, default: []].append(
                SidecarTrack(language: inheritedLanguage, text: raw, syllables: [])
            )
        }

        return result
    }

    private static func parseSidecarBackground(
        in textNode: AmllTtmlNode
    ) -> (text: String?, syllables: [AmllTtmlSyllable]) {
        let backgrounds = textNode.descendants {
            $0.localName == "span" && $0.hasRole("x-bg")
        }
        guard !backgrounds.isEmpty else { return (nil, []) }

        var pieces: [String] = []
        var syllables: [AmllTtmlSyllable] = []
        for background in backgrounds {
            let raw = background.text(
                excludingRoles: ["x-translation", "x-roman"],
                ignoringFormattingWhitespace: true
            )
            if let text = normalizedBackgroundText(raw) {
                pieces.append(text)
            }
            syllables.append(
                contentsOf: cleanedBackgroundSyllables(parseTimedSpans(in: background))
            )
        }
        return (pieces.isEmpty ? nil : pieces.joined(separator: " "), syllables)
    }

    // MARK: - 单行解析

    private static func parseLine(
        _ node: AmllTtmlNode,
        translations: [String: [SidecarTrack]],
        transliterations: [String: [SidecarTrack]],
        translationLanguage: String?
    ) -> AmllTtmlLine? {
        var syllables = parseTimedSpans(in: node)
        var backgroundVocal = parseBackgroundVocal(in: node, translationLanguage: translationLanguage)

        let paragraphBegin = parseTimeMs(node.attribute("begin"))
        let paragraphEnd = parseTimeMs(node.attribute("end"))
        // 显式给出的非法行时间不能伪装成“缺失”并从词级时间兜底。
        if node.attribute("begin") != nil, paragraphBegin == nil {
            writeDetailedLog("[AMLL] dropped line with unparsable begin")
            return nil
        }
        if node.attribute("end") != nil, paragraphEnd == nil {
            writeDetailedLog("[AMLL] dropped line with unparsable end")
            return nil
        }

        // 行级时间：`<p begin>` 优先；缺失时取主词最早 begin，纯副唱行取副唱时间。
        //
        // （Apple Music 官方 TTML 那条线）：Apple 的 `syllable-lyrics` 里
        // `<p>` **有时不带 begin/end**，时间只挂在 span 上（`dropcreations/Manzana...`
        // 的转换器就是被迫从首个/末个 span 反推行时间的）。以前的硬判据是
        // `guard let startMs = parseTimeMs(node.attribute("begin"))` ⇒ 那种文件会被
        // **整首丢光**（"没有 <p> 能解析" → noSuchSong），表现为"实验打开了却永远没词"。
        let timedStarts = syllables.map(\.startMs)
            + (backgroundVocal?.syllables.map(\.startMs) ?? [])
        let timedEnds = syllables.map(\.endMs)
            + (backgroundVocal?.syllables.map(\.endMs) ?? [])
        let startMs = paragraphBegin ?? timedStarts.min()
        guard let startMs else { return nil }

        // 作者给的行尾优先；缺少 end 时由主词和副唱的最晚结束兜底。
        let endMs = paragraphEnd ?? timedEnds.max()

        if let endMs, endMs < startMs {
            writeDetailedLog("[AMLL] dropped line with end < begin (\(startMs)ms > \(endMs)ms)")
            return nil
        }

        let rawPlainText = node.text(
            excludingRoles: ["x-translation", "x-roman", "x-bg"],
            ignoringFormattingWhitespace: !syllables.isEmpty
        )
        let plainText = collapsedWhitespace(rawPlainText)

        // 用独立提取的完整正文校验计时覆盖；缺字时保留整行，退回行级。
        if !syllables.isEmpty,
           joinedText(of: syllables) != plainText {
            writeDetailedLog("[AMLL] incomplete timed text — keeping full text with line-level timing")
            syllables.removeAll()
        }

        let key = node.attribute("key")

        // 行内与侧轨的译文/音译全部并集保留（AMLL 的 translations[] / romanizations[]）。
        // 行内只认 <p> 直接子级，避免误取背景人声内部的翻译。
        let inlineTranslations = inlineSubContents(
            role: "x-translation",
            in: node,
            includeNested: false
        )
        let inlineTranslationBackground = inlineBackgroundSubContents(
            role: "x-translation",
            in: node,
            includeNested: false
        )
        let sidecarTranslations = (key.flatMap { translations[$0] } ?? [])
            .map { subContent(from: $0) }
        let allTranslations = inlineTranslations + sidecarTranslations
        // 旧的单条展示字段仍按原优先级（行内优先，同级按语言偏好）选一条。
        let inlineTranslation = preferredSubContent(
            in: inlineTranslations,
            preferring: translationLanguage
        )
        let sidecarTranslation = preferredSubContent(
            in: sidecarTranslations,
            preferring: translationLanguage
        )
        let primaryTranslation = inlineTranslation ?? sidecarTranslation

        let inlineRomanizations = inlineSubContents(
            role: "x-roman",
            in: node,
            includeNested: false
        )
        let inlineRomanizationBackground = inlineBackgroundSubContents(
            role: "x-roman",
            in: node,
            includeNested: false
        )
        let sidecarRomanizations = (key.flatMap { transliterations[$0] } ?? [])
            .map { subContent(from: $0) }
        let allRomanizations = inlineRomanizations + sidecarRomanizations
        let primaryRomanization = preferredPrimaryRomanization(
            inline: inlineRomanizations,
            sidecar: sidecarRomanizations
        )

        let translationLanguage = primaryTranslation?.language

        if var background = backgroundVocal {
            let inlineBgTranslations = background.translations + inlineTranslationBackground
            let inlineBgRomanizations = background.romanizations + inlineRomanizationBackground
            let sidecarBgTranslations = (key.flatMap { translations[$0] } ?? [])
                .compactMap { track -> AmllTtmlSubContent? in
                    guard let text = normalized(track.backgroundText) else { return nil }
                    return AmllTtmlSubContent(
                        language: track.language,
                        text: text,
                        syllables: track.backgroundSyllables
                    )
                }
            let sidecarBgRomanizations = (key.flatMap { transliterations[$0] } ?? [])
                .compactMap { track -> AmllTtmlSubContent? in
                    guard let text = normalized(track.backgroundText) else { return nil }
                    return AmllTtmlSubContent(
                        language: track.language,
                        text: text,
                        syllables: track.backgroundSyllables
                    )
                }
            background.translations = inlineBgTranslations + sidecarBgTranslations
            background.romanizations = inlineBgRomanizations + sidecarBgRomanizations

            if let translation = preferredSubContent(
                in: inlineBgTranslations,
                preferring: translationLanguage
            ) ?? preferredSubContent(
                in: sidecarBgTranslations,
                preferring: translationLanguage
            ) {
                background.translation = normalized(translation.text)
                background.translationSyllables = translation.syllables
            } else {
                background.translation = nil
                background.translationSyllables = []
            }
            if let romanization = preferredPrimaryRomanization(
                inline: inlineBgRomanizations,
                sidecar: sidecarBgRomanizations
            ) {
                background.romanization = normalized(romanization.text)
                background.romanizationSyllables = romanization.syllables
            } else {
                background.romanization = nil
                background.romanizationSyllables = []
            }
            backgroundVocal = background
        }

        return AmllTtmlLine(
            key: key,
            offsetMs: startMs,
            endMs: endMs,
            syllables: syllables,
            plainText: plainText,
            translation: normalized(primaryTranslation?.text),
            translationLanguage: translationLanguage,
            translationSyllables: primaryTranslation?.syllables ?? [],
            translations: allTranslations,
            romanization: normalized(primaryRomanization?.text),
            romanizationSyllables: primaryRomanization?.syllables ?? [],
            romanizations: allRomanizations,
            backgroundVocal: backgroundVocal,
            agent: node.attribute("agent")
        )
    }

    /// 收集 <p> 内有序的计时词。
    ///
    /// 与 AMLL 对齐：`text` 只保存 trim 后的词正文，词间/词尾空白记在
    /// `endsWithSpace`；span 之间或词内部的连续空白折叠成一个空格。
    private static func parseTimedSpans(
        in parent: AmllTtmlNode,
        finalizingTrailingSpace: Bool = true
    ) -> [AmllTtmlSyllable] {
        var result: [AmllTtmlSyllable] = []
        let contents = parent.contents

        for index in contents.indices {
            guard case .child(let span) = contents[index], span.localName == "span" else { continue }
            // 角色与注音过滤必须先于 ruby 特判，辅助轨不能混入主词。
            guard !span.hasRole("x-translation"), !span.hasRole("x-roman"), !span.hasRole("x-bg"),
                  !AmllTtmlNode.rubyAnnotationStyles.contains(span.rubyStyle ?? "") else { continue }

            // 无计时包装节点：递归收集计时叶子，保留包装节点之后的词间空格。
            if span.rubyStyle != "container",
               span.attribute("begin") == nil, span.attribute("end") == nil {
                var nested = parseTimedSpans(in: span, finalizingTrailingSpace: false)
                if !nested.isEmpty, hasTrailingSeparator(after: index, in: contents) {
                    nested[nested.count - 1].endsWithSpace = true
                }
                result.append(contentsOf: nested)
                continue
            }

            // **ruby 注音容器**（`tts:ruby="container"`）单独处理 ——
            // 它的正文（base）与注音都不带 begin/end，时间只挂在 `tts:ruby="text"` 上。
            // 见 `rubySyllable(in:)` 与 `AmllTtmlNode.rubyAnnotationStyles`。
            if span.rubyStyle == "container" {
                guard var syllable = rubySyllable(in: span) else { continue }
                if hasTrailingSeparator(after: index, in: contents) {
                    syllable.endsWithSpace = true
                }
                result.append(syllable)
                continue
            }

            guard let startMs = parseTimeMs(span.attribute("begin")),
                  let endMs = parseTimeMs(span.attribute("end")),
                  endMs >= startMs else { continue }

            let rawText = span.text(
                excludingRoles: ["x-translation", "x-roman", "x-bg"],
                ignoringFormattingWhitespace: true
            )
            let parsed = normalizedWordText(rawText)
            guard !parsed.text.isEmpty else {
                // 纯空白的计时 span 不产生词，但它是前一个词之后的分隔。
                if !rawText.contains(where: \.isNewline),
                   rawText.allSatisfy(\.isWhitespace),
                   !rawText.isEmpty,
                   !result.isEmpty {
                    result[result.count - 1].endsWithSpace = true
                }
                continue
            }
            if parsed.leadingSpace, !result.isEmpty {
                result[result.count - 1].endsWithSpace = true
            }
            let markers = wordMarkers(in: span)
            result.append(
                AmllTtmlSyllable(
                    text: parsed.text,
                    startMs: startMs,
                    endMs: endMs,
                    isObscene: markers.isObscene,
                    emptyBeat: markers.emptyBeat,
                    endsWithSpace: parsed.trailingSpace
                        || hasTrailingSeparator(after: index, in: contents)
                )
            )
        }

        if finalizingTrailingSpace, !result.isEmpty {
            result[result.count - 1].endsWithSpace = false
        }
        return result
    }

    private static func wordMarkers(in node: AmllTtmlNode) -> (isObscene: Bool, emptyBeat: Int?) {
        let isObscene = node.attribute("obscene")?.lowercased() == "true"
        let emptyBeat = node.attribute("empty-beat").flatMap { Int($0) }
        return (isObscene, emptyBeat)
    }

    /// 词文本的规范化：内部连续空白折叠成一个空格；首尾空白转成
    /// `leadingSpace` / `trailingSpace`（来自排版换行的空白不算词间空格）。
    private static func collapsedWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func normalizedWordText(
        _ raw: String
    ) -> (text: String, leadingSpace: Bool, trailingSpace: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false, false) }
        let collapsed = collapsedWhitespace(trimmed)
        let containsNewline = raw.contains(where: \.isNewline)
        let leading = !containsNewline && raw.first?.isWhitespace == true
        let trailing = !containsNewline && raw.last?.isWhitespace == true
        return (collapsed, leading, trailing)
    }

    /// 把带 `endsWithSpace` 的音节拼回整行文本（用于正文覆盖校验与纯文本展示）。
    private static func joinedText(of syllables: [AmllTtmlSyllable]) -> String {
        syllables.map { $0.text + ($0.endsWithSpace ? " " : "") }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `index` 之后是否是**纯空白文本节点**（换行不算词间空格，见 `parseTimedSpans`）。
    private static func hasTrailingSeparator(
        after index: Int,
        in contents: [AmllTtmlNode.Content]
    ) -> Bool {
        guard index + 1 < contents.count,
              case .text(let separator) = contents[index + 1],
              !separator.isEmpty,
              !separator.contains(where: \.isNewline),
              separator.allSatisfy(\.isWhitespace) else { return false }
        return true
    }

    /// 一个 ruby 容器（`tts:ruby="container"`）→ **一个词条**：正文取 base、时间取注音的并集。
    ///
    /// AMLL 的 ruby 是 `tts:ruby` 属性（不是 HTML 的 `<ruby>/<rt>`），官方文档
    /// <https://amll.dev/guides/lyric/ttml> 的「Ruby 注音」一节：
    /// ```
    /// <span tts:ruby="container">
    ///   <span tts:ruby="base">所</span>
    ///   <span tts:ruby="textContainer">
    ///     <span tts:ruby="text" begin="00:27.690" end="00:27.820">しょ</span>
    ///   </span>
    /// </span>
    /// ```
    /// ⚠️ 不特判的话：容器自己没有 begin/end ⇒ 整段被跳过（**正文丢了**），而有时间戳的
    /// `tts:ruby="text"` 注音又不在 `<p>` 的直接子级里、不会被当词条 —— 但 `plainText`
    /// 会把注音一起拼进来 ⇒ 所しょ詮せん这种正文混读音。
    private static func rubySyllable(in container: AmllTtmlNode) -> AmllTtmlSyllable? {
        // `text` 已经跳过 `textContainer` / `text` ⇒ 这里拿到的就是 base 的正文。
        let rawText = container.text(
            excludingRoles: ["x-translation", "x-roman", "x-bg"],
            ignoringFormattingWhitespace: true
        )
        let parsed = normalizedWordText(rawText)
        let text = parsed.text
        guard !text.isEmpty else { return nil }

        let rubyTags: [AmllTtmlRubyTag] = container.descendants {
            $0.rubyStyle == "text"
        }.compactMap { node in
            // ⚠️ 不能用 `node.text()`：`text()` 把 `tts:ruby="text"` 整个当成注音跳过
            // （它不是歌词正文），对注音节点自己恒返回空串 ⇒ 取不到读音，连带取不到时间，
            // 整个 ruby 容器就被丢了（AMLL 官方 ruby 样本：期望 3 个词条，解析出 0 个）。
            guard let reading = normalized(rubyReadingText(in: node)),
                  let begin = parseTimeMs(node.attribute("begin")),
                  let end = parseTimeMs(node.attribute("end")),
                  end >= begin else { return nil }
            return AmllTtmlRubyTag(text: reading, startMs: begin, endMs: end)
        }

        var startMs = parseTimeMs(container.attribute("begin"))
        var endMs = parseTimeMs(container.attribute("end"))
        for tag in rubyTags {
            startMs = min(startMs ?? tag.startMs, tag.startMs)
            endMs = max(endMs ?? tag.endMs, tag.endMs)
        }
        guard let start = startMs, let end = endMs, end >= start else { return nil }
        let markers = wordMarkers(in: container)
        return AmllTtmlSyllable(
            text: text,
            startMs: start,
            endMs: end,
            rubyTags: rubyTags,
            isObscene: markers.isObscene,
            emptyBeat: markers.emptyBeat,
            endsWithSpace: parsed.trailingSpace
        )
    }

    /// `tts:ruby="text"` 节点自己的读音：直接拼它的文本子节点（CDATA 由文档层并成文本节点）。
    /// 嵌套在里面的 ruby 容器不属于这一片注音，跳过。
    private static func rubyReadingText(in node: AmllTtmlNode) -> String {
        node.contents.map { content in
            switch content {
            case .text(let text):
                return text
            case .child(let child):
                guard child.rubyStyle != "container", child.rubyStyle != "textContainer" else {
                    return ""
                }
                return rubyReadingText(in: child)
            }
        }.joined()
    }

    /// 解析背景人声子树。v1 只负责把内容取出来，拼到行尾的决策在 mapper 里。
    private static func parseBackgroundVocal(
        in node: AmllTtmlNode,
        translationLanguage: String?
    ) -> AmllTtmlBackgroundVocal? {
        let entries = node.contents.enumerated().compactMap {
            index, content -> (index: Int, node: AmllTtmlNode)? in
            guard case .child(let child) = content,
                  child.localName == "span",
                  child.hasRole("x-bg") else { return nil }
            return (index, child)
        }
        guard let first = entries.first else { return nil }

        // 每段副唱独立校验完整正文。容器自己计时或子词覆盖不全时，
        // 用容器/行时间保留整段，不可仅输出那些恰好带时间的字。
        let syllables = entries.flatMap { entry -> [AmllTtmlSyllable] in
            let child = entry.node
            // 明确非法的副唱容器时间不可退回父行而伪装成有效时间。
            if child.attribute("begin") != nil, parseTimeMs(child.attribute("begin")) == nil { return [] }
            if child.attribute("end") != nil, parseTimeMs(child.attribute("end")) == nil { return [] }
            let timed = cleanedBackgroundSyllables(parseTimedSpans(in: child))
            let rawText = child.text(
                excludingRoles: ["x-translation", "x-roman"],
                ignoringFormattingWhitespace: true
            )
            guard let text = normalizedBackgroundText(rawText) else { return [] }
            if !timed.isEmpty,
               joinedText(of: timed) == text {
                return timed
            }
            // 子词只覆盖了一部分正文时，它们的区间不能代表整段：用第一颗子词的开始、
            // 最后一颗的结束，会让这段副唱在句子还没唱完时提前熄灭。所以整段文本配
            // 整段的时间 —— 容器自己的 begin/end，没有再退回行；子词区间只在两者
            // 都没有时兜底。
            let start = parseTimeMs(child.attribute("begin"))
                ?? parseTimeMs(node.attribute("begin")) ?? timed.map(\.startMs).min()
            let end = parseTimeMs(child.attribute("end"))
                ?? parseTimeMs(node.attribute("end")) ?? timed.map(\.endMs).max()
            guard let start, let end, end >= start else { return [] }
            return [AmllTtmlSyllable(text: text, startMs: start, endMs: end)]
        }
        guard let text = normalized(joinedText(of: syllables)) else { return nil }

        // 背景人声内部的翻译/音译全部保留；侧轨在 parseLine 里按 itunes:key 追加。
        let translations = entries.flatMap {
            inlineSubContents(role: "x-translation", in: $0.node, includeNested: true)
        }
        let romanizations = entries.flatMap {
            inlineSubContents(role: "x-roman", in: $0.node, includeNested: true)
        }
        let primaryTranslation = preferredSubContent(
            in: translations,
            preferring: translationLanguage
        )
        let primaryRomanization = preferredPrimaryRomanization(
            inline: romanizations,
            sidecar: []
        )

        // 位置：背景人声出现在第一个「主词 span」之前还是之后。
        let firstPrimaryIndex = node.contents.firstIndex { content in
            guard case .child(let child) = content, child.localName == "span" else { return false }
            return !child.hasRole("x-translation")
                && !child.hasRole("x-roman")
                && !child.hasRole("x-bg")
        }
        let isBeforePrimary = firstPrimaryIndex.map { first.index < $0 } ?? false

        return AmllTtmlBackgroundVocal(
            text: text,
            syllables: syllables,
            translation: normalized(primaryTranslation?.text),
            translationSyllables: primaryTranslation?.syllables ?? [],
            romanization: normalized(primaryRomanization?.text),
            romanizationSyllables: primaryRomanization?.syllables ?? [],
            translations: translations,
            romanizations: romanizations,
            isBeforePrimary: isBeforePrimary
        )
    }

    // MARK: - 辅助轨道取值

    /// 收集所有行内辅助轨道（多语言全部保留），并带上可选的逐词计时。
    private static func inlineSubContents(
        role: String,
        in node: AmllTtmlNode,
        includeNested: Bool
    ) -> [AmllTtmlSubContent] {
        let candidates: [AmllTtmlNode]
        if includeNested {
            candidates = node.descendants {
                $0.localName == "span" && $0.hasRole(role)
            }
        } else {
            candidates = node.children.filter {
                $0.localName == "span" && $0.hasRole(role)
            }
        }
        return candidates.compactMap { candidate -> AmllTtmlSubContent? in
            let text = auxiliaryMainText(in: candidate)
            guard !text.isEmpty else { return nil }
            return AmllTtmlSubContent(
                language: candidate.attribute("lang"),
                text: text,
                syllables: parseTimedSpans(in: candidate)
            )
        }
    }

    /// `x-translation` / `x-roman` 的自身正文：跳过嵌套的辅助角色与 `x-bg`
    /// （嵌套 `x-bg` 单独收进副唱轨道，不能混进主译文/主罗马字文本）。
    private static func auxiliaryMainText(in candidate: AmllTtmlNode) -> String {
        let raw = candidate.contents.map { content -> String in
            switch content {
            case .text(let text):
                return text
            case .child(let child):
                guard child.localName == "span" else { return "" }
                if child.hasRole("x-bg") || child.hasRole("x-translation") || child.hasRole("x-roman") {
                    return ""
                }
                return child.text(
                    excludingRoles: ["x-bg", "x-translation", "x-roman"],
                    ignoringFormattingWhitespace: true
                )
            }
        }.joined()
        return collapsedWhitespace(raw)
    }

    /// 行内 `x-translation` / `x-roman` 里嵌套的 `x-bg`：官方写法允许一条只有
    /// 副唱内容的译文/音译轨道，它归属这一行的副唱而不是主行。
    private static func inlineBackgroundSubContents(
        role: String,
        in node: AmllTtmlNode,
        includeNested: Bool
    ) -> [AmllTtmlSubContent] {
        let candidates: [AmllTtmlNode]
        if includeNested {
            candidates = node.descendants {
                $0.localName == "span" && $0.hasRole(role)
            }
        } else {
            candidates = node.children.filter {
                $0.localName == "span" && $0.hasRole(role)
            }
        }
        return candidates.flatMap { candidate -> [AmllTtmlSubContent] in
            let language = candidate.attribute("lang")
            let backgrounds = candidate.descendants {
                $0.localName == "span" && $0.hasRole("x-bg")
            }
            return backgrounds.compactMap { background -> AmllTtmlSubContent? in
                let rawText = background.text(
                    excludingRoles: ["x-translation", "x-roman"],
                    ignoringFormattingWhitespace: true
                )
                guard let text = normalizedBackgroundText(rawText) else { return nil }
                return AmllTtmlSubContent(
                    language: language,
                    text: text,
                    syllables: cleanedBackgroundSyllables(parseTimedSpans(in: background))
                )
            }
        }
    }

    /// 背景人声文本归一：折叠连续空白，并去掉官方生成器包在整段副唱两端的括号。
    private static func collapsedBackgroundText(_ raw: String) -> String {
        var text = collapsedWhitespace(raw)
        while let first = text.first, first == "(" || first == "（" {
            text.removeFirst()
        }
        while let last = text.last, last == ")" || last == "）" {
            text.removeLast()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedBackgroundText(_ raw: String) -> String? {
        let text = collapsedBackgroundText(raw)
        return text.isEmpty ? nil : text
    }

    /// AMLL 对副唱的逐词文本同样剥掉首词开头的括号与末词结尾的括号，
    /// 整段首尾的括号在背景文本与音节上各处理一次。
    private static func cleanedBackgroundSyllables(
        _ syllables: [AmllTtmlSyllable]
    ) -> [AmllTtmlSyllable] {
        guard !syllables.isEmpty else { return syllables }
        var result = syllables
        result[0].text = trimmedLeadingBackgroundParentheses(result[0].text)
        let lastIndex = result.count - 1
        result[lastIndex].text = trimmedTrailingBackgroundParentheses(result[lastIndex].text)
        return result
    }

    private static func trimmedLeadingBackgroundParentheses(_ text: String) -> String {
        var value = text
        while let first = value.first, first == "(" || first == "（" {
            value.removeFirst()
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func trimmedTrailingBackgroundParentheses(_ text: String) -> String {
        var value = text
        while let last = value.last, last == ")" || last == "）" {
            value.removeLast()
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func subContent(from track: SidecarTrack) -> AmllTtmlSubContent {
        AmllTtmlSubContent(
            language: track.language,
            text: track.text,
            syllables: track.syllables
        )
    }

    private static func preferredSubContent(
        in contents: [AmllTtmlSubContent],
        preferring preferredLanguage: String? = nil
    ) -> AmllTtmlSubContent? {
        preferredTrack(
            in: contents.map { (language: $0.language, text: $0) },
            preferring: preferredLanguage
        )?.text
    }

    /// 选供旧单轨界面显示的那条罗马字：优先带逐词计时的那条
    /// （行内整行静音条 + 侧轨带计时同时存在时，侧轨的计时不能丢）；
    /// 都没有计时时保持行内优先、侧轨按语言优先级。
    private static func preferredPrimaryRomanization(
        inline: [AmllTtmlSubContent],
        sidecar: [AmllTtmlSubContent]
    ) -> AmllTtmlSubContent? {
        let inlinePick = preferredSubContent(in: inline)
        let sidecarPick = preferredSubContent(in: sidecar)
        if let inlinePick, !inlinePick.syllables.isEmpty { return inlinePick }
        if let sidecarPick, !sidecarPick.syllables.isEmpty { return sidecarPick }
        if let inlinePick { return inlinePick }
        if let sidecarPick { return sidecarPick }
        return sidecar.first(where: { !$0.syllables.isEmpty })
    }

    /// 同一行/同一 key 可能挂多语言翻译：**指定了语言就挑那门语言**，否则按
    /// 「简体中文 → 其他中文 → 英文 → 其他」挑一个。
    ///
    /// 语言比较是**前缀式**的（`zh` 命中 `zh-Hans` / `zh-Hans-CN`，反之亦然），
    /// 因为用户填的短码与文件里的 `xml:lang` 很少逐字相同（`zh` vs `zh-Hans`）。
    private static func preferredTrack<T>(
        in tracks: [(language: String?, text: T)],
        preferring preferredLanguage: String? = nil
    ) -> (language: String?, text: T)? {
        guard !tracks.isEmpty else { return nil }

        if let preferredLanguage {
            let matching = tracks.filter { languageCodeMatches($0.language, preferredLanguage) }
            if let best = matching.min(by: { languagePriority($0.language) < languagePriority($1.language) }) {
                return best
            }
            // 文件里没有这门语言 ⇒ 退回原来的优先级（显示别的语言好过显示空白）。
        }

        return tracks.min { languagePriority($0.language) < languagePriority($1.language) }
    }

    /// `zh` / `zh-Hans` / `zh-Hans-CN` 视为同一门语言（下划线也归一成连字符）。
    private static func languageCodeMatches(_ candidate: String?, _ wanted: String) -> Bool {
        guard let candidate else { return false }
        let lhs = candidate.lowercased().replacingOccurrences(of: "_", with: "-")
        let rhs = wanted.lowercased().replacingOccurrences(of: "_", with: "-")
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        return lhs.hasPrefix(rhs + "-") || rhs.hasPrefix(lhs + "-")
    }

    /// 设置里填的语言码（空 / 全空白 = 自动）。
    private static func normalizedLanguagePreference(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func languagePriority(_ language: String?) -> Int {
        let value = language?.lowercased() ?? ""
        if value.contains("zh-hans") || value.contains("zh_cn") || value.contains("zh-cn") {
            return 0
        }
        if value == "zh" || value.hasPrefix("zh-") { return 1 }
        if value.hasPrefix("en") { return 2 }
        return 3
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - 时间解析
    //
    // 解析 TTML 时间值，返回毫秒。支持：
    // `12.3s` / `500ms` —— 带单位
    // `1:02.189` —— MM:SS.fff
    // `1:02:03.456` —— HH:MM:SS.fff
    // `12.345` —— 裸秒数
    // 统一走 Double 再 rounded，避免 Float 精度把 34.010 算成 34009。
    // 非负、有限，且毫秒值必须能装入 Spotify payload 的 Int32；其它 TTML 时间格式安全拒绝。
    static func parseTimeMs(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // 只接受非负十进制，拒绝 NaN/Infinity、指数和不支持的帧/时钟格式。
        func decimal(_ raw: Substring) -> Double? {
            guard !raw.isEmpty,
                  raw.contains(where: { $0 >= "0" && $0 <= "9" }),
                  raw.allSatisfy({ ($0 >= "0" && $0 <= "9") || $0 == "." }),
                  let number = Double(raw), number.isFinite, number >= 0 else { return nil }
            return number
        }
        func milliseconds(_ value: Double) -> Int? {
            let rounded = value.rounded()
            // 最终 Spotify payload 使用 Int32；解析阶段就限制，避免后续窄化转换 trap。
            guard rounded.isFinite, rounded >= 0, rounded <= Double(Int32.max) else { return nil }
            return Int(rounded)
        }

        if value.hasSuffix("ms") {
            guard let ms = decimal(value.dropLast(2)) else { return nil }
            return milliseconds(ms)
        }
        if value.hasSuffix("s") {
            guard let seconds = decimal(value.dropLast()) else { return nil }
            return milliseconds(seconds * 1000)
        }

        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            guard let seconds = decimal(parts[0]) else { return nil }
            return milliseconds(seconds * 1000)
        }
        guard parts.count == 2 || parts.count == 3,
              parts.dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0 >= "0" && $0 <= "9" }) }),
              let seconds = decimal(parts[parts.count - 1]), seconds < 60,
              let minutes = decimal(parts[parts.count - 2]) else { return nil }
        var hours = 0.0
        if parts.count == 3 {
            guard minutes < 60, let parsedHours = decimal(parts[0]) else { return nil }
            hours = parsedHours
        }
        return milliseconds((hours * 3600 + minutes * 60 + seconds) * 1000)
    }
}
