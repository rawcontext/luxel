import Accelerate
import Foundation

/// Two-pass offline STFT subband NLMS acoustic echo canceller with double-talk
/// detection and soft Wiener residual echo suppression.
enum SubbandAdaptiveEchoFilter {
    private static let fftSize = 512
    private static let hopSize = 256
    private static let bins = fftSize / 2 + 1
    private static let taps = 8 // 8 * 16 ms = 128 ms room echo tail
    private static let stepSize: Float = 0.35
    private static let leakage: Float = 0.9998
    private static let regularization: Float = 1e-4

    static func process(reference: [Float], microphone: [Float]) -> [Float] {
        let stft = SubbandSTFT(fftSize: fftSize, hopSize: hopSize)
        let refSpec = stft.forward(reference)
        let micSpec = stft.forward(microphone)
        let frameCount = min(refSpec.frameCount, micSpec.frameCount)
        guard frameCount > 0 else {
            return microphone
        }

        var weights = FilterWeights(bins: bins, taps: taps, leakage: leakage)
        adaptWeights(
            refSpec: refSpec,
            micSpec: micSpec,
            frameCount: frameCount,
            weights: &weights
        )
        let cleaned = filterSpectrum(
            refSpec: refSpec,
            micSpec: micSpec,
            frameCount: frameCount,
            weights: &weights
        )
        return stft.inverse(
            real: cleaned.real,
            imag: cleaned.imag,
            frameCount: frameCount,
            outputCount: microphone.count
        )
    }

    private static func adaptWeights(
        refSpec: SubbandSpectrum,
        micSpec: SubbandSpectrum,
        frameCount: Int,
        weights: inout FilterWeights
    ) {
        var runningEchoRatio: Float = 0.5
        for frame in 0..<frameCount {
            let (frameRefPower, frameMicPower) = framePowers(
                refSpec: refSpec,
                micSpec: micSpec,
                frame: frame
            )
            guard frameRefPower > 1e-5 else {
                continue
            }

            let ratio = frameMicPower / (frameRefPower + 1e-6)
            if frame > 40, ratio > runningEchoRatio * 3.5 {
                continue
            }
            runningEchoRatio = 0.98 * runningEchoRatio + 0.02 * min(ratio, runningEchoRatio * 2.5)

            let baseOffset = frame * bins
            for bin in 0..<bins {
                let prediction = predictEcho(
                    refSpec: refSpec,
                    frame: frame,
                    bin: bin,
                    weights: weights
                )
                let errorReal = micSpec.real[baseOffset + bin] - prediction.real
                let errorImag = micSpec.imag[baseOffset + bin] - prediction.imag
                let normStep = stepSize / (prediction.refTapPower + regularization)
                weights.update(
                    refSpec: refSpec,
                    frame: frame,
                    bin: bin,
                    error: ComplexSample(real: errorReal, imag: errorImag),
                    normStep: normStep
                )
            }
        }
    }

