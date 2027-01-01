import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「音频效果」页：插入在 Spotify 音源单元与输出单元之间的那条链。
///
/// 一节一件事：总开关（含安装状态）/ 前置增益 / 架式 / 十段 EQ / 压缩器 / 交叉馈送 / 预设。
/// 压缩器有独立开关，交叉馈送的 0 档即直通，所以两者都不再另设一颗总开关 —— 多一颗开关
/// 只会多一种"开了没反应"的解释。
///
/// 与「律动与节拍触感」的分工：那一页只**读**解码后的 PCM，不改样本；这一页改样本。
/// 两页分开是因为它们管的东西不同，合并成一页会让"找 EQ"变成在长页里滚。
///
/// 分工的第二层放在同一页里：总开关关着时整页只剩「总开关 + 安装状态」，其余每一节都是它的
/// 二级选项；图形 EQ 关着时，只有它自己的开关，曲线与「摊平」收起来。
struct AuralisAudioEffectsSettingsView: View {

    /// 本页拥有的键（写属性名即可 —— 本仓库的键名与属性名同名）。
    private static let ownedKeys = [
        "dspEnabled",
        "dspPreampDb",
        "dspBandGainsDb",
        "dspPreset",
        "dspLowShelfDb",
        "dspHighShelfDb",
        "dspCompanderAmount",
        "dspCompanderSpeed",
        "dspCrossfeedLevel",
        "dspBalance",
        "dspDeviceProfilesEnabled",
        "dspDeviceProfiles",
        "dspAutoEqText",
        "dspAutoEqName",
        "dspGraphicEQEnabled",
        "dspGraphicEQGains",
        "dspImpulseEnabled",
        "dspImpulseName",
        "dspImpulseMix",
        "dspImpulseMode",
        "dspGraphicEQText",
        "dspUserPresets",
        "dspCompanderEnabled",
        "dspMultibandEnabled",
        "dspMultibandGains",
        "dspMultibandTime",
        "dspWideningEnabled",
        "dspWideningLevel",
        "dspBassBoostEnabled",
        "dspBassBoostGainDb",
        "dspReverbEnabled",
        "dspReverbPreset",
        "dspReverbAmount",
        "dspTubeEnabled",
        "dspTubeDriveDb",
        "dspPostGainDb",
        "dspLimiterEnabled",
        "dspLimiterThresholdDb",
        "dspLimiterReleaseMs",
    ]

    /// 「自己调过」不是 `AudioDSPPreset` 的档位，但选择器要能显示它。
    private static let customPreset = "custom"

    /// 本页同一时刻只开一张弹窗：三处入口共用一个 `item` 驱动，不在同一个视图上叠多张
    /// `.sheet`（叠着挂既会互相顶掉，也会出现"弹窗里再弹一张"）。
    private enum ActiveSheet: String, Identifiable {
        case headphoneLibrary
        case autoEqEditor
        case savePreset

        var id: String { rawValue }
    }

    @State private var enabled = UserDefaults.dspEnabled
    @State private var preamp = UserDefaults.dspPreampDb
    @State private var gains = UserDefaults.dspBandGainsDb
    @State private var preset = UserDefaults.dspPreset
    @State private var lowShelf = UserDefaults.dspLowShelfDb
    @State private var highShelf = UserDefaults.dspHighShelfDb
    @State private var compander = UserDefaults.dspCompanderAmount
    @State private var companderSpeed = UserDefaults.dspCompanderSpeed
    @State private var crossfeed = UserDefaults.dspCrossfeedLevel
    @State private var balance = UserDefaults.dspBalance
    @State private var perDevice = UserDefaults.dspDeviceProfilesEnabled
    @State private var insertActive = AudioDSP.isInsertActive
    @State private var autoEqName = UserDefaults.dspAutoEqName
    @State private var autoEqFailed = false
    @State private var activeSheet: ActiveSheet?
    @State private var autoEqDraft = ""
    @State private var autoEqEditorFailed = false
    @State private var graphicEQEnabled = UserDefaults.dspGraphicEQEnabled
    @State private var graphicEQGains = UserDefaults.dspGraphicEQGains
    @State private var impulseEnabled = UserDefaults.dspImpulseEnabled
    @State private var impulseName = UserDefaults.dspImpulseName
    @State private var impulseMix = UserDefaults.dspImpulseMix
    @State private var impulseFailed = false
    @State private var companderEnabled = UserDefaults.dspCompanderEnabled
    @State private var multibandEnabled = UserDefaults.dspMultibandEnabled
    @State private var multibandGains = UserDefaults.dspMultibandGains
    @State private var multibandTime = UserDefaults.dspMultibandTime
    @State private var wideningEnabled = UserDefaults.dspWideningEnabled
    @State private var wideningLevel = UserDefaults.dspWideningLevel
    @State private var bassBoostEnabled = UserDefaults.dspBassBoostEnabled
    @State private var bassBoostGain = UserDefaults.dspBassBoostGainDb
    @State private var reverbEnabled = UserDefaults.dspReverbEnabled
    @State private var reverbPreset = UserDefaults.dspReverbPreset
    @State private var reverbAmount = UserDefaults.dspReverbAmount
    @State private var tubeEnabled = UserDefaults.dspTubeEnabled
    @State private var tubeDrive = UserDefaults.dspTubeDriveDb
    @State private var postGain = UserDefaults.dspPostGainDb
    @State private var limiterEnabled = UserDefaults.dspLimiterEnabled
    @State private var limiterThreshold = UserDefaults.dspLimiterThresholdDb
    @State private var limiterRelease = UserDefaults.dspLimiterReleaseMs
    @State private var impulseMode = UserDefaults.dspImpulseMode
    @State private var graphicEQText = UserDefaults.dspGraphicEQText ?? ""
    @State private var userPresets: [String] = AudioDSPPresetLibrary.userPresetNames()
    @State private var presetNameDraft = ""
    @State private var presetNameError = false

