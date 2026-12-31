import Foundation

// Extra effect building blocks for the audio chain. Pure math on Foundation types so the same
// code compiles in the Windows test harness and on iOS. The multiband compander and the
// analog-style saturation follow vitrine's AudioEffects (GPL-3.0, by Vojtěch Škopek and
// contributors), rewritten for Swift.

extension BiquadCoefficients {
    /// RBJ low-pass (Q 0.7071 gives a Butterworth response).
    static func lowPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard sampleRate > 0, frequency > 0, frequency < sampleRate * 0.5, q > 0 else { return .bypass }
        let omega = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosOmega = cos(omega)
        let a0 = 1 + alpha
        return normalized(b0: (1 - cosOmega) / 2, b1: 1 - cosOmega, b2: (1 - cosOmega) / 2,
                          a0: a0, a1: -2 * cosOmega, a2: 1 - alpha)
    }

    /// RBJ high-pass.
    static func highPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard sampleRate > 0, frequency > 0, frequency < sampleRate * 0.5, q > 0 else { return .bypass }
        let omega = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosOmega = cos(omega)
        let a0 = 1 + alpha
        return normalized(b0: (1 + cosOmega) / 2, b1: -(1 + cosOmega), b2: (1 + cosOmega) / 2,
                          a0: a0, a1: -2 * cosOmega, a2: 1 - alpha)
    }

    /// Second-order all-pass, used to keep the summed bands phase-aligned.
    static func allPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard sampleRate > 0, frequency > 0, frequency < sampleRate * 0.5, q > 0 else { return .bypass }
        let omega = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosOmega = cos(omega)
        let a0 = 1 + alpha
        return normalized(b0: 1 - alpha, b1: -2 * cosOmega, b2: 1 + alpha,
                          a0: a0, a1: -2 * cosOmega, a2: 1 - alpha)
    }
}

// MARK: - 七段压缩 / 扩展（多段压缩器）

/// Seven bands split by Linkwitz-Riley crossovers at `frequencies`. Each band's gain follows how far
/// its fast level sits above or below its slow running level: a positive amount pulls peaks down and
/// lifts quiet passages (companding), a negative amount pushes them apart. The gain change is capped
/// at 12 dB and bands quieter than -70 dB are never lifted, so silence stays silent.
enum AudioDSPMultiband {
    static let frequencies: [Double] = [95, 200, 400, 800, 1600, 3400, 7500]
    static let bandCount = frequencies.count
    static let crossoverCount = bandCount - 1
    static let gainLimit: Double = 1
    static let amountScale: Double = 0.6
    static let mostGainDb: Double = 12
    static let quietDb: Double = -70
    static let timeRange: ClosedRange<Double> = 0.05...0.5
    static let defaultTime: Double = 0.2
    static let defaultGains: [Double] = [Double](repeating: 0, count: bandCount)

    static func clamped(_ gains: [Double]) -> [Double] {
        (0..<bandCount).map { index in
            let value = index < gains.count ? gains[index] : 0
            return value.isFinite ? min(max(value, -gainLimit), gainLimit) : 0
        }
    }

    static func isBypass(_ gains: [Double]) -> Bool {
        clamped(gains).allSatisfy { abs($0) < 0.0001 }
    }

    static func clampedTime(_ time: Double) -> Double {
        time.isFinite ? min(max(time, timeRange.lowerBound), timeRange.upperBound) : defaultTime
    }

    /// Envelope coefficients for a time constant in seconds: attack is a tenth of the release, and
    /// the slow running level follows ten times slower.
    static func coefficients(timeConstant: Double, sampleRate: Double) -> (attack: Double, release: Double, settle: Double) {
        let time = clampedTime(timeConstant)
        guard sampleRate > 0 else { return (0, 0, 0) }
        return (
            attack: 1 - exp(-1 / (0.1 * time * sampleRate)),
            release: 1 - exp(-1 / (time * sampleRate)),
            settle: 1 - exp(-1 / (10 * time * sampleRate))
        )
    }

    /// Gain in linear terms for one band given its fast and slow power levels.
    static func bandGain(fastPower: Double, slowPower: Double, amount: Double) -> Double {
        let fastDb = 10 * log10(fastPower + 1e-12)
        let slowDb = 10 * log10(slowPower + 1e-12)
        var gainDb = -amountScale * amount * (fastDb - slowDb)
        gainDb = min(max(gainDb, -mostGainDb), mostGainDb)
        if fastDb < quietDb, gainDb > 0 { gainDb = 0 }
        return pow(10, gainDb / 20)
    }
}

