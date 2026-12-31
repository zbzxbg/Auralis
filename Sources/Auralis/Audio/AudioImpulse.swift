import Foundation

/// 导入的脉冲响应（`.wav`）与它到渲染线程之间的那几步纯计算。
///
/// 三段，都是同一份数据的处理：
/// · **读** —— 只认 RIFF/WAVE 里的 PCM 与 IEEE float，交错样本解成每声道一条数组；
/// · **配** —— 文件采样率与设备不一致时线性重采样，然后截到固定抽头数。截断是有意的：
///   这一层做的是短冲激（耳机/箱体校正、DDC 文件，几十毫秒内），不做混响尾；尾巴越长，
///   逐样本卷积的代价线性上升，而听感上最先失去的是细节而不是尾音；
/// · **卷** —— `AudioDSPFIR` 是逐样本 FIR 的参考实现，渲染线程上那份是同一套下标写法
///   （指针版，见 `AudioDSP.convolve`）。
///
/// 这个文件不 import UI / 音频框架、也不碰 `AudioDSP`：CI 用 `swiftc` 真编真跑它
/// （`Tests/AudioDSP/main.swift`），而本机没有 Swift 工具链，这里是它唯一被编译的地方。
enum AudioDSPImpulseTaps {
    /// 短冲激 FIR 路径的抽头数上限（1024 个，48 kHz 下约 21 ms）。
    static let maximum = 1024
    /// 长卷积路径的上限：2^18 帧（48 kHz 下约 5.5 秒），超过的 IR 尾部会被截断。
    static let longMaximum = 1 << 18
}

/// IR 的三种处理方式：原始、裁掉峰值以下 −80 dB 的尾巴、先取最小相位再裁剪。
enum AudioDSPImpulseMode: Int, CaseIterable {
    case original = 0
    case trimmed = 1
    case minimumPhase = 2

    var titleKey: String {
        switch self {
        case .original: return "audio_effects_impulse_mode_original"
        case .trimmed: return "audio_effects_impulse_mode_trimmed"
        case .minimumPhase: return "audio_effects_impulse_mode_minimum_phase"
        }
    }
}

/// 一份解析好的脉冲响应。样本已经按峰值归一化（见 `normalized`）。
struct AudioDSPImpulse {

    let name: String
    /// 文件自己的采样率，不是设备的。
    let sampleRate: Double
    /// 每声道一条；`1` = 单声道（两个声道共用），`2` = 立体声。
    let channels: [[Double]]

    // MARK: - 读

    /// 解析一个 `.wav`。不认识的容器 / 编码 / 声道数一律返回 `nil`，调用方按"导入失败"处理，
    /// 不会留下半份 IR 在链上。
    static func wav(_ data: Data, name: String) -> AudioDSPImpulse? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12,
              fourCC(bytes, at: 0) == "RIFF",
              fourCC(bytes, at: 8) == "WAVE" else { return nil }

        var format: UInt16 = 0
        var channelCount = 0
        var sampleRate = 0.0
        var bitsPerSample = 0
        var payload: ArraySlice<UInt8>?

        var offset = 12
        while offset + 8 <= bytes.count {
            let identifier = fourCC(bytes, at: offset)
            let size = Int(littleEndian32(bytes, at: offset + 4))
            let body = offset + 8
            let available = bytes.count - body
            guard available >= 0 else { break }
            // 声明长度超过剩余字节的文件是截断的：按实际有的读，剩下的当噪声丢掉。
            let end = body + min(size, available)

            if identifier == "fmt ", end - body >= 16 {
                format = littleEndian16(bytes, at: body)
                channelCount = Int(littleEndian16(bytes, at: body + 2))
                sampleRate = Double(littleEndian32(bytes, at: body + 4))
                bitsPerSample = Int(littleEndian16(bytes, at: body + 14))
                // WAVE_FORMAT_EXTENSIBLE：真正的编码在 SubFormat GUID 的头两个字节。
                if format == 0xFFFE, end - body >= 26 {
                    format = littleEndian16(bytes, at: body + 24)
                }
            } else if identifier == "data" {
                payload = bytes[body..<end]
                break
            }

            offset = body + size + (size % 2)
        }

        guard let payload,
              channelCount >= 1, channelCount <= 2,
              sampleRate >= 8000, sampleRate <= 192000,
              bitsPerSample >= 8 else { return nil }

