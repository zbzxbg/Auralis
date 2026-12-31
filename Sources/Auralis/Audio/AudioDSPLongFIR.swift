import Foundation

/// Render-thread-safe partitioned FFT convolver for long impulse responses.
///
/// Every buffer is allocated once in `init`; `process` only does pointer arithmetic on
/// preallocated storage. Fixed geometry: 256-sample input blocks, 512-point complex FFT,
/// overlap-add partitioned response up to `maxFrames` samples (default 262144 = ~5.5 s at 48 kHz).
/// Callers must feed complete blocks (`blockSize` frames) from the audio render thread.
final class AudioDSPLongFIR {

    static let blockSize = 256
    static let fftSize = 512
    private static let log2n = 9
    private static let half = 256

    let partitions: Int
    private let channels = 2
    private let cosTable: UnsafeMutablePointer<Double>
    private let sinTable: UnsafeMutablePointer<Double>
    private let reversed: UnsafeMutablePointer<Int>
    private let responseRe: UnsafeMutablePointer<Double>
    private let responseIm: UnsafeMutablePointer<Double>
    private let historyRe: UnsafeMutablePointer<Double>
    private let historyIm: UnsafeMutablePointer<Double>
    private let overlap: UnsafeMutablePointer<Double>
    private let scratchRe: UnsafeMutablePointer<Double>
    private let scratchIm: UnsafeMutablePointer<Double>
    private let accumRe: UnsafeMutablePointer<Double>
    private let accumIm: UnsafeMutablePointer<Double>
    private var cursor = 0

    init(responses: [[Double]], maxFrames: Int = 1 << 18) {
        let block = AudioDSPLongFIR.blockSize
        let size = AudioDSPLongFIR.fftSize
        let usable = responses.filter { !$0.isEmpty }
        let length = max(1, min(maxFrames, usable.map(\.count).max() ?? 0))
        let count = (length + block - 1) / block
        self.partitions = count
        func alloc<T: ExpressibleByIntegerLiteral>(_ type: T.Type, _ count: Int) -> UnsafeMutablePointer<T> {
            let p = UnsafeMutablePointer<T>.allocate(capacity: max(count, 1))
            p.initialize(repeating: 0, count: max(count, 1))
            return p
        }
        cosTable = alloc(Double.self, size / 2)
        sinTable = alloc(Double.self, size / 2)
        reversed = alloc(Int.self, size)
        let spectrum = size * max(count, 1) * 2
        responseRe = alloc(Double.self, spectrum)
        responseIm = alloc(Double.self, spectrum)
        historyRe = alloc(Double.self, spectrum)
        historyIm = alloc(Double.self, spectrum)
        overlap = alloc(Double.self, 2 * block)
        scratchRe = alloc(Double.self, size)
        scratchIm = alloc(Double.self, size)
        accumRe = alloc(Double.self, size)
        accumIm = alloc(Double.self, size)
        for i in 0..<(size / 2) {
            let angle = -2 * Double.pi * Double(i) / Double(size)
            cosTable[i] = cos(angle)
            sinTable[i] = sin(angle)
        }
        var log = 0
        while (1 << log) < size { log += 1 }
        for i in 1..<size {
            reversed[i] = (reversed[i >> 1] >> 1) | ((i & 1) << (log - 1))
        }
        let first = usable.first ?? [1]
        for channel in 0..<2 {
            let source = channel < usable.count ? usable[channel] : first
            for p in 0..<count {
                for i in 0..<size { scratchRe[i] = 0; scratchIm[i] = 0 }
                let start = p * block
                for i in 0..<block where start + i < source.count {
                    scratchRe[i] = source[start + i]
                }
                fft(re: scratchRe, im: scratchIm, inverse: false)
                let base = (channel * count + p) * size
                for k in 0..<size {
                    responseRe[base + k] = scratchRe[k]
                    responseIm[base + k] = scratchIm[k]
                }
            }
        }
    }

    deinit {
        cosTable.deallocate(); sinTable.deallocate(); reversed.deallocate()
        responseRe.deallocate(); responseIm.deallocate()
        historyRe.deallocate(); historyIm.deallocate()
        overlap.deallocate()
        scratchRe.deallocate(); scratchIm.deallocate()
        accumRe.deallocate(); accumIm.deallocate()
    }

    func reset() {
        let block = AudioDSPLongFIR.blockSize
        let size = AudioDSPLongFIR.fftSize
        let count = partitions
        for i in 0..<(2 * count * size) {
            historyRe[i] = 0
            historyIm[i] = 0
        }
        for i in 0..<(2 * block) { overlap[i] = 0 }
        cursor = 0
    }

    /// Processes `frames` samples in place; `frames` must be a multiple of `blockSize`.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let block = AudioDSPLongFIR.blockSize
        var offset = 0
        while offset + block <= frames {
            processBlock(left: left + offset, right: right + offset)
            offset += block
        }
    }

    private func processBlock(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let block = AudioDSPLongFIR.blockSize
        let size = AudioDSPLongFIR.fftSize
        let count = partitions
        let slot = cursor * size
        for channel in 0..<2 {
            let lane = channel == 0 ? left : right
            for i in 0..<size {
                scratchRe[i] = i < block ? Double(lane[i]) : 0
                scratchIm[i] = 0
            }
            fft(re: scratchRe, im: scratchIm, inverse: false)
            let historyBase = channel * count * size + slot
            for k in 0..<size {
                historyRe[historyBase + k] = scratchRe[k]
                historyIm[historyBase + k] = scratchIm[k]
            }
            for k in 0..<size { accumRe[k] = 0; accumIm[k] = 0 }
            for p in 0..<count {
                let histSlot = ((cursor - p + count) % count) * size
                let histBase = channel * count * size + histSlot
                let respBase = (channel * count + p) * size
                for k in 0..<size {
                    let xr = historyRe[histBase + k]
                    let xi = historyIm[histBase + k]
                    let hr = responseRe[respBase + k]
                    let hi = responseIm[respBase + k]
                    accumRe[k] += xr * hr - xi * hi
                    accumIm[k] += xr * hi + xi * hr
                }
            }
            fft(re: accumRe, im: accumIm, inverse: true)
            let scale = 1.0 / Double(size)
            let overlapBase = channel * block
            for i in 0..<block {
                let value = Float(accumRe[i] * scale + overlap[overlapBase + i])
                lane[i] = value.isFinite ? value : 0
                overlap[overlapBase + i] = accumRe[block + i] * scale
            }
        }
        cursor = (cursor + 1) % count
    }

    private func fft(re: UnsafeMutablePointer<Double>, im: UnsafeMutablePointer<Double>, inverse: Bool) {
        let n = AudioDSPLongFIR.fftSize
        for i in 0..<n {
            let j = reversed[i]
            if j > i {
                let tr = re[i]; re[i] = re[j]; re[j] = tr
                let ti = im[i]; im[i] = im[j]; im[j] = ti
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
                    let tr = re[j] * wr - im[j] * wi
                    let ti = re[j] * wi + im[j] * wr
                    re[j] = re[i] - tr
                    im[j] = im[i] - ti
                    re[i] += tr
                    im[i] += ti
                }
                start += length
            }
            length <<= 1
        }
    }
}
