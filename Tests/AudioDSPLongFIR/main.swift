import Foundation

func require(_ condition: Bool, _ message: String) {
    if !condition {
        print("FAIL: \(message)")
        exit(1)
    }
}

// A response longer than one partition (256 frames) forces the partitioned path.
let frames = 1024
let responseLength = 700
var response = [Double](repeating: 0, count: responseLength)
for i in 0..<responseLength {
    response[i] = exp(-Double(i) / 180.0) * sin(Double(i) * 0.11) * 0.02
}
var input = [Double](repeating: 0, count: frames)
for i in 0..<frames {
    input[i] = sin(Double(i) * 0.07) * 0.4 + (i % 31 == 0 ? 0.3 : 0)
}

// Reference: direct time-domain convolution, truncated to the input length.
var reference = [Double](repeating: 0, count: frames)
for t in 0..<frames {
    var sum = 0.0
    for k in 0..<min(t + 1, responseLength) {
        sum += input[t - k] * response[k]
    }
    reference[t] = sum
}

var left = [Float](repeating: 0, count: frames)
var right = [Float](repeating: 0, count: frames)
for i in 0..<frames {
    left[i] = Float(input[i])
    right[i] = Float(input[i])
}
let convolver = AudioDSPLongFIR(responses: [response], maxFrames: AudioDSPLongFIR.blockSize * 4)
require(convolver.partitions == 3, "700-frame response should occupy three 256-frame partitions")
left.withUnsafeMutableBufferPointer { l in
    right.withUnsafeMutableBufferPointer { r in
        convolver.process(left: l.baseAddress!, right: r.baseAddress!, frames: frames)
    }
}
var maxError = 0.0
for i in 0..<frames {
    maxError = max(maxError, abs(Double(left[i]) - reference[i]))
}
require(maxError < 1e-4, "partitioned FFT output matches direct convolution (max error \(maxError))")

// Reset forgets the previous signal: convolving a silent block yields silence.
convolver.reset()
var silentL = [Float](repeating: 0, count: 512)
var silentR = [Float](repeating: 0, count: 512)
silentL.withUnsafeMutableBufferPointer { l in
    silentR.withUnsafeMutableBufferPointer { r in
        convolver.process(left: l.baseAddress!, right: r.baseAddress!, frames: 512)
    }
}
require(silentL.allSatisfy { abs($0) < 1e-6 }, "silence in gives silence out after reset")
print("AudioDSPLongFIR tests passed")