        let isFloat = format == 3
        guard (format == 1 && [8, 16, 24, 32].contains(bitsPerSample))
            || (isFloat && [32, 64].contains(bitsPerSample)) else { return nil }

        let bytesPerSample = bitsPerSample / 8
        let frameBytes = bytesPerSample * channelCount
        guard frameBytes > 0 else { return nil }
        let frames = payload.count / frameBytes
        guard frames > 0 else { return nil }

        var channels = [[Double]](
            repeating: [Double](repeating: 0, count: frames),
            count: channelCount
        )
        let start = payload.startIndex
        for frame in 0..<frames {
            for channel in 0..<channelCount {
                let sampleOffset = start + frame * frameBytes + channel * bytesPerSample
                channels[channel][frame] = decode(
                    bytes,
                    at: sampleOffset,
                    bits: bitsPerSample,
                    isFloat: isFloat
                )
            }
        }

        guard channels.contains(where: { channel in channel.contains { $0 != 0 } }) else { return nil }
        return AudioDSPImpulse(name: name, sampleRate: sampleRate, channels: normalized(channels))
    }

    // MARK: - 配

    /// 按设备采样率重采样、截到 `limit` 个抽头；单声道 IR 返回一条，两条声道的返回两条。
    func taps(sampleRate target: Double, limit: Int = AudioDSPImpulseTaps.maximum) -> [[Double]] {
        guard limit > 0 else { return [] }
        return channels.map { source in
            var output = AudioDSPImpulse.resampled(source, from: sampleRate, to: target)
            if output.count > limit {
                output.removeLast(output.count - limit)
            }
            // 空数组进链上等于"静音"，比不装更难查；用单位冲激退化成直通。
            if output.isEmpty { output = [1] }
            return output
        }
    }

    /// 线性重采样。脉冲响应是短信号、带宽本来有限，线性插值引入的误差在可听范围之外；
    /// 换 sinc 只是把同样长度的核算得更贵。
    static func resampled(_ source: [Double], from: Double, to target: Double) -> [Double] {
        guard !source.isEmpty else { return [] }
        guard from > 0, target > 0, abs(target - from) > 0.5 else { return source }

        let step = from / target
        let count = max(1, Int((Double(source.count) - 1) / step))
        var output = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) * step
            let lower = Int(position)
            let upper = min(lower + 1, source.count - 1)
            let fraction = position - Double(lower)
            output[index] = source[min(lower, source.count - 1)]
                + (source[upper] - source[min(lower, source.count - 1)]) * fraction
        }
        return output
    }

    /// 峰值归一化到 1。
    ///
    /// DDC 文件里的系数常在 0.02 量级，混响 IR 又可能远大于 1：不归一化的话，"导入后声音
    /// 变小/变响"取决于文件本身，用户没法判断是效果还是故障。归一化之后音量由湿/干比与
    /// 前置增益决定，与文件无关。
    // MARK: - 长卷积：模式处理、质量重采样

    /// 峰值以下 `thresholdDb` dB 的尾部裁掉，至少保留一帧。返回新的声道数组。
    func trimmed(thresholdDb: Double = -80) -> AudioDSPImpulse {
        var peak = 0.0
        for channel in channels {
            for value in channel { peak = max(peak, abs(value)) }
        }
        guard peak > 0, peak.isFinite else { return self }
        let limit = peak * pow(10, thresholdDb / 20)
        var lastAudible = 0
        for channel in channels {
            for (index, value) in channel.enumerated() where abs(value) > limit {
                lastAudible = max(lastAudible, index)
            }
        }
        let kept = Array(channels.map { Array($0.prefix(lastAudible + 1)) })
        return AudioDSPImpulse(name: name, sampleRate: sampleRate, channels: kept)
    }

    /// 每个声道先取最小相位（实倒谱法），再做裁剪。需要 FFT，只在控制线程调用。
    func minimumPhase() -> AudioDSPImpulse {
        let length = channels.map { $0.count }.max() ?? 0
        guard length > 0 else { return self }
        var log2 = 0
        while (1 << log2) < 2 * length { log2 += 1 }
        let n = 1 << log2
        let half = n / 2
        var transformed: [[Double]] = []
        for channel in channels {
            var padded = [Double](repeating: 0, count: n)
            for (index, value) in channel.enumerated() where index < n { padded[index] = value }
            let fft = AudioDSPFFT(size: n)
            let spectrum = fft.forward(padded)
            var magnitude = [Double](repeating: 0, count: half + 1)
            // Packed bin 0: DC in the real part, Nyquist in the imaginary part.
            magnitude[0] = abs(spectrum.re[0])
            magnitude[half] = abs(spectrum.im[0])
            for k in 1..<half {
                magnitude[k] = hypot(spectrum.re[k], spectrum.im[k])
            }
            let taps = AudioDSPMinimumPhaseResponse.impulse(magnitude: magnitude, taps: length)
            transformed.append(taps)
        }
        return AudioDSPImpulse(name: name, sampleRate: sampleRate, channels: transformed)
    }

    /// Applies `mode` to this impulse.
    func processed(mode: AudioDSPImpulseMode) -> AudioDSPImpulse {
        switch mode {
        case .original: return self
        case .trimmed: return trimmed()
        case .minimumPhase: return minimumPhase().trimmed()
        }
    }

    /// 以目标采样率输出，每个声道最多 `limit` 个抽头。与 `taps(sampleRate:limit:)` 不同，这里
    /// 下采样前做带限（窗函数 sinc 低通），避免 48 kHz → 44.1 kHz 的混叠；上采样用 Catmull-Rom
    /// 三次插值，比线性更平滑。只在控制线程调用。
    func highQualityTaps(sampleRate target: Double, limit: Int) -> [[Double]] {
        guard limit > 0 else { return [] }
        return channels.map { source in
            var output: [Double]
            if abs(target - sampleRate) <= 0.5 {
                output = source
            } else if target < sampleRate {
                output = AudioDSPImpulse.bandLimitedResample(source, from: sampleRate, to: target)
            } else {
                output = AudioDSPImpulse.cubicResample(source, from: sampleRate, to: target)
            }
            if output.count > limit { output.removeLast(output.count - limit) }
            if output.isEmpty { output = [1] }
            return output
        }
    }

    /// Band-limited resample for downsampling: a 24-tap raised-cosine windowed sinc at the new
    /// Nyquist (0.45 of the target rate), evaluated at each output position. Good enough for
    /// impulse responses where stopband accuracy below about -60 dB barely matters.
    static func bandLimitedResample(_ source: [Double], from: Double, to target: Double) -> [Double] {
        guard !source.isEmpty, from > 0, target > 0 else { return [] }
        let step = from / target
        let count = max(1, Int((Double(source.count - 1) / step).rounded(.down)))
        let halfWidth = 12
        let fc = min(0.45 * target / from, 0.49)
        var output = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) * step
            let center = Int(position)
            var accumulator = 0.0
            for offset in -halfWidth...halfWidth {
                let sampleIndex = center + offset
                guard sampleIndex >= 0, sampleIndex < source.count else { continue }
                let distance = position - Double(sampleIndex)
                let x = distance / Double(halfWidth)
                guard abs(x) < 1 else { continue }
                let window = 0.5 + 0.5 * cos(Double.pi * x)
                let arg = 2 * fc * distance
                let sinc = abs(arg) < 1e-9 ? 1.0 : sin(Double.pi * arg) / (Double.pi * arg)
                accumulator += source[sampleIndex] * sinc * window * (2 * fc)
            }
            output[index] = accumulator
        }
        return output
    }

    /// Catmull-Rom cubic interpolation for upsampling.
    static func cubicResample(_ source: [Double], from: Double, to target: Double) -> [Double] {
        guard !source.isEmpty, from > 0, target > 0 else { return [] }
        let step = from / target
        let count = max(1, Int((Double(source.count - 1) / step).rounded(.down)))
        var output = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) * step
            let base = Int(position)
            let t = position - Double(base)
            let p0 = source[max(base - 1, 0)]
            let p1 = source[min(base, source.count - 1)]
            let p2 = source[min(base + 1, source.count - 1)]
            let p3 = source[min(base + 2, source.count - 1)]
            let a = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3
            let b = p0 - 2.5 * p1 + 2 * p2 - 0.5 * p3
            let c = -0.5 * p0 + 0.5 * p2
            output[index] = ((a * t + b) * t + c) * t + p1
        }
        return output
    }

    private static func normalized(_ channels: [[Double]]) -> [[Double]] {
        var peak = 0.0
        for channel in channels {
            for value in channel {
                peak = max(peak, abs(value))
            }
        }
        guard peak > 0, peak.isFinite else { return channels }
        return channels.map { channel in channel.map { $0 / peak } }
    }

    // MARK: - 字节

    private static func fourCC(_ bytes: [UInt8], at offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return String(bytes: bytes[offset..<(offset + 4)], encoding: .utf8)
    }

    private static func littleEndian16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        var value: UInt32 = 0
        for index in 0..<4 {
            value |= UInt32(bytes[offset + index]) << (8 * index)
        }
        return value
    }

    private static func decode(_ bytes: [UInt8], at offset: Int, bits: Int, isFloat: Bool) -> Double {
        if isFloat {
            if bits == 32 {
                return Double(Float(bitPattern: littleEndian32(bytes, at: offset)))
            }
            var value: UInt64 = 0
            for index in 0..<8 where offset + index < bytes.count {
                value |= UInt64(bytes[offset + index]) << (8 * index)
            }
            return Double(bitPattern: value)
        }

        switch bits {
        case 8:
            return (Double(bytes[offset]) - 128) / 128
        case 16:
            return Double(Int16(bitPattern: littleEndian16(bytes, at: offset))) / 32768
        case 24:
            var value = 0
            for index in 0..<3 where offset + index < bytes.count {
                value |= Int(bytes[offset + index]) << (8 * index)
            }
            if value & 0x800000 != 0 { value -= 0x1000000 }
            return Double(value) / 8_388_608
        default:
            return Double(Int32(bitPattern: littleEndian32(bytes, at: offset))) / 2_147_483_648
        }
    }
}