/// Stateful per-channel bank for `AudioDSPMultiband`. One render thread owns it; parameters are
/// passed in on every call so the control side never mutates it. No allocation happens after init.
///
/// Split: a fourth-order Linkwitz-Riley tree. Band k (k < crossoverCount) is
/// HP(0)^2 · … · HP(k−1)^2 · LP(k)^2 and the top band is HP(0)^2 · … · HP(crossoverCount−1)^2,
/// each band starting from the same input with its own filter states. Adjacent LR4 bands overlap
/// by 6 dB at their crossover and are 90° apart there, so with all gains at unity they sum back to
/// the input without extra phase compensation.
final class AudioDSPMultibandCompander {
    private struct Section {
        let coefficients: BiquadCoefficients
    }

    private let sampleRate: Double
    private let crossoverCount: Int
    private let bandSections: [[Section]]
    private var bandStates: [[BiquadState]]
    private var fast = [Double](repeating: 0, count: AudioDSPMultiband.bandCount)
    private var slow = [Double](repeating: 0, count: AudioDSPMultiband.bandCount)
    private var gains = [Double](repeating: 1, count: AudioDSPMultiband.bandCount)
    private var bandLeft = [Double](repeating: 0, count: AudioDSPMultiband.bandCount)
    private var bandRight = [Double](repeating: 0, count: AudioDSPMultiband.bandCount)
    private var primed = false
    private let bandCount = AudioDSPMultiband.bandCount
    private let butterworthQ: Double = 0.7071067811865476

    init(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 44100
        let frequencies = AudioDSPMultiband.frequencies
        var lows: [BiquadCoefficients] = []
        var highs: [BiquadCoefficients] = []
        var passes: [BiquadCoefficients] = []
        for index in 0..<AudioDSPMultiband.crossoverCount {
            let crossover = sqrt(frequencies[index] * frequencies[index + 1])
            guard crossover < 0.46 * self.sampleRate else { break }
            lows.append(.lowPass(frequency: crossover, q: butterworthQ, sampleRate: self.sampleRate))
            highs.append(.highPass(frequency: crossover, q: butterworthQ, sampleRate: self.sampleRate))
            passes.append(.allPass(frequency: crossover, q: butterworthQ, sampleRate: self.sampleRate))
        }
        let usable = lows.count
        crossoverCount = usable
        // Band k (k < usable): HP(0)^2 … HP(k−1)^2 · LP(k)^2 · AP(k+1) … AP(usable−1).
        // The single all-pass of every crossover above k realigns the low band with the bands that
        // went through those crossovers' high-passes: for one crossover LP^2 + HP^2 has unity
        // magnitude and the phase of AP, so HP^2 = AP − LP^2 and the sum telescopes to the input.
        // The top band is HP(0)^2 … HP(usable−1)^2.
        var lists: [[Section]] = []
        for k in 0...usable {
            var list: [Section] = []
            for j in 0..<k {
                list.append(Section(coefficients: highs[j]))
                list.append(Section(coefficients: highs[j]))
            }
            if k < usable {
                list.append(Section(coefficients: lows[k]))
                list.append(Section(coefficients: lows[k]))
                for j in (k + 1)..<usable {
                    list.append(Section(coefficients: passes[j]))
                }
            }
            lists.append(list)
        }
        bandSections = lists
        bandStates = lists.map { list in [BiquadState](repeating: BiquadState(), count: list.count) }
    }

    func reset() {
        for index in bandStates.indices {
            for i in bandStates[index].indices { bandStates[index][i] = BiquadState() }
        }
        for index in fast.indices {
            fast[index] = 0
            slow[index] = 0
            gains[index] = 1
        }
        primed = false
    }

