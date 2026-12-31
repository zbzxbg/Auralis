import SwiftUI
import UIKit

/// 「律动与节拍触感」页：两件事共用一条**只读**的音频特征通道（`AudioReactiveEngine`）。
///
/// · **律动**：封面跟着低频起伏，模糊底图跟着动；
/// · **节拍触感**：kick / snare 瞬态变成轻触（`MusicHaptics`，走 Taptic Engine）。
///
/// 两者都不改音频样本 —— 改样本的是「音频效果」页。开关当场起停，不必重启 Spotify；
/// 如果打开时已经有歌在播，要暂停再播一次那条 tap 才会挂上（页脚各自写清楚）。
///
/// 每一组的**二级选项**（节拍触感的强度与「试一下」）只在它自己的主开关打开时出现 ——
/// 关着的功能不在设置里占一行用不到的选项。
struct AuralisAudioReactiveSettingsView: View {

    /// 本页拥有的键（写属性名即可 —— 本仓库的键名与属性名同名）。
    private static let ownedKeys = [
        "coverPulseEnabled",
        "musicHapticsEnabled",
        "musicHapticsStrength",
        "musicHapticsStrengthPercent",
        "musicHapticsFollows",
    ]

    @State private var coverPulse = UserDefaults.coverPulseEnabled
    @State private var musicHaptics = UserDefaults.musicHapticsEnabled
    @State private var musicHapticsStrengthPercent = Double(UserDefaults.musicHapticsStrengthPercent)
    @State private var musicHapticsFollows = UserDefaults.musicHapticsFollows

    var body: some View {
        List {
            // ── 律动
            Section(
                header: Text("audio_rhythm_section".localized),
                footer: Text("cover_pulse_description".localized)
            ) {
                Toggle("cover_pulse".localized, isOn: $coverPulse)
                    .onChange(of: coverPulse) { value in
                        UserDefaults.coverPulseEnabled = value
                        // 当场起 / 停那条 30Hz 通道（hook 的安装也是这里发起的）。
                        AudioReactiveEngine.shared.refresh()
                    }
            }

            // ── 节拍触感
            Section(footer: Text("music_haptics_description".localized)) {
                Toggle("music_haptics".localized, isOn: $musicHaptics)
                    .onChange(of: musicHaptics) { value in
                        UserDefaults.musicHapticsEnabled = value
                        AudioReactiveEngine.shared.refresh()
                    }

                // 强度与「试一下」只在节拍触感开着时出现：关着的功能不该留一屏用不到的选项。
                // `musicHaptics` 是本页的 `@State`，跟着上面那个 `Toggle` 一起变，所以这一组
                // 拨开关的当场就长出来 / 收起来（列表上挂了 `.animation`）。
                if musicHaptics {
                    Text("music_haptics_follows".localized)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Picker("music_haptics_follows".localized, selection: $musicHapticsFollows) {
                        Text("music_haptics_follows_all".localized).tag(0)
                        Text("music_haptics_follows_beat".localized).tag(1)
                        Text("music_haptics_follows_bass".localized).tag(2)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: musicHapticsFollows) { value in
                        UserDefaults.musicHapticsFollows = value
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("music_haptics_strength".localized)
                            Spacer()
                            Text(verbatim: "\(Int(musicHapticsStrengthPercent.rounded()))%")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $musicHapticsStrengthPercent, in: 20...200, step: 10)
                            .onChange(of: musicHapticsStrengthPercent) { value in
                                UserDefaults.musicHapticsStrengthPercent = Int(value.rounded())
                            }
                    }

                    // 「试一下」用的是同一个引擎与同一档强度 ——
                    // 能当场分辨"引擎没反应"和"设置没生效"。
                    Button {
                        MusicHaptics.testTap()
                    } label: {
                        Label("music_haptics_test".localized, systemImage: "hand.tap")
                    }
                }
            }

            SettingsResetSection(
                keys: Self.ownedKeys,
                afterReset: {
                    refreshShadowFromDefaults()
                    AudioReactiveEngine.shared.refresh()
                }
            )
        }
        // inset-grouped（胶囊卡片）—— 与设置里其它页一致。
        .listStyle(InsetGroupedListStyle())
        // 主开关拨动时那组选项"长出来/收起来"要有个过渡，否则它是一次跳变。
        .animation(.default, value: musicHaptics)
        .onAppear {
            refreshShadowFromDefaults()
            AudioReactiveEngine.shared.refresh()
        }
    }

    /// 本页的影子值读回来（备份导入 / 重置 / 重新进页面时用）。
    private func refreshShadowFromDefaults() {
        coverPulse = UserDefaults.coverPulseEnabled
        musicHaptics = UserDefaults.musicHapticsEnabled
        musicHapticsStrengthPercent = Double(UserDefaults.musicHapticsStrengthPercent)
        musicHapticsFollows = UserDefaults.musicHapticsFollows
    }
}