    private static func filterSpectrum(
        refSpec: SubbandSpectrum,
        micSpec: SubbandSpectrum,
        frameCount: Int,
        weights: inout FilterWeights
    ) -> SubbandSpectrum {
        var outReal = [Float](repeating: 0, count: frameCount * bins)
        var outImag = [Float](repeating: 0, count: frameCount * bins)
        var smoothErrPower = [Float](repeating: 0, count: bins)
        var smoothEchoPower = [Float](repeating: 0, count: bins)
        let powerAlpha: Float = 0.72
        let residualOverSubtraction: Float = 1.6
        let gainFloor: Float = 0.02

        for frame in 0..<frameCount {
            let baseOffset = frame * bins
            let frameRefPower = framePowers(refSpec: refSpec, micSpec: micSpec, frame: frame).ref
            for bin in 0..<bins {
                let prediction = predictEcho(
                    refSpec: refSpec,
                    frame: frame,
                    bin: bin,
                    weights: weights
                )
                let errorReal = micSpec.real[baseOffset + bin] - prediction.real
                let errorImag = micSpec.imag[baseOffset + bin] - prediction.imag
                let errorPower = errorReal * errorReal + errorImag * errorImag
                let echoPower = prediction.real * prediction.real + prediction.imag * prediction.imag

                smoothErrPower[bin] = powerAlpha * smoothErrPower[bin] + (1 - powerAlpha) * errorPower
                smoothEchoPower[bin] = powerAlpha * smoothEchoPower[bin] + (1 - powerAlpha) * echoPower

                let gain: Float
                if smoothEchoPower[bin] > 1e-8 {
                    let excess = max(0, smoothErrPower[bin] - residualOverSubtraction * smoothEchoPower[bin])
                    gain = max(gainFloor, excess / (smoothErrPower[bin] + 1e-9))
                } else {
                    gain = 1
                }

                outReal[baseOffset + bin] = errorReal * gain
                outImag[baseOffset + bin] = errorImag * gain

                if prediction.refTapPower > regularization,
                    frameRefPower > 1e-6,
                    errorPower <= echoPower * 1.5 + 1e-6 {
                    let normStep = (stepSize * 0.3) / (prediction.refTapPower + regularization)
                    weights.update(
                        refSpec: refSpec,
                        frame: frame,
                        bin: bin,
                        error: ComplexSample(real: errorReal, imag: errorImag),
                        normStep: normStep
                    )
                }
            }
        }

        return SubbandSpectrum(real: outReal, imag: outImag, frameCount: frameCount)
    }

    private static func framePowers(
        refSpec: SubbandSpectrum,
        micSpec: SubbandSpectrum,
        frame: Int
    ) -> (ref: Float, mic: Float) {
        let baseOffset = frame * bins
        var refPower: Float = 0
        var micPower: Float = 0
        for bin in 0..<bins {
            let xRe = refSpec.real[baseOffset + bin]
            let xIm = refSpec.imag[baseOffset + bin]
            let dRe = micSpec.real[baseOffset + bin]
            let dIm = micSpec.imag[baseOffset + bin]
            refPower += xRe * xRe + xIm * xIm
            micPower += dRe * dRe + dIm * dIm
        }
        return (refPower, micPower)
    }

    private static func predictEcho(
        refSpec: SubbandSpectrum,
        frame: Int,
        bin: Int,
        weights: FilterWeights
    ) -> EchoPrediction {
        var yRe: Float = 0
        var yIm: Float = 0
        var refTapPower: Float = 0
        let weightBase = bin * taps
        let availableTaps = min(taps, frame + 1)

        for tap in 0..<availableTaps {
            let refIndex = (frame - tap) * bins + bin
            let xRe = refSpec.real[refIndex]
            let xIm = refSpec.imag[refIndex]
            let wRe = weights.real[weightBase + tap]
            let wIm = weights.imag[weightBase + tap]
            yRe += wRe * xRe + wIm * xIm
            yIm += wRe * xIm - wIm * xRe
            refTapPower += xRe * xRe + xIm * xIm
        }
        return EchoPrediction(real: yRe, imag: yIm, refTapPower: refTapPower)
    }
}

private struct EchoPrediction {
    let real: Float
    let imag: Float
    let refTapPower: Float
}

private struct ComplexSample {
    let real: Float
    let imag: Float
}

private struct FilterWeights {
    let bins: Int
    let taps: Int
    let leakage: Float
    var real: [Float]
    var imag: [Float]

    init(bins: Int, taps: Int, leakage: Float) {
        self.bins = bins
        self.taps = taps
        self.leakage = leakage
        real = [Float](repeating: 0, count: bins * taps)
        imag = [Float](repeating: 0, count: bins * taps)
    }

