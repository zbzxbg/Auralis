import Foundation

/// Which sources supplied the layers shown for a mixed-source result.
///
/// `romanizationSource` / `translationSource` are set only when that layer was adopted from a
/// donor. The base flags distinguish the base source's own official layers from the local
/// romanization / on-device translation fallbacks when the credit text is built.
struct LyricsCrossSourceProvenance: Equatable {
    let lyricsSource: String
    let baseCanRomanize: Bool
    let baseHadRomanization: Bool
    let baseHadTranslation: Bool
    let romanizationSource: String?
    let translationSource: String?
}

/// Experimental cross-source enrichment.
///
/// The lyrics, timing and word-level structure always stay with the base source (A). After A is
/// stored, other sources are asked only for missing whole-line official romanization (B) or a
/// missing whole-line translation (C). A donor is used only when its normalized lyric lines match
/// A one-to-one in the same order. Donor timing and word-level romanization groups are never
/// copied, and nothing is merged per line.
///
/// Enrichment runs after the base lyrics are already displayed and bumps `currentLyricsVersion`
/// when it lands. The native Spotify payload is built before enrichment and keeps the base data;
/// the self-drawn lyrics layers read `currentLyricsDto` and pick up the added layers.
enum LyricsCrossSource {

    // 串行：仓库持有 NSCache / 令牌刷新状态，不保证可被多首曲目同时调用。
    // 切歌后旧任务在下一次唤醒时看到令牌失效即退出，新曲目最多多等一个在途请求。
    private static let queue = DispatchQueue(
        label: "auralis.lyrics.cross-source",
        qos: .utility
    )
    private static let fetchQueue = DispatchQueue(
        label: "auralis.lyrics.cross-source.fetch",
        qos: .utility,
        attributes: .concurrent
    )
    private static let stateLock = NSLock()
    private static var activeToken = UUID()

    private final class FetchBox {
        var dto: LyricsDto?
    }

    private struct AdoptedRomanization {
        let lines: [String]
        let source: LyricsSource
        let languageCode: String?
    }

    private struct AdoptedTranslation {
        let translation: LyricsTranslationDto
        let source: LyricsSource
    }

    /// Called after the base lyrics have been stored. Returns true when the on-device translation
    /// pass must wait for this coordinator; the coordinator starts it itself if no official
    /// translation is adopted.
    @discardableResult
    static func considerAfterLoad(source: LyricsSource, query: LyricsSearchQuery) -> Bool {
        guard UserDefaults.experimentsOptions.lyricsCrossSource else { return false }
        guard let base = currentLyricsDto, !base.lines.isEmpty, !base.isInstrumental else { return false }
        switch source {
        case .imported, .appleMusicOfficialTtml, .notReplaced, .autoSelect:
            return false
        default:
            break
        }

        let wantsRomanization = lacksOfficialRomanization(base)
        let wantsTranslation = !NgzhwmSettingsViewModel.isHideLyricsTranslationEnabled
            && lacksTranslation(base)
        guard wantsRomanization || wantsTranslation else { return false }

        let donors = donorSources(
            excluding: source,
            trackId: query.spotifyTrackId,
            wantsRomanization: wantsRomanization,
            wantsTranslation: wantsTranslation
        )
        guard !donors.isEmpty else { return false }

        let token = beginToken()
        let trackId = currentLyricsDtoTrackId
        let baseLines = base.lines.map(\.content)
        let options = UserDefaults.lyricsOptions
        let wantedParts = [
            wantsRomanization ? "romanization" : nil,
            wantsTranslation ? "translation" : nil
        ].compactMap { $0 }.joined(separator: "+")
        writeDebugLog(
            "[CrossSource] enabled — base \(source.description) has \(baseLines.count) line(s),"
                + " looking for missing \(wantedParts) in [\(donors.map(\.description).joined(separator: ", "))]"
        )

        queue.async {
            run(
                token: token,
                trackId: trackId,
                baseSource: source,
                baseLines: baseLines,
                wantsRomanization: wantsRomanization,
                wantsTranslation: wantsTranslation,
                donors: donors,
                query: query,
                options: options
            )
        }

        return wantsTranslation && donors.contains(where: canSupplyTranslation)
    }

    /// Invalidates any in-flight enrichment when the lyrics layer is cleared or replaced.
    static func cancel() {
        _ = beginToken()
    }

    // MARK: - Donor selection

    private static func canSupplyRomanization(_ source: LyricsSource) -> Bool {
        switch source {
        case .netease, .qqMusic, .kugou, .musixmatch, .amllTtml, .spicy:
            return true
        default:
            return false
        }
    }

    private static func canSupplyTranslation(_ source: LyricsSource) -> Bool {
        switch source {
        case .netease, .qqMusic, .kugou, .musixmatch, .amllTtml, .spicy:
            return true
        default:
            return false
        }
    }

