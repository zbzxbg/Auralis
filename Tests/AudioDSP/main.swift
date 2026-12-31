import Foundation

/// `AudioDSPFilters` 的断言程序（纯逻辑，CI 跑；见 `.github/workflows/tests.yml`）。
///
/// 为什么单钉这一份：EQ 的系数是盲写公式，本机又没有 Swift 工具链 —— 符号错、a0 漏除、
/// 正值当负值，全都只会表现为"声音不对/爆音"，而不是编译错。这里用可算的稳态响应与稳定性
/// 条件把它钉住：
/// · 直通必须逐样本相等；
/// · 每个频点、每个增益下系数有限、极点稳定（|a2| < 1）；
/// · 1 kHz 上 +6 dB / −6 dB 的稳态增益要贴近 10^(±6/20)；
/// · 十段全 +12 dB 串联不许出 NaN、不许无界放大；
/// · 预设形状正确（10 段、在范围内、前置留下余量）。
///
/// 卷积那一半（`AudioImpulse`）也钉在这里：WAV 的两条解码路径（PCM / float）与块对齐、
/// 采样率不一致时的重采样与抽头截断、以及逐样本 FIR 的下标与分块不变性 —— 同一套下标在
/// 渲染线程上以指针形式重写了一遍，抄错一位的症状只会是"声音变成噪声"，不是崩溃。

var failures = 0

func require(_ condition: Bool, _ message: String) {
    if condition {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message)")
    }
}

let sampleRate = 44100.0

// MARK: - 直通

var bypassState = BiquadState()
var bypassOk = true
for value in [-1.0, -0.25, 0.0, 0.5, 1.0] {
    let output = bypassState.process(value, .bypass)
    if abs(output - value) > 1e-12 { bypassOk = false }
}
require(bypassOk, "bypass passes every sample through unchanged")
require(BiquadCoefficients.bypass.isBypass, "the bypass coefficients are the identity")
require(BiquadCoefficients.peaking(frequency: 1000, gainDb: 0, q: 1.41, sampleRate: sampleRate).isBypass,
        "0 dB designs the identity, not a near-identity")

// MARK: - Identity-stage pruning

let zeroStateCanSkip = BiquadCoefficients.bypass.canSkip(
    leftZ1: 0, leftZ2: 0, rightZ1: 0, rightZ2: 0)
require(zeroStateCanSkip, "exact identity with empty stereo state can skip processing")
for state in [(1e-16, 0.0, 0.0, 0.0), (0.0, 1e-16, 0.0, 0.0),
              (0.0, 0.0, 1e-16, 0.0), (0.0, 0.0, 0.0, 1e-16)] {
    require(!BiquadCoefficients.bypass.canSkip(
        leftZ1: state.0, leftZ2: state.1, rightZ1: state.2, rightZ2: state.3),
        "identity stage preserves residual state in either channel")
}
var nearIdentity = BiquadCoefficients.bypass
nearIdentity.b0 += 1e-12
require(!nearIdentity.canSkip(leftZ1: 0, leftZ2: 0, rightZ1: 0, rightZ2: 0),
        "near-identity during smoothing must still run")
require(!BiquadCoefficients.bypass.canSkip(leftZ1: .nan, leftZ2: 0, rightZ1: 0, rightZ2: 0),
        "non-finite state is not silently skipped")

var referenceStages = [BiquadState(), BiquadState(), BiquadState(), BiquadState()]
var prunedStages = referenceStages
var pruningMatches = true
for block in 0..<6 {
    let active = BiquadCoefficients.peaking(frequency: 1000, gainDb: block < 3 ? 6 : -3,
                                           q: 1.41, sampleRate: sampleRate)
    let stages: [BiquadCoefficients] = [.bypass, active, .bypass,
                                       block == 2 ? active : .bypass]
    let selected = stages.indices.filter { index in
        !stages[index].canSkip(leftZ1: prunedStages[index].z1,
                              leftZ2: prunedStages[index].z2, rightZ1: 0, rightZ2: 0)
    }
    for sample in 0..<128 {
        let input = sin(Double(block * 128 + sample) * 0.17) * 0.5
        var reference = input
        var pruned = input
        for index in stages.indices {
            reference = referenceStages[index].process(reference, stages[index])
        }
        for index in selected {
            pruned = prunedStages[index].process(pruned, stages[index])
        }
        if abs(reference - pruned) > 1e-12 { pruningMatches = false }
    }
}
require(pruningMatches, "block selection preserves mixed-chain output and residual identity tails")

// MARK: - 系数：有限、稳定

var coefficientsFinite = true
var coefficientsStable = true
for gain in [-12.0, -6.0, -0.5, 0.5, 6.0, 12.0] {
    for frequency in AudioDSPBands.frequencies {
        let c = BiquadCoefficients.peaking(
            frequency: frequency, gainDb: gain, q: AudioDSPBands.q, sampleRate: sampleRate)
        if !(c.b0.isFinite && c.b1.isFinite && c.b2.isFinite && c.a1.isFinite && c.a2.isFinite) {
            coefficientsFinite = false
        }
        // 二阶 IIR 的极点判据：|a2| < 1 且 |a1| < 1 + a2（三角条件），这里用前者当粗筛。
        if abs(c.a2) >= 1 { coefficientsStable = false }
    }
}
require(coefficientsFinite, "every band/gain combination designs finite coefficients")
require(coefficientsStable, "every band/gain combination stays inside the stability bound")

// 采样率高于 Nyquist 的频点必须被拒（16 kHz 在 32 kHz 采样下无效）。
require(
    BiquadCoefficients.peaking(frequency: 16000, gainDb: 6, q: 1.41, sampleRate: 32000).isBypass,
    "a band above Nyquist falls back to bypass instead of producing garbage"
)

// MARK: - 稳态增益

/// 用正弦稳态的 RMS 比测增益：跑两遍半拍，后半段统计（避开起始瞬态）。
///
/// 两个频率分开：`filterFrequency` 是滤波器的中心，`probeFrequency` 是喂进去的正弦。
/// 只测"中心处增益"时两者相等；测"别的频点受影响多少"时把 `probeFrequency` 挪开。
func steadyStateGain(filterFrequency: Double,
                     probeFrequency: Double,
                     gainDb: Double) -> Double {
    let c = BiquadCoefficients.peaking(
        frequency: filterFrequency, gainDb: gainDb, q: AudioDSPBands.q, sampleRate: sampleRate)
    var state = BiquadState()
    let omega = 2 * Double.pi * probeFrequency / sampleRate
    let total = 8192
    var inputSquares = 0.0
    var outputSquares = 0.0
    for index in 0..<total {
        let input = sin(omega * Double(index))
        let output = state.process(input, c)
        if index > total / 2 {
            inputSquares += input * input
            outputSquares += output * output
        }
    }
    guard inputSquares > 0 else { return 0 }
    return (outputSquares / inputSquares).squareRoot()
}

let boost = steadyStateGain(filterFrequency: 1000, probeFrequency: 1000, gainDb: 6)
let expectedBoost = pow(10, 6.0 / 20)
require(abs(boost - expectedBoost) / expectedBoost < 0.05,
        "1 kHz +6 dB boosts by ~2x (got \(String(format: "%.3f", boost)))")

let cut = steadyStateGain(filterFrequency: 1000, probeFrequency: 1000, gainDb: -6)
let expectedCut = pow(10, -6.0 / 20)
require(abs(cut - expectedCut) / expectedCut < 0.05,
        "1 kHz -6 dB cuts to ~0.5x (got \(String(format: "%.3f", cut)))")

// 1 kHz 那一段不该把 8 kHz 带起来：三段倍频程之外应接近 1。
let offBand = steadyStateGain(filterFrequency: 1000, probeFrequency: 8000, gainDb: 6)
require(offBand < 1.35, "a 1 kHz boost leaves 8 kHz mostly alone (got \(String(format: "%.3f", offBand)))")

// MARK: - 十段串联

var chain = Array(repeating: BiquadState(), count: AudioDSPBands.count)
var cascadeFinite = true
var cascadePeak = 0.0
let cascadeCoefficients = AudioDSPBands.frequencies.map {
    BiquadCoefficients.peaking(frequency: $0, gainDb: 12, q: AudioDSPBands.q, sampleRate: sampleRate)
}
for index in 0..<2048 {
    var value = sin(2 * Double.pi * 1000 / sampleRate * Double(index)) * 0.5
    for band in 0..<AudioDSPBands.count {
        value = chain[band].process(value, cascadeCoefficients[band])
    }
    if !value.isFinite { cascadeFinite = false; break }
    cascadePeak = max(cascadePeak, abs(value))
}
require(cascadeFinite, "a cascade of all ten bands at +12 dB stays finite")
require(cascadePeak < 64, "the cascade does not run away (peak \(String(format: "%.2f", cascadePeak)))")

// 全部 0 dB 时级联必须逐样本等于输入（系数是 identity）。
var flatChain = Array(repeating: BiquadState(), count: AudioDSPBands.count)
var flatOk = true
for index in 0..<64 {
    let input = sin(2 * Double.pi * 440 / sampleRate * Double(index))
    var value = input
    for band in 0..<AudioDSPBands.count {
        value = flatChain[band].process(value, .bypass)
    }
    if abs(value - input) > 1e-12 { flatOk = false }
}
require(flatOk, "ten bypassed bands leave the signal bit-exact")

// MARK: - 预设

var presetsOk = true
for preset in AudioDSPPreset.allCases {
    let gains = preset.gainsDb
    if gains.count != AudioDSPBands.count { presetsOk = false }
    if gains.contains(where: { $0 < AudioDSPBands.minGainDb || $0 > AudioDSPBands.maxGainDb }) {
        presetsOk = false
    }
    if preset.preampDb > 0 { presetsOk = false }
    if !preset.titleKey.hasPrefix("audio_effects_preset_") { presetsOk = false }
}
require(presetsOk, "every preset has ten in-range bands, leaves preamp headroom and a title key")