// MARK: - 逐样本卷积

/// 单声道逐样本 FIR（参考实现）。
///
/// 历史缓冲是 `2 × limit`，写入时两边各写一份：读第 `i` 个抽头时下标 `limit + cursor − i`
/// 永远落在 `1 … 2 × limit − 1` 之间，省掉每抽头一次取模。渲染线程上的指针版逐字相同。
struct AudioDSPFIR {

    private let taps: [Double]
    private var history: [Double]
    private var cursor = 0

    init(taps: [Double]) {
        self.taps = taps
        history = [Double](repeating: 0, count: max(taps.count, 1) * 2)
    }

    mutating func reset() {
        for index in 0..<history.count {
            history[index] = 0
        }
        cursor = 0
    }

    mutating func process(_ input: Double) -> Double {
        let limit = history.count / 2
        guard !taps.isEmpty, limit > 0 else { return input }

        history[cursor] = input
        history[limit + cursor] = input

        var accumulator = 0.0
        for index in 0..<taps.count {
            accumulator += taps[index] * history[limit + cursor - index]
        }

        cursor += 1
        if cursor >= limit { cursor = 0 }
        return accumulator
    }
}

// MARK: - 长脉冲响应：FFT 分块卷积

/// Uniformly-partitioned overlap-save convolution for long impulse responses. The input and the
/// impulse are cut into blocks of `blockSize` frames; each block's spectrum is multiplied with every
/// impulse partition and accumulated, so the cost per block stays linear in the response length
/// instead of quadratic. Pure Swift on Foundation so the same class runs in the Windows harness.
///
/// Spectra are packed half-size complex arrays as `AudioDSPFFT` produces them (bin 0 holds DC in
/// the real part and the Nyquist term in the imaginary part). Pointwise multiplication of two
/// packed spectra is the ordinary complex product for bins 1..<bins and two real products at bin 0.
final class AudioDSPPartitionedConvolver {
    let blockSize: Int
    let responseLength: Int
    let partitionCount: Int
    private let fftSize: Int
    private let bins: Int
    private let channels: Int
    private let fft: AudioDSPFFT
    /// Impulse partition spectra per channel: `[channel][partition]` → re/im of `bins`.
    private var responseRe: [[[Double]]] = []
    private var responseIm: [[[Double]]] = []
    /// Input spectra ring per channel: `[channel][slot * bins + bin]`.
    private var historyRe: [[Double]] = []
    private var historyIm: [[Double]] = []
    private var historyCursor = 0
    /// Raw input samples per channel for the previous block, per partition slot.
    private var previousRaw: [[Float]] = []

