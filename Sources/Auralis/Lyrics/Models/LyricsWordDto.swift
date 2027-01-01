import Foundation

struct LyricsRubyTagDto: Equatable {
    var text: String
    var startMs: Int
    var endMs: Int
}

/// 一条译文或音译轨道（对应 AMLL `SubLyricContent`）：语言码、完整文本与可选逐词时间。
struct LyricsSubContentDto {
    var languageCode: String?
    var text: String
    var words: [LyricsWordDto] = []
}

/// 词级（逐字/逐音节）时间轴。
/// 仅当「开启逐字歌词」且上游返回词级数据时填充；
/// 注入 Spotify 的最终输出仍是行级（本字段暂不映射到 protobuf）。
struct LyricsWordDto {
    var text: String
    var startMs: Int
    var endMs: Int? = nil
    /// AMLL `tts:ruby="text"` 的分片读音与时间。
    var ruby: [LyricsRubyTagDto]? = nil
    /// AMLL `amll:obscene="true"`。
    var isObscene: Bool? = nil
    /// AMLL `amll:empty-beat`。
    var emptyBeat: Int? = nil

    var hasDisplayAnnotations: Bool {
        (ruby?.isEmpty == false) || isObscene == true || emptyBeat != nil
    }
}
