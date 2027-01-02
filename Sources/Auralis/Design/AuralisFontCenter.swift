import CoreText
import Foundation
import UIKit

/// Font presets and custom font import for the surfaces Auralis draws itself.
///
/// Spotify's native labels keep their own typography: changing them with a global
/// swizzle would break its Auto Layout and Dynamic Type. Our self-drawn headlines,
/// home edits, lyrics credits and settings previews ask this centre instead, so a
/// user can pick a rounder/serif tone or import an OFL font without destabilising
/// Spotify's layout. Custom fonts are copied into the app's Documents folder and
/// registered with Core Text; the original licence file remains the user's.
@MainActor
enum AuralisFontCenter {

    private static let folderName = "AuralisFonts"
    private static var didRegisterStored = false

    static var fontsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    static var customFontName: String {
        let stored = UserDefaults.auralisCustomFontName.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "" : stored
    }

    /// Registers fonts copied by an earlier import. Safe to call repeatedly.
    static func registerStoredFontsIfNeeded() {
        guard !didRegisterStored else { return }
        didRegisterStored = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: fontsDirectory, includingPropertiesForKeys: nil) else { return }
        for url in files where ["ttf", "otf"].contains(url.pathExtension.lowercased()) {
            var error: Unmanaged<CFError>?
            _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        }
    }

    /// Copies a picked font into Auralis' folder, registers it, and returns its
    /// PostScript name. Throws a readable error when the file is not a usable font.
    static func importFont(from source: URL) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: fontsDirectory, withIntermediateDirectories: true)
        let ext = source.pathExtension.lowercased()
        guard ext == "ttf" || ext == "otf" else {
            throw NSError(
                domain: "AuralisFontCenter", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "auralis_font_import_invalid".localized]
            )
        }
        let destination = fontsDirectory.appendingPathComponent(source.lastPathComponent)
        if source.standardizedFileURL != destination.standardizedFileURL {
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
        }
        var error: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &error)
        if !registered, let error {
            // Already registered is harmless (re-importing the same file); only a
            // descriptor we cannot read is treated as a failure below.
            _ = error.takeRetainedValue()
        }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(destination as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first else {
            throw NSError(
                domain: "AuralisFontCenter", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "auralis_font_import_invalid".localized]
            )
        }
        let font = CTFontCreateWithFontDescriptor(first, 16, nil)
        let name = CTFontCopyPostScriptName(font) as String
        guard !name.isEmpty, UIFont(name: name, size: 16) != nil else {
            throw NSError(
                domain: "AuralisFontCenter", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "auralis_font_import_invalid".localized]
            )
        }
        return name
    }

    /// Resolves the live choice into a UIKit font. Monospaced digits are kept for
    /// clocks even when a display font is selected, so playback time never jitters.
    static func font(
        size: CGFloat,
        weight: UIFont.Weight = .regular,
        textStyle: UIFont.TextStyle? = nil,
        monospacedDigits: Bool = false
    ) -> UIFont {
        registerStoredFontsIfNeeded()
        let choice = AuralisFontChoice.current
        let base: UIFont
        switch choice {
        case .system:
            base = UIFont.systemFont(ofSize: size, weight: weight)
        case .rounded:
            base = designedFont(size: size, weight: weight, design: .rounded)
        case .serif:
            base = designedFont(size: size, weight: weight, design: .serif)
        case .monospaced:
            base = designedFont(size: size, weight: weight, design: .monospaced)
        case .custom:
            let name = customFontName
            if let custom = UIFont(name: name, size: size) {
                base = applyingWeight(weight, to: custom)
            } else {
                base = UIFont.systemFont(ofSize: size, weight: weight)
            }
        }
        let digits = monospacedDigits ? base.withMonospacedDigits : base
        guard let textStyle else { return digits }
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: digits)
    }

    static func scaledFont(
        size: CGFloat,
        weight: UIFont.Weight = .regular,
        textStyle: UIFont.TextStyle
    ) -> UIFont {
        font(size: size, weight: weight, textStyle: textStyle)
    }

    private static func designedFont(size: CGFloat, weight: UIFont.Weight, design: UIFontDescriptor.SystemDesign) -> UIFont {
        let system = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
        return UIFont(descriptor: descriptor, size: size)
    }

    private static func applyingWeight(_ weight: UIFont.Weight, to font: UIFont) -> UIFont {
        guard weight.rawValue >= UIFont.Weight.semibold.rawValue else { return font }
        let traits = font.fontDescriptor.symbolicTraits
        guard !traits.contains(.traitBold),
              let descriptor = font.fontDescriptor.withSymbolicTraits(traits.union(.traitBold)) else {
            return font
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}

private extension UIFont {
    var withMonospacedDigits: UIFont {
        guard let descriptor = fontDescriptor.withDesign(.monospaced) else {
            return UIFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .regular)
        }
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