    init(responses: [[Double]], maxLength: Int, blockSize: Int = 256) {
        let size = max(16, blockSize)
        self.blockSize = size
        self.fftSize = size * 2
        self.bins = fftSize / 2
        self.fft = AudioDSPFFT(size: fftSize)
        let usable = responses.filter { !$0.isEmpty }
        let length = max(1, min(maxLength, usable.map { $0.count }.max() ?? 0))
        self.responseLength = length
        self.partitionCount = (length + size - 1) / size
        self.channels = usable.count >= 2 ? 2 : 1
        let first = usable.first ?? [1]
        for channel in 0..<channels {
            let source = channel < usable.count ? usable[channel] : first
            var reList: [[Double]] = []
            var imList: [[Double]] = []
            for partition in 0..<partitionCount {
                var block = [Double](repeating: 0, count: fftSize)
                let start = partition * size
                for i in 0..<size where start + i < source.count {
                    block[i] = source[start + i]
                }
                let spectrum = fft.forward(block)
                reList.append(spectrum.re)
                imList.append(spectrum.im)
            }
            responseRe.append(reList)
            responseIm.append(imList)
        }
        for _ in 0..<channels {
            historyRe.append([Double](repeating: 0, count: bins * partitionCount))
            historyIm.append([Double](repeating: 0, count: bins * partitionCount))
            previousRaw.append([Float](repeating: 0, count: size * partitionCount))
        }
    }

