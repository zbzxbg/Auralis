import Foundation
import SwiftUI

/// 「本地文件」页：列出 Spotify `Documents` 里的本地音频，并给它们补「艺人 / 歌名 / Spotify 曲目 id」。
///
/// 为什么需要手填：导入的本地文件可能既没有标签也没有封面，Spotify 给我们的那一份
/// 元数据只有文件名（"艺人 - 歌名"整串、艺人为空）。只按标题去搜，最容易落到翻唱/卡拉
/// OK 版上；补上艺人或者一个真实的 Spotify 曲目 id 之后，取词链路就能和普通曲目一样走。
///
/// 填的条目按**文件路径**保存，只在本地文件上生效，不影响任何在线曲目。已保存的条目
/// 可以再点开改（不必等那首歌重新播放）。
///
/// 「本机音频」列的是 `Documents` 里**真实存在的文件**（`LocalAudioLibrary`），不是覆盖记录：
/// 导入只负责把文件拷进去，没有单独一份导入清单可读。覆盖记录只是叠在某个文件上的备注，
/// 文件被删掉之后那条记录会落到「已失效的条目」里，可以单独清理。
struct AuralisLocalFilesSettingsView: View {

    /// 一条指向的文件已不在 `Documents` 里的覆盖记录。
    private struct OrphanOverride: Identifiable {
        let path: String
        let override: LocalTrackOverride
        var id: String { path }
    }

    /// 正在播放的本地文件（进页面时算一次）。
    @State private var currentPath: String?
    /// 当前正在编辑的那一条；默认就是正在播放的文件。
    @State private var editingPath: String?
    @State private var title = ""
    @State private var artist = ""
    @State private var spotifyID = ""
    @State private var listing = LocalAudioLibrary.Listing(files: [], orphans: [], failure: nil)
    /// 覆盖记录按清单里那个磁盘文件的路径索引（已按规范路径对过，`/var` 与 `/private/var` 不会漏配）。
    @State private var overridesByFile: [String: LocalTrackOverride] = [:]
    /// 覆盖记录里指向的文件已不在 `Documents` 里的那些条目（按覆盖记录原来的路径保留）。
    @State private var orphans: [OrphanOverride] = []
    @State private var errorText: String?
    @State private var libraryError: String?
    @State private var isImporting = false
    @State private var importResult: String?