    mutating func update(
        refSpec: SubbandSpectrum,
        frame: Int,
        bin: Int,
        error: ComplexSample,
        normStep: Float
    ) {
        let weightBase = bin * taps
        let availableTaps = min(taps, frame + 1)
        for tap in 0..<availableTaps {
            let refIndex = (frame - tap) * bins + bin
            let xRe = refSpec.real[refIndex]
            let xIm = refSpec.imag[refIndex]
            let deltaRe = normStep * (xRe * error.real + xIm * error.imag)
            let deltaIm = normStep * (xIm * error.real - xRe * error.imag)
            let weightIndex = weightBase + tap
            real[weightIndex] = real[weightIndex] * leakage + deltaRe
            imag[weightIndex] = imag[weightIndex] * leakage + deltaIm
        }
    }
}

private struct SubbandSpectrum {
    let real: [Float]
    let imag: [Float]
    let frameCount: Int
}

private final class SubbandSTFT {
    private let fftSize: Int
    private let hopSize: Int
    private let bins: Int
    private let window: [Float]
    private let forwardSetup: OpaquePointer
    private let inverseSetup: OpaquePointer

    init(fftSize: Int, hopSize: Int) {
        self.fftSize = fftSize
        self.hopSize = hopSize
        bins = fftSize / 2 + 1
        // Square-root denormalized Hann window gives exact 50% COLA reconstruction.
        var hann = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&hann, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))
        for index in hann.indices {
            hann[index] = sqrtf(max(0, hann[index]))
        }
        window = hann
        forwardSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD)!
        inverseSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .INVERSE)!
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    func forward(_ audio: [Float]) -> SubbandSpectrum {
        let paddedCount = audio.count + fftSize
        let frameCount = max(1, (paddedCount - fftSize) / hopSize + 1)
        var padded = [Float](repeating: 0, count: (frameCount - 1) * hopSize + fftSize)
        padded.replaceSubrange(0..<audio.count, with: audio)

        var real = [Float](repeating: 0, count: frameCount * bins)
        var imag = [Float](repeating: 0, count: frameCount * bins)
        var windowed = [Float](repeating: 0, count: fftSize)
        let zeroes = [Float](repeating: 0, count: fftSize)
        var outRe = [Float](repeating: 0, count: fftSize)
        var outIm = [Float](repeating: 0, count: fftSize)
        let scale = 1 / Float(fftSize)

        for frame in 0..<frameCount {
            let start = frame * hopSize
            padded.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                vDSP_vmul(base + start, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
            }
            vDSP_DFT_Execute(forwardSetup, windowed, zeroes, &outRe, &outIm)
            let dest = frame * bins
            for bin in 0..<bins {
                real[dest + bin] = outRe[bin] * scale
                imag[dest + bin] = outIm[bin] * scale
            }
        }
        return SubbandSpectrum(real: real, imag: imag, frameCount: frameCount)
    }

    func inverse(
        real: [Float],
        imag: [Float],
        frameCount: Int,
        outputCount: Int
    ) -> [Float] {
        var output = [Float](repeating: 0, count: (frameCount - 1) * hopSize + fftSize)
        var fullRe = [Float](repeating: 0, count: fftSize)
        var fullIm = [Float](repeating: 0, count: fftSize)
        var invRe = [Float](repeating: 0, count: fftSize)
        var invIm = [Float](repeating: 0, count: fftSize)
        var windowed = [Float](repeating: 0, count: fftSize)

        for frame in 0..<frameCount {
            let src = frame * bins
            for bin in 0..<bins {
                fullRe[bin] = real[src + bin]
                fullIm[bin] = imag[src + bin]
            }
            for bin in 1..<(fftSize / 2) {
                fullRe[fftSize - bin] = fullRe[bin]
                fullIm[fftSize - bin] = -fullIm[bin]
            }
            vDSP_DFT_Execute(inverseSetup, fullRe, fullIm, &invRe, &invIm)
            vDSP_vmul(invRe, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
            let dest = frame * hopSize
            for index in 0..<fftSize {
                output[dest + index] += windowed[index]
            }
        }
        return Array(output.prefix(outputCount))
    }
}
