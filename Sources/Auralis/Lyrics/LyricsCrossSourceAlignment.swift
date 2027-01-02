import Foundation

/// Line-level alignment gate for moving official romanization or translations between sources.
///
/// Only one-to-one, same-order line sets are accepted. Case, width, whitespace, punctuation
/// and symbols are ignored so that formatting differences between providers do not reject an
/// otherwise identical lyric. Line splitting is not normalized: 49 full lines and 64 shorter
/// word-timed rows are different shapes and are rejected.
enum LyricsCrossSourceAlignment {

    private static let ignoredScalars: CharacterSet = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)
        .union(.controlCharacters)

    static func canonicalLine(_ line: String) -> String {
        let folded = line.precomposedStringWithCompatibilityMapping.lowercased()
        var result = ""
        for scalar in folded.unicodeScalars where !ignoredScalars.contains(scalar) {
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    static func isAligned(base: [String], donor: [String]) -> Bool {
        guard !base.isEmpty, base.count == donor.count else { return false }
        for index in base.indices where canonicalLine(base[index]) != canonicalLine(donor[index]) {
            return false
        }
        return true
    }
}
