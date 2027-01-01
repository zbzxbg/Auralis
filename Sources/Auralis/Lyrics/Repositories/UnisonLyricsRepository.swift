import Foundation

/// Unison（`unison.betterlyrics.org`）—— Better Lyrics 的众包歌词库，人工打轴的 TTML。
///
/// GET /lyrics?song=<曲名>&artist=<艺人>[&album=<专辑>][&duration=<秒>]
/// → {"success": true,
///   "data": {"song", "artist", "lyrics", "format": "ttml" | "lrc" | "plain",
///            "syncType": "richsync" | "linesync" | "plain",
///            "confidence": "low" | "medium" | "high",
///            "id", "videoId", "language", "score", "voteCount"}}
/// 没命中时**没有 `data`**，只有 `{"success": false, "error", "code", "hint"}`；
/// `503 LOOKUP_PENDING` 是"还在匹配、稍后再试"（带 `Retry-After`），不是没命中（见 `fetchData`）。
/// 公开文档在 `github.com/better-lyrics/unison`（AGPL-3.0）与 `docs.betterlyrics.org/unison`。
///
/// ── 匹配是谁做的
/// **服务端**，按 `v` → `isrc` → `song + artist` 的顺序找；歌手按完整署名比；给了
/// `duration` 就按 **±2 秒**收窄。所以这里不再拿时长兜一道：响应里**根本没有
/// `duration` 字段**，而服务端的 ±2 秒比我们要兜的 ±4 秒更严，重复一遍只会误杀。
///
/// 客户端只做三件事：确认 `success`、只收 `format == "ttml"`、能解析出至少一行。
/// 它也会回 LRC 和纯文本，那两样别的源都有，没有理由用它。
/// 服务端按共享署名匹配时可能过宽，所以再核对响应里的 `song` 与本曲是否指同一首；
/// 完整的多艺人署名查不到时用第一艺人重试一次。署名读取 `submitter` 与 `videoId`。
///
/// ── 为什么不用 `syncType` 定时
/// `richsync` 只说明它自己认为这份是逐字；最终逐字还是逐行由 `hasUsableWordLevelData`
/// 按解析出来的行判 —— 那是自动优选与渲染层共用的唯一口径。
final class UnisonLyricsRepository: LyricsRepository {

    static let shared = UnisonLyricsRepository()
    private init() {}

    private static let endpoint = "https://unison.betterlyrics.org/lyrics"
    private static let site = "https://unison.betterlyrics.org"

    // MARK: - 取词

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        let title = query.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = query.primaryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !artist.isEmpty else {
            writeDetailedLog("[Unison] search skipped — empty title or artist")
            throw LyricsError.noSuchSong
        }

        var data: [String: Any]?
        if let url = Self.searchURL(title: title, artist: artist, query: query) {
            data = Self.fetchData(url, title: title, artist: artist)
        }
        if data == nil {
            let lead = Self.leadArtist(artist)
            if lead != artist, let retryURL = Self.searchURL(title: title, artist: lead, query: query) {
                writeDetailedLog("[Unison] retrying with lead artist \"\(lead)\"")
                data = Self.fetchData(retryURL, title: title, artist: lead)
            }
        }
        guard let data else { throw LyricsError.noSuchSong }

        if let served = data["song"] as? String, !Self.titlesAgree(served, title) {
            writeDetailedLog("[Unison] rejected \"\(served)\" for requested \"\(title)\"")
            throw LyricsError.noSuchSong
        }

        guard let ttml = data["lyrics"] as? String, !ttml.isEmpty else {
            writeDetailedLog("[Unison] \"\(title)\": response carried no lyric body")
            throw LyricsError.noSuchSong
        }

        guard var dto = Self.makeDto(fromTTML: ttml) else {
            writeDetailedLog("[Unison] \"\(title)\": TTML would not parse into lines")
            throw LyricsError.noSuchSong
        }
        Self.applyAttribution(to: &dto, from: data)