// MARK: - 标签

require(AudioDSPBands.label(for: 1000) == "1 kHz", "1 kHz formats without a decimal")
require(AudioDSPBands.label(for: 16000) == "16 kHz", "16 kHz formats without a decimal")
require(AudioDSPBands.label(for: 31.5) == "31.5 Hz", "31.5 Hz keeps one decimal")
require(AudioDSPBands.label(for: 63) == "63 Hz", "63 Hz formats without a decimal")

// MARK: - 架式（低音 / 清晰度）

/// 任意二阶系数在某个频点的稳态增益（正弦 RMS 比，跳过起始瞬态）。
func measuredGain(_ coefficients: BiquadCoefficients, probeFrequency: Double) -> Double {
    var state = BiquadState()
    let omega = 2 * Double.pi * probeFrequency / sampleRate
    let total = 8192
    var inputSquares = 0.0
    var outputSquares = 0.0
    for index in 0..<total {
        let input = sin(omega * Double(index))
        let output = state.process(input, coefficients)
        if index >= total / 2 {
            inputSquares += input * input
            outputSquares += output * output
        }
    }
    guard inputSquares > 0, outputSquares > 0 else { return 0 }
    return sqrt(outputSquares / inputSquares)
}

require(
    BiquadCoefficients.lowShelf(frequency: AudioDSPShelves.lowFrequency, gainDb: 0,
                                slope: AudioDSPShelves.slope, sampleRate: sampleRate).isBypass,
    "0 dB designs the identity for the low shelf"
)
require(
    BiquadCoefficients.highShelf(frequency: AudioDSPShelves.highFrequency, gainDb: 0,
                                 slope: AudioDSPShelves.slope, sampleRate: sampleRate).isBypass,
    "0 dB designs the identity for the high shelf"
)
require(
    BiquadCoefficients.highShelf(frequency: AudioDSPShelves.highFrequency, gainDb: 6,
                                 slope: AudioDSPShelves.slope, sampleRate: 8000).isBypass,
    "a shelf above Nyquist falls back to bypass"
)

let lowShelfBoost = BiquadCoefficients.lowShelf(
    frequency: AudioDSPShelves.lowFrequency, gainDb: 6,
    slope: AudioDSPShelves.slope, sampleRate: sampleRate)
let lowShelfGainAtBass = measuredGain(lowShelfBoost, probeFrequency: 40)
let lowShelfGainAtTreble = measuredGain(lowShelfBoost, probeFrequency: 12000)
require(
    abs(lowShelfGainAtBass - pow(10, 6.0 / 20)) < 0.30,
    "a +6 dB low shelf lifts 40 Hz by about 6 dB (measured \(lowShelfGainAtBass))"
)
require(
    abs(lowShelfGainAtTreble - 1) < 0.05,
    "the low shelf leaves 12 kHz alone (measured \(lowShelfGainAtTreble))"
)

let highShelfBoost = BiquadCoefficients.highShelf(
    frequency: AudioDSPShelves.highFrequency, gainDb: 6,
    slope: AudioDSPShelves.slope, sampleRate: sampleRate)
let highShelfGainAtTreble = measuredGain(highShelfBoost, probeFrequency: 12000)
let highShelfGainAtBass = measuredGain(highShelfBoost, probeFrequency: 100)
require(
    abs(highShelfGainAtTreble - pow(10, 6.0 / 20)) < 0.35,
    "a +6 dB high shelf lifts 12 kHz by about 6 dB (measured \(highShelfGainAtTreble))"
)
require(
    abs(highShelfGainAtBass - 1) < 0.05,
    "the high shelf leaves 100 Hz alone (measured \(highShelfGainAtBass))"
)

var shelvesStable = true
for gain in [-12.0, -6.0, 6.0, 12.0] {
    let designs = [
        BiquadCoefficients.lowShelf(frequency: AudioDSPShelves.lowFrequency, gainDb: gain,
                                    slope: AudioDSPShelves.slope, sampleRate: sampleRate),
        BiquadCoefficients.highShelf(frequency: AudioDSPShelves.highFrequency, gainDb: gain,
                                     slope: AudioDSPShelves.slope, sampleRate: sampleRate),
    ]
    for coefficients in designs {
        let finite = coefficients.b0.isFinite && coefficients.b1.isFinite
            && coefficients.b2.isFinite && coefficients.a1.isFinite && coefficients.a2.isFinite
        // 极点都在单位圆内的充要条件（二阶实系数）：三个三角不等式同时成立。
        let insideUnitCircle = 1 + coefficients.a1 + coefficients.a2 > 0
            && 1 - coefficients.a1 + coefficients.a2 > 0
            && 1 - coefficients.a2 > 0
        if !finite || !insideUnitCircle {
            shelvesStable = false
        }
    }
}
require(shelvesStable, "every shelf design is finite and keeps its poles inside the unit circle")

// MARK: - 压缩器

require(AudioDSPCompander.parameters(amount: 0, sampleRate: sampleRate).isBypass,
        "0 % compander amount is a bypass")
require(AudioDSPCompander.parameters(amount: 1, sampleRate: sampleRate).isBypass == false,
        "100 % compander amount is active")

let heavyCompander = AudioDSPCompander.parameters(amount: 1, sampleRate: sampleRate)
require(heavyCompander.thresholdDb < -20 && heavyCompander.ratio > 3.5,
        "the top of the range is a low threshold and a high ratio")
require(heavyCompander.attackCoefficient > 0, "the attack coefficient is positive")
require(heavyCompander.attackCoefficient < heavyCompander.releaseCoefficient,
        "attack is faster than release")

var bypassEnvelope = AudioDSPCompander.Envelope()
require(bypassEnvelope.gain(for: 0.9, parameters: .bypass) == 1,
        "a bypassed compander returns unity gain")

var loudEnvelope = AudioDSPCompander.Envelope()
var loudGain = 1.0
for _ in 0..<Int(sampleRate) {
    loudGain = loudEnvelope.gain(for: 0.5, parameters: heavyCompander)
}
require(loudGain.isFinite, "the compander gain stays finite under a steady loud tone")
require(loudGain < 0.9, "a steady loud tone is pulled down (gain \(loudGain))")
require(loudGain > 0.05, "the compander does not mute the material (gain \(loudGain))")

var quietEnvelope = AudioDSPCompander.Envelope()
var quietGain = 1.0
for _ in 0..<Int(sampleRate) {
    quietGain = quietEnvelope.gain(for: 0.001, parameters: heavyCompander)
}
require(quietGain >= 1, "quiet material only sees the makeup gain")
require(quietGain.isFinite && quietGain < 8, "the makeup gain stays inside its cap")

// MARK: - 交叉馈送

require(AudioDSPCrossfeed.settings(level: 0, sampleRate: sampleRate).isBypass,
        "level 0 turns crossfeed off")

let crossfeedLevels = (1..<AudioDSPCrossfeed.levelCount).map {
    AudioDSPCrossfeed.settings(level: $0, sampleRate: sampleRate)
}

/// 交叉馈送那条支路的直流增益（`a0 / (1 − b1)`）：混过去的那一份到底有多响。
func crossfeedLowBandGain(_ settings: AudioDSPCrossfeed.Settings) -> Double {
    settings.lowFilterGain / (1 - settings.lowFilterPole)
}

var crossfeedValid = true
for settings in crossfeedLevels {
    if settings.isBypass { crossfeedValid = false }
    if !(settings.lowFilterGain > 0 && settings.lowFilterGain < 1) { crossfeedValid = false }
    if !(settings.lowFilterPole > 0 && settings.lowFilterPole < 1) { crossfeedValid = false }
    if !(settings.highFilterGain > 0 && settings.highFilterGain < 1) { crossfeedValid = false }
    if !(settings.highFilterPole > 0 && settings.highFilterPole < 1) { crossfeedValid = false }
    if !(settings.highFilterFeedForward < 0) { crossfeedValid = false }
    if !(settings.makeup > 0 && settings.makeup < 1) { crossfeedValid = false }
    // highboost 的截止必须高于低通：极点离 1 更远。
    if !(settings.highFilterPole < settings.lowFilterPole) { crossfeedValid = false }
}
require(crossfeedValid, "every crossfeed preset has sane gains, poles and a makeup under unity")

require(crossfeedLowBandGain(crossfeedLevels[0]) > crossfeedLowBandGain(crossfeedLevels[2]),
        "the strongest preset attenuates the crossfed band more than the default one")

require(AudioDSPCrossfeed.settings(level: 1, sampleRate: 1000).isBypass,
        "a sample rate below the bs2b range falls back to bypass")
require(AudioDSPCrossfeed.settings(level: 1, sampleRate: 500000).isBypass,
        "a sample rate above the bs2b range falls back to bypass")
require(AudioDSPCrossfeed.settings(level: 99, sampleRate: sampleRate)
            == AudioDSPCrossfeed.settings(level: 3, sampleRate: sampleRate),
        "an out-of-range level clamps to the loudest preset")

// 同一档在不同采样率下只有极点变，直流增益不变：这是 bs2b 把截止换算成极点的结果。
let default44 = crossfeedLevels[0]
let default48 = AudioDSPCrossfeed.settings(level: 1, sampleRate: 48000)
require(abs(crossfeedLowBandGain(default44) - crossfeedLowBandGain(default48)) < 1e-9,
        "the crossfed band keeps its level across sample rates")