    private static func donorSources(
        excluding base: LyricsSource,
        trackId: String,
        wantsRomanization: Bool,
        wantsTranslation: Bool
    ) -> [LyricsSource] {
        let ordered = LyricsSongSourceExclusions.resolvedChain(LyricsSourceOrder.current, trackId: trackId)
        return ordered.filter { source in
            guard source != base else { return false }
            let canRomanize = wantsRomanization && canSupplyRomanization(source)
            let canTranslate = wantsTranslation && canSupplyTranslation(source)
            return canRomanize || canTranslate
        }
    }

    private static func skipReason(_ source: LyricsSource) -> String? {
        if source == .spicy, !UserDefaults.hasSpicyLyricsApiKey { return "no client key" }
        if LyricsSourceCooldown.isCoolingDown(source) { return "rate-limit cooldown" }
        return nil
    }

    // MARK: - Worker

    private static func run(
        token: UUID,
        trackId: String,
        baseSource: LyricsSource,
        baseLines: [String],
        wantsRomanization: Bool,
        wantsTranslation: Bool,
        donors: [LyricsSource],
        query: LyricsSearchQuery,
        options: LyricsOptions
    ) {
        var adoptedRomanization: AdoptedRomanization?
        var adoptedTranslation: AdoptedTranslation?

        for source in donors {
            if !needsMore(
                wantsRomanization: wantsRomanization,
                wantsTranslation: wantsTranslation,
                adoptedRomanization: adoptedRomanization != nil,
                adoptedTranslation: adoptedTranslation != nil
            ) {
                break
            }
            guard isActive(token) else { return }
            guard UserDefaults.experimentsOptions.lyricsCrossSource else {
                writeDetailedLog("[CrossSource] disabled while running — stopping donor lookups")
                break
            }
            if let reason = skipReason(source) {
                writeDetailedLog("[CrossSource] skipped \(source.description): \(reason)")
                continue
            }

            let budget = LyricsAutoSelect.timeout(for: source)
            guard let fetched = fetch(source, query: query, options: options, budget: budget) else {
                writeDetailedLog("[CrossSource] \(source.description) gave no usable lyrics")
                continue
            }
            guard isActive(token) else { return }

            let donor = preparedDonor(fetched, query: query)
            let donorLines = donor.lines.map(\.content)
            guard LyricsCrossSourceAlignment.isAligned(base: baseLines, donor: donorLines) else {
                writeDetailedLog(
                    "[CrossSource] rejected \(source.description): \(donorLines.count) line(s)"
                        + " vs base \(baseLines.count) — not strictly aligned after normalization"
                )
                continue
            }

            var adopted: [String] = []
            if wantsRomanization, adoptedRomanization == nil {
                let lines = donor.officialRomanizedLines
                if lines.count == donor.lines.count, containsVisibleLine(lines) {
                    adoptedRomanization = AdoptedRomanization(
                        lines: lines,
                        source: source,
                        languageCode: donor.languageCode
                    )
                    adopted.append("romanization \(visibleCount(lines))/\(lines.count)")
                }
            }
            if wantsTranslation, adoptedTranslation == nil, let translation = donor.translation {
                if translation.lines.count == donor.lines.count, containsVisibleLine(translation.lines) {
                    adoptedTranslation = AdoptedTranslation(translation: translation, source: source)
                    adopted.append("translation \(visibleCount(translation.lines))/\(translation.lines.count)")
                }
            }
            if adopted.isEmpty {
                writeDetailedLog(
                    "[CrossSource] \(source.description) is aligned but carries no missing layer"
                )
            } else {
                writeDebugLog(
                    "[CrossSource] adopted \(adopted.joined(separator: ", ")) from \(source.description)"
                        + " — \(donorLines.count) line(s) match base"
                )
            }
        }

        apply(
            token: token,
            trackId: trackId,
            baseSource: baseSource,
            wantsTranslation: wantsTranslation,
            adoptedRomanization: adoptedRomanization,
            adoptedTranslation: adoptedTranslation
        )
    }

    private static func needsMore(
        wantsRomanization: Bool,
        wantsTranslation: Bool,
        adoptedRomanization: Bool,
        adoptedTranslation: Bool
    ) -> Bool {
        (wantsRomanization && !adoptedRomanization) || (wantsTranslation && !adoptedTranslation)
    }

    private static func preparedDonor(_ dto: LyricsDto, query: LyricsSearchQuery) -> LyricsDto {
        let withoutHeader = dto.droppingTitleArtistHeader(
            titleCandidates: [query.title] + query.titleVariants,
            artists: query.allArtistNames
        )
        return withoutHeader.droppingBlankLinesForDisplay()
    }