        writeDetailedLog(
            "[Unison] \"\(title)\" — \(artist): \(dto.lines.count) line(s), \(Self.describe(data))"
        )
        return dto
    }

    // MARK: - 请求

    private static func searchURL(title: String, artist: String, query: LyricsSearchQuery) -> URL? {
        var components = URLComponents(string: endpoint)
        var items = [
            URLQueryItem(name: "song", value: title),
            URLQueryItem(name: "artist", value: artist)
        ]

        // 服务端按 `v` → `isrc` → `song + artist` 的顺序找，给了 ISRC 它就先按它找
        // —— 那一步落到的是**这一条录音**，不是名字碰巧对上的那一份。
        if let isrc = query.isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !isrc.isEmpty {
            items.append(URLQueryItem(name: "isrc", value: isrc))
        }

        // 秒。给了它，服务端就按 ±2 秒收窄候选。
        if let durationMs = query.durationMs, durationMs > 0 {
            items.append(URLQueryItem(name: "duration", value: String(durationMs / 1000)))
        }
        if let album = query.albumTitle, !album.isEmpty {
            items.append(URLQueryItem(name: "album", value: album))
        }

        components?.queryItems = items
        return components?.url
    }

    /// 拿到 `data` 才算成功：信封里的 `success` 为假时没有 `data`，
    /// `format` 不是 ttml 时也没必要往下走。
    ///
    /// `503 LOOKUP_PENDING`：服务端还在给这首曲子匹配歌词（官方文档："We're still matching
    /// this track. Try again in a few seconds."，带 `Retry-After`）。这不是"没有词" ——
    /// 以前一次 503 就被当成查无此歌；现在按文档退避重试两次（见 `getJSONRetrying`）。
    private static func fetchData(_ url: URL, title: String, artist: String) -> [String: Any]? {
        guard let payload = LyricsSourceHTTP.getJSONRetrying(
            url, tag: "Unison", when: 503, delays: [1.0, 2.0]
        ) else { return nil }

        guard let envelope = payload as? [String: Any] else {
            writeDetailedLog("[Unison] \"\(title)\": response was not an object")
            return nil
        }

        guard isSuccess(envelope["success"]), let data = envelope["data"] as? [String: Any] else {
            let code = envelope["code"] as? String ?? "no code"
            writeDetailedLog("[Unison] \"\(title)\" — \(artist): no match (\(code))")
            return nil
        }

        let format = data["format"] as? String ?? "unknown"
        guard format == "ttml" else {
            writeDetailedLog("[Unison] \"\(title)\": came back as \(format), not ttml — skipping")
            return nil
        }

        return data
    }

    /// JSON 的布尔在 `JSONSerialization` 里可能是 `Bool`，也可能是 `NSNumber`。
    private static func isSuccess(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    // MARK: - 解析

    private static func makeDto(fromTTML ttml: String) -> LyricsDto? {
        guard let parsed = try? AmllTtmlParser.parse(ttml) else { return nil }
        let dto = AmllLyricsMapper.makeDto(parsed, logTag: "Unison")
        return dto.lines.isEmpty ? nil : dto
    }

    private static func leadArtist(_ artist: String) -> String {
        artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? artist
    }

    /// 服务端匹配较宽松时，标题至少要共享完整主名；版本后缀（Live / Remaster）不否决。
    static func titlesAgree(_ served: String, _ requested: String) -> Bool {
        let a = LyricsMatch.key(served)
        let b = LyricsMatch.key(requested)
        guard !a.isEmpty, !b.isEmpty else { return true }
        if a == b || a.contains(b) || b.contains(a) { return true }
        return LyricsMatch.sameRecording(served, requested)
    }

    private static func applyAttribution(to dto: inout LyricsDto, from data: [String: Any]) {
        dto.providerName = "Unison"
        dto.providerCredit = "Unison"
        dto.providerURL = URL(string: site)

        let videoId = data["videoId"] as? String
        if let videoId, !videoId.isEmpty,
           let songURL = URL(string: "\(site)/song/\(videoId)") {
            dto.providerURL = songURL
        }

        guard let submitter = data["submitter"] as? [String: Any] else { return }
        let name = (submitter["displayName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return }
        let keyId = (submitter["keyId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curatorURL = keyId.isEmpty ? nil : URL(string: "\(site)/curator/\(keyId)")
        dto.providerCredit = "Unison · \(name)"
        dto.providerContributors = [
            LyricsContributor(role: .uploader, name: name, url: curatorURL)
        ]
    }

    private static func describe(_ data: [String: Any]) -> String {
        var parts: [String] = []
        if let sync = data["syncType"] as? String { parts.append(sync) }
        if let confidence = data["confidence"] as? String { parts.append("confidence \(confidence)") }
        return parts.isEmpty ? "no metadata" : parts.joined(separator: ", ")
    }
}
