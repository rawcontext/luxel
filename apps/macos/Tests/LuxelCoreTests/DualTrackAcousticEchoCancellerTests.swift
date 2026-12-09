import Foundation
import Testing

@testable import LuxelCore

@Suite("Dual-track acoustic echo canceller")
struct DualTrackAcousticEchoCancellerTests {
    private static let sampleRate = Int(DualTrackAcousticEchoCanceller.processingSampleRate)

    @Test("leaves clean headphone recordings untouched when tracks are independent")
    func skipsCleanIndependentTracks() {
        let count = Self.sampleRate * 4
        // Even when two independent speakers happen to start bursts 400 ms apart,
        // waveform coherence verification must reject a false echo trigger.
        let system = makeSpeechLikeSignal(
            count: count,
            seed: 11,
            bursts: [(0.2, 1.4), (2.0, 3.5)],
            fundamentalHz: 180,
            syllableHz: 3.7
        )
        let microphone = makeSpeechLikeSignal(
            count: count,
            seed: 97,
            bursts: [(0.6, 1.8), (2.4, 3.8)],
            fundamentalHz: 290,
            syllableHz: 5.1
        )

        #expect(DualTrackAcousticEchoCanceller.detectEchoLag(system: system, microphone: microphone) == nil)
        #expect(DualTrackAcousticEchoCanceller.cancelEchoIfDetected(system: system, microphone: microphone) == nil)
    }

    @Test("detects positive acoustic echo delay and suppresses echo while preserving near-end speech")
    func suppressesPositiveLagEchoAndPreservesNearEndSpeech() throws {
        let count = Self.sampleRate * 6
        let lagSamples = Int(0.12 * Double(Self.sampleRate)) // +120 ms acoustic delay
        let system = makeSpeechLikeSignal(
            count: count,
            seed: 23,
            bursts: [(0.3, 1.5), (1.8, 3.2), (3.5, 4.4)]
        )
        let nearEnd = makeSpeechLikeSignal(
            count: count,
            seed: 71,
            bursts: [(4.6, 5.7)]
        )
        let echo = convolvedEcho(of: system, lagSamples: lagSamples, gain: 0.45)
        let microphone = zip(echo, nearEnd).map(+)

        let detection = try #require(
            DualTrackAcousticEchoCanceller.detectEchoLag(system: system, microphone: microphone)
        )
        #expect(abs(detection.lagSamples - lagSamples) <= 40)