    private static func fetch(
        _ source: LyricsSource,
        query: LyricsSearchQuery,
        options: LyricsOptions,
        budget: TimeInterval
    ) -> LyricsDto? {
        guard budget > 0 else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        let box = FetchBox()
        fetchQueue.async {
            box.dto = try? lyricsRepository(for: source).getLyrics(query, options: options)
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + budget) == .timedOut {
            writeDetailedLog("[CrossSource] \(source.description) timed out after \(budget)s")
            return nil
        }
        return box.dto
    }

    // MARK: - Apply

    private static func apply(
        token: UUID,
        trackId: String,
        baseSource: LyricsSource,
        wantsTranslation: Bool,
        adoptedRomanization: AdoptedRomanization?,
        adoptedTranslation: AdoptedTranslation?
    ) {
        onMainThreadSync {
            guard isActive(token) else { return }
            guard var dto = currentLyricsDto, currentLyricsDtoTrackId == trackId else { return }
            let enabled = UserDefaults.experimentsOptions.lyricsCrossSource
            var changed = false
            let hadBaseRomanization = !lacksOfficialRomanization(dto)
            let hadBaseTranslation = !lacksTranslation(dto)
            let baseCanRomanize = dto.romanization == .canBeRomanized
            var adoptedRomanizationNow = false
            var adoptedTranslationNow = false

            if enabled, let adoptedRomanization, !hadBaseRomanization {
                dto.officialRomanizedLines = adoptedRomanization.lines
                if dto.languageCode == nil, let code = adoptedRomanization.languageCode, !code.isEmpty {
                    dto.languageCode = code
                }
                changed = true
                adoptedRomanizationNow = true
                writeDebugLog(
                    "[CrossSource] applied official romanization from \(adoptedRomanization.source.description)"
                        + " (\(visibleCount(adoptedRomanization.lines))/\(dto.lines.count) line(s))"
                )
            }
            if enabled, let adoptedTranslation, !hadBaseTranslation {
                dto.translation = adoptedTranslation.translation
                changed = true
                adoptedTranslationNow = true
                writeDebugLog(
                    "[CrossSource] applied translation from \(adoptedTranslation.source.description)"
                        + " (\(visibleCount(adoptedTranslation.translation.lines))/\(dto.lines.count) line(s))"
                )
            }
            if changed {
                if adoptedRomanizationNow || adoptedTranslationNow {
                    let mixedProvider = "lyrics_cross_source_mixed_provider".localized
                    currentLyricsCrossSourceProvenance = LyricsCrossSourceProvenance(
                        lyricsSource: baseSource.description,
                        baseCanRomanize: baseCanRomanize,
                        baseHadRomanization: hadBaseRomanization,
                        baseHadTranslation: hadBaseTranslation,
                        romanizationSource: adoptedRomanizationNow
                            ? adoptedRomanization?.source.description
                            : nil,
                        translationSource: adoptedTranslationNow
                            ? adoptedTranslation?.source.description
                            : nil
                    )
                    dto.providerName = mixedProvider
                    dto.providerCredit = mixedProvider
                    dto.providerURL = nil
                    dto.providerContributors = []
                    currentLyricsProvider = mixedProvider
                    currentLyricsProviderURL = nil
                    currentLyricsContributors = []
                    writeDebugLog(
                        "[CrossSource] provider label switched to \(mixedProvider)"
                            + " — base=\(baseSource.description)"
                            + ", romanization donor=\(adoptedRomanizationNow ? (adoptedRomanization?.source.description ?? "none") : "none")"
                            + ", translation donor=\(adoptedTranslationNow ? (adoptedTranslation?.source.description ?? "none") : "none")"
                    )
                }
                currentLyricsDto = dto
                currentLyricsVersion += 1
            }

            // No aligned official translation was adopted: resume the normal on-device pass.
            if wantsTranslation, lacksTranslation(dto) {
                writeDetailedLog("[CrossSource] no official translation adopted — continuing normal translation pass")
                LyricsAutoTranslation.considerAfterLoad()
            }
        }
    }

    // MARK: - State probes

    private static func lacksOfficialRomanization(_ dto: LyricsDto) -> Bool {
        guard dto.romanization == .canBeRomanized else { return false }
        guard dto.officialRomanizedLines.count == dto.lines.count else { return true }
        return !containsVisibleLine(dto.officialRomanizedLines)
    }

    private static func lacksTranslation(_ dto: LyricsDto) -> Bool {
        guard let translation = dto.translation else { return true }
        return !containsVisibleLine(translation.lines)
    }

    private static func containsVisibleLine(_ lines: [String]) -> Bool {
        lines.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func visibleCount(_ lines: [String]) -> Int {
        lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    // MARK: - Token

    private static func beginToken() -> UUID {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeToken = UUID()
        return activeToken
    }

    private static func isActive(_ token: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeToken == token
    }
}
