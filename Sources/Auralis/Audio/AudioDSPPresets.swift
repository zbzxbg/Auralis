import Foundation

/// Built-in and user-saved presets for the effect chain. Pure Foundation so the Windows harness
/// can test it; the settings page calls `applyBuiltIn` / `save` / `load` / `delete`.
///
/// A built-in preset resets the effects and sets a few of them, leaving the headphone correction
/// (GraphicEQ / AutoEq / convolution) alone: that belongs to the headphones, not to taste. It also
/// turns the master switch on so the pick is heard. A user preset is a full snapshot of every
/// `dsp*` key except the master switch, so loading it reproduces exactly what was saved.
enum AudioDSPPresetLibrary {

    static let builtInCount = 7

    struct BuiltIn {
        let titleKey: String
        let detailKey: String
    }

    static let builtIns: [BuiltIn] = [
        BuiltIn(titleKey: "audio_effects_builtin_bass_boost", detailKey: "audio_effects_builtin_bass_boost_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_vocal_clarity", detailKey: "audio_effects_builtin_vocal_clarity_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_night", detailKey: "audio_effects_builtin_night_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_spacious", detailKey: "audio_effects_builtin_spacious_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_warm_tube", detailKey: "audio_effects_builtin_warm_tube_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_headphone", detailKey: "audio_effects_builtin_headphone_detail"),
        BuiltIn(titleKey: "audio_effects_builtin_wide", detailKey: "audio_effects_builtin_wide_detail"),
    ]

    // MARK: - Built-in presets

    /// Writes the preset's values into the given defaults suite. GraphicEQ / AutoEq / convolution
    /// keys are not touched, so a headphone correction survives a preset change.
    static func applyBuiltIn(_ index: Int, store: UserDefaults = .standard) {
        guard index >= 0, index < builtIns.count else { return }
        AudioDSPBuiltInPresets.apply(index, store: store)
    }

    // MARK: - User presets

    /// Snapshot of every `dsp*` key except the master switch, keyed by the defaults key name.
    static func snapshot(store: UserDefaults = .standard) -> [String: Any] {
        var values: [String: Any] = [:]
        // Only the keys this app owns: dictionaryRepresentation() also contains registered defaults
        // and system entries, and on Windows Foundation can hold a non-JSON value that would make
        // the whole preset fail to serialize.
        let keys = store.dictionaryRepresentation().keys.filter { $0.hasPrefix("dsp") && $0 != "dspEnabled" && $0 != "dspUserPresets" }
        for key in keys {
            if let value = store.object(forKey: key) {
                if let number = value as? NSNumber {
                    values[key] = number
                } else if let string = value as? String {
                    values[key] = string
                } else if let array = value as? [NSNumber] {
                    values[key] = array
                } else if let array = value as? [Any], array.allSatisfy({ $0 is NSNumber }) {
                    values[key] = array
                }
            }
        }
        return values
    }

    /// Reads the saved presets (name → snapshot). Corrupt JSON yields an empty dictionary.
    static func allUserPresets(store: UserDefaults = .standard) -> [String: [String: Any]] {
        guard let json = store.string(forKey: "dspUserPresets"),
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var result: [String: [String: Any]] = [:]
        for (name, value) in object {
            if let snapshot = value as? [String: Any] { result[name] = snapshot }
        }
        return result
    }

    static func userPresetNames(store: UserDefaults = .standard) -> [String] {
        allUserPresets(store: store).keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func write(_ presets: [String: [String: Any]], store: UserDefaults) {
        guard let data = try? JSONSerialization.data(withJSONObject: presets, options: []),
              let json = String(data: data, encoding: .utf8) else { return }
        store.set(json, forKey: "dspUserPresets")
    }

    /// Saves the current settings under `name`, replacing a preset of the same name.
    @discardableResult
    static func save(name: String, store: UserDefaults = .standard) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var presets = allUserPresets(store: store)
        presets[trimmed] = snapshot(store: store)
        write(presets, store: store)
        return true
    }

    /// Writes a saved preset back over the current `dsp*` keys. Keys the preset does not mention
    /// are cleared so the result matches the snapshot; the master switch is turned on.
    @discardableResult
    static func load(name: String, store: UserDefaults = .standard) -> Bool {
        let presets = allUserPresets(store: store)
        guard let saved = presets[name] else { return false }
        for (key, _) in store.dictionaryRepresentation() where key.hasPrefix("dsp") && key != "dspEnabled" && key != "dspUserPresets" {
            store.removeObject(forKey: key)
        }
        for (key, value) in saved {
            guard key.hasPrefix("dsp"), key != "dspEnabled", key != "dspUserPresets" else { continue }
            store.set(value, forKey: key)
        }
        store.set(true, forKey: "dspEnabled")
        return true
    }

