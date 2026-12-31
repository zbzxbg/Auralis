import Foundation

// 「日志脱敏」回归测试（2026-09-30）。
//
// 跑法（CI 里就是这么编的，见 .github/workflows/builddeb.yml）：
//   swiftc Sources/Auralis/Shared/Helpers/DebugLogSanitizer.swift \
//          Tests/DebugLogRedaction/main.swift -o /tmp/debug-log-redaction-tests
//
// 这里**只**依赖 DebugLogSanitizer.swift 本身（Foundation only）——
// 所以它不需要 Spotify、不需要 Orion，也不需要整个 tweak 能编过。

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

// ── ① 凭证：任何形态都不能把值留下 ──────────────────────────────────────────

let bearer = DebugLogSanitizer.sanitize("[NET] Authorization=Bearer FAKEBearerTokenValue123")
require(!bearer.contains("FAKEBearerTokenValue123"), "Bearer token must be redacted, got: \(bearer)")
require(bearer.contains("<redacted>"), "Bearer line must carry the marker, got: \(bearer)")

require(
    !DebugLogSanitizer.sanitize("Cookie: sp_dc=AQBc1234567890").contains("AQBc1234567890"),
    "sp_dc cookie value must be redacted"
)
require(
    !DebugLogSanitizer.sanitize("request cookie sp_t=abcdef").contains("abcdef"),
    "sp_t cookie value must be redacted"
)
require(
    !DebugLogSanitizer.sanitize("__csrf=deadbeef").contains("deadbeef"),
    "__csrf must be redacted"
)
require(
    !DebugLogSanitizer.sanitize("[NetEase] Invalid URL for /api/x, csrf=9f8a7b").contains("9f8a7b"),
    "bare csrf must be redacted"
)
require(
    !DebugLogSanitizer.sanitize(#"{"userID":"AbC123xyz","service":"Spotify"}"#).contains("AbC123xyz"),
    "SponsorBlock userID (JSON form) must be redacted"
)
// ⚠️ 这三条是审查抓出来的：`"UUID"` 会从 SponsorBlock 的错误响应体里**回显**，
// 而那条日志走的是 `auralisSanitizedNSLog`（系统统一日志，清不掉）。
require(
    !DebugLogSanitizer.sanitize(#"{"UUID":"AbC123","success":false}"#).contains("AbC123"),
    "JSON UUID must be redacted at the write entry point"
)
// `enablePassiveProductStateLog` 默认 true → `country=…` 默认就会进系统日志。
let productState = DebugLogSanitizer.sanitize("[REVERT_WATCH][setOriginal] country=jp product=premium")
require(!productState.contains("country=jp"), "country must be redacted, got: \(productState)")
require(productState.contains("product=premium"), "region masking must not nuke the rest of the line")
let regionQuery = DebugLogSanitizer.sanitize("?region=jp&locale=zh-Hans_JP")
require(
    !regionQuery.contains("region=jp") && !regionQuery.contains("zh-Hans_JP"),
    "region/locale must be redacted, got: \(regionQuery)"
)
let languageQuery = DebugLogSanitizer.sanitize(
    "[Musixmatch] request /ws/1.1/macro.subtitles.get?q_track=<redacted>&selected_language=zh&subtitle_format=mxm"
)
require(
    !languageQuery.contains("selected_language=zh") && languageQuery.contains("selected_language=<redacted>"),
    "the chosen lyrics language must be redacted, got: \(languageQuery)"
)

// 出口 IP：GitHub 403 的响应体会原样整段进日志（`[GitHub] ⚠️ … 403 {"message":"API rate
// limit exceeded for <ip>. …"}`）。那个地址把用户定位到一个网络出口，而"被限流"这件事
// 不需要具体地址才读得懂 —— 而这条 body 是**导出前脱敏关着**时唯一会漏出去的网络标识。
let rateLimited = DebugLogSanitizer.sanitize(
    #"[GitHub] ⚠️ /repos/zbzxbg/x/releases/latest → HTTP 403（280 bytes）{"message":"API rate limit exceeded for 23.132.124.130. (But here's the good news: …)"}"#
)
require(!rateLimited.contains("23.132.124.130"), "the egress IP must be masked, got: \(rateLimited)")
require(
    rateLimited.contains("API rate limit exceeded"),
    "masking the IP must not eat the rest of the sentence"
)
require(
    DebugLogSanitizer.sanitize(rateLimited) == rateLimited,
    "IP masking must be idempotent, got: \(DebugLogSanitizer.sanitize(rateLimited))"
)

// ── ② 设备 / 账号标识 ───────────────────────────────────────────────────────

let deviceLine = "[TokenCapture] len=427 from "
    + "https://gae2-spclient.spotify.com:443"
    + "/social-connect/v2/devices/0123456789abcdef0123456789abcdef/jam_status?alt=protobuf"
let deviceSafe = DebugLogSanitizer.sanitize(deviceLine)
require(!deviceSafe.contains("01234567"), "device id must be redacted, got: \(deviceSafe)")
require(
    deviceSafe.contains("/devices/<device>/jam_status"),
    "device placeholder must keep the path readable, got: \(deviceSafe)"
)
require(
    !DebugLogSanitizer.sanitize("GET spotify:user:someuser/x").contains("someuser"),
    "spotify:user id must be redacted"
)
let accountPath = "[TokenCapture] len=440 dots=0 token#2 from "
    + "https://spclient.wg.spotify.com/identity/v3/user/username/opaqueAccount42"
let accountSafe = DebugLogSanitizer.sanitize(accountPath)
require(
    !accountSafe.contains("opaqueAccount42"),
    "the opaque username path segment must be redacted, got: \(accountSafe)"
)
require(
    accountSafe.contains("/identity/v3/user/username/<redacted>"),
    "the username path should keep its shape, got: \(accountSafe)"
)

// ── ③ URL：只留 scheme+host+path ────────────────────────────────────────────

let scrollURL = URL(string: "https://gae2-spclient.spotify.com:443/scrollsita/v1/scroll/"
    + "spotify:track:2Fkzxa6EiI43U6s8RkLjht"
    + "?is_personalized_context=false"
    + "&timezone=Etc/GMT-9"
    + "&play_context_uri=spotify%3Aplaylist%3ATESTPLAYLISTID0000000")!
require(
    DebugLogSanitizer.logSafeURL(scrollURL)
        == "https://gae2-spclient.spotify.com/scrollsita/v1/scroll/spotify:track:2Fkzxa6EiI43U6s8RkLjht",
    "logSafeURL must drop the whole query, got: \(DebugLogSanitizer.logSafeURL(scrollURL))"
)
require(DebugLogSanitizer.logSafeURL(nil) == "<no url>", "nil url must stay readable")
require(
    DebugLogSanitizer.logSafeURLString("https://sponsor.ajay.app/api/voteOnSponsorTime?UUID=x&userID=y")
        == "https://sponsor.ajay.app/api/voteOnSponsorTime",
    "logSafeURLString must drop the SponsorBlock query"
)

// ── ④ 措辞与信息量：该保留的判据一个字都不能少 ──────────────────────────────

let flagsLine = "[Flags] lyrics flag — scope=ios-feature-lyrics name=lyrics_entry_point_enabled bool=false"
require(
    DebugLogSanitizer.sanitize(flagsLine) == flagsLine,
    "flag diagnostics must survive sanitize untouched, got: \(DebugLogSanitizer.sanitize(flagsLine))"
)

let initLine = "[INIT] card element inject: ON | official lyrics hidden: ON | lyrics feature disabled: OFF"
require(
    DebugLogSanitizer.sanitize(initLine) == initLine,
    "startup marker line must survive untouched"
)

// ── ⑤ 幂等：同一行被处理两次的结果必须和一次一样 ────────────────────────────

let composite = "Bearer abc.def sp_dc=xyz country=jp "
    + "/devices/0123456789abcdef0123456789abcdef/x "
    + "spotify:user:someuser \"userID\":\"q1w2e3\""
let once = DebugLogSanitizer.sanitize(composite)
let twice = DebugLogSanitizer.sanitize(once)
require(once == twice, "sanitize must be idempotent:\n once=\(once)\n twice=\(twice)")

// ── ⑥ token 轮换序号：能看出换过，但不含 token 片段 ─────────────────────────

let tokenA1 = SpotifyTokenOrdinal.label(for: "token-A-aaaa")
let tokenA2 = SpotifyTokenOrdinal.label(for: "token-A-aaaa")
let tokenB = SpotifyTokenOrdinal.label(for: "token-B-bbbb")
require(tokenA1 == tokenA2, "the same token must keep the same ordinal")
require(tokenA1 != tokenB, "a rotated token must get a different ordinal")
require(
    tokenA1.hasPrefix("token#") && !tokenA1.contains("token-A"),
    "the ordinal label must not embed the token, got: \(tokenA1)"
)

// ── ⑦ 导出：曲目/艺人/曲名假名化，但同一 id 必须映射到同一个假名 ────────────

let logSample = """
[2026-09-30 09:53:56 +0000] [Scrollsita] manifest track=spotify:track:2Fkzxa6EiI43U6s8RkLjht body=584B has5=false elements=[5{spotify:track:2Fkzxa6EiI43U6s8RkLjht,spotify:section:0JQ5DB6s3cssW5Bo6cGq21} 2{spotify:artist:7p59bvZexyLPxLprpZRV6L}]
[2026-09-30 09:54:01 +0000] [Scrollsita] manifest track=spotify:track:4GUHLhDe4dn3KVe8nazF9w body=585B has5=true
[2026-09-30 09:53:53 +0000] [NetEase] Fetching lyrics for "短夜の星" - shallm
[2026-09-30 09:53:54 +0000] [NetEase] Chosen[0]: 短夜の星 (id 2044457637)
[2026-09-30 09:54:14 +0000] [Artwork] fetching https://i.scdn.co/image/ab67616d00001e02de2d1cf763ed06e6874e1e91 for 2e1gUS6Wv8GS8ZT6FMeE1J
[2026-09-30 09:54:10 +0000] [NetEase] yrc raw head: {"t":0,"c":[{"tx":"作词: "},{"tx":"MIMI"}]}
[2026-09-30 09:53:53 +0000] [NPVModule] body path=/merch-npv-service/v1/merch/track/2Fkzxa6EiI43U6s8RkLjht 126B printable={"code":5,"message":"No artists with merch for track_id 2Fkzxa6EiI43U6s8RkLjht, album_id 00C345qa1C9et1uiN0yP1I"}
[2026-09-30 09:53:56 +0000] [ScrollProbe] path=/scrollsita/v1/scroll/spotify:track:2Fkzxa6EiI43U6s8RkLjht body=584B hex512B=0a9d040a7c5a4f0a2673706f746966793a747261636b3a32466b7a786136456949343355367338526b4c6a6874
[2026-09-30 09:53:57 +0000] [NPVModule] hex path=/spotify.liveeventdistribution.v1.EventCardInfoService/EventCardInfo 256B=0a4068747470733a2f2f692e7363646e2e636f2f696d6167652f61623637363138363030303036363065616634633937663433663163393037626533316233376631
[2026-09-30 09:54:10 +0000] [Lyrics] Track "短夜の星" - shallm (id 2Fkzxa6EiI43U6s8RkLjht)
[2026-09-30 09:54:11 +0000] [Shell] legacy metadata "短夜の星" — "shallm"
[2026-09-30 09:54:12 +0000] [Musixmatch] macro.subtitles.get — response is not JSON / no message: {"message":"NoSuchSong","title":"短夜の星"}
[2026-09-30 09:54:13 +0000] [NetEase] Non-200 status 404 for /api/song/lyric: {"code":404,"title":"短夜の星"}
[2026-09-30 09:54:14 +0000] [SpicyLyrics] Malformed envelope for 2Fkzxa6EiI43U6s8RkLjht: {"error":"bad-envelope"}
[2026-09-30 09:54:15 +0000] [SpicyLyrics] Received 1234 bytes for track 4GUHLhDe4dn3KVe8nazF9w
[2026-09-30 09:54:16 +0000] [CASITA][HEX] deadbeefcafe0123456789abcdef00112233
[2026-09-30 09:54:17 +0000] [AMLL] 400 Bad Request for 2Fkzxa6EiI43U6s8RkLjht: {"detail":"bad-request"}
[2026-09-30 09:54:18 +0000] [Artwork] metadata keys: ["album_title", "image_large_url", "title"]
"""

let shared = DebugLogSanitizer.redactForSharing(logSample)

// 该被抹掉的：
require(!shared.contains("2Fkzxa6EiI43U6s8RkLjht"), "track id must not survive export")
require(!shared.contains("4GUHLhDe4dn3KVe8nazF9w"), "second track id must not survive export")
require(!shared.contains("7p59bvZexyLPxLprpZRV6L"), "artist id must not survive export")
require(!shared.contains("短夜の星"), "title must not survive export")
require(!shared.contains("shallm"), "artist name must not survive export")
require(!shared.contains("2044457637"), "NetEase song id must not survive export")
require(!shared.contains("ab67616d00001e02de2d1cf763ed06e6874e1e91"), "artwork hash must not survive export")
require(!shared.contains("2e1gUS6Wv8GS8ZT6FMeE1J"), "bare track id must not survive export")
require(!shared.contains("00C345qa1C9et1uiN0yP1I"), "album id must not survive export")
require(!shared.contains("MIMI"), "raw response-body head must be dropped in the shared copy")
// hex dump 里的字节是可解码还原的（`73706f746966793a747261636b3a` = `spotify:track:`），
// 模式匹配看不见 —— 只能整段打掉。
require(
    !shared.contains("0a9d040a7c5a4f0a2673706f746966793a747261636b3a"),
    "hex dump must not survive export (ScrollProbe)"
)
require(
    !shared.contains("0a4068747470733a2f2f692e7363646e"),
    "hex dump must not survive export (NPVModule)"
)
// `printable=` 是同一类「原始服务端内容」：里面是裸的艺人名/场馆/城市，模式匹配盖不住。
require(
    !shared.contains("No artists with merch"),
    "printable= dumps must not survive export"
)
require(shared.contains("126B printable=<redacted>"), "printable= must degrade to a marker")

// ⚠️ 下面这五条是**审查抓出来的真实漏洞**（原实现整条穿过去，而文档却声称已覆盖）：
// ① 每首歌必打的 `[Lyrics] Track "标题" - 艺人 (id <base62>)` 与 `[Shell] legacy metadata`
require(!shared.contains("NoSuchSong"), "Musixmatch 'no message' body head must be dropped")
require(!shared.contains(#""code":404"#), "NetEase Non-200 body head must be dropped")
require(!shared.contains("bad-envelope"), "SpicyLyrics malformed envelope body must be dropped")
require(!shared.contains("deadbeefcafe0123456789"), "CASITA hex dump must be dropped")
require(!shared.contains("bad-request"), "AMLL body tail must be dropped by the generic `: {` rule")
require(
    shared.contains("[Artwork] metadata keys: [\"album_title\", \"image_large_url\", \"title\"]"),
    "the metadata-key list must survive — the generic rule must not eat `: [`"
)
require(
    shared.contains("(id <redacted>)"),
    "bare base62 track ids in `(id …)` must be redacted (spotify trackIdentifier is base62)"
)

// 该留下的（否则日志没法读了）：
require(
    shared.contains("spotify:section:0JQ5DB6s3cssW5Bo6cGq21"),
    "section URI must survive — element type identification depends on it"
)
require(shared.contains("[2026-09-30 09:53:56 +0000]"), "timestamps must survive")
// ⚠️ 这一条是回归点：`body=584B` 是**字节数**，不能让"响应体片段"那条规则把它连整行吞掉 ——
// 那一行（manifest + elements 清单）是元素类型排查的唯一判据。
require(
    shared.contains("body=584B has5=false elements=[5{"),
    "the manifest byte-count line must survive, got: \(shared)"
)
require(
    shared.contains("hex512B=<hex-redacted>") && shared.contains("256B=<hex-redacted>"),
    "hex dumps must degrade to a marker, not vanish, got: \(shared)"
)
require(
    shared.contains("manifest track=spotify:track:t1"),
    "the first track must keep a readable alias, got: \(shared)"
)
require(
    shared.contains("manifest track=spotify:track:t2"),
    "a different track must get a different alias"
)
require(
    shared.contains("[NPVModule] body path=/merch-npv-service/v1/merch/track/t1"),
    "paths must survive and keep the same alias as the manifest line"
)

// ── ⑧ 假名一致性：同一 id 在同一份日志里必须始终是同一个假名 ────────────────

let firstAliasUses = shared.components(separatedBy: "spotify:track:t1").count - 1
require(
    firstAliasUses >= 2,
    "the same track id appeared twice in the sample and must map to one alias, got \(firstAliasUses)"
)

// ── ⑨ 各功能自己的句式：曲名 / 艺人 / 裸 id 也必须按同一套规则处理 ──────────

let featureLines = """
[2027-01-01 03:42:00 +0900] [TokenCapture] len=440 dots=0 token#2 from https://spclient.wg.spotify.com/identity/v3/user/username/opaqueAccount42
[2027-01-01 03:42:00 +0900] [LockLyrics] track "Night Window"
[2027-01-01 03:42:00 +0900] [LockArt] warming — tall, "Night Window"
[2027-01-01 03:42:00 +0900] [AMLL] fuzzy search "Night Window" → 0 candidate(s)
[2027-01-01 03:42:00 +0900] [KuGou] song search "Night Window": 1 playable match(es)
[2027-01-01 03:42:00 +0900] [KuGou] dropped the title/artist header line — Night Window - Paper Artist
[2027-01-01 03:42:00 +0900] [KuGou] "Night Window" — Paper Artist: no usable lyrics
[2027-01-01 03:42:00 +0900] [KuGou] lyrics 551870060 gave 35 line(s), credit NightContributor
[2027-01-01 03:42:00 +0900] [QQMusic] searching "Night Window" — Paper Artist
[2027-01-01 03:42:00 +0900] [QQ Music] dropped the title/artist header line — Night Window - Paper Artist
[2027-01-01 03:42:00 +0900] [QQMusic] song 643651131 — asking for its lyric
[2027-01-01 03:42:00 +0900] [LRC] "Night Window" — Paper Artist: 1/5 passed, picking USUYG1734433
[2027-01-01 03:42:00 +0900] [LRC] USUYG1734433: 18 line(s)
[2027-01-01 03:42:00 +0900] [Meanings] Night Window — Paper Artist: no Genius song match
[2027-01-01 03:42:00 +0900] [NetEase] credits — lyricUser=NightUser, transUser=OtherUser → 2 contributor(s)
[2027-01-01 03:42:00 +0900] [EntityMotion] subject → album|Night Window|Paper Artist
[2027-01-01 03:42:00 +0900] [EntityMotion] skipped "album|Night Window|Paper Artist" — no catalog match in us
[2027-01-01 03:42:00 +0900] [MotionCover] skipped "Night Window" — no Apple Music editorial video
[2027-01-01 03:42:00 +0900] [Release] spotify — "Paper Artist": matched artist id 66icuwRNOsZJv6UCTsP0KH, asking for its albums
[2027-01-01 03:42:00 +0900] [Release] spotify — "Paper Artist": picked Secret Album / spotify:album:00C345qa1C9et1uiN0yP1I (2 track(s)) through the album search
[2027-01-01 03:42:00 +0900] [Release] spotify — "Paper Artist": card shows "Secret Album" (2026年8月22日)
[2027-01-01 03:42:00 +0900] [EntityPageHeader] album page — title "Night Window", artist "Paper Artist", kind "EP"
[2027-01-01 03:42:00 +0900] [EntityPageHeader] about-artist captured on sight — Paper Artist, 270 char
[2027-01-01 03:42:00 +0900] [ArtistBio] sheet — name Paper Artist, source 0 (自动), native text 270 char
[2027-01-01 03:42:00 +0900] [ArtistConcerts] Paper Artist: no Songkick artist id on the search page
[2027-01-01 03:42:00 +0900] [Musixmatch] request /ws/1.1/macro.subtitles.get?track_spotify_id=SameTrackId0000000001&q_track=<redacted>
[2027-01-01 03:42:00 +0900] [ISRC] SameTrackId0000000001: lookup failed, status 404, -
[2027-01-01 03:42:00 +0900] [Lyrics] track changed (SameTrackId0000000001) — clearing word-by-word layer
[2027-01-01 03:42:00 +0900] [PlayerMenu] copied Spotify track ID SameTrackId0000000001
[2027-01-01 03:42:00 +0900] [LyricsOffset] player menu: row(s) attached (4) — SomeTableView 414×442, Musixmatch, SameTrackId0000000001, speed row true, copy ID row true
[2027-01-01 03:42:00 +0900] [Lyrics] Track "Night Window" - Paper Artist (id SameTrackId0000000001)
"""

let sharedFeatures = DebugLogSanitizer.redactForSharing(DebugLogSanitizer.sanitize(featureLines))

for secret in [
    "Night Window", "Paper Artist", "NightContributor", "NightUser", "OtherUser",
    "Secret Album", "opaqueAccount42", "USUYG1734433", "551870060", "643651131",
    "66icuwRNOsZJv6UCTsP0KH", "SameTrackId0000000001",
] {
    require(!sharedFeatures.contains(secret), "shared log still leaks \(secret)")
}
require(
    sharedFeatures.contains("[KuGou] song search \"<redacted>\": 1 playable match(es)"),
    "tag-specific title redaction must keep the technical tail"
)
require(
    sharedFeatures.contains("[LockArt] warming — tall, \"<redacted>\""),
    "LockArt title must be replaced in place"
)
require(
    sharedFeatures.contains("[Release] spotify — \"<redacted>\": matched artist id ar1, asking for its albums"),
    "Release artist name and id must be redacted / aliased"
)
require(
    sharedFeatures.contains("picked <album> / spotify:album:al1"),
    "the release album name must be redacted while the album alias survives"
)
require(
    sharedFeatures.contains("track_spotify_id=t1")
        && sharedFeatures.contains("[Lyrics] Track \"<title>\" - <artist> (id <redacted>)"),
    "bare ids in feature logs must map to the same alias as the shared track"
)
require(
    sharedFeatures.contains("lyricUser=<redacted>, transUser=<redacted> → 2 contributor(s)"),
    "third-party lyric contributor names must be redacted"
)
require(
    sharedFeatures.contains("[LRC] \"<redacted>\" — <artist>: 1/5 passed, picking <id>")
        && sharedFeatures.contains("[LRC] <id>: 18 line(s)"),
    "LRC candidate title, artist and provider id must be redacted"
)

print("Debug log redaction tests passed")