    /// One stereo frame through the band split, level followers and gain application.
    @inline(__always)
    func processFrame(left: Double, right: Double, amounts: UnsafePointer<Double>,
                      attack: Double, release: Double, settle: Double) -> (Double, Double) {
        let bandCount = self.bandCount
        let count = crossoverCount + 1
        for k in 0..<count {
            let sections = bandSections[k]
            var l = left
            var r = right
            for s in 0..<sections.count {
                l = bandStates[k][s].process(l, sections[s].coefficients)
                r = bandStates[k][s].process(r, sections[s].coefficients)
            }
            bandLeft[k] = l
            bandRight[k] = r
        }
        for b in 0..<count {
            let l = bandLeft[b]
            let r = bandRight[b]
            let power = 0.5 * (l * l + r * r)
            let rising = power > fast[b]
            fast[b] += (power - fast[b]) * (rising ? attack : release)
            slow[b] += (power - slow[b]) * settle
        }
        if !primed {
            for b in 0..<count { slow[b] = fast[b] }
            primed = true
        }
        var outLeft = 0.0
        var outRight = 0.0
        for b in 0..<count {
            let amount = b < bandCount ? amounts[b] : 0
            let target = AudioDSPMultiband.bandGain(fastPower: fast[b], slowPower: slow[b], amount: amount)
            // One-pole smoothing of the applied gain avoids zipper noise on abrupt changes.
            gains[b] += (target - gains[b]) * 0.25
            outLeft += bandLeft[b] * gains[b]
            outRight += bandRight[b] * gains[b]
        }
        if outLeft.isFinite, outRight.isFinite {
            return (outLeft, outRight)
        }
        reset()
        return (left, right)
    }

    /// Block convenience used by the tests; identical to calling `processFrame` per frame.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int,
                 gains amounts: [Double], timeConstant: Double) {
        guard frames > 0 else { return }
        let coefficients = AudioDSPMultiband.coefficients(timeConstant: timeConstant, sampleRate: sampleRate)
        let clamped = AudioDSPMultiband.clamped(amounts)
        clamped.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for frame in 0..<frames {
                let (l, r) = processFrame(left: Double(left[frame]), right: Double(right[frame]), amounts: base,
                                          attack: coefficients.attack, release: coefficients.release, settle: coefficients.settle)
                left[frame] = Float(l)
                right[frame] = Float(r)
            }
        }
    }
}
// MARK: - 立体声加宽

/// Scales the side signal by `level / 50` (50 leaves the width unchanged, below narrows the whole
/// side, above widens only the content over 150 Hz so the bass stays centred).
enum AudioDSPWidening {
    static let minLevel: Double = 0
    static let maxLevel: Double = 100
    static let neutralLevel: Double = 50
    static let defaultLevel: Double = 60
    static let highPassFrequency: Double = 150

    static func clamped(_ level: Double) -> Double {
        level.isFinite ? min(max(level, minLevel), maxLevel) : defaultLevel
    }

    static func isBypass(_ level: Double) -> Bool {
        abs(clamped(level) - neutralLevel) < 0.01
    }
}

final class AudioDSPWidener {
    private let highPass: BiquadCoefficients
    private var sideState = BiquadState()

    init(sampleRate: Double) {
        let rate = sampleRate > 0 ? sampleRate : 44100
        highPass = .highPass(frequency: AudioDSPWidening.highPassFrequency, q: 0.7071067811865476, sampleRate: rate)
    }

    func reset() {
        sideState = BiquadState()
    }

    @inline(__always)
    func processFrame(left: Double, right: Double, level: Double) -> (Double, Double) {
        let sideScale = AudioDSPWidening.clamped(level) / AudioDSPWidening.neutralLevel
        let extra = sideScale - 1
        let mid = 0.5 * (left + right)
        var side = 0.5 * (left - right)
        if extra > 0 {
            // Widening adds the high-passed side back, so lows stay centred.
            side += extra * sideState.process(side, highPass)
        } else {
            side *= sideScale
        }
        let outLeft = mid + side
        let outRight = mid - side
        guard outLeft.isFinite, outRight.isFinite else { return (left, right) }
        return (outLeft, outRight)
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, level: Double) {
        for frame in 0..<max(frames, 0) {
            let (l, r) = processFrame(left: Double(left[frame]), right: Double(right[frame]), level: level)
            left[frame] = Float(l)
            right[frame] = Float(r)
        }
    }
}

// MARK: - 动态低音增强

/// A low shelf at 100 Hz lifting by up to `maxGainDb`, but less while the lows are already loud: the
/// detector (a 150 Hz low-pass on the mono sum) must stay under a -3 dBFS knee, so the boost backs
/// off as the bass peaks approach full scale.
enum AudioDSPBassLift {
    static let minGainDb: Double = 1
    static let maxGainDb: Double = 15
    static let defaultGainDb: Double = 6
    static let shelfFrequency: Double = 100
    static let detectorFrequency: Double = 150
    static let kneeDb: Double = -3
    static let step = 32

