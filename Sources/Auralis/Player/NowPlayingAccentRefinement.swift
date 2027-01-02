import Foundation
import UIKit

/// Calms the now-playing favourite button.
///
/// Spotify draws a large, saturated green tick once a track is liked. On a red or amber
/// ambient field that tick becomes the brightest accent on the screen and pulls attention
/// away from the artwork/lyrics. In automatic accent mode the button is retinted to the
/// softly tinted active ink; the action and its pressed state are untouched.
@MainActor
extension NowPlayingIOS27 {

    @discardableResult
    static func refineFavouriteButton(in page: UIView) -> Bool {
        let refined = UserDefaults.chromeRefinement
        if let button = calmedFavourite {
            if refined {
                let wanted = RuntimeAccent.calmsActiveState
                    ? UIColor.white.withAlphaComponent(0.88)
                    : RuntimeAccent.current
                if button.tintColor != wanted {
                    button.tintColor = wanted
                    return true
                }
            } else {
                if let original = originalFavouriteTint, button.tintColor != original {
                    button.tintColor = original
                }
                calmedFavourite = nil
                originalFavouriteTint = nil
            }
            return false
        }
        guard refined,
              let button = visibleView(identifier: NowPlayingIOS27.lyricsChromeLikeButtonIdentifier, in: page)
        else { return false }
        calmedFavourite = button
        originalFavouriteTint = button.tintColor
        let wanted = RuntimeAccent.calmsActiveState
            ? UIColor.white.withAlphaComponent(0.88)
            : RuntimeAccent.current
        if button.tintColor != wanted {
            button.tintColor = wanted
            return true
        }
        return false
    }

    static func resetFavouriteRefinement() {
        if let button = calmedFavourite, let original = originalFavouriteTint {
            button.tintColor = original
        }
        calmedFavourite = nil
        originalFavouriteTint = nil
    }
}