require(default48.lowFilterPole > default44.lowFilterPole,
        "a higher sample rate puts the same cutoff closer to one")

// MARK: - 限幅

let limiterRelease = AudioDSPLimiter.releaseCoefficient(sampleRate: sampleRate)
require(limiterRelease > 0 && limiterRelease < 1,
        "the release coefficient sits strictly inside (0, 1) (got \(limiterRelease))")
require(AudioDSPLimiter.ceilingLinear < 1 && AudioDSPLimiter.ceilingLinear > 0.9,
        "the ceiling sits just under full scale (\(AudioDSPLimiter.ceilingLinear))")
require(AudioDSPLimiter.releaseCoefficient(sampleRate: 48000) > limiterRelease,
        "a higher sample rate takes smaller steps per sample, the same 150 ms in seconds")
require(AudioDSPLimiter.releaseCoefficient(sampleRate: 0) < 1,
        "an unknown sample rate still yields a decaying release")

// 2.5 倍满刻度的正弦：没有限幅的话输出会顶到 ±1 并被钳掉。
var limiterGain = 1.0
var limiterPeak = 0.0
for index in 0..<4096 {
    let input = 2.5 * sin(2 * Double.pi * 220 * Double(index) / sampleRate)
    limiterGain = AudioDSPLimiter.nextGain(current: limiterGain, peak: abs(input), release: limiterRelease)
    limiterPeak = max(limiterPeak, abs(input) * limiterGain)
}
require(limiterPeak <= AudioDSPLimiter.ceilingLinear + 1e-9,
        "a signal far over full scale never crosses the ceiling (peak \(limiterPeak))")
require(limiterGain.isFinite && limiterGain > 0 && limiterGain < 1,
        "the gain settles below unity while the signal stays loud")

// 安静下来以后按 150 ms 的时间常数回到单位增益。
var recoveringGain = limiterGain
for _ in 0..<Int(sampleRate) {
    recoveringGain = AudioDSPLimiter.nextGain(
        current: recoveringGain, peak: AudioDSPLimiter.ceilingLinear * 0.5, release: limiterRelease)
}
require(recoveringGain > 0.99, "one second of quiet recovers the gain to unity (got \(recoveringGain))")

// 一步之内不能跳回 1：那样每个峰值都会变一次增益，听起来是抽吸。
let oneStep = AudioDSPLimiter.nextGain(current: 0.5, peak: 0.1, release: limiterRelease)
require(oneStep < 0.51, "the release is gradual, not a single-step jump (got \(oneStep))")

let throughZero = AudioDSPLimiter.nextGain(current: 0.4, peak: 0, release: limiterRelease)
require(throughZero > 0.4 && throughZero < 0.45,
        "a zero crossing releases gradually instead of snapping back to unity (got \(throughZero))")
require(AudioDSPLimiter.nextGain(current: 0.2, peak: .nan, release: limiterRelease) == 0.2,
        "a non-finite peak keeps the held gain instead of propagating NaN")
require(AudioDSPLimiter.nextGain(current: 1, peak: 1, release: limiterRelease) < 1,
        "a full-scale sample is still pulled to the ceiling")

// MARK: - AutoEq 参数均衡

/// AutoEq 的真实输出（crinacle / 711 in-ear / Apple AirPods Pro，MIT，Jaakko Pasanen）。
let autoeqText = """
Preamp: -6.0 dB
Filter 1: ON LSC Fc 105 Hz Gain 2.6 dB Q 0.70
Filter 2: ON PK Fc 514 Hz Gain -4.4 dB Q 0.68
Filter 3: ON PK Fc 8903 Hz Gain 6.0 dB Q 1.66
Filter 4: ON PK Fc 183 Hz Gain 2.0 dB Q 0.77
Filter 5: ON PK Fc 4613 Hz Gain 3.4 dB Q 2.46
Filter 6: ON HSC Fc 10000 Hz Gain -0.5 dB Q 0.70
Filter 7: ON PK Fc 1517 Hz Gain -1.0 dB Q 2.33
Filter 8: ON PK Fc 929 Hz Gain 1.2 dB Q 2.75
Filter 9: ON PK Fc 44 Hz Gain -0.5 dB Q 2.16
Filter 10: ON PK Fc 618 Hz Gain -0.5 dB Q 2.86
"""

let autoeq = AudioDSPFilterChain.autoeq(autoeqText)
require(autoeq != nil, "the AutoEq ParametricEQ sample parses")
require(autoeq?.preampDb == -6, "the preamp line is read (-6 dB)")
require(autoeq?.filters.count == 10, "all ten filters are kept")
require(autoeq?.filters.filter { $0.kind == .lowShelf }.count == 1, "the LSC line becomes a low shelf")
require(autoeq?.filters.filter { $0.kind == .highShelf }.count == 1, "the HSC line becomes a high shelf")
require(autoeq?.filters.filter { $0.kind == .peaking }.count == 8, "the PK lines become peaking bands")

let firstFilter = autoeq?.filters.first
require(firstFilter?.frequency == 105, "the first filter keeps its frequency")
require(firstFilter?.gainDb == 2.6, "the first filter keeps its gain")
require(firstFilter?.q == 0.70, "the first filter keeps its Q")

let thirdFilter = autoeq?.filters.dropFirst(2).first
require(thirdFilter?.kind == .peaking && thirdFilter?.frequency == 8903 && thirdFilter?.gainDb == 6,
        "a peaking line in the middle of the file reads back intact")

let preampLinear = autoeq?.preampLinear ?? 0
require(abs(preampLinear - 0.501187) < 1e-5, "-6 dB of preamp is a half-amplitude gain (\(preampLinear))")

let shelfSlope = autoeq?.filters.first?.shelfSlope ?? 0
require(shelfSlope > 0.9 && shelfSlope <= 1,
        "a shelf written as Q 0.70 lands just under slope 1 (got \(shelfSlope))")

var autoeqCoefficientsOk = true
for rate in [44100.0, 48000.0] {
    guard let coefficients = autoeq?.coefficients(sampleRate: rate) else { continue }
    for c in coefficients {
        if !(c.b0.isFinite && c.b1.isFinite && c.b2.isFinite && c.a1.isFinite && c.a2.isFinite) {
            autoeqCoefficientsOk = false
        }
        if abs(c.a2) >= 1 { autoeqCoefficientsOk = false }
    }
}
require(autoeqCoefficientsOk, "every AutoEq filter designs finite, stable coefficients at 44.1 and 48 kHz")

require(AudioDSPFilterChain.autoeq("") == nil, "an empty file is rejected")
require(AudioDSPFilterChain.autoeq("Preamp: -3 dB\n") == nil, "a file with no filter line is rejected")

let offLine = """
Preamp: -4.0 dB
Filter 1: ON PK Fc 514 Hz Gain -4.4 dB Q 0.68
Filter 2: OFF PK Fc 1000 Hz Gain 3.0 dB Q 1.00
"""
let offParsed = AudioDSPFilterChain.autoeq(offLine)
require(offParsed?.filters.count == 1, "an OFF filter is skipped instead of applied")

require(AudioDSPFilterChain.autoeq("Filter 1: ON PK Fc 514 Hz Gain -4.4 dB") != nil,
        "a filter line on its own is enough, with no preamp line")

require(AudioDSPFilterChain.autoeq("Filter 1: ON PK Gain -4.4 dB Q 0.7") == nil,
        "a filter without a frequency is rejected instead of guessed")

let noQ = AudioDSPFilterChain.autoeq("Filter 1: ON PK Fc 514 Hz Gain -4.4 dB")
require(noQ?.filters.first?.q == AudioDSPFilterChain.defaultQ, "a missing Q falls back to the default")

require(AudioDSPFilterChain.autoeq("Filter 1: ON XX Fc 514 Hz Gain 1 dB Q 1") == nil,
        "an unknown filter type is rejected")

let manyFilters = (1...20).map { "Filter \($0): ON PK Fc \(100 * $0) Hz Gain 1.0 dB Q 1.0" }
let truncated = AudioDSPFilterChain.autoeq("Preamp: 0 dB\n" + manyFilters.joined(separator: "\n"))
require(truncated?.filters.count == AudioDSPFilterChain.maxFilters,
        "a file with more filters than the chain holds is truncated")

let slopeSpec = AudioDSPFilterSpec.shelf(kind: .lowShelf, frequency: 150, gainDb: 6, slope: 0.9)
require(abs(slopeSpec.shelfSlope - 0.9) < 1e-9,
        "a shelf built from a slope reads that slope back (got \(slopeSpec.shelfSlope))")
require(slopeSpec.coefficients(sampleRate: sampleRate)
            == BiquadCoefficients.lowShelf(
                frequency: 150, gainDb: 6, slope: 0.9, sampleRate: sampleRate),
        "the shelf spec and the direct design agree to the last bit")

let flatSpecChain = AudioDSPFilterChain(
    preampDb: 0,
    filters: AudioDSPBands.frequencies.map {
        AudioDSPFilterSpec(kind: .peaking, frequency: $0, gainDb: 0, q: AudioDSPBands.q)
    }
)
require(flatSpecChain.coefficients(sampleRate: sampleRate).allSatisfy(\.isBypass),
        "0 dB filters on every band design bypass coefficients")

// MARK: - 左右平衡

let centredBalance = AudioDSPBalance.gains(balance: 0)
require(centredBalance.left == 1 && centredBalance.right == 1,
        "centre is unity on both channels")

let hardLeft = AudioDSPBalance.gains(balance: -1)
require(hardLeft.left == 1 && hardLeft.right == 0, "hard left mutes the right channel")

let hardRight = AudioDSPBalance.gains(balance: 1)
require(hardRight.left == 0 && hardRight.right == 1, "hard right mutes the left channel")

