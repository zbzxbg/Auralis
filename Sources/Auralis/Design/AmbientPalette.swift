import Foundation
import UIKit

/// The dominant colours of one cover, keeping the separation between them.
///
/// `CoverPalette.seed` intentionally picks a single field colour. An ambient field needs
/// at least two: a red/cyan sleeve should stay red on one side and cyan on the other.
/// This sampler clusters the sleeves into coarse RGB buckets, picks the dominant cluster
/// with the existing OKLab seed, then picks the most distinct well-covered clusters.
struct AmbientPalette {

    let primary: UIColor
    let secondary: UIColor
    let tertiary: UIColor

    static let coolFallback = UIColor(red: 0.10, green: 0.24, blue: 0.34, alpha: 1)
    static let warmFallback = UIColor(red: 0.42, green: 0.19, blue: 0.12, alpha: 1)

    static func make(from image: UIImage) -> AmbientPalette {
        guard let cgImage = image.cgImage else {
            return AmbientPalette(
                primary: AmbientPalette.warmFallback,
                secondary: AmbientPalette.coolFallback,
                tertiary: AmbientPalette.warmFallback
            )
        }
        let side = 36
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return AmbientPalette(
                primary: AmbientPalette.warmFallback,
                secondary: AmbientPalette.coolFallback,
                tertiary: AmbientPalette.warmFallback
            )
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        struct Bucket {
            var count: Double
            var red: Double
            var green: Double
            var blue: Double
            var rgb: CoverPalette.RGB {
                CoverPalette.RGB(red: red / count, green: green / count, blue: blue / count)
            }
        }

        var buckets: [Int: Bucket] = [:]
        var samples: [CoverPalette.RGB] = []
        samples.reserveCapacity(side * side)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            guard pixels[index + 3] > 200 else { continue }
            let r = Double(pixels[index]) / 255
            let g = Double(pixels[index + 1]) / 255
            let b = Double(pixels[index + 2]) / 255
            samples.append(CoverPalette.RGB(red: r, green: g, blue: b))
            let redNibble = Int(pixels[index] >> 4)
            let greenNibble = Int(pixels[index + 1] >> 4)
            let blueNibble = Int(pixels[index + 2] >> 4)
            let key = (redNibble << 8) | (greenNibble << 4) | blueNibble
            var bucket = buckets[key] ?? Bucket(count: 0, red: 0, green: 0, blue: 0)
            bucket.count += 1
            bucket.red += r
            bucket.green += g
            bucket.blue += b
            buckets[key] = bucket
        }
        guard !samples.isEmpty else {
            return AmbientPalette(
                primary: AmbientPalette.warmFallback,
                secondary: AmbientPalette.coolFallback,
                tertiary: AmbientPalette.warmFallback
            )
        }

        let seed = CoverPalette.seed(from: samples)
        let dominant = seed?.uiColor ?? AmbientPalette.warmFallback
        let clusters = buckets.values.map { ($0.rgb, $0.count) }
        var picked: [CoverPalette.RGB] = []
        var remaining = clusters
        if let seed { picked.append(seed) }

        // Two further picks: reward coverage but strongly penalise colours already chosen.
        for _ in 0..<2 {
            var best: CoverPalette.RGB?
            var bestScore = -Double.infinity
            let references = picked.isEmpty ? [CoverPalette.RGB(primaryColor: dominant)] : picked
            for (candidate, count) in remaining {
                let lab = CoverPalette.lab(candidate)
                guard lab.lightness > 0.12, lab.lightness < 0.94 else { continue }
                var nearest = Double.infinity
                for reference in references {
                    let other = CoverPalette.lab(reference)
                    let dl = lab.lightness - other.lightness
                    let da = lab.greenRed - other.greenRed
                    let db = lab.blueYellow - other.blueYellow
                    nearest = min(nearest, (dl * dl + da * da + db * db).squareRoot())
                }
                let score = pow(count, 0.45) * (0.20 + min(lab.chroma, 0.25) * 3.2) * nearest
                if score > bestScore {
                    bestScore = score
                    best = candidate
                }
            }
            if let best {
                picked.append(best)
                remaining.removeAll { $0.0 == best }
            }
        }

        func graded(_ colour: CoverPalette.RGB, lightness: Double) -> UIColor {
            if let mapped = CoverPalette.fieldColour(seed: colour, lightness: lightness) {
                return mapped.uiColor
            }
            return colour.uiColor
        }

        let primary = graded(picked.first ?? CoverPalette.RGB(primaryColor: dominant), lightness: 0.46)
        let secondSeed = picked.count > 1 ? picked[1] : nil
        let thirdSeed = picked.count > 2 ? picked[2] : nil
        let secondary = secondSeed.map { graded($0, lightness: 0.48) } ?? AmbientPalette.coolFallback
        let tertiary = thirdSeed.map { graded($0, lightness: 0.42) } ?? graded(picked.first ?? CoverPalette.RGB(primaryColor: dominant), lightness: 0.32)
        return AmbientPalette(primary: primary, secondary: secondary, tertiary: tertiary)
    }
}

private extension CoverPalette.RGB {
    init(primaryColor colour: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        _ = colour.getRed(&r, green: &g, blue: &b, alpha: &a)
        self.init(red: Double(r), green: Double(g), blue: Double(b))
    }
}