    var body: some View {
        List {
            Section(
                header: Text("audio_effects_title".localized),
                footer: Text("audio_effects_description".localized)
            ) {
                Toggle("audio_effects_enabled".localized, isOn: $enabled)
                    .onChange(of: enabled) { value in
                        UserDefaults.dspEnabled = value
                        AudioDSP.syncWithSettings()
                        insertActive = AudioDSP.isInsertActive
                    }

                audioInsertStatusRow
            }

            // 主开关关着时，本页只剩总开关与安装状态：下面的滑杆、EQ、预设都是它的二级选项 ——
            // 关着的功能不在设置里占一屏用不到的控件。`enabled` 是本页的 `@State`，
            // 拨开关当场长出来 / 收起来（列表上挂了 `.animation`）。
            if enabled {
                Section(header: Text("audio_effects_preamp".localized)) {
                    HStack(spacing: 10) {
                        Slider(value: $preamp, in: -12...6, step: 0.5)
                            .onChange(of: preamp) { value in
                                UserDefaults.dspPreampDb = value
                                AudioDSP.reloadParameters()
                            }
                        Text(verbatim: String(format: "%+.1f dB", preamp))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 58, alignment: .trailing)
                    }
                }

                // 架式放在十段之前：它是"整体往哪边偏"，十段是"具体哪个频点"，先粗后细。
                Section(
                    header: Text("audio_effects_shelves".localized),
                    footer: Text("audio_effects_shelves_description".localized)
                ) {
                    shelfRow(titleKey: "audio_effects_low_shelf", value: $lowShelf) { value in
                        UserDefaults.dspLowShelfDb = value
                        AudioDSP.reloadParameters()
                    }
                    shelfRow(titleKey: "audio_effects_high_shelf", value: $highShelf) { value in
                        UserDefaults.dspHighShelfDb = value
                        AudioDSP.reloadParameters()
                    }
                }

                Section(header: Text("audio_effects_equalizer".localized)) {
                    ForEach(Array(AudioDSPBands.frequencies.enumerated()), id: \.offset) { index, frequency in
                        bandRow(index: index, frequency: frequency)
                    }
                }

                Section(
                    header: Text("audio_effects_compander".localized),
                    footer: Text("audio_effects_compander_description".localized)
                ) {
                    Toggle("audio_effects_compander_enabled".localized, isOn: $companderEnabled)
                        .onChange(of: companderEnabled) { value in
                            UserDefaults.dspCompanderEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    HStack(spacing: 10) {
                        Slider(value: $compander, in: 0...1, step: 0.05)
                            .onChange(of: compander) { value in
                                UserDefaults.dspCompanderAmount = value
                                AudioDSP.reloadParameters()
                            }
                        Text(verbatim: "\(Int((compander * 100).rounded()))%")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 46, alignment: .trailing)
                    }

                    HStack(spacing: 10) {
                        Text("audio_effects_compander_speed".localized)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .leading)
                        Slider(value: $companderSpeed, in: 0...1, step: 0.05)
                            .onChange(of: companderSpeed) { value in
                                UserDefaults.dspCompanderSpeed = value
                                AudioDSP.reloadParameters()
                            }
                        Text(verbatim: speedLabel(companderSpeed))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                }

                Section(
                    header: Text("audio_effects_crossfeed".localized),
                    footer: Text("audio_effects_crossfeed_description".localized)
                ) {
                    Picker("audio_effects_crossfeed".localized, selection: $crossfeed) {
                        ForEach(0..<AudioDSPCrossfeed.levelCount, id: \.self) { level in
                            Text(AudioDSPCrossfeed.titleKey(for: level).localized).tag(level)
                        }
                    }
                    .onChange(of: crossfeed) { value in
                        UserDefaults.dspCrossfeedLevel = value
                        AudioDSP.reloadParameters()
                    }
                }

                Section(
                    header: Text("audio_effects_presets".localized),
                    footer: Text("audio_effects_presets_description".localized)
                ) {
                    Picker("audio_effects_presets".localized, selection: $preset) {
                        ForEach(AudioDSPPreset.allCases, id: \.self) { value in
                            Text(value.titleKey.localized).tag(value.rawValue)
                        }
                        if preset == Self.customPreset {
                            Text("audio_effects_preset_custom".localized).tag(Self.customPreset)
                        }
                    }
                    .onChange(of: preset) { value in
                        applyPreset(named: value)
                    }
                }

                Section(
                    header: Text("audio_effects_presets_library".localized),
                    footer: Text("audio_effects_presets_library_description".localized)
                ) {
                    ForEach(0..<AudioDSPPresetLibrary.builtInCount, id: \.self) { index in
                        Button {
                            AudioDSPPresetLibrary.applyBuiltIn(index)
                            AudioDSPAutoEq.applyStoredChain()
                            refreshShadowFromDefaults()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AudioDSPPresetLibrary.builtIns[index].titleKey.localized)
                                Text(AudioDSPPresetLibrary.builtIns[index].detailKey.localized)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                Section(header: Text("audio_effects_user_presets".localized)) {
                    ForEach(userPresets, id: \.self) { name in
                        HStack {
                            Button(name) {
                                AudioDSPPresetLibrary.load(name: name)
                                AudioDSPAutoEq.applyStoredChain()
                                refreshShadowFromDefaults()
                            }
                            Spacer()
                            Button(role: .destructive) {
                                AudioDSPPresetLibrary.delete(name: name)
                                userPresets = AudioDSPPresetLibrary.userPresetNames()
                            } label: {
                                Text("audio_effects_user_presets_delete".localized)
                            }
                        }
                    }
                    Button("audio_effects_user_presets_save".localized) {
                        presetNameDraft = ""
                        presetNameError = false
                        activeSheet = .savePreset
                    }
                }

                Section(header: Text("audio_effects_tone_preamp_post".localized)) {
                    HStack(spacing: 10) {
                        Text("audio_effects_post_gain".localized)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 88, alignment: .leading)
                        Slider(value: $postGain, in: -12...12, step: 0.5)
                            .onChange(of: postGain) { value in
                                UserDefaults.dspPostGainDb = value
                                AudioDSP.reloadParameters()
                            }
                        Text(verbatim: String(format: "%+.1f dB", postGain))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .trailing)
                    }
                }

                Section(
                    header: Text("audio_effects_autoeq".localized),
                    footer: Text("audio_effects_autoeq_footer".localized)
                ) {
                    if let autoEqName {
                        Text(verbatim: autoEqName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Button("audio_effects_autoeq_import".localized) {
                        AudioEffectsFilePickerPresenter.present(
                            contentTypes: [.plainText, .text],
                            title: "AutoEq",
                            onPick: { url in importAutoEq(from: url) },
                            onCancel: {},
                            onFailure: { _ in autoEqFailed = true }
                        )
                    }

                    Button("audio_effects_autoeq_library".localized) {
                        activeSheet = .headphoneLibrary
                    }

                    // AutoEq 的 ParametricEQ 是一小段纯文本：除了导入文件，也允许直接写/改。
                    // 两条入口最终走同一个解析器（`AudioDSPFilterChain.autoeq`）。
                    Button("audio_effects_autoeq_edit".localized) {
                        openAutoEqEditor()
                    }

                    if autoEqName != nil {
                        Button("audio_effects_autoeq_remove".localized, role: .destructive) {
                            AudioDSPAutoEq.removeProfile()
                            self.autoEqName = nil
                            autoEqFailed = false
                        }
                    }

                    if autoEqFailed {
                        Text("audio_effects_autoeq_error".localized)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section(
                    header: Text("audio_effects_impulse".localized),
                    footer: Text("audio_effects_impulse_footer".localized)
                ) {
                    Toggle("audio_effects_impulse_enabled".localized, isOn: $impulseEnabled)
                        .disabled(impulseName == nil)
                        .onChange(of: impulseEnabled) { value in
                            UserDefaults.dspImpulseEnabled = value
                            AudioDSP.reloadParameters()
                        }

                    if let impulseName {
                        Text(verbatim: impulseName)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 10) {
                            Text("audio_effects_impulse_mix".localized)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Slider(value: $impulseMix, in: 0...1, step: 0.05)
                                .onChange(of: impulseMix) { value in
                                    UserDefaults.dspImpulseMix = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: "\(Int((impulseMix * 100).rounded()))%")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }

                    Picker("audio_effects_impulse_mode".localized, selection: $impulseMode) {
                        ForEach(AudioDSPImpulseMode.allCases, id: \.rawValue) { mode in
                            Text(mode.titleKey.localized).tag(mode.rawValue)
                        }
                    }
                    .onChange(of: impulseMode) { value in
                        UserDefaults.dspImpulseMode = value
                        AudioDSP.reloadParameters()
                    }

                    Button("audio_effects_impulse_import".localized) {
                        AudioEffectsFilePickerPresenter.present(
                            contentTypes: [.wav],
                            title: "WAV",
                            onPick: { url in importImpulse(from: url) },
                            onCancel: {},
                            onFailure: { _ in impulseFailed = true }
                        )
                    }

                    if impulseName != nil {
                        Button("audio_effects_impulse_remove".localized, role: .destructive) {
                            AudioDSPImpulseLibrary.removeProfile()
                            self.impulseName = nil
                            impulseEnabled = false
                            impulseFailed = false
                        }
                    }

                    if impulseFailed {
                        Text("audio_effects_impulse_error".localized)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section(
                    header: Text("audio_effects_balance".localized),
                    footer: Text("audio_effects_balance_description".localized)
                ) {
                    HStack(spacing: 10) {
                        Text(verbatim: "L")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Slider(value: $balance, in: -1...1, step: 0.05)
                            .onChange(of: balance) { value in
                                UserDefaults.dspBalance = value
                                AudioDSP.reloadParameters()
                            }
                        Text(verbatim: "R")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(verbatim: balanceLabel(balance))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                Section(
                    header: Text("audio_effects_graphic_eq".localized),
                    footer: Text("audio_effects_graphic_eq_description".localized)
                ) {
                    Toggle("audio_effects_graphic_eq_enabled".localized, isOn: $graphicEQEnabled)
                        .onChange(of: graphicEQEnabled) { value in
                            UserDefaults.dspGraphicEQEnabled = value
                            AudioDSPAutoEq.applyStoredChain()
                        }

                    // 曲线与「摊平」只在图形 EQ 打开时出现：关着的时候拖它听不到任何变化，
                    // 留在页上只会被当成"调了没反应"。
                    if graphicEQEnabled {
                        AuralisGraphicEQCurveView(gains: $graphicEQGains)
                            .onChange(of: graphicEQGains) { value in
                                UserDefaults.dspGraphicEQGains = value
                                AudioDSPAutoEq.applyStoredChain()
                            }

                        if !AudioDSPGraphicEQ.isFlat(graphicEQGains) {
                            Button("audio_effects_graphic_eq_reset".localized) {
                                graphicEQGains = AudioDSPGraphicEQ.flat
                            }
                        }
                    }

                    TextField("audio_effects_graphic_eq_text_placeholder".localized, text: $graphicEQText)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: graphicEQText) { value in
                            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            UserDefaults.dspGraphicEQText = trimmed.isEmpty ? nil : value
                            AudioDSPAutoEq.applyStoredChain()
                        }
                }

                Section(
                    header: Text("audio_effects_multiband".localized),
                    footer: Text("audio_effects_multiband_description".localized)
                ) {
                    Toggle("audio_effects_multiband_enabled".localized, isOn: $multibandEnabled)
                        .onChange(of: multibandEnabled) { value in
                            UserDefaults.dspMultibandEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if multibandEnabled {
                        ForEach(0..<AudioDSPMultiband.bandCount, id: \.self) { index in
                            HStack(spacing: 10) {
                                Text(verbatim: AudioDSPBands.label(for: AudioDSPMultiband.frequencies[index]))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .frame(width: 56, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { multibandGains[index] },
                                        set: { value in
                                            multibandGains[index] = value
                                            UserDefaults.dspMultibandGains = multibandGains
                                            AudioDSP.reloadParameters()
                                        }
                                    ),
                                    in: -1...1,
                                    step: 0.05
                                )
                                Text(verbatim: String(format: "%+.2f", multibandGains[index]))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundColor(.secondary)
                                    .frame(width: 42, alignment: .trailing)
                            }
                        }
                        HStack(spacing: 10) {
                            Text("audio_effects_multiband_time".localized)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(width: 56, alignment: .leading)
                            Slider(value: $multibandTime, in: AudioDSPMultiband.timeRange.lowerBound...AudioDSPMultiband.timeRange.upperBound, step: 0.01)
                                .onChange(of: multibandTime) { value in
                                    UserDefaults.dspMultibandTime = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: String(format: "%.2f s", multibandTime))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 54, alignment: .trailing)
                        }
                    }
                }

                Section(
                    header: Text("audio_effects_widening".localized),
                    footer: Text("audio_effects_widening_description".localized)
                ) {
                    Toggle("audio_effects_widening_enabled".localized, isOn: $wideningEnabled)
                        .onChange(of: wideningEnabled) { value in
                            UserDefaults.dspWideningEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if wideningEnabled {
                        HStack(spacing: 10) {
                            Slider(value: $wideningLevel, in: AudioDSPWidening.minLevel...AudioDSPWidening.maxLevel, step: 1)
                                .onChange(of: wideningLevel) { value in
                                    UserDefaults.dspWideningLevel = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: "\(Int(wideningLevel))%")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                }

                Section(
                    header: Text("audio_effects_bass_boost".localized),
                    footer: Text("audio_effects_bass_boost_description".localized)
                ) {
                    Toggle("audio_effects_bass_boost_enabled".localized, isOn: $bassBoostEnabled)
                        .onChange(of: bassBoostEnabled) { value in
                            UserDefaults.dspBassBoostEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if bassBoostEnabled {
                        HStack(spacing: 10) {
                            Slider(value: $bassBoostGain, in: AudioDSPBassLift.minGainDb...AudioDSPBassLift.maxGainDb, step: 0.5)
                                .onChange(of: bassBoostGain) { value in
                                    UserDefaults.dspBassBoostGainDb = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: String(format: "+%.1f dB", bassBoostGain))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }

                Section(
                    header: Text("audio_effects_reverb".localized),
                    footer: Text("audio_effects_reverb_description".localized)
                ) {
                    Toggle("audio_effects_reverb_enabled".localized, isOn: $reverbEnabled)
                        .onChange(of: reverbEnabled) { value in
                            UserDefaults.dspReverbEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if reverbEnabled {
                        Picker("audio_effects_reverb_preset".localized, selection: $reverbPreset) {
                            ForEach(0..<AudioDSPReverb.presetCount, id: \.self) { index in
                                Text("audio_effects_reverb_preset_\(index)".localized).tag(index)
                            }
                        }
                        .onChange(of: reverbPreset) { value in
                            UserDefaults.dspReverbPreset = value
                            AudioDSP.reloadParameters()
                        }
                        HStack(spacing: 10) {
                            Text("audio_effects_reverb_amount".localized)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Slider(value: $reverbAmount, in: AudioDSPReverb.amountRange.lowerBound...AudioDSPReverb.amountRange.upperBound, step: 1)
                                .onChange(of: reverbAmount) { value in
                                    UserDefaults.dspReverbAmount = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: "\(Int(reverbAmount))%")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }

                Section(
                    header: Text("audio_effects_tube".localized),
                    footer: Text("audio_effects_tube_description".localized)
                ) {
                    Toggle("audio_effects_tube_enabled".localized, isOn: $tubeEnabled)
                        .onChange(of: tubeEnabled) { value in
                            UserDefaults.dspTubeEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if tubeEnabled {
                        HStack(spacing: 10) {
                            Slider(value: $tubeDrive, in: AudioDSPTube.driveRange.lowerBound...AudioDSPTube.driveRange.upperBound, step: 0.5)
                                .onChange(of: tubeDrive) { value in
                                    UserDefaults.dspTubeDriveDb = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: String(format: "%+.1f dB", tubeDrive))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }

                Section(
                    header: Text("audio_effects_limiter".localized),
                    footer: Text("audio_effects_limiter_description".localized)
                ) {
                    Toggle("audio_effects_limiter_enabled".localized, isOn: $limiterEnabled)
                        .onChange(of: limiterEnabled) { value in
                            UserDefaults.dspLimiterEnabled = value
                            AudioDSP.reloadParameters()
                        }
                    if limiterEnabled {
                        HStack(spacing: 10) {
                            Text("audio_effects_limiter_threshold".localized)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(width: 88, alignment: .leading)
                            Slider(value: $limiterThreshold, in: AudioDSPLimiter.thresholdRange.lowerBound...AudioDSPLimiter.thresholdRange.upperBound, step: 0.1)
                                .onChange(of: limiterThreshold) { value in
                                    UserDefaults.dspLimiterThresholdDb = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: String(format: "%.1f dB", limiterThreshold))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                        HStack(spacing: 10) {
                            Text("audio_effects_limiter_release".localized)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(width: 88, alignment: .leading)
                            Slider(value: $limiterRelease, in: AudioDSPLimiter.releaseRange.lowerBound...AudioDSPLimiter.releaseRange.upperBound, step: 5)
                                .onChange(of: limiterRelease) { value in
                                    UserDefaults.dspLimiterReleaseMs = value
                                    AudioDSP.reloadParameters()
                                }
                            Text(verbatim: "\(Int(limiterRelease)) ms")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }

                Section(footer: Text("audio_effects_per_device_description".localized)) {
                    Toggle("audio_effects_per_device".localized, isOn: $perDevice)
                        .onChange(of: perDevice) { value in
                            UserDefaults.dspDeviceProfilesEnabled = value
                            if value {
                                // 打开的那一刻把当前这套记到当前设备桶里，否则第一次换设备会"没有旧值可存"。
                                AudioDSPDeviceProfiles.storeCurrent(into: AudioDSPDeviceProfiles.activeBucket())
                            }
                        }
                }

            }

            SettingsResetSection(
                keys: Self.ownedKeys,
                afterReset: {
                    refreshShadowFromDefaults()
                    AudioDSP.syncWithSettings()
                    insertActive = AudioDSP.isInsertActive
                }
            )
        }
        // inset-grouped（胶囊卡片）—— 与设置里其它页一致。
        .listStyle(InsetGroupedListStyle())
        // 主开关 / 图形 EQ 各自的二级选项出现与收起都要有过渡，否则是一次跳变。
        .animation(.default, value: enabled)
        .animation(.default, value: graphicEQEnabled)
        .sheet(item: $activeSheet, onDismiss: {
            // 耳机库 / 编辑器里改过耳机校正时，回到本页要显示最新的名称与状态。
            autoEqName = UserDefaults.dspAutoEqName
            autoEqFailed = false
        }) { sheet in
            switch sheet {
            case .headphoneLibrary:
                AutoEqHeadphoneLibraryView()
            case .autoEqEditor:
                autoEqEditor
            case .savePreset:
                savePresetSheet
            }
        }
        .onAppear {
            // 备份导入 / 别处改过键时，显示与运行态都对齐一次。
            // 先同步再读影子：开启按设备记住时，同步会先把这台设备的设置装进来。
            AudioDSP.syncWithSettings()
            refreshShadowFromDefaults()
            insertActive = AudioDSP.isInsertActive
        }
        .onReceive(NotificationCenter.default.publisher(for: AudioDSPDeviceProfiles.didSwitchNotification)) { _ in
            // 换设备时链上的值已经被换掉，影子要跟着读回来，否则滑杆显示的是上一台设备。
            refreshShadowFromDefaults()
        }
    }

    /// 压缩器速度那格：直接显示换算出来的攻击/释放时间，比 0…100% 更好判断。
    private func speedLabel(_ value: Double) -> String {
        let attack = 3 * pow(6, 0.5 - value)
        let release = 120 * pow(4, 0.5 - value)
        return String(format: "%.0f/%.0f ms", attack, release)
    }

    /// 平衡滑杆右侧那格：居中显示 `C`，两侧显示百分比（`L 40%` / `R 25%`）。
    private func balanceLabel(_ value: Double) -> String {
        let magnitude = Int((abs(value) * 100).rounded())
        if magnitude < 1 { return "C" }
        return (value < 0 ? "L " : "R ") + "\(magnitude)%"
    }

    /// 编辑框里的初始内容：已装的那份原文；没有就放一条能被解析器接受的起点。
    private static let autoEqStarter = """
    Preamp: 0 dB
    Filter 1: ON PK Fc 1000 Hz Gain 0 dB Q 0.70
    """

    private var autoEqEditor: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("audio_effects_autoeq_editor_hint".localized)
                    .font(.footnote)
                    .foregroundColor(.secondary)

                TextEditor(text: $autoEqDraft)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(6)
                    .frame(minHeight: 240)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                    )

                if autoEqEditorFailed {
                    Text("audio_effects_autoeq_editor_error".localized)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }
            .padding()
            .navigationTitle("audio_effects_autoeq_editor_title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("audio_effects_autoeq_editor_cancel".localized) {
                        activeSheet = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("audio_effects_autoeq_editor_apply".localized) {
                        applyAutoEqDraft()
                    }
                }
            }
        }
    }

    /// 「保存预设」弹窗：只问一个名字；名称为空时就地提示，不静默失败。
    private var savePresetSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("audio_effects_user_presets_name_hint".localized)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                TextField("audio_effects_user_presets_name_placeholder".localized, text: $presetNameDraft)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                if presetNameError {
                    Text("audio_effects_user_presets_name_empty".localized)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("audio_effects_user_presets_save_title".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("audio_effects_autoeq_editor_cancel".localized) { activeSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("audio_effects_user_presets_save_confirm".localized) {
                        if AudioDSPPresetLibrary.save(name: presetNameDraft) {
                            userPresets = AudioDSPPresetLibrary.userPresetNames()
                            activeSheet = nil
                        } else {
                            presetNameError = true
                        }
                    }
                }
            }
        }
    }

    private func openAutoEqEditor() {
        autoEqDraft = UserDefaults.dspAutoEqText ?? Self.autoEqStarter
        autoEqEditorFailed = false
        activeSheet = .autoEqEditor
    }

    /// 手写/修改的文本走与文件导入完全相同的校验与存储；失败时留在编辑器里。
    private func applyAutoEqDraft() {
        let name = autoEqName ?? "audio_effects_autoeq_custom_name".localized
        let applied = AudioDSPAutoEq.importProfile(text: autoEqDraft, name: name)
        if applied {
            autoEqName = UserDefaults.dspAutoEqName
            autoEqFailed = false
            autoEqEditorFailed = false
            activeSheet = nil
            writeDebugLog("[AudioEffects] AutoEq custom parameters applied — \(autoEqDraft.count) chars")
        } else {
            autoEqEditorFailed = true
            writeDebugLog("[AudioEffects] AutoEq custom parameters rejected — \(autoEqDraft.count) chars")
        }
    }

    /// 读一份 AutoEq 文本（或任意 `.txt`）并接到链上；失败只留一行提示，不改现有档。
    ///
    /// 选择器用 `asCopy: true` 把 iCloud 占位符/外部文件先导出到 App 临时目录，所以这里
    /// 拿到的已经是可读副本；仍保留安全作用域的开合，兼容以后换来源。
    private func importAutoEq(from url: URL) {
        let name = url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url),
              let text = Self.autoEqText(from: data) else {
            autoEqFailed = true
            writeDebugLog("[AudioEffects] AutoEq import failed — could not read \(name)")
            return
        }
        let imported = AudioDSPAutoEq.importProfile(text: text, name: name)
        autoEqName = UserDefaults.dspAutoEqName
        autoEqFailed = !imported
        writeDebugLog(
            "[AudioEffects] AutoEq import \(imported ? "ok" : "rejected") — \(name), \(data.count) bytes"
        )
    }

    /// AutoEq 的 txt 是 UTF-8；也认带 BOM 的 UTF-16。UTF-16 的零字节必须按 UTF-16 解，
    /// 交给 UTF-8 会得到一串夹着 NUL 的字符，解析器只会报"没有滤波器"。
    private static func autoEqText(from data: Data) -> String? {
        let startsWithUTF16BOM = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if !startsWithUTF16BOM, let text = String(data: data, encoding: .utf8) {
            return text
        }
        if let text = String(data: data, encoding: .utf16) {
            return text
        }
        return String(data: data, encoding: .isoLatin1)
    }

    /// 读一份 `.wav` 脉冲响应并接到链上；失败只留一行提示，不动现有那一份。
    ///
    /// 导入成功就顺带打开开关：用户挑了文件之后最不希望看到的是"什么都没变"。
    private func importImpulse(from url: URL) {
        let name = url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url) else {
            impulseFailed = true
            writeDebugLog("[AudioEffects] WAV import failed — could not read \(name)")
            return
        }
        let imported = AudioDSPImpulseLibrary.importProfile(data: data, name: name)
        impulseName = UserDefaults.dspImpulseName
        impulseFailed = !imported
        if imported {
            UserDefaults.dspImpulseEnabled = true
            impulseEnabled = true
            if let impulse = AudioDSPImpulseLibrary.current {
                writeDebugLog(
                    "[AudioEffects] WAV import ok — \(name), \(data.count) bytes,"
                        + " \(Int(impulse.sampleRate)) Hz, \(impulse.channels.count) channel(s)"
                )
            }
        } else {
            writeDebugLog("[AudioEffects] WAV import rejected — \(name), \(data.count) bytes")
        }
        AudioDSP.reloadParameters()
    }

    // MARK: - 行

    /// 一行：频点 + 滑杆 + 当前 dB。拖动时把预设切到「自定义」，避免选择器说谎。
    private func bandRow(index: Int, frequency: Double) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: AudioDSPBands.label(for: frequency))
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 56, alignment: .leading)

            Slider(
                value: Binding(
                    get: { gains[index] },
                    set: { value in
                        gains[index] = value
                        UserDefaults.dspBandGainsDb = gains
                        UserDefaults.dspPreset = Self.customPreset
                        preset = Self.customPreset
                        AudioDSP.reloadParameters()
                    }
                ),
                in: AudioDSPBands.minGainDb...AudioDSPBands.maxGainDb,
                step: 0.5
            )

            Text(verbatim: String(format: "%+.1f", gains[index]))
                .font(.caption)
                .monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    /// 一行：架式名称 + 滑杆 + 当前 dB。
    private func shelfRow(
        titleKey: String,
        value: Binding<Double>,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(titleKey.localized)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 76, alignment: .leading)

            Slider(value: value, in: AudioDSPShelves.minGainDb...AudioDSPShelves.maxGainDb, step: 0.5)
                .onChange(of: value.wrappedValue) { newValue in
                    onChange(newValue)
                }

            Text(verbatim: String(format: "%+.1f", value.wrappedValue))
                .font(.caption)
                .monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    /// 状态行：这一版有没有真的接管音频输出。`AudioDSP.isInsertActive` 不是 `@Published`，
    /// 所以在进页面 / 动开关 / 重置之后各重读一次就够。
    private var audioInsertStatusRow: some View {
        HStack(spacing: 8) {
            Image(systemName: insertActive ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundColor(insertActive ? Color.green : Color.secondary)
            Text(
                insertActive
                    ? "audio_effects_status_active".localized
                    : "audio_effects_status_restart".localized
            )
            .font(.footnote)
            .foregroundColor(.secondary)
        }
    }

    // MARK: - 预设

    /// 把「自定义」预设的档位名写回盘上，并把系数重算一遍。
    private func applyPreset(named name: String) {
        guard let selected = AudioDSPPreset(rawValue: name) else { return }
        gains = selected.gainsDb
        preamp = selected.preampDb
        UserDefaults.dspBandGainsDb = gains
        UserDefaults.dspPreampDb = preamp
        UserDefaults.dspPreset = name
        AudioDSP.reloadParameters()
    }

    // MARK: - 影子值

    /// 本页的影子值一次全读回来（备份导入 / 重置 / 重新进页面时用）。
    private func refreshShadowFromDefaults() {
        enabled = UserDefaults.dspEnabled
        preamp = UserDefaults.dspPreampDb
        gains = UserDefaults.dspBandGainsDb
        preset = UserDefaults.dspPreset
        lowShelf = UserDefaults.dspLowShelfDb
        highShelf = UserDefaults.dspHighShelfDb
        compander = UserDefaults.dspCompanderAmount
        companderSpeed = UserDefaults.dspCompanderSpeed
        crossfeed = UserDefaults.dspCrossfeedLevel
        balance = UserDefaults.dspBalance
        perDevice = UserDefaults.dspDeviceProfilesEnabled
        autoEqName = UserDefaults.dspAutoEqName
        graphicEQEnabled = UserDefaults.dspGraphicEQEnabled
        graphicEQGains = UserDefaults.dspGraphicEQGains
        impulseEnabled = UserDefaults.dspImpulseEnabled
        impulseName = UserDefaults.dspImpulseName
        impulseMix = UserDefaults.dspImpulseMix
        impulseFailed = false
        autoEqFailed = false
        companderEnabled = UserDefaults.dspCompanderEnabled
        multibandEnabled = UserDefaults.dspMultibandEnabled
        multibandGains = UserDefaults.dspMultibandGains
        multibandTime = UserDefaults.dspMultibandTime
        wideningEnabled = UserDefaults.dspWideningEnabled
        wideningLevel = UserDefaults.dspWideningLevel
        bassBoostEnabled = UserDefaults.dspBassBoostEnabled
        bassBoostGain = UserDefaults.dspBassBoostGainDb
        reverbEnabled = UserDefaults.dspReverbEnabled
        reverbPreset = UserDefaults.dspReverbPreset
        reverbAmount = UserDefaults.dspReverbAmount
        tubeEnabled = UserDefaults.dspTubeEnabled
        tubeDrive = UserDefaults.dspTubeDriveDb
        postGain = UserDefaults.dspPostGainDb
        limiterEnabled = UserDefaults.dspLimiterEnabled
        limiterThreshold = UserDefaults.dspLimiterThresholdDb
        limiterRelease = UserDefaults.dspLimiterReleaseMs
        impulseMode = UserDefaults.dspImpulseMode
        graphicEQText = UserDefaults.dspGraphicEQText ?? ""
        userPresets = AudioDSPPresetLibrary.userPresetNames()
    }
}

/// 音频效果页的文件选择器。
///
/// 这里不能用 SwiftUI `.fileImporter`：设置页本身在 Spotify 的一个 sheet 里，而
/// `.fileImporter` 的 `asCopy: false` 语义碰到 iCloud 占位文件时，选中和取消的回调都可能
/// 不来（本仓库的「导入听歌历史」「本地音频」已经踩过同一个坑，见
/// `StreamingHistoryFilePickerPresenter` / `LocalAudioPickerPresenter`）。同一视图上挂两个
/// `.fileImporter` 还会互相遮蔽。这里沿用那两处验证过的做法：从窗口最上层 VC 直接 present
/// `UIDocumentPickerViewController`，并传 `asCopy: true`，让系统先把 iCloud 文件下载/导出到
/// App 临时目录再回调。delegate 是 weak，静态变量负责持有 coordinator。
enum AudioEffectsFilePickerPresenter {

    private static var activeCoordinator: Coordinator?

    static func present(
        contentTypes: [UTType],
        title: String,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        guard activeCoordinator == nil else {
            let message = "one is already presented"
            writeDebugLog("[AudioEffects] \(title) picker skipped — \(message)")
            onFailure(message)
            return
        }
        guard let window = EntityPageAppearance.frontWindow(),
              var host = window.rootViewController else {
            let message = "no front window"
            writeDebugLog("[AudioEffects] \(title) picker skipped — \(message)")
            onFailure(message)
            return
        }
        while let presented = host.presentedViewController, !presented.isBeingDismissed {
            host = presented
        }

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = false

        let coordinator = Coordinator(
            title: title,
            onPick: { url in
                activeCoordinator = nil
                writeDebugLog("[AudioEffects] \(title) picker picked \(url.lastPathComponent)")
                onPick(url)
            },
            onCancel: {
                activeCoordinator = nil
                onCancel()
            }
        )
        activeCoordinator = coordinator
        picker.delegate = coordinator
        host.present(picker, animated: true)
        writeDebugLog(
            "[AudioEffects] \(title) picker presented from \(NSStringFromClass(type(of: host)))"
        )
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let title: String
        private let pick: (URL) -> Void
        private let cancel: () -> Void

        init(
            title: String,
            onPick: @escaping (URL) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.title = title
            self.pick = onPick
            self.cancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard let url = urls.first else {
                writeDebugLog("[AudioEffects] \(title) picker returned no URL")
                cancel()
                return
            }
            pick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            writeDebugLog("[AudioEffects] \(title) picker cancelled")
            cancel()
        }
    }
}
