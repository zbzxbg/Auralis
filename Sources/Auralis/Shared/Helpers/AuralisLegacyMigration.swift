import Foundation

/// One-time migration of preferences and user-owned files from the previous brand.
enum AuralisLegacyMigration {
    private static let completedKey = "auralisLegacyMigrationV3Completed"

    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: completedKey) else { return }

        migratePreferences(defaults)
        migrateDirectory("Eevee", to: "Auralis", in: .applicationSupportDirectory)
        migrateDirectory("EeveeSpotifyDSP", to: "AuralisSpotifyDSP", in: .applicationSupportDirectory)
        migrateDirectory("EeveeSpotifyLyrics", to: "AuralisSpotifyLyrics", in: .documentDirectory)
        migrateDirectory("EeveeKaraoke", to: "AuralisKaraoke", in: .documentDirectory)

        defaults.set(true, forKey: completedKey)
    }

    private static func migratePreferences(_ defaults: UserDefaults) {
        for (oldKey, value) in defaults.dictionaryRepresentation() {
            let newKey = oldKey
                .replacingOccurrences(of: "Eevee", with: "Auralis")
                .replacingOccurrences(of: "eevee", with: "auralis")
            guard newKey != oldKey,
                  oldKey != "EeveeSelectedAppIconName",
                  defaults.object(forKey: newKey) == nil else { continue }
            defaults.set(value, forKey: newKey)
        }
    }

    private static func migrateDirectory(
        _ oldName: String,
        to newName: String,
        in directory: FileManager.SearchPathDirectory
    ) {
        guard let base = FileManager.default.urls(for: directory, in: .userDomainMask).first else { return }
        let oldURL = base.appendingPathComponent(oldName, isDirectory: true)
        let newURL = base.appendingPathComponent(newName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: oldURL.path),
              !FileManager.default.fileExists(atPath: newURL.path) else { return }
        try? FileManager.default.moveItem(at: oldURL, to: newURL)
    }
}
