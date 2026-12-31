import Foundation

// 本地音频清单：`Documents` 里真实存在的文件才出现在「本机音频」里。
//
// 跑法（需要 Swift 工具链）：
//   swiftc Tests/LocalAudioLibrary/main.swift \
//          Sources/Auralis/LocalFiles/LocalAudioLibrary.swift \
//          -o local-audio-library-tests && ./local-audio-library-tests
//
// 覆盖记录与磁盘对账：
//   · 支持的扩展名（大小写不敏感），隐藏文件、目录、其它类型都不算音频；
//   · 文件被删掉后它的覆盖记录进 orphans，不假装文件还在；
//   · 覆盖记录写的路径与清单路径只有 /private 前缀或符号链接不同时，仍算同一个文件。

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

// MARK: - 扩展名筛选

for name in ["song.mp3", "Song.M4A", "track.flac", "clip.wav", "a.aiff", "b.aif", "c.m4b", "d.aac"] {
    require(LocalAudioLibrary.isSupportedAudio(fileName: name), "\(name) is a supported audio file")
}
for name in ["cover.jpg", "notes.txt", "song.mp3.bak", "mp3", ".mp3", "video.mp4"] {
    require(!LocalAudioLibrary.isSupportedAudio(fileName: name), "\(name) is not a supported audio file")
}

// MARK: - 临时 Documents 目录

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("local-audio-library-tests-\(UUID().uuidString)", isDirectory: true)
let documents = root.appendingPathComponent("Documents", isDirectory: true)
try fm.createDirectory(at: documents, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }

func touch(_ relative: String) {
    let url = documents.appendingPathComponent(relative)
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    fm.createFile(atPath: url.path, contents: Data())
}

touch("Zeta.mp3")
touch("alpha.M4A")
touch("beta.flac")
touch("beta.aiff")
touch(".hidden.mp3")
touch("cover.jpg")
touch("notes.txt")
try fm.createDirectory(at: documents.appendingPathComponent("folder.mp3"), withIntermediateDirectories: true)
touch("sub/nested.mp3")

let listing = LocalAudioLibrary.list(documents: documents, overrides: [])
require(listing.failure == nil, "a readable directory has no failure")
require(
    listing.files.map(\.fileName) == ["alpha.M4A", "beta.aiff", "beta.flac", "Zeta.mp3"],
    "audio files are listed case-insensitively, without hidden files, directories, non-audio or nested folders"
)
require(listing.files.allSatisfy { $0.path == documents.appendingPathComponent($0.fileName).path }, "entry paths live in Documents")
require(listing.orphans.isEmpty, "no overrides means no orphans")

// MARK: - 覆盖记录对账

let livePath = documents.appendingPathComponent("Zeta.mp3").path
let gonePath = documents.appendingPathComponent("deleted-song.mp3").path
let reconciled = LocalAudioLibrary.list(documents: documents, overrides: [livePath, gonePath])
require(reconciled.orphans == [gonePath], "an override for a missing file is an orphan; a live one is not")
require(reconciled.files.count == listing.files.count, "overrides do not change which files exist")

let privateAlias = "/private" + livePath
let aliasListing = LocalAudioLibrary.list(documents: documents, overrides: [privateAlias])
require(aliasListing.orphans.isEmpty, "an override written with a /private prefix still matches the live file")

// MARK: - 不可读目录

let missing = LocalAudioLibrary.list(
    documents: root.appendingPathComponent("does-not-exist", isDirectory: true),
    overrides: [livePath]
)
require(missing.files.isEmpty, "a missing directory lists no files")
require(missing.failure != nil, "a missing directory is reported as a failure, not as an empty library")
require(missing.orphans == [livePath], "overrides survive a failed scan as orphans")
require(LocalAudioLibrary.list(documents: nil, overrides: []).failure != nil, "nil Documents is a failure")

print("LocalAudioLibrary: all checks passed")