    static func clamped(_ gainDb: Double) -> Double {
        gainDb.isFinite ? min(max(gainDb, minGainDb), maxGainDb) : defaultGainDb
    }
}

final class AudioDSPBassBoost {
    private let sampleRate: Double
    private let detector: BiquadCoefficients
    private var detectorState = BiquadState()
    private var shelfLeft = BiquadState()
    private var shelfRight = BiquadState()
    private var shelf: BiquadCoefficients
    private var level = 0.0
    private var gain = 0.0
    private var lastDesignedGain = 0.0
    private var levelAttack = 0.0
    private var levelRelease = 0.0
    private var gainAttack = 0.0
    private var gainRelease = 0.0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 44100
        detector = .lowPass(frequency: AudioDSPBassLift.detectorFrequency, q: 0.7071067811865476, sampleRate: self.sampleRate)
        shelf = .lowShelf(frequency: AudioDSPBassLift.shelfFrequency, gainDb: 0, slope: 1, sampleRate: self.sampleRate)
        levelAttack = exp(-1 / (0.005 * self.sampleRate))
        levelRelease = exp(-1 / (0.2 * self.sampleRate))
        gainAttack = exp(-Double(AudioDSPBassLift.step) / (0.01 * self.sampleRate))
        gainRelease = exp(-Double(AudioDSPBassLift.step) / (0.3 * self.sampleRate))
    }

    func reset() {
        detectorState = BiquadState()
        shelfLeft = BiquadState()
        shelfRight = BiquadState()
        level = 0
        gain = 0
        lastDesignedGain = 0
        shelf = .lowShelf(frequency: AudioDSPBassLift.shelfFrequency, gainDb: 0, slope: 1, sampleRate: sampleRate)
    }

    @inline(__always)
    func processFrame(left: Double, right: Double, maxGainDb: Double) -> (Double, Double) {
        // The detector runs every sample; the shelf gain is redesigned only when it moved enough.
        let low = abs(detectorState.process(0.5 * (left + right), detector))
        let levelCoefficient = low > level ? levelAttack : levelRelease
        level = low + (level - low) * levelCoefficient
        let levelDb = 20 * log10(level + 1e-9)
        let target = max(0, min(AudioDSPBassLift.clamped(maxGainDb), AudioDSPBassLift.kneeDb - levelDb))
        let gainCoefficient = target < gain ? gainAttack : gainRelease
        gain = target + (gain - target) * gainCoefficient
        if abs(gain - lastDesignedGain) > 0.005 {
            lastDesignedGain = gain
            shelf = .lowShelf(frequency: AudioDSPBassLift.shelfFrequency, gainDb: gain, slope: 1, sampleRate: sampleRate)
        }
        let outLeft = shelf.isBypass ? left : shelfLeft.process(left, shelf)
        let outRight = shelf.isBypass ? right : shelfRight.process(right, shelf)
        guard outLeft.isFinite, outRight.isFinite else { return (left, right) }
        return (outLeft, outRight)
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, maxGainDb: Double) {
        for frame in 0..<max(frames, 0) {
            let (l, r) = processFrame(left: Double(left[frame]), right: Double(right[frame]), maxGainDb: maxGainDb)
            left[frame] = Float(l)
            right[frame] = Float(r)
        }
    }
}
// MARK: - 混响（Freeverb 结构）

/// Nine room presets built on a Schroeder/Freeverb network: eight damped comb filters in parallel,
/// then four all-pass filters in series per channel. `amount` scales the preset's wet mix from 0
/// (dry) to 100 (twice the preset's own wet level).
enum AudioDSPReverb {
    struct Preset {
        let roomSize: Double
        let damping: Double
        let wet: Double
    }

    static let presetCount = 9
    static let defaultPreset = 5
    static let defaultAmount: Double = 50
    static let amountRange: ClosedRange<Double> = 0...100
    static let amountStep: Double = 1
    static let combTunings: [Int] = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    static let allPassTunings: [Int] = [556, 441, 341, 225]
    static let stereoSpread = 23