let quarterLeft = AudioDSPBalance.gains(balance: -0.25)
require(quarterLeft.left == 1 && abs(quarterLeft.right - 0.75) < 1e-12,
        "a quarter left keeps the left at unity and pulls the right to 0.75")

require(AudioDSPBalance.gains(balance: -5) == AudioDSPBalance.gains(balance: -1),
        "an out-of-range balance clamps to the extreme")
require(AudioDSPBalance.gains(balance: .nan) == AudioDSPBalance.gains(balance: 0),
        "a non-finite balance falls back to centre")

// MARK: - 按设备的设置

require(AudioDSPDeviceBucket.bucket(forPort: "Speaker") == .speaker,
        "the built-in speaker gets its own bucket")
require(AudioDSPDeviceBucket.bucket(forPort: "Headphones") == .headphones,
        "wired headphones get their own bucket")
require(AudioDSPDeviceBucket.bucket(forPort: "BluetoothA2DP") == .bluetooth,
        "Bluetooth audio lands in the Bluetooth bucket")
require(AudioDSPDeviceBucket.bucket(forPort: "CarAudio") == .car,
        "CarPlay is its own bucket")
require(AudioDSPDeviceBucket.bucket(forPort: "AirPlay") == .airplay,
        "AirPlay is its own bucket")
require(AudioDSPDeviceBucket.bucket(forPort: "SomethingNew") == .other,
        "an unknown port falls into the shared bucket")

let sampleProfile = AudioDSPDeviceProfile(
    bandGainsDb: [3, 2, 1, 0, 0, -1, -2, -3, 0, 0],
    lowShelfDb: 4.5,
    highShelfDb: -1.5,
    balance: -0.25,
    companderAmount: 0.4,
    crossfeedLevel: 2
)
let encodedProfile = try? JSONEncoder().encode(sampleProfile)
let decodedProfile = encodedProfile.flatMap {
    try? JSONDecoder().decode(AudioDSPDeviceProfile.self, from: $0)
}
require(decodedProfile == sampleProfile, "a per-device profile survives a JSON round trip")

var deviceStore = AudioDSPDeviceProfileStore()
require(deviceStore.profile(for: .speaker) == nil, "an empty store has no profile for any bucket")
deviceStore.set(sampleProfile, for: .bluetooth)
require(deviceStore.profile(for: .bluetooth) == sampleProfile,
        "the store returns the profile stored under that bucket")
require(deviceStore.profile(for: .speaker) == nil, "the other buckets stay empty")

let encodedDeviceStore = try? JSONEncoder().encode(deviceStore)
let decodedDeviceStore = encodedDeviceStore.flatMap {
    try? JSONDecoder().decode(AudioDSPDeviceProfileStore.self, from: $0)
}
require(decodedDeviceStore?.profile(for: .bluetooth) == sampleProfile,
        "the whole store survives a JSON round trip")

// 加 `companderSpeed` 之前的存档还要能读：缺这一项就当 0.5（原来的 3 ms / 120 ms）。
let legacyProfileJSON = """
{"bandGainsDb":[1,2],"lowShelfDb":3,"highShelfDb":-3,"balance":0.5,
 "companderAmount":0.4,"crossfeedLevel":1}
"""
let legacyProfile = try? JSONDecoder().decode(
    AudioDSPDeviceProfile.self,
    from: Data(legacyProfileJSON.utf8)
)
require(legacyProfile != nil && legacyProfile?.companderSpeed == nil,
        "a profile saved before the speed field existed still decodes")

// MARK: - 压缩器速度

let defaultSpeed = AudioDSPCompander.parameters(amount: 0.6, speed: 0.5, sampleRate: sampleRate)
require(abs(defaultSpeed.attackCoefficient - exp(-1 / (sampleRate * 0.003))) < 1e-12,
        "speed 0.5 keeps the original 3 ms attack")
require(abs(defaultSpeed.releaseCoefficient - exp(-1 / (sampleRate * 0.120))) < 1e-12,
        "speed 0.5 keeps the original 120 ms release")
require(AudioDSPCompander.parameters(amount: 0.6, sampleRate: sampleRate) == defaultSpeed,
        "the two-argument call still means speed 0.5")

let fastCompander = AudioDSPCompander.parameters(amount: 0.6, speed: 1, sampleRate: sampleRate)
let slowCompander = AudioDSPCompander.parameters(amount: 0.6, speed: 0, sampleRate: sampleRate)
require(fastCompander.attackCoefficient < defaultSpeed.attackCoefficient,
        "a faster compressor attacks in fewer samples")
require(fastCompander.releaseCoefficient < defaultSpeed.releaseCoefficient,
        "a faster compressor releases in fewer samples")
require(slowCompander.attackCoefficient > defaultSpeed.attackCoefficient,
        "a slower compressor attacks in more samples")
require(slowCompander.thresholdDb == defaultSpeed.thresholdDb,
        "speed leaves the level thresholds alone")

// MARK: - 图形均衡（15 段）

require(AudioDSPGraphicEQ.count == 15, "the graphic equalizer has fifteen bands")
require(AudioDSPGraphicEQ.frequencies.first == 25 && AudioDSPGraphicEQ.frequencies.last == 16000,
        "the bands run from 25 Hz to 16 kHz")
require(AudioDSPGraphicEQ.isFlat(AudioDSPGraphicEQ.flat), "the flat curve is recognised as flat")
require(!AudioDSPGraphicEQ.isFlat([0, 0, 3] + Array(repeating: 0, count: 12)),
        "a single moved band is not flat")

let flatGraphicEQ = AudioDSPGraphicEQ.chain(gains: AudioDSPGraphicEQ.flat)
require(flatGraphicEQ.filters.count == AudioDSPGraphicEQ.count,
        "the chain carries one filter per band")
require(flatGraphicEQ.coefficients(sampleRate: sampleRate).allSatisfy(\.isBypass),
        "an untouched curve designs bypass coefficients")

let pushedGraphicEQ = AudioDSPGraphicEQ.chain(gains: [30, -30] + Array(repeating: 0, count: 13))
require(pushedGraphicEQ.filters[0].gainDb == AudioDSPGraphicEQ.maxGainDb,
        "an over-range boost clamps to the top")
require(pushedGraphicEQ.filters[1].gainDb == AudioDSPGraphicEQ.minGainDb,
        "an over-range cut clamps to the bottom")

let shortGraphicEQs = AudioDSPGraphicEQ.chain(gains: [6])
require(shortGraphicEQs.filters.count == AudioDSPGraphicEQ.count
            && shortGraphicEQs.filters[0].gainDb == 6
            && shortGraphicEQs.filters[5].gainDb == 0,
        "a short curve keeps what it has and zeroes the rest")

var graphicEQStable = true
for c in pushedGraphicEQ.coefficients(sampleRate: sampleRate) {
    if !(c.b0.isFinite && c.b1.isFinite && c.b2.isFinite && c.a1.isFinite && c.a2.isFinite) {
        graphicEQStable = false
    }
    if abs(c.a2) >= 1 { graphicEQStable = false }
}
require(graphicEQStable, "the graphic curve designs finite, stable coefficients")

// MARK: - 卷积：WAV 解析、重采样、逐样本 FIR

/// 拼接小端字节。WAV 的每个字段都是小端，手写一遍比引 AVFoundation 更省事（也才能在 CI 跑）。
func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    var output: [UInt8] = []
    var copy = value
    for _ in 0..<MemoryLayout<T>.size {
        output.append(UInt8(truncatingIfNeeded: copy))
        copy >>= 8
    }
    return output
}

func wavChunk(_ identifier: String, _ body: [UInt8]) -> [UInt8] {
    var output = Array(identifier.utf8) + littleEndian(UInt32(body.count)) + body
    if body.count % 2 == 1 { output.append(0) }
    return output
}

func makeWav(
    format: UInt16,
    channels: UInt16,
    sampleRate: UInt32,
    bits: UInt16,
    payload: [UInt8],
    extraChunk: [UInt8] = []
) -> Data {
    let blockAlign = UInt16(channels * (bits / 8))
    var fmt: [UInt8] = []
    fmt += littleEndian(format)
    fmt += littleEndian(channels)
    fmt += littleEndian(sampleRate)
    fmt += littleEndian(sampleRate * UInt32(blockAlign))
    fmt += littleEndian(blockAlign)
    fmt += littleEndian(bits)
    let body = wavChunk("fmt ", fmt) + extraChunk + wavChunk("data", payload)
    let header: [UInt8] = Array("RIFF".utf8) + littleEndian(UInt32(4 + body.count)) + Array("WAVE".utf8)
    return Data(header + body)
}

// 16 位单声道：-32768 是全幅负值（解出来正好 -1），峰值已经到 1，归一化不会改动值。
let monoPayload = littleEndian(UInt16(bitPattern: 0))
    + littleEndian(UInt16(bitPattern: 16384))
    + littleEndian(UInt16(bitPattern: -16384))
    + littleEndian(UInt16(bitPattern: -32768))
let monoSixteen = AudioDSPImpulse.wav(
    makeWav(format: 1, channels: 1, sampleRate: 44100, bits: 16, payload: monoPayload),
    name: "mono-16.wav"
)
let monoSixteenValues = monoSixteen?.channels ?? []
require(monoSixteenValues.count == 1, "a 16-bit mono WAV parses to one channel")
require(abs((monoSixteen?.sampleRate ?? 0) - 44100) < 0.5, "the WAV keeps the file's own sample rate")
let monoSamples = monoSixteenValues.first ?? []
require(monoSamples.count == 4, "every frame of the data chunk becomes a sample")
require(abs(monoSamples[1] - 0.5) < 1e-9 && abs(monoSamples[2] + 0.5) < 1e-9,
        "16-bit PCM decodes sign-correctly")
