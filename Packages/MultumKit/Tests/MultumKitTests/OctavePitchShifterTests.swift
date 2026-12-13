#if os(macOS)
import Foundation
import Testing
@testable import MultumProviders

@Suite("Telegram Joke OctavePitchShifter")
struct OctavePitchShifterTests {
    @Test("Shifts 440 Hz sine wave +1 octave to ~880 Hz with non-silent output and 1:1 duration, plus clean bypass")
    func octaveUpAndBypass() throws {
        let shifter = try #require(OctavePitchShifter())

        let sampleRate = 48_000.0
        let totalSamples = 48_000 // 1.0 second
        let chunkSize = 960 // 20 ms @ 48 kHz
        let inputFreq = 440.0
        let amplitude = 16_000.0

        let original: [Int16] = (0..<totalSamples).map { i in
            Int16((sin(2.0 * .pi * inputFreq * Double(i) / sampleRate) * amplitude).rounded())
        }

        // 1. Pitch shift enabled: feed 960-sample chunks in real time
        var shifted = original
        var offset = 0
        while offset < totalSamples {
            let count = min(chunkSize, totalSamples - offset)
            shifted.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                shifter.processInPlace(base.advanced(by: offset), count: count, enabled: true)
            }
            offset += count
        }

        // Measure RMS and frequency in second half (samples 24_000..<48_000 = 0.5 s steady state)
        let evalStart = 24_000
        let evalEnd = 48_000
        var sumSquares = 0.0
        var positiveCrossings = 0
        for i in evalStart..<evalEnd {
            let v = Double(shifted[i])
            sumSquares += v * v
            if i > evalStart, shifted[i - 1] <= 0, shifted[i] > 0 {
                positiveCrossings += 1
            }
        }
        let rms = sqrt(sumSquares / Double(evalEnd - evalStart))
        let durationSeconds = Double(evalEnd - evalStart) / sampleRate
        let estimatedFreq = Double(positiveCrossings) / durationSeconds

        #expect(rms > 2_000.0)
        #expect(estimatedFreq >= 820.0 && estimatedFreq <= 940.0)

        // 2. Clean bypass when disabled
        var bypassed = original
        offset = 0
        while offset < totalSamples {
            let count = min(chunkSize, totalSamples - offset)
            bypassed.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                shifter.processInPlace(base.advanced(by: offset), count: count, enabled: false)
            }
            offset += count
        }
        #expect(bypassed == original)
    }
}
#endif
