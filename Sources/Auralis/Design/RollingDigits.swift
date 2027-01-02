import Foundation
import QuartzCore
import UIKit

/// Per-label rolling transition for playback clocks.
///
/// The clock labels are Spotify's own `UILabel`s (updated once a second), so we cannot
/// replace them with a custom text view without losing layout or accessibility. Instead
/// this helper watches the text from the existing layout pass and attaches a short
/// vertical `CATransition` only when the displayed string actually changes. No timer,
/// no polling and no change to VoiceOver's text. Reduce Motion keeps the plain swap.
@MainActor
enum RollingDigits {

    private static var lastText: [ObjectIdentifier: String] = [:]

    static func note(_ label: UILabel) {
        let key = ObjectIdentifier(label)
        let new = label.text ?? ""
        let old = lastText[key]
        lastText[key] = new
        guard UserDefaults.rollingDigits,
              !UIAccessibility.isReduceMotionEnabled,
              label.window != nil,
              let old, !old.isEmpty,
              old != new, !new.isEmpty,
              old.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
        else { return }
        let transition = CATransition()
        transition.type = .push
        transition.subtype = .fromTop
        transition.duration = AMRefinedMotion.digitDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
        label.layer.removeAnimation(forKey: "auralis.roll")
        label.layer.add(transition, forKey: "auralis.roll")
    }

    static func reset() {
        lastText.removeAll()
    }
}