    static let presets: [Preset] = [
        Preset(roomSize: 0.30, damping: 0.55, wet: 0.12),  // ambience
        Preset(roomSize: 0.42, damping: 0.50, wet: 0.18),  // small room
        Preset(roomSize: 0.52, damping: 0.48, wet: 0.22),  // medium room
        Preset(roomSize: 0.64, damping: 0.45, wet: 0.24),  // large room
        Preset(roomSize: 0.58, damping: 0.25, wet: 0.25),  // chamber
        Preset(roomSize: 0.62, damping: 0.15, wet: 0.22),  // plate
        Preset(roomSize: 0.74, damping: 0.38, wet: 0.25),  // small hall
        Preset(roomSize: 0.82, damping: 0.32, wet: 0.28),  // large hall
        Preset(roomSize: 0.90, damping: 0.22, wet: 0.30),  // cathedral
    ]

    static func clampedPreset(_ index: Int) -> Int {
        min(max(index, 0), presetCount - 1)
    }

    static func clampedAmount(_ amount: Double) -> Double {
        amount.isFinite ? min(max(amount, amountRange.lowerBound), amountRange.upperBound) : defaultAmount
    }
}

final class AudioDSPFreeverbReverb {
    private var combBuffers: [UnsafeMutablePointer<Float>] = []
    private var combLengths: [Int] = []
    private var combPositions: [Int] = []
    private var combFilters: [Float] = []
    private var allPassBuffers: [UnsafeMutablePointer<Float>] = []
    private var allPassLengths: [Int] = []
    private var allPassPositions: [Int] = []
    private let combCount = AudioDSPReverb.combTunings.count
    private let allPassCount = AudioDSPReverb.allPassTunings.count

    init(sampleRate: Double) {
        let rate = sampleRate > 0 ? sampleRate : 44100
        let scale = rate / 44100
        for channel in 0..<2 {
            for tuning in AudioDSPReverb.combTunings {
                let length = max(1, Int(Double(tuning + channel * AudioDSPReverb.stereoSpread) * scale))
                let buffer = UnsafeMutablePointer<Float>.allocate(capacity: length)
                buffer.initialize(repeating: 0, count: length)
                combBuffers.append(buffer)
                combLengths.append(length)
                combPositions.append(0)
                combFilters.append(0)
            }
            for tuning in AudioDSPReverb.allPassTunings {
                let length = max(1, Int(Double(tuning + channel * AudioDSPReverb.stereoSpread) * scale))
                let buffer = UnsafeMutablePointer<Float>.allocate(capacity: length)
                buffer.initialize(repeating: 0, count: length)
                allPassBuffers.append(buffer)
                allPassLengths.append(length)
                allPassPositions.append(0)
            }
        }
    }

    deinit {
        for index in combBuffers.indices {
            combBuffers[index].deinitialize(count: combLengths[index])
            combBuffers[index].deallocate()
        }
        for index in allPassBuffers.indices {
            allPassBuffers[index].deinitialize(count: allPassLengths[index])
            allPassBuffers[index].deallocate()
        }
    }

    func reset() {
        for index in combBuffers.indices { combBuffers[index].update(repeating: 0, count: combLengths[index]) }
        for index in combPositions.indices { combPositions[index] = 0 }
        for index in combFilters.indices { combFilters[index] = 0 }
        for index in allPassBuffers.indices { allPassBuffers[index].update(repeating: 0, count: allPassLengths[index]) }
        for index in allPassPositions.indices { allPassPositions[index] = 0 }
    }

    /// Returns the stereo wet signal for one frame; the caller mixes it in at the desired wet amount.
    @inline(__always)
    func processFrame(left: Double, right: Double, roomSize: Double, damping: Double, wet: Double) -> (Float, Float) {
        let input = Float((left + right) * 0.015)
        let feedback = Float(roomSize)
        let damp = Float(damping)
        var leftWet: Float = 0
        var rightWet: Float = 0
        for channel in 0..<2 {
            let combBase = channel * combCount
            var accumulator: Float = 0
            for c in 0..<combCount {
                let index = combBase + c
                let buffer = combBuffers[index]
                let position = combPositions[index]
                let output = buffer[position]
                combFilters[index] = output * (1 - damp) + combFilters[index] * damp
                let written = input + combFilters[index] * feedback
                buffer[position] = written.isFinite ? written : 0
                combPositions[index] = position + 1 >= combLengths[index] ? 0 : position + 1
                accumulator += output
            }
            let passBase = channel * allPassCount
            for a in 0..<allPassCount {
                let index = passBase + a
                let buffer = allPassBuffers[index]
                let position = allPassPositions[index]
                let buffered = buffer[position]
                let output = -accumulator + buffered
                let written = accumulator + buffered * 0.5
                buffer[position] = written.isFinite ? written : 0
                allPassPositions[index] = position + 1 >= allPassLengths[index] ? 0 : position + 1
                accumulator = output
            }
            let wetSignal = accumulator * Float(wet)
            if channel == 0 { leftWet = wetSignal } else { rightWet = wetSignal }
        }
        return (leftWet.isFinite ? leftWet : 0, rightWet.isFinite ? rightWet : 0)
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, preset: Int, amount: Double) {
        let selected = AudioDSPReverb.presets[AudioDSPReverb.clampedPreset(preset)]
        let wet = selected.wet * AudioDSPReverb.clampedAmount(amount) / 100
        for frame in 0..<max(frames, 0) {
            let (l, r) = processFrame(left: Double(left[frame]), right: Double(right[frame]),
                                      roomSize: selected.roomSize, damping: selected.damping, wet: wet)
            left[frame] += l
            right[frame] += r
        }
    }
}

