import Foundation
import Testing
@testable import MultumProviders

@Suite("Telegram VoiceNoiseAndEchoSuppressor")
struct VoiceNoiseAndEchoSuppressorTests {
    @Test("Preserves speech-level 440 Hz tone while attenuating stationary noise and residual speaker echo")
    func speechPreservedNoiseAndEchoSuppressed() {
        let sampleRate = 48_000.0
        let totalSamples = 48_000 // 1.0 second
        let chunkSize = 480 // 10 ms @ 48 kHz

        func measureRMS(_ samples: [Int16], range: Range<Int>) -> Double {
            let slice = samples[range]
            let sumSq = slice.reduce(0.0) { acc, s in
                let f = Double(s)
                return acc + f * f
            }
            return sqrt(sumSq / Double(slice.count))
        }

        // 1. Speech-level 440 Hz tone should pass through cleanly (>70% RMS preserved)
        let suppressor = VoiceNoiseAndEchoSuppressor()
        let speechInput: [Int16] = (0..<totalSamples).map { i in
            Int16((sin(2.0 * .pi * 440.0 * Double(i) / sampleRate) * 10_000.0).rounded())
        }
        var speechOutput = speechInput
        var offset = 0
        while offset < totalSamples {
            let count = min(chunkSize, totalSamples - offset)
            speechOutput.withUnsafeMutableBufferPointer { buf in
                suppressor.processInPlace(buf.baseAddress!.advanced(by: offset), count: count)
            }
            offset += count
        }
        let speechInRMS = measureRMS(speechInput, range: 24_000..<48_000)
        let speechOutRMS = measureRMS(speechOutput, range: 24_000..<48_000)
        #expect(speechOutRMS > speechInRMS * 0.70)

        // 2. Stationary low-level noise should be attenuated by >12 dB (RMS ratio < 0.25)
        suppressor.reset()
        let noiseInput: [Int16] = (0..<totalSamples).map { i in
            Int16((sin(2.0 * .pi * 300.0 * Double(i) / sampleRate) * 90.0).rounded())
        }
        var noiseOutput = noiseInput
        offset = 0
        while offset < totalSamples {
            let count = min(chunkSize, totalSamples - offset)
            noiseOutput.withUnsafeMutableBufferPointer { buf in
                suppressor.processInPlace(buf.baseAddress!.advanced(by: offset), count: count)
            }
            offset += count
        }
        let noiseInRMS = measureRMS(noiseInput, range: 24_000..<48_000)
        let noiseOutRMS = measureRMS(noiseOutput, range: 24_000..<48_000)
        #expect(noiseOutRMS < noiseInRMS * 0.25)

        // 3. Far-end residual echo (speaker playing at 0.40 RMS, mic echo leaking at ~0.08 RMS)
        //    should be attenuated by >12 dB (RMS ratio < 0.25)
        suppressor.reset()
        let echoInput: [Int16] = (0..<totalSamples).map { i in
            Int16((sin(2.0 * .pi * 500.0 * Double(i) / sampleRate) * 3_200.0).rounded())
        }
        var echoOutput = echoInput
        offset = 0
        while offset < totalSamples {
            suppressor.updateFarEndRMS(0.40)
            let count = min(chunkSize, totalSamples - offset)
            echoOutput.withUnsafeMutableBufferPointer { buf in
                suppressor.processInPlace(buf.baseAddress!.advanced(by: offset), count: count)
            }
            offset += count
        }
        let echoInRMS = measureRMS(echoInput, range: 24_000..<48_000)
        let echoOutRMS = measureRMS(echoOutput, range: 24_000..<48_000)
        #expect(echoOutRMS < echoInRMS * 0.25)
    }
}
