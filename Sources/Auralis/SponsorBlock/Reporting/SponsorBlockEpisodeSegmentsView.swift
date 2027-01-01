import SwiftUI

/// 「这一集的段落」页：以 formSheet 呈现。
///
/// 页面本身已经是弹窗，所以分类选择不再从最上层 VC 另弹一层 action sheet ——
/// 那是"弹窗里再弹弹窗"；改用行内的 `Menu`，菜单就长在那一行的标签键上。
struct SponsorBlockEpisodeSegmentsView: View {
    @Environment(\.presentationMode) private var presentationMode

    let episodeID: String
    @State private var segments: [SponsorBlockSegment] = []
    @State private var hiddenUUIDs: Set<String> = Set(SponsorBlockHiddenStore.all())
    @State private var votedMap: [String: SponsorBlockVotedStore.Direction] = SponsorBlockVotedStore.all()
    @State private var voteStatus: [String: String] = [:]

    var body: some View {
        NavigationView {
            ZStack {
                Color(UIColor.systemBackground).ignoresSafeArea()
                List {
                Section(
                    header: Text("sb_segments_header".localizeWithFormat(episodeID, segments.count)),
                    footer: segments.isEmpty ? nil : Text("sb_segments_footer".localized)
                ) {
                    if segments.isEmpty {
                        Text("sb_segments_empty".localized)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(segments, id: \.uuid) { seg in
                            row(seg)
                        }
                    }
                }

                Section {
                    Color.clear
                        .frame(height: 90)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationBarTitle("sb_segments_title".localized, displayMode: .inline)
            .navigationBarItems(trailing: Button("Done".uiKitLocalized) {
                presentationMode.wrappedValue.dismiss()
            })
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: SponsorBlockSkipper.segmentsChangedNotification)) { _ in
                reload()
            }
            .onReceive(NotificationCenter.default.publisher(for: SponsorBlockHiddenStore.changedNotification)) { _ in
                hiddenUUIDs = Set(SponsorBlockHiddenStore.all())
            }
            .onReceive(NotificationCenter.default.publisher(for: SponsorBlockVotedStore.changedNotification)) { _ in
                votedMap = SponsorBlockVotedStore.all()
            }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func row(_ seg: SponsorBlockSegment) -> some View {
        let isHidden = hiddenUUIDs.contains(seg.uuid)
        let isLocal  = SponsorBlockLocalSegment.isLocalUUID(seg.uuid)
        let voted    = votedMap[seg.uuid]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hex: UserDefaults.sponsorBlockOptions.color(for: seg.category)))
                    .frame(width: 10, height: 10)
                Text(SponsorBlockFormatters.categoryName(seg.category))
                    .font(.subheadline.weight(.semibold))
                if isLocal {
                    badge(text: "sb_badge_mine".localized, color: .accentColor)
                }
                if let voted {
                    badge(text: voted == .up ? "sb_badge_upvoted".localized : "sb_badge_downvoted".localized,
                          color: voted == .up ? .green : .red)
                }
                if isHidden {
                    badge(text: "sb_badge_hidden".localized, color: .orange)
                }
                Spacer()
                if let status = voteStatus[seg.uuid] {
                    Text(verbatim: status)
                        .font(.caption2)
                        .foregroundColor(.green)
                }
            }
            Text(verbatim: "\(SponsorBlockFormatters.time(seg.start)) → \(SponsorBlockFormatters.time(seg.end))  ·  \(Int(seg.duration))s")
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.secondary)
            HStack(spacing: 10) {
                iconButton(systemImage: "hand.thumbsup.fill",   tint: .green, highlighted: voted == .up, disabled: isLocal) {
                    vote(uuid: seg.uuid, type: voted == .up ? .undo : .up)
                }
                iconButton(systemImage: "hand.thumbsdown.fill", tint: .red,   highlighted: voted == .down, disabled: isLocal) {
                    vote(uuid: seg.uuid, type: voted == .down ? .undo : .down)
                }
                // 分类改在这颗标签键的行内菜单里选，不再另弹一层 action sheet。
                Menu {
                    ForEach(
                        SponsorBlockOptions.allCategoryOrder.filter { $0 != seg.category },
                        id: \.self
                    ) { key in
                        Button(SponsorBlockFormatters.categoryName(key)) {
                            sendCategoryVote(seg, category: key)
                        }
                    }
                } label: {
                    Image(systemName: "tag.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(isLocal ? .secondary : .blue)
                        .frame(width: 36, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isLocal ? Color.secondary.opacity(0.10)
                                              : Color.blue.opacity(0.15))
                        )
                }
                .accessibilityLabel(Text("sb_change_category".localized))
                .disabled(isLocal)
                Spacer()
                Button(action: {
                    if isHidden {
                        SponsorBlockHiddenStore.remove(seg.uuid)
                    } else {
                        SponsorBlockHiddenStore.add(seg.uuid)
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: isHidden ? "eye.fill" : "eye.slash.fill")
                        Text(isHidden ? "sb_unhide".localized : "sb_hide".localized)
                            .font(.footnote.weight(.medium))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15)))
                }
                .buttonStyle(PlainButtonStyle())
            }
            if isLocal {
                Text("sb_local_voting_note".localized)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { jumpTo(seg) }
    }

    private func badge(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundColor(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.15)))
    }

    private func jumpTo(_ seg: SponsorBlockSegment) {
        let snap = SponsorBlockSkipper.shared.currentPlayhead()
        guard snap.episodeID == episodeID else {
            SponsorBlockToast.shared.show("sb_jump_other_episode".localized)
            return
        }
        let ok = SponsorBlockSkipper.shared.seekTo(seconds: seg.start)
        if ok {
            SponsorBlockToast.shared.show("sb_jump_done".localizeWithFormat(SponsorBlockFormatters.shortTime(seg.start)))
        } else {
            SponsorBlockToast.shared.show("sb_jump_no_player".localized)
        }
    }

    private func iconButton(systemImage: String, tint: Color, highlighted: Bool, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(disabled ? .secondary : (highlighted ? .white : tint))
                .frame(width: 36, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(disabled ? Color.secondary.opacity(0.10)
                                       : (highlighted ? tint : tint.opacity(0.15)))
                )
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
    }

    private func vote(uuid: String, type: SponsorBlockVote) {
        let sending = "sb_status_sending".localized
        voteStatus[uuid] = sending
        SponsorBlockReporter.vote(uuid: uuid, type: type) { result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    SponsorBlockVotedStore.record(uuid: uuid, vote: type)
                    voteStatus[uuid] = {
                        switch type {
                        case .up:   return "sb_status_upvoted".localized
                        case .down: return "sb_status_downvoted".localized
                        case .undo: return "sb_status_vote_cleared".localized
                        }
                    }()
                case .failure(let err):
                    voteStatus[uuid] = "sb_status_failed".localizeWithFormat(err.localizedDescription)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if voteStatus[uuid] != sending { voteStatus.removeValue(forKey: uuid) }
                }
            }
        }
    }

    /// 分类投票：状态就地显示在那一行里，不再弹任何东西。
    private func sendCategoryVote(_ seg: SponsorBlockSegment, category: String) {
        voteStatus[seg.uuid] = "sb_status_sending".localized
        SponsorBlockReporter.categoryVote(uuid: seg.uuid, category: category) { result in
            DispatchQueue.main.async {
                switch result {
                case .success: voteStatus[seg.uuid] = "sb_status_category_sent".localized
                case .failure(let err):
                    voteStatus[seg.uuid] = "sb_status_failed".localizeWithFormat(err.localizedDescription)
                }
            }
        }
    }

    private func reload() {
        let snap = SponsorBlockSkipper.shared.snapshot()
        segments = snap.segments.sorted { $0.start < $1.start }
        hiddenUUIDs = Set(SponsorBlockHiddenStore.all())
    }
}