// MARK: - 模拟染色（电子管软削波）

/// An asymmetric soft clip (tanh with a small bias) that adds mostly even harmonics and keeps quiet
/// material at its own level. The signal is oversampled 2x with a short windowed-sinc half-band
/// filter around the nonlinearity and then DC-blocked. The idea follows vitrine's SGDSPDynamics.m
/// (GPL-3.0); this version uses a plain polyphase half-band pair instead of a minimum-phase one.
enum AudioDSPTube {
    static let driveRange: ClosedRange<Double> = 0...18
    static let defaultDriveDb: Double = 4
    static let bias: Float = 0.25
    /// Taps of the half-band low-pass (even number). Its even and odd phases each sum to about 1.
    static let taps = 24
    static let phaseTaps = taps / 2

    static func clamped(_ driveDb: Double) -> Double {
        driveDb.isFinite ? min(max(driveDb, driveRange.lowerBound), driveRange.upperBound) : defaultDriveDb
    }

    /// Half-band low-pass with cutoff at a quarter of the sampling rate, gain 2 for interpolation:
    /// h[n] = 2 · 0.5 · sinc(0.5 · (n − centre)) · Blackman window. Even-index taps interpolate
    /// the even upsampled outputs, odd-index taps the odd ones. Both phases are symmetric.
    static let evenPhase: [Float] = makePhase(offset: 0)
    static let oddPhase: [Float] = makePhase(offset: 1)

    private static func makePhase(offset: Int) -> [Float] {
        let center = Double(taps - 1) / 2
        var filter = [Float](repeating: 0, count: phaseTaps)
        for j in 0..<phaseTaps {
            let index = 2 * j + offset
            let m = Double(index) - center
            let sinc = abs(m) < 1e-9 ? 1.0 : sin(Double.pi * m / 2) / (Double.pi * m / 2)
            let window = 0.42 - 0.5 * cos(2 * Double.pi * Double(index) / Double(taps - 1))
                + 0.08 * cos(4 * Double.pi * Double(index) / Double(taps - 1))
            filter[j] = Float(sinc * window)
        }
        return filter
    }
}

final class AudioDSPTubeStage {
    private var dcCoefficient: Double = 0
    private var dcIn: (Double, Double) = (0, 0)
    private var dcOut: (Double, Double) = (0, 0)
    private let evenPhase: [Float]
    private let oddPhase: [Float]
    private let phase: Int
    // Per channel, newest first. inputHistory holds the last `phase` input samples; evenShaped and
    // oddShaped hold the shaped upsampled outputs of the last `phase + 1` frames.
    private var inputHistory: [[Float]]
    private var evenShaped: [[Float]]
    private var oddShaped: [[Float]]

    init(sampleRate: Double) {
        let rate = sampleRate > 0 ? sampleRate : 44100
        evenPhase = AudioDSPTube.evenPhase
        oddPhase = AudioDSPTube.oddPhase
        phase = AudioDSPTube.phaseTaps
        dcCoefficient = exp(-2 * Double.pi * 10 / rate)
        inputHistory = [[Float]](repeating: [Float](repeating: 0, count: AudioDSPTube.phaseTaps), count: 2)
        evenShaped = [[Float]](repeating: [Float](repeating: 0, count: AudioDSPTube.phaseTaps + 1), count: 2)
        oddShaped = [[Float]](repeating: [Float](repeating: 0, count: AudioDSPTube.phaseTaps + 1), count: 2)
    }

