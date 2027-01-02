import Foundation
import UIKit

/// The appearance models behind the refinement layer.
///
/// Every model is derived from a live `UserDefaults` value. Unknown strings left by an
/// older build fall back to the default instead of trapping or producing an empty picker.

enum AmbientBackgroundMode: String, CaseIterable, Hashable {
    case still
    case colors
    case fluid

    static var current: AmbientBackgroundMode {
        AmbientBackgroundMode(rawValue: UserDefaults.ambientBackgroundMode) ?? .fluid
    }

    var titleKey: String {
        switch self {
        case .still: return "ambient_mode_still"
        case .colors: return "ambient_mode_colors"
        case .fluid: return "ambient_mode_fluid"
        }
    }
}

enum RuntimeAccentMode: String, CaseIterable, Hashable {
    case picked
    case artwork

    static var current: RuntimeAccentMode {
        RuntimeAccentMode(rawValue: UserDefaults.runtimeAccentMode) ?? .artwork
    }

    var titleKey: String {
        switch self {
        case .picked: return "runtime_accent_picked"
        case .artwork: return "runtime_accent_artwork"
        }
    }
}

enum GlassDepth: String, CaseIterable, Hashable {
    case clear
    case regular
    case deep

    static var current: GlassDepth {
        GlassDepth(rawValue: UserDefaults.glassDepth) ?? .deep
    }

    var titleKey: String {
        switch self {
        case .clear: return "glass_depth_clear"
        case .regular: return "glass_depth_regular"
        case .deep: return "glass_depth_deep"
        }
    }

    var backingAlpha: CGFloat {
        switch self {
        case .clear: return AMGlassDepthTokens.clearBackingAlpha
        case .regular: return AMGlassDepthTokens.regularBackingAlpha
        case .deep: return AMGlassDepthTokens.deepBackingAlpha
        }
    }
}

enum AuralisFontChoice: String, CaseIterable, Hashable {
    case system
    case rounded
    case serif
    case monospaced
    case custom

    static var current: AuralisFontChoice {
        AuralisFontChoice(rawValue: UserDefaults.auralisFontChoice) ?? .system
    }

    var titleKey: String {
        switch self {
        case .system: return "auralis_font_system"
        case .rounded: return "auralis_font_rounded"
        case .serif: return "auralis_font_serif"
        case .monospaced: return "auralis_font_monospaced"
        case .custom: return "auralis_font_custom"
        }
    }
}

/// Runtime accent used by Auralis' own surfaces.
///
/// Spotify's native green lives in its own token layer and still follows the launch
/// colour swap in `Sources/AuralisC`. Views we draw should read this provider instead:
/// in automatic mode it follows the playing artwork and falls back to the picked colour
/// when nothing is playing. The provider never changes the user's picked colour.
enum RuntimeAccent {

    private static var artworkAccent: UIColor?

    static var picksArtwork: Bool {
        RuntimeAccentMode.current == .artwork
    }

    static var current: UIColor {
        if picksArtwork, let artworkAccent { return artworkAccent }
        return Theme.accent
    }

    /// Called by the now-playing layer when the artwork palette is resolved.
    static func noteArtwork(_ colour: UIColor?) {
        guard let colour else {
            artworkAccent = nil
            return
        }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 1
        if colour.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) {
            artworkAccent = UIColor(
                hue: hue,
                saturation: min(0.88, max(0.38, saturation)),
                brightness: min(0.96, max(0.70, brightness)),
                alpha: 1
            )
        } else {
            artworkAccent = colour
        }
    }

    /// Soft variant for tinted fills and rims; keeps the hue but stays readable behind white.
    static var soft: UIColor {
        let colour = current
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        guard colour.getRed(&r, green: &g, blue: &b, alpha: &a) else { return colour }
        return UIColor(
            red: min(1, 0.18 + r * 0.82),
            green: min(1, 0.18 + g * 0.82),
            blue: min(1, 0.18 + b * 0.82),
            alpha: 1
        )
    }

    /// Whether chrome should calm its active states: no saturated green badges against
    /// a red or amber cover. Manual picked colours stay exactly as the user chose them.
    static var calmsActiveState: Bool {
        UserDefaults.chromeRefinement && picksArtwork
    }

    /// Active-state tint for repeat, shuffle and similar glyph toggles.
    static var activeTint: UIColor {
        calmsActiveState ? UIColor.white.withAlphaComponent(0.92) : current
    }
}
