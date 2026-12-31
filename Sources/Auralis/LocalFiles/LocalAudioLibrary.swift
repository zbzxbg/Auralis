import Foundation

/// `Documents` 里的本地音频清单：插件自己的「本地文件」页据此列出磁盘上真实存在的文件。
///
/// Spotify 的本地文件列表跟着它自己的 `Documents` 目录走（「文件」App → 我的 iPhone → Spotify），
/// 插件的导入只是把音频拷进那里，并不维护一份自己的导入记录。因此这里的真相只能是
/// **目录本身**：每次进页面 / 导入完成后重扫，用户在「文件」App 里删掉或加进来的文件都会立刻反映。
///
/// 只认 Spotify 声明支持的那几种扩展名（`Info.plist` 的 `CFBundleDocumentTypes`：
/// mp3 / m4a / aac / wav / aiff / flac），另外带上 m4b 有声书与 aif。扩展名大小写不敏感。
///
/// 目录访问与纯逻辑分开：`audioFileNames(in:)` 只按文件名筛，`list(documents:overrides:)` 才去问文件系统。
enum LocalAudioLibrary {

    /// Spotify 会扫描的音频扩展名（小写，不带点）。
    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "flac",
    ]

    /// 一个磁盘上的音频文件。
    struct Entry: Equatable {
        /// 文件在 `Documents` 里的绝对路径，用作覆盖记录的键。
        let path: String
        /// 文件名（含扩展名）。
        let fileName: String
    }

    /// 一次扫描的结果：磁盘上真实存在的文件 + 覆盖记录里已经找不到文件的路径。
    struct Listing: Equatable {
        /// 目录里真实存在的音频文件，按文件名不区分大小写排序。
        let files: [Entry]
        /// 覆盖记录里指向的文件已不在目录中的路径，按路径排序。
        let orphans: [String]
        /// 目录本身读不出来时的错误描述（不是「空目录」）。
        let failure: String?
    }

    /// 这个文件名是不是支持的音频。
    static func isSupportedAudio(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// 把目录项筛成音频文件名（不含隐藏文件、不含目录）。
    static func audioFileNames(in directory: URL, fileManager: FileManager = .default) -> [String] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return names
            .filter { !$0.hasPrefix(".") }
            .filter { isSupportedAudio(fileName: $0) }
            .filter { !isDirectory(directory.appendingPathComponent($0), fileManager: fileManager) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 扫 `Documents` 并和覆盖记录对账。`documents` 为 nil 或不可读时 `files` 为空、`failure` 有值。
    static func list(documents: URL?, overrides: [String], fileManager: FileManager = .default) -> Listing {
        guard let documents else {
            return Listing(files: [], orphans: overrides.sorted(), failure: "no Documents directory")
        }
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: documents.path)
        } catch {
            return Listing(files: [], orphans: overrides.sorted(), failure: error.localizedDescription)
        }
        let files = names
            .filter { !$0.hasPrefix(".") }
            .filter { isSupportedAudio(fileName: $0) }
            .filter { !isDirectory(documents.appendingPathComponent($0), fileManager: fileManager) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Entry(path: documents.appendingPathComponent($0).path, fileName: $0) }

        // 覆盖记录按路径存；同一个文件在不同写法下（/private/var 与 /var、符号链接）指向同一个磁盘文件。
        let livePaths = Set(files.map { canonicalPath($0.path) })
        let orphans = overrides
            .filter { !livePaths.contains(canonicalPath($0)) }
            .sorted()

        return Listing(files: files, orphans: orphans, failure: nil)
    }

    /// 覆盖记录里写的是 Spotify 给的 `local_file_path`。同一个文件可能一边是 `/var/...`、
    /// 一边是 `/private/var/...`（或经过符号链接），直接按字符串比会漏掉。
    /// 给一条覆盖记录的路径找它在清单里对应的那一项；清单里没有就返回 nil。
    static func entry(matching overridePath: String, in files: [Entry]) -> Entry? {
        if let exact = files.first(where: { $0.path == overridePath }) { return exact }
        let wanted = canonicalPath(overridePath)
        return files.first(where: { canonicalPath($0.path) == wanted })
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        return isDir.boolValue
    }

    /// 把路径规整成可比较的规范形式（解析符号链接、去掉 `/private` 这类前缀差异）。
    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