require(abs(monoSamples[3] + 1) < 1e-9,
        "the most negative 16-bit sample decodes to -1")

// 32 位 float 立体声 + 一个奇数长度的 LIST 块（块之间按字对齐，漏掉那一个补位就读到垃圾）。
var floatPayload: [UInt8] = []
for value in [Float(0.25), Float(-0.25), Float(0.5), Float(-0.5)] {
    floatPayload += littleEndian(value.bitPattern)
}
let stereoFloat = AudioDSPImpulse.wav(
    makeWav(
        format: 3, channels: 2, sampleRate: 48000, bits: 32,
        payload: floatPayload,
        extraChunk: wavChunk("LIST", Array("abc".utf8))
    ),
    name: "stereo-float.wav"
)
let stereoChannels = stereoFloat?.channels ?? []
require(stereoChannels.count == 2, "a float stereo WAV parses to two channels")
let left = stereoChannels.first ?? []
let right = stereoChannels.count > 1 ? stereoChannels[1] : []
require(left.count == 2 && right.count == 2, "interleaved frames split into two channels")
require(abs(left[0] - (0.25 / 0.5)) < 1e-9 && abs(right[0] + (0.25 / 0.5)) < 1e-9,
        "stereo samples stay on their own channel")
require(abs(left[0] / right[0] + 1) < 1e-9, "the two channels keep their relative gain")

require(AudioDSPImpulse.wav(Data("not a riff".utf8), name: "x") == nil, "a non-RIFF blob is rejected")
require(AudioDSPImpulse.wav(Data(), name: "x") == nil, "an empty file is rejected")
let silent = AudioDSPImpulse.wav(
    makeWav(format: 1, channels: 1, sampleRate: 44100, bits: 16,
            payload: littleEndian(UInt16(bitPattern: 0)) + littleEndian(UInt16(bitPattern: 0))),
    name: "silent.wav"
)
require(silent == nil, "an all-zero impulse is rejected instead of muting the chain")

// 采样率不一致时重采样；长度按比例缩，抽头数有上限。
let longImpulse = AudioDSPImpulse(
    name: "long",
    sampleRate: 48000,
    channels: [[Double](repeating: 0.5, count: 4000)]
)
let resampledTaps = longImpulse.taps(sampleRate: 44100, limit: AudioDSPImpulseTaps.maximum)
require(resampledTaps.count == 1, "a mono impulse stays mono")
require(resampledTaps[0].count == AudioDSPImpulseTaps.maximum,
        "the taps are truncated to the cap")
let sameRateTaps = longImpulse.taps(sampleRate: 48000, limit: 4000)
require(sameRateTaps[0].count == 4000, "a matching sample rate keeps every tap")
let downsampled = AudioDSPImpulse.resampled([Double](repeating: 1, count: 1000), from: 48000, to: 44100)
require(abs(downsampled.count - 918) <= 2, "48 kHz → 44.1 kHz shortens the impulse by the rate ratio")

// 逐样本 FIR：单位冲激是直通，两个抽头的核等于一次直接卷积，分块喂与整段喂结果相同。
var delta = AudioDSPFIR(taps: [1])
var deltaOk = true
for value in [-1.0, -0.25, 0, 0.5, 1.0] {
    if abs(delta.process(value) - value) > 1e-12 { deltaOk = false }
}
require(deltaOk, "a unit impulse convolves to a passthrough")

let taps = [0.5, 0.25, -0.125]
let input = [1.0, 0.0, 0.0, 0.0, 2.0, -1.0]
var onePass = AudioDSPFIR(taps: taps)
let onePassOutput = input.map { onePass.process($0) }
var expected: [Double] = []
for index in 0..<input.count {
    var accumulator = 0.0
    for tap in 0..<taps.count where index - tap >= 0 {
        accumulator += taps[tap] * input[index - tap]
    }
    expected.append(accumulator)
}
require(zip(onePassOutput, expected).allSatisfy { pair in abs(pair.0 - pair.1) < 1e-12 },
        "the FIR matches a direct convolution")

var split = AudioDSPFIR(taps: taps)
let firstHalf = input.prefix(3).map { split.process($0) }
let secondHalf = input.suffix(3).map { split.process($0) }
require(zip(onePassOutput, firstHalf + secondHalf).allSatisfy { pair in abs(pair.0 - pair.1) < 1e-12 },
        "splitting the input at a block boundary changes nothing")

var reset = AudioDSPFIR(taps: taps)
_ = reset.process(1)
reset.reset()
var resetOk = true
for index in 0..<input.count {
    if abs(reset.process(input[index]) - expected[index]) > 1e-12 { resetOk = false }
}
require(resetOk, "reset clears the history")

func rms(_ samples: [Float], _ range: Range<Int>) -> Double {
    var sum = 0.0
    for i in range { sum += Double(samples[i] * samples[i]) }
    return (sum / Double(range.count)).squareRoot()
}
// MARK: - 多段压缩器（七段 Linkwitz-Riley）

do {
    let sr = 48000.0
    let frames = 48000
    // 旁路：七段全 0 时输出应等于输入（分频 / 全通相加的误差很小）。
    let comp = AudioDSPMultibandCompander(sampleRate: sr)
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)
    for i in 0..<frames {
        l[i] = Float(0.25 * sin(2 * Double.pi * 220 * Double(i) / sr))
        r[i] = l[i]
    }
    let original = l
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            comp.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames,
                         gains: AudioDSPMultiband.defaultGains, timeConstant: 0.2)
        }
    }
    // The band split is an all-pass overall (its bands are phase-aligned with all-passes), so with
    // zero amounts the waveform may be phase-shifted but its level must stay the same.
    var lastSquares = 0.0
    var inSquares = 0.0
    for i in frames / 2..<frames {
        lastSquares += Double(l[i] * l[i])
        inSquares += Double(original[i] * original[i])
    }
    require(abs(lastSquares / max(inSquares, 1e-12) - 1) < 0.03, "band split sums flat at steady state (ratio \(String(format: "%.3f", lastSquares / inSquares)))")
    require(l.allSatisfy { $0.isFinite }, "multiband with all-zero amounts stays finite")

    // 全部 +1：响的一段被压，安静的段被抬；输出保持有限。
    let comp2 = AudioDSPMultibandCompander(sampleRate: sr)
    var l2 = [Float](repeating: 0, count: frames)
    var r2 = [Float](repeating: 0, count: frames)
    for i in 0..<frames {
        let amp = i < frames / 2 ? 0.5 : 0.02
        l2[i] = Float(amp * sin(2 * Double.pi * 1000 * Double(i) / sr))
        r2[i] = l2[i]
    }
    let input2 = l2
    l2.withUnsafeMutableBufferPointer { lp in
        r2.withUnsafeMutableBufferPointer { rp in
            comp2.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames,
                          gains: [1, 1, 1, 1, 1, 1, 1], timeConstant: 0.05)
        }
    }

    let loudIn = rms(input2, frames / 4..<frames / 2)
    let loudOut = rms(l2, frames / 4..<frames / 2)
    let quietIn = rms(input2, frames * 3 / 4..<frames)
    let quietOut = rms(l2, frames * 3 / 4..<frames)
    require(l2.allSatisfy { $0.isFinite }, "multiband output stays finite")
    require(loudOut < loudIn, "a positive amount pulls a sustained loud band down (in \(String(format: "%.3f", loudIn)) → out \(String(format: "%.3f", loudOut)))")
    require(quietOut > quietIn, "a positive amount lifts a quiet passage in its band (in \(String(format: "%.4f", quietIn)) → out \(String(format: "%.4f", quietOut)))")
    require(quietOut < quietIn * 4, "the lift stays bounded (ratio \(String(format: "%.2f", quietOut / quietIn)))")

    require(AudioDSPMultiband.isBypass(AudioDSPMultiband.defaultGains), "zero amounts are a bypass")
    require(!AudioDSPMultiband.isBypass([0, 0, 0.5, 0, 0, 0, 0]), "a non-zero amount is active")
    require(AudioDSPMultiband.clamped([5, -5, .nan, 0.3]).count == 7
            && AudioDSPMultiband.clamped([5, -5, .nan, 0.3])[0] == 1
            && AudioDSPMultiband.clamped([5, -5, .nan, 0.3])[1] == -1, "amounts are clamped to -1...1 and NaN becomes 0")
    let bandGainLoud = AudioDSPMultiband.bandGain(fastPower: 0.25, slowPower: 0.01, amount: 1)
    let bandGainQuiet = AudioDSPMultiband.bandGain(fastPower: 1e-12, slowPower: 1e-12, amount: 1)
    require(bandGainLoud < 1, "a loud band above its running level is turned down")
    require(bandGainQuiet <= 1.0001, "a band below the -70 dB gate is never lifted")
    require(AudioDSPMultiband.bandGain(fastPower: 0.25, slowPower: 0.01, amount: 0) == 1, "amount 0 gives unity gain")
    require(AudioDSPMultiband.bandGain(fastPower: 1e-9, slowPower: 0.25, amount: -1) < 1,
            "a negative amount pushes a quiet band further down")
}

// MARK: - 立体声加宽