    func reset() {
        for channel in 0..<channels {
            for i in historyRe[channel].indices {
                historyRe[channel][i] = 0
                historyIm[channel][i] = 0
            }
            for i in previousRaw[channel].indices { previousRaw[channel][i] = 0 }
        }
        historyCursor = 0
    }

    /// Processes `frames` samples in place; `frames` must be a multiple of `blockSize`.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let size = blockSize
        guard frames >= size else { return }
        var offset = 0
        while offset + size <= frames {
            processBlock(left: left + offset, right: right + offset)
            offset += size
        }
    }

    /// Processes one block of exactly `blockSize` frames in place. A mono impulse feeds both
    /// channels; a stereo impulse maps left→left and right→right.
    func processBlock(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let size = blockSize
        let partitions = partitionCount
        historyCursor = (historyCursor + 1) % partitions
        let slotBase = historyCursor * bins
        for inputChannel in 0..<channels {
            let lane = inputChannel == 0 ? left : right
            // Overlap-save window: the previous block's samples (kept from the ring) sit in the first
            // half and the new block in the second half; the valid outputs are the second half of
            // the inverse transform.
            var block = [Double](repeating: 0, count: fftSize)
            let previous = (historyCursor - 1 + partitions) % partitions
            if partitions > 0 {
                for i in 0..<size {
                    block[i] = Double(previousRaw[inputChannel][previous * size + i])
                }
            }
            for i in 0..<size {
                block[size + i] = Double(lane[i])
                previousRaw[inputChannel][historyCursor * size + i] = lane[i]
            }
            let spectrum = fft.forward(block)
            for i in 0..<bins {
                historyRe[inputChannel][slotBase + i] = spectrum.re[i]
                historyIm[inputChannel][slotBase + i] = spectrum.im[i]
            }
        }
        var outLeft = [Float](repeating: 0, count: size)
        var outRight = [Float](repeating: 0, count: size)
        for outputChannel in 0..<2 {
            let inputChannel = channels > 1 ? outputChannel : 0
            var sumRe = [Double](repeating: 0, count: bins)
            var sumIm = [Double](repeating: 0, count: bins)
            for partition in 0..<partitions {
                let slot = (historyCursor - partition + partitions) % partitions
                let historyBase = slot * bins
                let xr = historyRe[inputChannel]
                let xi = historyIm[inputChannel]
                let hr = responseRe[inputChannel][partition]
                let hi = responseIm[inputChannel][partition]
                sumRe[0] += xr[historyBase] * hr[0]
                sumIm[0] += xi[historyBase] * hi[0]
                for i in 1..<bins {
                    let a = xr[historyBase + i]
                    let b = xi[historyBase + i]
                    sumRe[i] += a * hr[i] - b * hi[i]
                    sumIm[i] += a * hi[i] + b * hr[i]
                }
            }
            let time = fft.inverse(re: sumRe, im: sumIm)
            // Overlap-save: the second half of the inverse transform is the valid block.
            let scale = 1.0 / Double(fftSize)
            for i in 0..<size {
                let value = Float(time[size + i] * scale)
                let clean = value.isFinite ? value : 0
                if outputChannel == 0 { outLeft[i] = clean } else { outRight[i] = clean }
            }
        }
        for i in 0..<size {
            left[i] = outLeft[i]
            right[i] = outRight[i]
        }
    }
}

