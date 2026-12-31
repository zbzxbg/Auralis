import Foundation

/// One normalized second-order section as stored in a ViPER DDC file.
struct DDCBiquad: Equatable {
    var b0: Double
    var b1: Double
    var b2: Double
    var a1: Double
    var a2: Double

    var isStable: Bool {
        [b0, b1, b2, a1, a2].allSatisfy(\.isFinite)
            && abs(a2) < 1
            && abs(a1) < 1 + a2
    }
}

/// A parsed DDC headphone-correction file: one biquad list for each reference sample rate.
struct DDCProfile: Equatable {
    let sections44100: [DDCBiquad]
    let sections48000: [DDCBiquad]

    /// Sections for an arbitrary output rate, resampling 44.1/48 kHz coefficient sets by
    /// first-order frequency warping (the lower-passband mapping used by biquad cascades).
    func sections(forSampleRate rate: Double) -> [DDCBiquad] {
        guard rate > 0 else { return [] }
        let base44 = 44100.0
        let base48 = 48000.0
        let use44 = abs(log(rate / base44)) <= abs(log(rate / base48))
        let base = use44 ? base44 : base48
        let source = use44 ? sections44100 : sections48000
        if abs(rate - base) < 0.5 { return source }
        let c = rate / base
        let alpha = (1 - c) / (1 + c)
        return source.map { q in
            let b = DDCProfile.warped(c0: q.b0, c1: q.b1, c2: q.b2, alpha: alpha)
            let a = DDCProfile.warped(c0: 1, c1: q.a1, c2: q.a2, alpha: alpha)
            let a0 = a.0
            guard abs(a0) > 1e-12, a0.isFinite else {
                return DDCBiquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)
            }
            return DDCBiquad(
                b0: b.0 / a0,
                b1: b.1 / a0,
                b2: b.2 / a0,
                a1: a.1 / a0,
                a2: a.2 / a0
            )
        }
    }

    private static func warped(c0: Double, c1: Double, c2: Double, alpha: Double) -> (Double, Double, Double) {
        (
            c0 + c1 * alpha + c2 * alpha * alpha,
            2 * alpha * c0 + c1 * (1 + alpha * alpha) + 2 * alpha * c2,
            alpha * alpha * c0 + alpha * c1 + c2
        )
    }
}

enum DDCProfileParser {

    private static let numberRegex = try! NSRegularExpression(
        pattern: #"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
    )

    /// Parse a `.vdc` text. Returns nil unless it contains readable `SR_44100` and `SR_48000`
    /// sections with a multiple-of-five count of numbers and stable biquads under one feedback sign.
    static func parse(_ text: String) -> DDCProfile? {
        guard let raw44 = numbers(after: "SR_44100", in: text),
              let raw48 = numbers(after: "SR_48000", in: text),
              !raw44.isEmpty, !raw48.isEmpty,
              raw44.count % 5 == 0, raw48.count % 5 == 0 else { return nil }

        var sign = 0
        for candidate in [1.0, -1.0] {
            let allStable = pairs(raw44).allSatisfy { q in
                DDCBiquad(b0: q[0], b1: q[1], b2: q[2], a1: candidate * q[3], a2: candidate * q[4]).isStable
            } && pairs(raw48).allSatisfy { q in
                DDCBiquad(b0: q[0], b1: q[1], b2: q[2], a1: candidate * q[3], a2: candidate * q[4]).isStable
            }
            if allStable {
                sign = Int(candidate)
                break
            }
        }
        guard sign != 0 else { return nil }

        func build(_ raw: [Double]) -> [DDCBiquad] {
            let gain = Double(sign)
            var sections: [DDCBiquad] = []
            sections.reserveCapacity(raw.count / 5)
            var index = 0
            while index + 4 < raw.count {
                sections.append(
                    DDCBiquad(
                        b0: raw[index],
                        b1: raw[index + 1],
                        b2: raw[index + 2],
                        a1: gain * raw[index + 3],
                        a2: gain * raw[index + 4]
                    )
                )
                index += 5
            }
            return sections
        }
        return DDCProfile(sections44100: build(raw44), sections48000: build(raw48))
    }

    private static func pairs(_ raw: [Double]) -> [[Double]] {
        var rows: [[Double]] = []
        rows.reserveCapacity(raw.count / 5)
        var index = 0
        while index + 4 < raw.count {
            let row: [Double] = [
                raw[index],
                raw[index + 1],
                raw[index + 2],
                raw[index + 3],
                raw[index + 4]
            ]
            rows.append(row)
            index += 5
        }
        return rows
    }

    private static func numbers(after marker: String, in text: String) -> [Double]? {
        guard let markerRange = text.range(of: marker) else { return nil }
        let rest = text[markerRange.upperBound...]
        let end = rest.range(of: "SR_")?.lowerBound ?? rest.endIndex
        let slice = String(rest[..<end])
        let ns = slice as NSString
        let matches = numberRegex.matches(in: slice, range: NSRange(location: 0, length: ns.length))
        var values: [Double] = []
        values.reserveCapacity(matches.count)
        for match in matches {
            if let value = Double(ns.substring(with: match.range)), value.isFinite {
                values.append(value)
            }
        }
        return values
    }
}