    @discardableResult
    static func delete(name: String, store: UserDefaults = .standard) -> Bool {
        var presets = allUserPresets(store: store)
        guard presets.removeValue(forKey: name) != nil else { return false }
        if presets.isEmpty {
            store.removeObject(forKey: "dspUserPresets")
        } else {
            write(presets, store: store)
        }
        return true
    }
}

/// The actual value writes for the seven built-in presets, separated so `AudioDSPPresetLibrary` stays
/// a thin API and tests can inspect what each one sets.
enum AudioDSPBuiltInPresets {
    static func apply(_ index: Int, store: UserDefaults) {
        let defaults = AudioDSPDefaults(store: store)
        defaults.resetEffects()
        switch index {
        case 0:
            // Bass boost: dynamic bass at its default lift plus a little low shelf.
            defaults.setBool(true, "dspBassBoostEnabled")
            defaults.setDouble(AudioDSPBassLift.defaultGainDb, "dspBassBoostGainDb")
        case 1:
            // Vocal clarity: the vocal EQ curve, a gentle single-band compression and a small presence shelf.
            defaults.setDoubleArray(AudioDSPPreset.vocal.gainsDb, "dspBandGainsDb")
            defaults.setDouble(-2, "dspPreampDb")
            defaults.setString("vocal", "dspPreset")
            defaults.setBool(true, "dspCompanderEnabled")
            defaults.setDouble(0.35, "dspCompanderAmount")
            defaults.setDouble(0.5, "dspCompanderSpeed")
            defaults.setDouble(1.5, "dspHighShelfDb")
        case 2:
            // Night: multiband companding for a quieter, flatter listen.
            defaults.setBool(true, "dspMultibandEnabled")
            defaults.setDoubleArray([0.6, 0.7, 0.8, 0.8, 0.8, 0.7, 0.6], "dspMultibandGains")
            defaults.setDouble(0.3, "dspMultibandTime")
            defaults.setDouble(-1.5, "dspPreampDb")
            defaults.setBool(true, "dspLimiterEnabled")
            defaults.setDouble(-3, "dspLimiterThresholdDb")
        case 3:
            // Spacious: a large hall reverb with modest stereo widening.
            defaults.setBool(true, "dspReverbEnabled")
            defaults.setInt(7, "dspReverbPreset")
            defaults.setDouble(40, "dspReverbAmount")
            defaults.setBool(true, "dspWideningEnabled")
            defaults.setDouble(65, "dspWideningLevel")
        case 4:
            // Warm tube: analog-style saturation plus a gentle high-shelf cut.
            defaults.setBool(true, "dspTubeEnabled")
            defaults.setDouble(6, "dspTubeDriveDb")
            defaults.setDouble(-2, "dspHighShelfDb")
        case 5:
            // Headphone: crossfeed on the strongest preset and a slight treble roll-off.
            defaults.setInt(3, "dspCrossfeedLevel")
            defaults.setDouble(-2, "dspHighShelfDb")
        case 6:
            // Wide: stereo widening only.
            defaults.setBool(true, "dspWideningEnabled")
            defaults.setDouble(75, "dspWideningLevel")
        default:
            break
        }
        store.set(true, forKey: "dspEnabled")
    }
}

/// Small typed writer over UserDefaults used by `AudioDSPBuiltInPresets`; keys mirror
/// `UserDefaults+Extension`.
struct AudioDSPDefaults {
    let store: UserDefaults

    /// Puts every effect parameter back to its default, leaving headphone correction keys
    /// (GraphicEQ / AutoEq / convolution) alone.
    func resetEffects() {
        let keys = [
            "dspPreampDb", "dspBandGainsDb", "dspPreset", "dspLowShelfDb", "dspHighShelfDb",
            "dspCompanderAmount", "dspCompanderSpeed", "dspCrossfeedLevel", "dspBalance",
            "dspCompanderEnabled", "dspMultibandEnabled", "dspMultibandGains", "dspMultibandTime",
            "dspWideningEnabled", "dspWideningLevel", "dspBassBoostEnabled", "dspBassBoostGainDb",
            "dspReverbEnabled", "dspReverbPreset", "dspReverbAmount", "dspTubeEnabled", "dspTubeDriveDb",
            "dspPostGainDb", "dspLimiterEnabled", "dspLimiterThresholdDb", "dspLimiterReleaseMs",
        ]
        for key in keys { store.removeObject(forKey: key) }
    }

    func setBool(_ value: Bool, _ key: String) { store.set(value, forKey: key) }
    func setInt(_ value: Int, _ key: String) { store.set(value, forKey: key) }
    func setDouble(_ value: Double, _ key: String) { store.set(value, forKey: key) }
    func setString(_ value: String, _ key: String) { store.set(value, forKey: key) }
    func setDoubleArray(_ value: [Double], _ key: String) { store.set(value, forKey: key) }
}