/// Radix-2 real-input FFT for power-of-two sizes, computed with a full complex transform of the
/// same length (simple and exact; the extra factor of two is irrelevant next to the partition work).
/// All arrays are passed in and returned by value; the class holds only scratch storage.
final class AudioDSPFFT {
    let size: Int
    private let cosTable: [Double]
    private let sinTable: [Double]
    private let reversed: [Int]
    private var real: [Double]
    private var imag: [Double]

    init(size: Int) {
        precondition(size > 0 && size & (size - 1) == 0, "FFT size must be a power of two")
        self.size = size
        var log2 = 0
        while (1 << log2) < size { log2 += 1 }
        var cosTable = [Double](repeating: 0, count: size / 2)
        var sinTable = [Double](repeating: 0, count: size / 2)
        for i in 0..<(size / 2) {
            let angle = -2 * Double.pi * Double(i) / Double(size)
            cosTable[i] = cos(angle)
            sinTable[i] = sin(angle)
        }
        self.cosTable = cosTable
        self.sinTable = sinTable
        var reversed = [Int](repeating: 0, count: size)
        for i in 1..<size {
            reversed[i] = (reversed[i >> 1] >> 1) | ((i & 1) << (log2 - 1))
        }
        self.reversed = reversed
        real = [Double](repeating: 0, count: size)
        imag = [Double](repeating: 0, count: size)
    }

    private func transform(inverse: Bool) {
        let n = size
        for i in 0..<n {
            let j = reversed[i]
            if j > i {
                real.swapAt(i, j)
                imag.swapAt(i, j)
            }
        }
        var length = 2
        while length <= n {
            let halfLength = length / 2
            let step = n / length
            var start = 0
            while start < n {
                for k in 0..<halfLength {
                    let wr = cosTable[k * step]
                    let wi = inverse ? -sinTable[k * step] : sinTable[k * step]
                    let i = start + k
                    let j = start + k + halfLength
                    let tr = real[j] * wr - imag[j] * wi
                    let ti = real[j] * wi + imag[j] * wr
                    real[j] = real[i] - tr
                    imag[j] = imag[i] - ti
                    real[i] += tr
                    imag[i] += ti
                }
                start += length
            }
            length <<= 1
        }
    }

    /// Real input of `size` doubles → packed spectrum of `size/2` bins: bins 1..<size/2 are the
    /// positive-frequency spectrum, bin 0 carries DC in the real part and Nyquist in the imaginary
    /// part (the packing vDSP's zrip uses).
    func forward(_ input: [Double]) -> (re: [Double], im: [Double]) {
        let n = size
        let half = n / 2
        for i in 0..<n {
            real[i] = i < input.count ? input[i] : 0
            imag[i] = 0
        }
        transform(inverse: false)
        var outRe = [Double](repeating: 0, count: half)
        var outIm = [Double](repeating: 0, count: half)
        outRe[0] = real[0]
        outIm[0] = real[half]
        for k in 1..<half {
            outRe[k] = real[k]
            outIm[k] = imag[k]
        }
        return (outRe, outIm)
    }

    /// Packed spectrum of `size/2` bins → real output of `size` doubles (unnormalised).
    func inverse(re inRe: [Double], im inIm: [Double]) -> [Double] {
        let n = size
        let half = n / 2
        real[0] = inRe[0]
        imag[0] = 0
        real[half] = inIm[0]
        imag[half] = 0
        for k in 1..<half {
            real[k] = inRe[k]
            imag[k] = inIm[k]
            real[n - k] = inRe[k]
            imag[n - k] = -inIm[k]
        }
        transform(inverse: true)
        return real
    }
}
// MARK: - 盘上的那一份

/// IR 文件存在容器里（`Application Support/AuralisSpotifyDSP/impulse.wav`），键里只放显示名。
///
/// 不放 `UserDefaults`：一份 `.wav` 从几十 KB 到几 MB，塞进 plist 会让每次写设置都拷一遍。
enum AudioDSPImpulseStore {

    private static let directoryName = "AuralisSpotifyDSP"
    private static let fileName = "impulse.wav"

    static var fileURL: URL? {
        let manager = FileManager.default
        guard let base = manager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { return nil }
        let directory = base.appendingPathComponent(directoryName, isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(fileName)
    }

    static func save(_ data: Data) -> Bool {
        guard let url = fileURL else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func load() -> Data? {
        guard let url = fileURL else { return nil }
        return try? Data(contentsOf: url)
    }

    static func remove() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}