    func reset() {
        for channel in 0..<2 {
            for i in 0..<phase { inputHistory[channel][i] = 0 }
            for i in 0...(phase) {
                evenShaped[channel][i] = 0
                oddShaped[channel][i] = 0
            }
        }
        dcIn = (0, 0)
        dcOut = (0, 0)
    }

    @inline(__always)
    private func shape(_ value: Float, drive: Float, normalize: Float, offset: Float) -> Float {
        let pushed = value * drive + AudioDSPTube.bias
        return (tanh(pushed) - offset) * normalize
    }

    /// `driveDb` sets how hard the curve is pushed; quiet material passes near its own level.
    @inline(__always)
    func processFrame(left: Double, right: Double, driveDb: Double) -> (Double, Double) {
        let drive = Float(0.5 * pow(10, AudioDSPTube.clamped(driveDb) / 20))
        let bias = AudioDSPTube.bias
        let slope = 1 - tanh(bias) * tanh(bias)
        let normalize = 1 / (drive * slope)
        let offset = tanh(bias)
        let count = phase
        var output: (Double, Double) = (0, 0)
        for channel in 0..<2 {
            let x = Float(channel == 0 ? left : right)
            for j in stride(from: count - 1, through: 1, by: -1) {
                inputHistory[channel][j] = inputHistory[channel][j - 1]
            }
            for j in stride(from: count, through: 1, by: -1) {
                evenShaped[channel][j] = evenShaped[channel][j - 1]
                oddShaped[channel][j] = oddShaped[channel][j - 1]
            }
            inputHistory[channel][0] = x
            // Upsample: the even output reads the newest input through the even phase, the odd
            // output sits half an input sample later and uses the odd phase on the same history.
            var evenInput: Float = 0
            var oddInput: Float = 0
            for j in 0..<count {
                let value = inputHistory[channel][j]
                evenInput += evenPhase[j] * value
                oddInput += oddPhase[j] * value
            }
            evenShaped[channel][0] = shape(evenInput, drive: drive, normalize: normalize, offset: offset)
            oddShaped[channel][0] = shape(oddInput, drive: drive, normalize: normalize, offset: offset)
            // Decimate with the same half-band at unity gain (its taps sum to 2 for interpolation):
            // even taps read the shaped even outputs of frames n, n−1, … (index j); odd tap j reads
            // the shaped odd output of frame n−j−1 (index j+1).
            var sum: Float = 0
            for j in 0..<count {
                sum += evenPhase[j] * evenShaped[channel][j] + oddPhase[j] * oddShaped[channel][j + 1]
            }
            sum *= 0.5
            let s = Double(sum)
            let inState = channel == 0 ? dcIn.0 : dcIn.1
            let outState = channel == 0 ? dcOut.0 : dcOut.1
            let out = s - inState + dcCoefficient * outState
            if channel == 0 {
                dcIn.0 = s
                dcOut.0 = out
                output.0 = out
            } else {
                dcIn.1 = s
                dcOut.1 = out
                output.1 = out
            }
        }
        guard output.0.isFinite, output.1.isFinite else { return (left, right) }
        return output
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, driveDb: Double) {
        for frame in 0..<max(frames, 0) {
            let (l, r) = processFrame(left: Double(left[frame]), right: Double(right[frame]), driveDb: driveDb)
            left[frame] = Float(l)
            right[frame] = Float(r)
        }
    }
}

/// The stateful effect stages for one sample rate, built on the control thread and then owned by
/// the render thread. Creating it allocates; calling `reset` or any `processFrame` does not.
final class AudioDSPExtrasStages {
    let multiband: AudioDSPMultibandCompander
    let widener: AudioDSPWidener
    let bass: AudioDSPBassBoost
    let reverb: AudioDSPFreeverbReverb
    let tube: AudioDSPTubeStage

    init(sampleRate: Double) {
        multiband = AudioDSPMultibandCompander(sampleRate: sampleRate)
        widener = AudioDSPWidener(sampleRate: sampleRate)
        bass = AudioDSPBassBoost(sampleRate: sampleRate)
        reverb = AudioDSPFreeverbReverb(sampleRate: sampleRate)
        tube = AudioDSPTubeStage(sampleRate: sampleRate)
    }

    func reset() {
        multiband.reset()
        widener.reset()
        bass.reset()
        reverb.reset()
        tube.reset()
    }
}