        let cleaned = try #require(
            DualTrackAcousticEchoCanceller.cancelEchoIfDetected(system: system, microphone: microphone)
        )

        let echoRegion = (Int(1.8 * Double(Self.sampleRate)))..<(Int(3.2 * Double(Self.sampleRate)))
        let nearEndRegion = (Int(4.6 * Double(Self.sampleRate)))..<(Int(5.7 * Double(Self.sampleRate)))

        let beforeEchoRMS = rms(of: microphone[echoRegion])
        let afterEchoRMS = rms(of: cleaned[echoRegion])
        let beforeNearEndRMS = rms(of: microphone[nearEndRegion])
        let afterNearEndRMS = rms(of: cleaned[nearEndRegion])

        // Echo-only region should drop by >14 dB (< 20% amplitude) while near-end
        // local speech stays essentially untouched (> 85% amplitude).
        #expect(afterEchoRMS < beforeEchoRMS * 0.2)
        #expect(afterNearEndRMS > beforeNearEndRMS * 0.85)
    }

    @Test("detects negative lag from desynced legacy M4A recordings and cancels the echo")
    func suppressesNegativeLagLegacyM4AEcho() throws {
        let count = Self.sampleRate * 6
        let lagSamples = -Int(0.30 * Double(Self.sampleRate)) // mic shifted 300 ms early
        let system = makeSpeechLikeSignal(
            count: count,
            seed: 37,
            bursts: [(0.5, 2.0), (2.4, 4.0)]
        )
        let nearEnd = makeSpeechLikeSignal(
            count: count,
            seed: 83,
            bursts: [(4.5, 5.6)]
        )
        let echo = convolvedEcho(of: system, lagSamples: lagSamples, gain: 0.4)
        let microphone = zip(echo, nearEnd).map(+)

        let detection = try #require(
            DualTrackAcousticEchoCanceller.detectEchoLag(system: system, microphone: microphone)
        )
        #expect(abs(detection.lagSamples - lagSamples) <= 40)

        let cleaned = try #require(
            DualTrackAcousticEchoCanceller.cancelEchoIfDetected(system: system, microphone: microphone)
        )

        let echoRegion = (Int(2.1 * Double(Self.sampleRate)))..<(Int(3.6 * Double(Self.sampleRate)))
        let nearEndRegion = (Int(4.5 * Double(Self.sampleRate)))..<(Int(5.6 * Double(Self.sampleRate)))
        #expect(rms(of: cleaned[echoRegion]) < rms(of: microphone[echoRegion]) * 0.2)
        #expect(rms(of: cleaned[nearEndRegion]) > rms(of: microphone[nearEndRegion]) * 0.85)
    }

    @Test("preserves local speech during double-talk while suppressing echo-only spans")
    func preservesDoubleTalkNearEndSpeech() throws {
        let count = Self.sampleRate * 6
        let lagSamples = Int(0.08 * Double(Self.sampleRate))
        let system = makeSpeechLikeSignal(
            count: count,
            seed: 53,
            bursts: [(0.2, 2.2), (2.5, 5.5)]
        )
        let nearEnd = makeSpeechLikeSignal(
            count: count,
            seed: 101,
            bursts: [(3.2, 4.2)]
        )
        let echo = convolvedEcho(of: system, lagSamples: lagSamples, gain: 0.35)
        let microphone = zip(echo, nearEnd).map(+)

        let cleaned = try #require(
            DualTrackAcousticEchoCanceller.cancelEchoIfDetected(system: system, microphone: microphone)
        )

        let echoOnly = (Int(0.4 * Double(Self.sampleRate)))..<(Int(2.0 * Double(Self.sampleRate)))
        let doubleTalk = (Int(3.2 * Double(Self.sampleRate)))..<(Int(4.2 * Double(Self.sampleRate)))
        #expect(rms(of: cleaned[echoOnly]) < rms(of: microphone[echoOnly]) * 0.2)
        #expect(rms(of: cleaned[doubleTalk]) > rms(of: nearEnd[doubleTalk]) * 0.6)
    }

    // MARK: - Signal generators

    private func makeSpeechLikeSignal(
        count: Int,
        seed: UInt64,
        bursts: [(Double, Double)],
        fundamentalHz: Float = 220,
        syllableHz: Float = 4.2
    ) -> [Float] {
        var rng = SeededGenerator(state: seed)
        var samples = [Float](repeating: 0, count: count)
        var state: Float = 0

        for (startSec, endSec) in bursts {
            let start = max(0, Int(startSec * Double(Self.sampleRate)))
            let end = min(count, Int(endSec * Double(Self.sampleRate)))
            for index in start..<end {
                let time = Float(index) / Float(Self.sampleRate)
                let syllable = 0.5 + 0.5 * sinf(2 * .pi * syllableHz * time + Float(seed % 7))
                let white = rng.nextFloat()
                state = 0.65 * state + 0.35 * white
                let carrier =
                    0.3 * sinf(2 * .pi * fundamentalHz * time)
                    + 0.2 * sinf(2 * .pi * fundamentalHz * 3 * time)
                samples[index] = (0.5 * state + carrier) * syllable * 0.5
            }
        }
        return samples
    }

    private func convolvedEcho(
        of reference: [Float],
        lagSamples: Int,
        gain: Float
    ) -> [Float] {
        // Multi-tap room impulse response (direct path + 2 early reflections).
        let taps: [(offset: Int, weight: Float)] = [
            (0, gain),
            (48, gain * 0.35),
            (130, -gain * 0.18)
        ]
        var output = [Float](repeating: 0, count: reference.count)
        for (offset, weight) in taps {
            let totalShift = lagSamples + offset
            for index in 0..<reference.count {
                let source = index - totalShift
                if source >= 0, source < reference.count {
                    output[index] += reference[source] * weight
                }
            }
        }
        return output
    }

    private func rms(of slice: ArraySlice<Float>) -> Float {
        guard !slice.isEmpty else { return 0 }
        let sumSq = slice.reduce(Float(0)) { $0 + $1 * $1 }
        return sqrtf(sumSq / Float(slice.count))
    }
}

private struct SeededGenerator {
    var state: UInt64

    mutating func nextFloat() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let normalized = Float((state >> 33) & 0x7FFF_FFFF) / Float(0x7FFF_FFFF)
        return normalized * 2 - 1
    }
}
