import Foundation

/// Musixmatch `track.richsync.get` 返回的 `richsync_body`（JSON 字符串）行结构。
/// 时间单位：秒；`l` 内每个词的 `o` 为相对该行 `ts` 的偏移秒数，`d` 是它的时长（可选）。
struct MusixmatchRichSyncLine: Decodable {
    var ts: Double
    var te: Double
    var x: String
    var l: [MusixmatchRichSyncWord]
}

struct MusixmatchRichSyncWord: Decodable {
    /// 词文本（含它自己的尾随空格；空格也会单独成一项）。
    var c: String
    /// 相对该行 `ts` 的偏移（秒）。
    var o: Double
    /// 时长（秒）。官方示例里每个词都带，但不是所有响应都给 ⇒ 可选。
    /// 以前没读它：词的结束时间只能退化成"下一个词的起点"，行末那个词会一直亮到下一行开口。
    var d: Double?
}