    var body: some View {
        List {
            Section(
                header: Text("local_files_import".localized),
                footer: Text("local_files_import_footer".localized)
            ) {
                Button {
                    beginImport()
                } label: {
                    Label("local_files_import".localized, systemImage: "square.and.arrow.down")
                }
                .disabled(isImporting)

                if isImporting {
                    ProgressView()
                        .accessibilityLabel(Text("local_files_import".localized))
                }

                if let importResult {
                    Text(importResult)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if let libraryError {
                    Text(libraryError)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }

            Section(header: Text("local_files_now_playing".localized)) {
                if let currentPath {
                    HStack {
                        Text(fileName(currentPath))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("local_files_edit_now_playing".localized) {
                            load(path: currentPath)
                        }
                        .font(.footnote)
                    }
                } else {
                    Text("local_files_no_local_track".localized)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            if let editingPath {
                Section(
                    header: Text(
                        "local_files_editing".localized + " · " + fileName(editingPath)
                    ),
                    footer: Text("local_files_spotify_id_footer".localized)
                ) {
                    TextField("local_files_title".localized, text: $title)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("local_files_artist".localized, text: $artist)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("local_files_spotify_id".localized, text: $spotifyID)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)

                    Button("local_files_save".localized) {
                        save(path: editingPath)
                    }
                    Button("local_files_cancel_edit".localized) {
                        cancelEditing()
                    }
                    Button("local_files_clear".localized, role: .destructive) {
                        LocalTrackOverrides.remove(for: editingPath)
                        load(path: editingPath)
                        reloadListing()
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
            }

            onDeviceSection

            if !orphans.isEmpty {
                orphanSection
            }
        }
        .onAppear(perform: reload)
    }

    // MARK: - 列表

    /// 磁盘上真实存在的音频文件。没填过覆盖的也在这里，点一下就能编辑。
    @ViewBuilder private var onDeviceSection: some View {
        Section(
            header: Text("local_files_on_device".localized),
            footer: Text("local_files_on_device_footer".localized)
        ) {
            if let failure = listing.failure {
                Text(failure)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else if listing.files.isEmpty {
                Text("local_files_empty".localized)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                ForEach(listing.files, id: \.path) { file in
                    Button {
                        load(path: file.path)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayName(for: file))
                                .foregroundColor(.primary)
                            Text(file.fileName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteFile(file)
                        } label: {
                            Label("local_files_delete_file".localized, systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    /// 覆盖记录指向的文件已经不在 `Documents` 里（被删 / 改名 / 换了路径前缀）。
    private var orphanSection: some View {
        Section(
            header: Text("local_files_orphans".localized),
            footer: Text("local_files_orphans_footer".localized)
        ) {
            ForEach(orphans) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.override.title ?? fileName(item.path))
                        .foregroundColor(.secondary)
                    Text(item.path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        removeOverride(for: item.path)
                    } label: {
                        Label("local_files_clear".localized, systemImage: "trash")
                    }
                }
            }
        }
    }

    // MARK: - 导入

    /// 打开系统文件选择器。
    ///
    /// 不用 SwiftUI `.fileImporter`：设置页挂在 Spotify 的 sheet 里，文档选择器是系统远程
    /// VC，点「打开」可能根本不回调；`.fileImporter` 又是 in-place 语义，iCloud 里的文件
    /// 还可能让两个回调都不来。这两条在本仓库「导入听歌历史」上都发生过，见
    /// `LocalAudioPickerPresenter` 的注释。这里走和它相同的路：从最上层 VC 直接 present，
    /// `asCopy: true` 先拿到系统复制到 App 临时目录的副本。
    private func beginImport() {
        guard !isImporting else { return }
        importResult = nil
        isImporting = true
        LocalAudioPickerPresenter.present(
            onPick: { urls in
                handlePicked(urls)
            },
            onCancel: {
                isImporting = false
            },
            onFailure: { _ in
                isImporting = false
                importResult = "local_files_import_failed".localized
            }
        )
    }

    /// 选择器回调（主线程）→ 后台拷贝 → 主线程更新结果。
    ///
    /// 失败时逐文件记日志，不在主线程碰几十 MB 的文件；临时副本拷完就删。
    private func handlePicked(_ urls: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = LocalAudioImporter.copyIntoDocuments(urls)
            LocalAudioImporter.removeTemporaryCopies(urls)

            var message = importMessage(for: outcome)
            if !outcome.copied.isEmpty {
                // 文件进的是 Spotify 的 `Documents`，但正在运行的 Spotify 会不会立刻
                // 重扫这个目录不由我们控制（官方给的刷新方式是重启 App）。只提示，
                // 不谎称「列表里马上出现」。
                message += "\n" + "restart_is_required_description".localized
            }

            let copiedNames = outcome.copied.map(\.lastPathComponent).joined(separator: ", ")
            let failedNames = outcome.failures.map { $0.url.lastPathComponent }.joined(separator: ", ")
            writeDebugLog(
                "[LocalFiles] import done — copied=\(outcome.copied.count) [\(copiedNames)]"
                    + " failed=\(outcome.failures.count) [\(failedNames)]"
            )

            DispatchQueue.main.async {
                isImporting = false
                importResult = message
                reloadListing()
            }
        }
    }

    /// 给用户看的结果：成功的文件逐个列文件名；部分失败时两类都列出来。
    private func importMessage(for outcome: LocalAudioImporter.Outcome) -> String {
        var lines: [String] = []
        if !outcome.copied.isEmpty {
            lines.append("local_files_import_done".localized)
            lines.append(contentsOf: outcome.copied.map(\.lastPathComponent))
        }
        if !outcome.failures.isEmpty {
            lines.append("local_files_import_failed".localized)
            lines.append(contentsOf: outcome.failures.map { $0.url.lastPathComponent })
        }
        if lines.isEmpty {
            lines.append("local_files_import_failed".localized)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 数据

    private func reload() {
        currentPath = playingLocalPath()
        reloadListing()
        if editingPath == nil { editingPath = currentPath }
        if let editingPath { load(path: editingPath) }
    }

    private func reloadListing() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let records = LocalTrackOverrides.all()
        let scanned = LocalAudioLibrary.list(
            documents: documents,
            overrides: records.map(\.path)
        )
        var matched: [String: LocalTrackOverride] = [:]
        var stale: [OrphanOverride] = []
        for record in records {
            let canonical = LocalAudioLibrary.canonicalPath(record.path)
            if let file = scanned.files.first(where: { LocalAudioLibrary.canonicalPath($0.path) == canonical }) {
                matched[file.path] = record.override
            } else {
                stale.append(OrphanOverride(path: record.path, override: record.override))
            }
        }
        listing = scanned
        overridesByFile = matched
        orphans = stale
        if let documents {
            writeDebugLog(
                "[LocalFiles] listing \(listing.files.count) audio file(s) in Documents,"
                    + " \(orphans.count) orphan override(s)"
                    + " (dir=\(documents.path))"
            )
        }
    }

    /// 左滑删除一个磁盘上的音频：文件与它的覆盖记录一起清掉。
    private func deleteFile(_ file: LocalAudioLibrary.Entry) {
        do {
            try FileManager.default.removeItem(atPath: file.path)
        } catch {
            writeDebugLog("[LocalFiles] delete failed — \(file.fileName): \(error.localizedDescription)")
            libraryError = error.localizedDescription
            return
        }
        libraryError = nil
        writeDebugLog("[LocalFiles] deleted \(file.fileName) from Documents")
        LocalTrackOverrides.remove(for: file.path)
        if editingPath == file.path { editingPath = nil }
        reloadListing()
        if currentPath == file.path { currentPath = nil }
    }

    /// 只清掉一条失效的覆盖记录，不碰磁盘（文件本来就不在了）。
    private func removeOverride(for path: String) {
        LocalTrackOverrides.remove(for: path)
        if editingPath == path { editingPath = nil }
        reloadListing()
    }

    /// 当前正在播放的本地文件路径；不是本地曲目时 nil。
    private func playingLocalPath() -> String? {
        guard let track = auralisCurrentTrack() else { return nil }
        let metadata = track.metadata()
        guard LocalTrackMetadata.isLocal(metadata: metadata) else { return nil }
        let path = metadata["local_file_path"] ?? ""
        return path.isEmpty ? nil : path
    }

    /// 把某一条（正在播放的或已保存的）读进编辑框。
    private func load(path: String) {
        editingPath = path
        let current = LocalTrackOverrides.override(for: path)
        title = current?.title ?? ""
        artist = current?.artist ?? ""
        spotifyID = current?.spotifyTrackID ?? ""
        errorText = nil
    }

    /// 关掉编辑区并丢掉没保存的输入；已保存的条目保持原样。
    private func cancelEditing() {
        editingPath = nil
        title = ""
        artist = ""
        spotifyID = ""
        errorText = nil
    }

    private func save(path: String) {
        // 曲目 id 是选填的：填了就必须是 22 位 base62，否则本地文件会以它为键去问
        // 一个不存在的曲目，取词链路只会拿到 404。
        let trimmedID = spotifyID.trimmingCharacters(in: .whitespacesAndNewlines)
        var identifier: String?
        if !trimmedID.isEmpty {
            guard let valid = LocalTrackOverrides.validSpotifyID(trimmedID) else {
                errorText = "local_files_spotify_id_invalid".localized
                return
            }
            identifier = valid
        }

        let override = LocalTrackOverride(
            title: trimmed(title),
            artist: trimmed(artist),
            spotifyTrackID: identifier
        )
        LocalTrackOverrides.set(override, for: path)
        errorText = nil
        reloadListing()
        load(path: path)
    }

    private func trimmed(_ value: String) -> String? {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private func fileName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private func displayName(for file: LocalAudioLibrary.Entry) -> String {
        let matched = overridesByFile[file.path]
        let title = matched?.title ?? file.fileName
        guard let artist = matched?.artist else { return title }
        return "\(artist) – \(title)"
    }
}