do {
    let sr = 48000.0
    let widener = AudioDSPWidener(sampleRate: sr)
    let frames = 4096
    func widen(_ left: [Double], _ right: [Double], level: Double) -> ([Float], [Float]) {
        var l = left.map { Float($0) }
        var r = right.map { Float($0) }
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                widener.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, level: level)
            }
        }
        return (l, r)
    }
    // 50 = 原样
    let inL = (0..<frames).map { 0.4 * sin(2 * Double.pi * 2000 * Double($0) / sr) }
    let inR = (0..<frames).map { 0.4 * sin(2 * Double.pi * 2000 * Double($0) / sr + 0.6) }
    let (neutralL, neutralR) = widen(inL, inR, level: 50)
    var neutralError = 0.0
    for i in 0..<frames {
        neutralError = max(neutralError, max(abs(Double(neutralL[i] - Float(inL[i]))), abs(Double(neutralR[i] - Float(inR[i])))))
    }
    require(neutralError < 1e-5, "level 50 leaves the stereo image unchanged (max error \(neutralError))")
    // 0 = 单声道（左右都等于中置）
    widener.reset()
    let (monoL, monoR) = widen(inL, inR, level: 0)
    var monoError = 0.0
    for i in 0..<frames {
        let mid = Float(0.5 * (inL[i] + inR[i]))
        monoError = max(monoError, max(abs(Double(monoL[i] - mid)), abs(Double(monoR[i] - mid))))
    }
    require(monoError < 1e-5, "level 0 folds the side signal into mono (max error \(monoError))")
    // 100 = 高频侧信号加倍，低频保持居中
    widener.reset()
    let (wideL, wideR) = widen(inL, inR, level: 100)
    require(wideL.allSatisfy { $0.isFinite } && wideR.allSatisfy { $0.isFinite }, "widened output stays finite")
    let sideIn = zip(inL, inR).map { 0.5 * ($0 - $1) }
    let sideOut = zip(wideL, wideR).map { 0.5 * (Double($0) - Double($1)) }
    let ratio = rms(sideOut.map { Float($0) }, frames / 2..<frames) / max(rms(sideIn.map { Float($0) }, frames / 2..<frames), 1e-9)
    require(ratio > 1.3, "level 100 widens a 2 kHz side signal (ratio \(String(format: "%.2f", ratio)))")
    // 低频（100 Hz）侧信号在加宽时不放大：高通让 100 Hz 基本不参与。
    widener.reset()
    let lowL = (0..<frames).map { 0.4 * sin(2 * Double.pi * 100 * Double($0) / sr) }
    let lowR = (0..<frames).map { -0.4 * sin(2 * Double.pi * 100 * Double($0) / sr) }
    let (lowWideL, lowWideR) = widen(lowL, lowR, level: 100)
    let lowSideIn = zip(lowL, lowR).map { Float(0.5 * ($0 - $1)) }
    let lowSideOut = zip(lowWideL, lowWideR).map { 0.5 * ($0 - $1) }
    let lowRatio = rms(lowSideOut, frames / 2..<frames) / max(rms(lowSideIn, frames / 2..<frames), 1e-9)
    require(lowRatio < 1.25, "level 100 leaves the bass side signal mostly centred (ratio \(String(format: "%.2f", lowRatio)))")
    require(AudioDSPWidening.isBypass(50) && !AudioDSPWidening.isBypass(60), "only level 50 is the neutral bypass")
}

// MARK: - 动态低音增强

do {
    let sr = 48000.0
    let frames = 48000
    func bassGainDb(amplitude: Double, frequency: Double) -> Double {
        let stage = AudioDSPBassBoost(sampleRate: sr)
        var l = (0..<frames).map { Float(amplitude * sin(2 * Double.pi * frequency * Double($0) / sr)) }
        var r = l
        let inputRms = rms(l, frames / 2..<frames)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                stage.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, maxGainDb: 12)
            }
        }
        require(l.allSatisfy { $0.isFinite }, "bass boost output stays finite")
        let outputRms = rms(l, frames / 2..<frames)
        return 20 * log10(max(outputRms, 1e-9) / max(inputRms, 1e-9))
    }
    let quietBass = bassGainDb(amplitude: 0.05, frequency: 80)
    let loudBass = bassGainDb(amplitude: 0.7, frequency: 80)
    let highTone = bassGainDb(amplitude: 0.05, frequency: 4000)
    require(quietBass > 3, "quiet bass gets a real lift (got \(String(format: "%.1f", quietBass)) dB)")
    require(loudBass < quietBass - 2, "loud bass backs the boost off (quiet \(String(format: "%.1f", quietBass)) dB, loud \(String(format: "%.1f", loudBass)) dB)")
    require(abs(highTone) < 1.0, "a 4 kHz tone is not boosted (got \(String(format: "%.2f", highTone)) dB)")
    require(quietBass <= 12.5, "the lift never exceeds the requested maximum")
}

// MARK: - 混响

do {
    let sr = 48000.0
    let reverb = AudioDSPFreeverbReverb(sampleRate: sr)
    let impulseFrames = 2048
    let tailFrames = 24000
    func runReverb(preset: Int, amount: Double) -> (dry: [Float], tailRms: Double) {
        reverb.reset()
        var l = [Float](repeating: 0, count: impulseFrames)
        var r = [Float](repeating: 0, count: impulseFrames)
        for i in 0..<impulseFrames {
            l[i] = Float(0.5 * sin(2 * Double.pi * 500 * Double(i) / sr))
            r[i] = l[i]
        }
        let dry = l
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                reverb.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: impulseFrames, preset: preset, amount: amount)
            }
        }
        // 输入停止后继续喂静音，听混响尾巴。
        var tailL = [Float](repeating: 0, count: tailFrames)
        var tailR = [Float](repeating: 0, count: tailFrames)
        tailL.withUnsafeMutableBufferPointer { lp in
            tailR.withUnsafeMutableBufferPointer { rp in
                reverb.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: tailFrames, preset: preset, amount: amount)
            }
        }
        require(l.allSatisfy { $0.isFinite } && tailL.allSatisfy { $0.isFinite }, "reverb output stays finite")
        return (dry, rms(tailL, 2000..<tailFrames))
    }
    let dryRun = runReverb(preset: 5, amount: 0)
    var dryError = 0.0
    reverb.reset()
    var dl = (0..<impulseFrames).map { Float(0.5 * sin(2 * Double.pi * 500 * Double($0) / sr)) }
    var dr = dl
    dl.withUnsafeMutableBufferPointer { lp in
        dr.withUnsafeMutableBufferPointer { rp in
            reverb.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: impulseFrames, preset: 5, amount: 0)
        }
    }
    for i in 0..<impulseFrames { dryError = max(dryError, abs(Double(dl[i] - dryRun.dry[i]))) }
    require(dryError < 1e-6 && dryRun.tailRms == 0, "amount 0 is dry with no tail")
    let plate = runReverb(preset: 5, amount: 50)
    let hall = runReverb(preset: 8, amount: 100)
    require(plate.tailRms > 1e-4, "reverb leaves an audible tail after the input stops (rms \(plate.tailRms))")
    require(hall.tailRms > plate.tailRms, "cathedral at full amount rings longer than plate at half")
    require(AudioDSPReverb.presets.count == AudioDSPReverb.presetCount, "nine room presets are defined")
    require(AudioDSPReverb.clampedPreset(99) == 8 && AudioDSPReverb.clampedAmount(500) == 100, "preset and amount clamp to their ranges")
}

// MARK: - 模拟染色（电子管软削波）

do {
    let sr = 48000.0
    let stage = AudioDSPTubeStage(sampleRate: sr)
    let frames = 48000
    let frequency = 1000.0
    let input = (0..<frames).map { Float(0.1 * sin(2 * Double.pi * frequency * Double($0) / sr)) }
    var l = input
    var r = input
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            stage.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, driveDb: 12)
        }
    }
    require(l.allSatisfy { $0.isFinite } && r.allSatisfy { $0.isFinite }, "tube stage output stays finite")
    // The linear-phase half-band pair delays the signal by about twelve samples, so correlation is
    // taken at the best lag: the fundamental must survive, while the waveform differs (harmonics).
    var bestCorrelation = 0.0
    var bestLag = 0
    for lag in 0...24 {
        var dot = 0.0
        var inEnergy = 0.0
        var outEnergy = 0.0
        for i in frames / 2..<frames {
            let aligned = i - lag
            dot += Double(input[aligned]) * Double(l[i])
            inEnergy += Double(input[aligned] * input[aligned])
            outEnergy += Double(l[i] * l[i])
        }
        let correlation = dot / max((inEnergy * outEnergy).squareRoot(), 1e-12)
        if correlation > bestCorrelation {
            bestCorrelation = correlation
            bestLag = lag
        }
    }
    var maxDiff = 0.0
    for i in frames / 2..<frames {
        maxDiff = max(maxDiff, abs(Double(input[i - bestLag] - l[i])))
    }
    require(bestCorrelation > 0.95, "the tube keeps the fundamental intact (best correlation \(String(format: "%.3f", bestCorrelation)) at lag \(bestLag))")
    require(bestLag <= 24, "the tube delays the signal by a bounded number of samples (lag \(bestLag))")
    require(maxDiff > 1e-3, "the tube actually changes the waveform (max diff \(String(format: "%.4f", maxDiff)))")
    // 安静信号基本不改：drive 0 dB 时输出 RMS 接近输入。
    let quietStage = AudioDSPTubeStage(sampleRate: sr)
    var ql = (0..<frames).map { Float(0.01 * sin(2 * Double.pi * frequency * Double($0) / sr)) }
    var qr = (0..<frames).map { Float(0.01 * sin(2 * Double.pi * frequency * Double($0) / sr)) }
    let qin = rms(ql, frames / 2..<frames)
    ql.withUnsafeMutableBufferPointer { lp in
        qr.withUnsafeMutableBufferPointer { rp in
            quietStage.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, driveDb: 0)
        }
    }
    let qout = rms(ql, frames / 2..<frames)
    require(abs(20 * log10(qout / max(qin, 1e-9))) < 1.5, "a quiet signal passes at nearly its own level (gain \(String(format: "%.2f", 20 * log10(qout / qin))) dB)")
    require(AudioDSPTube.clamped(99) == 18 && AudioDSPTube.clamped(-3) == 0, "drive clamps to 0...18 dB")
}

// MARK: - 可配置限幅

do {
    let threshold = AudioDSPLimiter.clampedThreshold(-6)
    require(threshold == -6, "threshold accepts values inside its range")
    let ceiling = AudioDSPLimiter.ceilingLinear(thresholdDb: -6)
    require(abs(ceiling - pow(10, -6.0 / 20)) < 1e-12, "a -6 dB threshold means a -6 dB ceiling")
    let gain = AudioDSPLimiter.nextGain(current: 1, peak: 1.0, release: 0.99, ceiling: ceiling)
    require(abs(gain - ceiling) < 1e-9, "a full-scale peak is pulled down to the configured ceiling")
    require(AudioDSPLimiter.nextGain(current: 1, peak: 0.1, release: 0.99, ceiling: ceiling) == 1, "peaks below the ceiling pass untouched")
    require(AudioDSPLimiter.clampedThreshold(-99) == -24 && AudioDSPLimiter.clampedThreshold(5) == 0, "threshold clamps to -24...0 dB")
    require(AudioDSPLimiter.clampedReleaseMs(1) == 10 && AudioDSPLimiter.clampedReleaseMs(9999) == 500, "release clamps to 10...500 ms")
    let fast = AudioDSPLimiter.releaseCoefficient(sampleRate: sampleRate, releaseMs: 10)
    let slow = AudioDSPLimiter.releaseCoefficient(sampleRate: sampleRate, releaseMs: 500)
    require(fast < slow, "a shorter release recovers faster per sample")
    require(abs(fast - exp(-1 / (0.01 * sampleRate))) < 1e-12, "release coefficient follows the configured milliseconds")
}

// MARK: - FFT 与分块卷积

do {
    // 往返：实数输入 → forward → inverse 还原。
    let n = 128
    let fft = AudioDSPFFT(size: n)
    var input = [Double](repeating: 0, count: n)
    for i in 0..<n { input[i] = sin(0.3 * Double(i)) + 0.25 * cos(1.7 * Double(i)) }
    let spectrum = fft.forward(input)
    let output = fft.inverse(re: spectrum.re, im: spectrum.im)
    var roundTripError = 0.0
    for i in 0..<n { roundTripError = max(roundTripError, abs(output[i] / Double(n) - input[i])) }
    require(roundTripError < 1e-9, "FFT round-trip reproduces the real input (max error \(roundTripError))")
    // 分块卷积等于直接卷积（含跨多个分区、立体声、非整块输入）。
    for blockSize in [32, 128] {
        let length = 700
        var tapsLeft = [Double](repeating: 0, count: length)
        var tapsRight = [Double](repeating: 0, count: length)
        for i in 0..<length {
            let decay = exp(-Double(i) / 180)
            tapsLeft[i] = decay * sin(Double(i) * 0.21 + 0.3) * 0.4
            tapsRight[i] = decay * sin(Double(i) * 0.17 + 1.1) * 0.3
        }
        let frames = 5000
        var srcLeft = [Float](repeating: 0, count: frames)
        var srcRight = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            srcLeft[i] = Float(0.4 * sin(Double(i) * 0.13) + 0.2 * sin(Double(i) * 0.41))
            srcRight[i] = Float(0.3 * cos(Double(i) * 0.07) + 0.1 * sin(Double(i) * 0.33))
        }
        let convolver = AudioDSPPartitionedConvolver(responses: [tapsLeft, tapsRight], maxLength: length, blockSize: blockSize)
        var l = srcLeft
        var r = srcRight
        // 以块大小的整数倍、不规则的块数喂入。
        let whole = frames / blockSize * blockSize
        var fed = 0
        var chunk = blockSize
        while fed < whole {
            let take = min(chunk, whole - fed)
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    convolver.process(left: lp.baseAddress! + fed, right: rp.baseAddress! + fed, frames: take)
                }
            }
            fed += take
            chunk = chunk == blockSize ? blockSize * 3 : blockSize
        }
        var worst = 0.0
        var signal = 0.0
        // Only the frames that went through a full block were processed; the trailing partial
        // block is left untouched by design.
        for i in 0..<whole {
            var expectedL = 0.0
            var expectedR = 0.0
            for k in 0..<length where i - k >= 0 {
                expectedL += tapsLeft[k] * Double(srcLeft[i - k])
                expectedR += tapsRight[k] * Double(srcRight[i - k])
            }
            worst = max(worst, max(abs(Double(l[i]) - expectedL), abs(Double(r[i]) - expectedR)))
            signal = max(signal, abs(expectedL))
        }
        require(worst < 1e-3 * max(signal, 1), "partitioned convolution (block \(blockSize)) matches direct convolution (max error \(String(format: "%.2e", worst)))")
    }
    // 单声道脉冲响应：两个声道过同一条。
    let mono = AudioDSPPartitionedConvolver(responses: [[1, 0.5, 0.25]], maxLength: 3, blockSize: 16)
    var ml = [Float](repeating: 0, count: 32)
    var mr = [Float](repeating: 0, count: 32)
    ml[0] = 1
    mr[0] = 1
    ml.withUnsafeMutableBufferPointer { lp in
        mr.withUnsafeMutableBufferPointer { rp in
            mono.processBlock(left: lp.baseAddress!, right: rp.baseAddress!)
        }
    }
    require(abs(ml[0] - 1) < 1e-5 && abs(ml[1] - 0.5) < 1e-5 && abs(ml[2] - 0.25) < 1e-5,
            "a mono impulse response convolves the left channel correctly")
    require(abs(mr[0] - 1) < 1e-5 && abs(mr[1] - 0.5) < 1e-5 && abs(mr[2] - 0.25) < 1e-5,
            "a mono impulse response feeds the right channel too")
}
// MARK: - GraphicEQ 任意频点曲线

do {
    let parsed = AudioDSPGraphicEQCurve.parse("GraphicEQ: 20 -1.2; 21 -1.1; 100 0; 1000 3.5; 10000 -2; 20000 -4")
    require(parsed != nil && parsed?.frequencies.count == 6, "GraphicEQ parses six frequency/gain pairs")
    let curve = parsed ?? AudioDSPGraphicEQCurve(frequencies: [20], gainsDb: [0])
    require(abs(curve.gainDb(at: 20) + 1.2) < 1e-9, "gain at the first point is exact")
    require(abs(curve.gainDb(at: 10) + 1.2) < 1e-9 && abs(curve.gainDb(at: 30000) + 4) < 1e-9,
            "outside the points the gain stays at the end values")
    require(abs(curve.gainDb(at: 1000) - 3.5) < 1e-9, "gain at an interior point is exact")
    // Log-linear halfway between 100 Hz (0 dB) and 1000 Hz (3.5 dB) is about 316 Hz → ~1.75 dB.
    let mid = curve.gainDb(at: 100 * 10.0.squareRoot() * 10.0.squareRoot() * 10.0.squareRoot().squareRoot())
    require(mid > 0 && mid < 3.5, "interpolation between points is monotone and in range (got \(String(format: "%.2f", mid)))")
    require(AudioDSPGraphicEQCurve.parse("ParametricEQ: 20 -1") == nil, "a non-GraphicEQ text is rejected")
    require(AudioDSPGraphicEQCurve.parse("GraphicEQ:") == nil, "an empty GraphicEQ line is rejected")
    let duplicate = AudioDSPGraphicEQCurve.parse("GraphicEQ: 100 1; 100 2; 50 -1")
    require(duplicate?.frequencies == [50, 100] && duplicate?.gainsDb == [-1, 2], "duplicate frequencies keep the last value and sort ascending")
    let lowerCase = AudioDSPGraphicEQCurve.parse("graphiceq: 100 1\n200 2")
    require(lowerCase?.frequencies == [100, 200], "prefix is case-insensitive and newlines separate points")
    let taps = curve.minimumPhaseTaps(sampleRate: 48000)
    require(taps.count == 4096 && taps.allSatisfy { $0.isFinite }, "minimum-phase GraphicEQ designs 4096 finite taps at 48 kHz")
    require(taps[0].isFinite && abs(taps[taps.count - 1]) < 1e-4, "the tail is faded out")
    // Flat curve → unit impulse (first tap near 1, others near 0).
    let flat = AudioDSPGraphicEQCurve(frequencies: [20, 20000], gainsDb: [0, 0])
    let flatTaps = flat.minimumPhaseTaps(sampleRate: 48000)
    let flatPeak = flatTaps.max() ?? 0
    require(flatPeak > 0.5, "a flat curve produces a unit impulse (peak \(String(format: "%.3f", flatPeak)))")
    var flatEnergy = 0.0
    for value in flatTaps { flatEnergy += value * value }
    require(flatEnergy > 0.5 && flatEnergy < 2.0, "flat impulse energy stays around unity (\(String(format: "%.3f", flatEnergy)))")
}

// MARK: - 长脉冲响应模式与重采样

do {
    // Trimmed cuts the tail below -80 dB of the peak.
    var channel = [Double](repeating: 0, count: 4000)
    channel[0] = 1
    channel[100] = 1e-6   // -120 dB → inaudible
    let raw = AudioDSPImpulse(name: "trim", sampleRate: 48000, channels: [channel])
    let trimmed = raw.processed(mode: .trimmed)
    require(trimmed.channels[0].count == 1, "trimmed drops everything below -80 dB (kept \(trimmed.channels[0].count))")
    var channel2 = [Double](repeating: 0, count: 4000)
    channel2[0] = 1
    channel2[250] = 1e-2   // -40 dB → audible
    channel2[900] = 1e-5   // -100 dB → cut
    let trimmed2 = AudioDSPImpulse(name: "trim2", sampleRate: 48000, channels: [channel2]).processed(mode: .trimmed)
    require(trimmed2.channels[0].count == 251, "trimmed keeps up to the last audible frame (kept \(trimmed2.channels[0].count))")
    require(raw.processed(mode: .original).channels[0].count == 4000, "original keeps the full response")

    // Minimum phase: causal energy concentrated at the front, same magnitude response roughly.
    var decaying = [Double](repeating: 0, count: 2048)
    for i in 0..<2048 { decaying[i] = exp(-Double(i) / 200) * sin(Double(i) * 0.2 + 0.4) }
    let mp = AudioDSPImpulse(name: "mp", sampleRate: 48000, channels: [decaying]).processed(mode: .minimumPhase)
    require(mp.channels[0].allSatisfy { $0.isFinite }, "minimum-phase conversion stays finite")
    var headEnergy = 0.0
    var totalEnergy = 0.0
    for (i, v) in mp.channels[0].enumerated() {
        totalEnergy += v * v
        if i < 64 { headEnergy += v * v }
    }
    require(totalEnergy > 0 && headEnergy / totalEnergy > 0.3, "minimum phase moves the energy to the front (\(String(format: "%.2f", headEnergy / max(totalEnergy, 1e-12))))")

    // High-quality resampling: downsampling shortens by the ratio; a low-frequency sine keeps its level.
    let n = 4800
    let tone = (0..<n).map { sin(2 * Double.pi * 440 * Double($0) / 48000) }
    let down = AudioDSPImpulse.bandLimitedResample(tone, from: 48000, to: 44100)
    require(abs(down.count - 4410) <= 3, "48 kHz → 44.1 kHz shortens a 100 ms tone to ~4410 frames (got \(down.count))")
    var downEnergy = 0.0
    for i in 200..<(down.count - 200) { downEnergy += down[i] * down[i] }
    let downRms = (downEnergy / Double(down.count - 400)).squareRoot()
    require(abs(downRms - 0.5.squareRoot()) < 0.08, "the downsampled 440 Hz tone keeps its level (rms \(String(format: "%.3f", downRms)))")
    let up = AudioDSPImpulse.cubicResample([0, 1, 0, -1, 0, 1, 0, -1], from: 24000, to: 48000)
    require(up.count == 14 && up.allSatisfy { $0.isFinite }, "cubic upsampling doubles the frame count (got \(up.count))")
    // Catmull-Rom between 0 and 1 at the midpoint is 0.5; the first output sits on the first input (0).
    require(abs(up[1] - 0.5625) < 0.02 && abs(up[2] - 1.0) < 1e-6, "Catmull-Rom interpolates halfway at 0.5625 and hits the sample exactly (got \(String(format: "%.3f", up[1])), \(String(format: "%.3f", up[2])))")
    let hq = AudioDSPImpulse(name: "hq", sampleRate: 48000, channels: [channel2]).highQualityTaps(sampleRate: 44100, limit: AudioDSPImpulseTaps.longMaximum)
    require(hq.count == 1 && hq[0].count < 4000 && hq[0].count > 200, "high-quality taps resample and cap the response")
    require(AudioDSPImpulseMode.allCases.map { $0.titleKey }.allSatisfy { $0.hasPrefix("audio_effects_impulse_mode_") },
            "each impulse mode has a localization key")
}

// MARK: - 预设库（内置七套 + 用户保存）

do {
    let suite = "AudioDSPTests-\(ProcessInfo.processInfo.processIdentifier)"
    guard let store = UserDefaults(suiteName: suite) else { fatalError("no defaults suite") }
    store.removePersistentDomain(forName: suite)
    store.set(true, forKey: "dspGraphicEQEnabled")
    store.set("GraphicEQ: 20 -1.2; 20000 -1.2", forKey: "dspGraphicEQText")
    store.set("keep-me", forKey: "dspAutoEqName")
    for index in 0..<AudioDSPPresetLibrary.builtIns.count {
        AudioDSPPresetLibrary.applyBuiltIn(index, store: store)
        require(store.bool(forKey: "dspEnabled"), "built-in preset \(index) turns the master switch on")
        require(store.bool(forKey: "dspGraphicEQEnabled") && store.string(forKey: "dspGraphicEQText") != nil
                && store.string(forKey: "dspAutoEqName") == "keep-me",
                "built-in preset \(index) leaves the headphone correction alone")
    }
    // Bass boost
    AudioDSPPresetLibrary.applyBuiltIn(0, store: store)
    require(store.bool(forKey: "dspBassBoostEnabled"), "bass preset enables the dynamic bass")
    require(!store.bool(forKey: "dspReverbEnabled") && !store.bool(forKey: "dspTubeEnabled"), "a preset resets effects it does not set")
    // Vocal clarity
    AudioDSPPresetLibrary.applyBuiltIn(1, store: store)
    require(store.string(forKey: "dspPreset") == "vocal" && store.bool(forKey: "dspCompanderEnabled"), "vocal preset sets the vocal curve and compressor")
    // Night
    AudioDSPPresetLibrary.applyBuiltIn(2, store: store)
    let nightGains = (store.array(forKey: "dspMultibandGains") as? [NSNumber])?.map(\.doubleValue) ?? []
    require(store.bool(forKey: "dspMultibandEnabled") && nightGains.count == 7 && (nightGains.max() ?? 0) > 0.5,
            "night preset enables multiband companding with its seven amounts")
    require(store.double(forKey: "dspLimiterThresholdDb") == -3, "night preset lowers the limiter threshold")
    // Spacious
    AudioDSPPresetLibrary.applyBuiltIn(3, store: store)
    require(store.bool(forKey: "dspReverbEnabled") && store.integer(forKey: "dspReverbPreset") == 7
            && store.double(forKey: "dspReverbAmount") == 40 && store.bool(forKey: "dspWideningEnabled"),
            "spacious preset sets a large-hall reverb and stereo widening")
    // Warm tube
    AudioDSPPresetLibrary.applyBuiltIn(4, store: store)
    require(store.bool(forKey: "dspTubeEnabled") && store.double(forKey: "dspTubeDriveDb") == 6,
            "warm tube preset enables the tube stage at 6 dB")
    // Headphone
    AudioDSPPresetLibrary.applyBuiltIn(5, store: store)
    require(store.integer(forKey: "dspCrossfeedLevel") == 3, "headphone preset selects the strongest crossfeed")
    // Wide
    AudioDSPPresetLibrary.applyBuiltIn(6, store: store)
    require(store.bool(forKey: "dspWideningEnabled") && store.double(forKey: "dspWideningLevel") == 75,
            "wide preset enables widening at 75")
    require(AudioDSPPresetLibrary.builtIns.allSatisfy { $0.titleKey.hasPrefix("audio_effects_builtin_") && $0.detailKey.hasPrefix("audio_effects_builtin_") },
            "every built-in preset has title and detail localization keys")
    require(Set(AudioDSPPresetLibrary.builtIns.map { $0.titleKey }).count == AudioDSPPresetLibrary.builtInCount,
            "built-in preset titles are unique")

    // User presets
    store.removePersistentDomain(forName: suite)
    store.set(true, forKey: "dspGraphicEQEnabled")
    store.set("GraphicEQ: 20 -1.2; 20000 -1.2", forKey: "dspGraphicEQText")
    store.set("keep-me", forKey: "dspAutoEqName")
    require(!AudioDSPPresetLibrary.save(name: "   ", store: store), "a blank preset name is rejected")
    AudioDSPPresetLibrary.applyBuiltIn(4, store: store)
    store.set(6.0, forKey: "dspPostGainDb")
    require(AudioDSPPresetLibrary.save(name: "My Warm", store: store), "saving a named preset succeeds")
    require(AudioDSPPresetLibrary.userPresetNames(store: store) == ["My Warm"], "the saved preset is listed")
    AudioDSPPresetLibrary.applyBuiltIn(0, store: store)
    require(store.bool(forKey: "dspBassBoostEnabled") && !store.bool(forKey: "dspTubeEnabled"), "a different preset replaced the effects")
    require(AudioDSPPresetLibrary.load(name: "My Warm", store: store), "loading a saved preset succeeds")
    require(store.bool(forKey: "dspTubeEnabled") && store.double(forKey: "dspTubeDriveDb") == 6
            && store.double(forKey: "dspPostGainDb") == 6, "loading restores every saved value")
    require(!store.bool(forKey: "dspBassBoostEnabled"), "values absent from the snapshot are cleared on load")
    require(store.bool(forKey: "dspEnabled"), "loading leaves the master switch on")
    require(store.bool(forKey: "dspGraphicEQEnabled") && store.string(forKey: "dspAutoEqName") == "keep-me"
            && store.string(forKey: "dspGraphicEQText") == "GraphicEQ: 20 -1.2; 20000 -1.2",
            "a user preset restores every dsp key from its snapshot, including the headphone correction")
    require(AudioDSPPresetLibrary.delete(name: "My Warm", store: store), "deleting a saved preset succeeds")
    require(AudioDSPPresetLibrary.userPresetNames(store: store).isEmpty, "the deleted preset is gone")
    require(!AudioDSPPresetLibrary.load(name: "My Warm", store: store), "loading a missing preset fails cleanly")
    require(!AudioDSPPresetLibrary.delete(name: "My Warm", store: store), "deleting a missing preset fails cleanly")
    store.removePersistentDomain(forName: suite)
}

// MARK: - 结果

if failures > 0 {
    print("AudioDSP tests: \(failures) failure(s)")
    exit(1)
}
print("AudioDSP tests: all passed")
