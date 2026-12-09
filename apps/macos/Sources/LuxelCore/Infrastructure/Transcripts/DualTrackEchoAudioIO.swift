import AVFoundation
import Accelerate
import CoreMedia
import Foundation

enum DualTrackEchoAudioIO {
    static func readMono16kPCM(
        from track: AVAssetTrack,
        duration: CMTime,
        sampleRate: Double
    ) throws -> [Float] {
        let composition = AVMutableComposition()
        guard
            let compositionTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            )
        else {
            return []
        }

        try compositionTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: duration),
            of: track,
            at: .zero
        )

        let reader = try AVAssetReader(asset: composition)
        let output = makePCMOutput(for: compositionTrack, sampleRate: sampleRate)
        guard reader.canAdd(output) else {
            return []
        }
        reader.add(output)
        guard reader.startReading() else {
            return []
        }

        return drainSamples(reader: reader, output: output, expectedFrames: Int(duration.seconds * sampleRate))
    }

    static func writeMono16kWAV(_ samples: [Float], to url: URL, sampleRate: Double) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let chunkCapacity = 16_384
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(chunkCapacity)
            )
        else {
            return
        }

        var offset = 0
        while offset < samples.count {
            let count = min(chunkCapacity, samples.count - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let channel = buffer.floatChannelData?[0] {
                for index in 0..<count {
                    let sample = samples[offset + index]
                    channel[index] = sample.isFinite ? min(max(sample, -1), 1) : 0
                }
            }
            try file.write(from: buffer)
            offset += count
        }
    }

    private static func makePCMOutput(
        for track: AVAssetTrack,
        sampleRate: Double
    ) -> AVAssetReaderAudioMixOutput {
        AVAssetReaderAudioMixOutput(
            audioTracks: [track],
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        )
    }

    private static func drainSamples(
        reader: AVAssetReader,
        output: AVAssetReaderAudioMixOutput,
        expectedFrames: Int
    ) -> [Float] {
        var samples: [Float] = []
        samples.reserveCapacity(max(0, expectedFrames) + 4_096)

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frameCount > 0 else {
                continue
            }
            var chunk = [Float](repeating: 0, count: frameCount)
            let status = chunk.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(rawBuffer.count),
                        mData: rawBuffer.baseAddress
                    )
                )
                return CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sampleBuffer,
                    at: 0,
                    frameCount: Int32(frameCount),
                    into: &list
                )
            }
            if status == noErr {
                samples.append(contentsOf: chunk)
            }
        }
        return samples
    }
}

enum DualTrackEchoSignalMath {
    static func onsetEnvelope(of samples: [Float], hopSamples: Int) -> [Float] {
        let frameCount = samples.count / hopSamples
        guard frameCount > 2 else {
            return []
        }

        var logEnergies = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for frame in 0..<frameCount {
                var sumSq: Float = 0
                vDSP_svesq(base + frame * hopSamples, 1, &sumSq, vDSP_Length(hopSamples))
                logEnergies[frame] = logf(sumSq / Float(hopSamples) + 1e-8)
            }
        }

        var diff = [Float](repeating: 0, count: frameCount - 1)
        var sum: Float = 0
        for index in 0..<(frameCount - 1) {
            let value = logEnergies[index + 1] - logEnergies[index]
            diff[index] = value
            sum += value
        }
        let mean = sum / Float(diff.count)
        for index in diff.indices {
            diff[index] -= mean
        }
        return diff
    }

    static func sumOfSquares(_ values: [Float], count: Int) -> Float {
        var result: Float = 0
        values.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_svesq(base, 1, &result, vDSP_Length(count))
        }
        return result
    }

    static func activeWindowStart(in samples: [Float], length: Int, step: Int) -> Int {
        guard samples.count > length else {
            return 0
        }
        var bestStart = 0
        var bestEnergy: Float = 0
        var start = 0
        while start + length <= samples.count {
            var energy: Float = 0
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                vDSP_svesq(base + start, 1, &energy, vDSP_Length(length))
            }
            if energy > bestEnergy {
                bestEnergy = energy
                bestStart = start
            }
            start += step
        }
        return bestStart
    }

    static func laggedDotProduct(
        reference: [Float],
        target: [Float],
        lag: Int,
        count: Int
    ) -> Float {
        let refStart = max(0, -lag)
        let tgtStart = max(0, lag)
        let overlap = count - abs(lag)
        guard overlap > 0 else {
            return 0
        }

        var result: Float = 0
        reference.withUnsafeBufferPointer { refBuf in
            target.withUnsafeBufferPointer { tgtBuf in
                guard let refBase = refBuf.baseAddress, let tgtBase = tgtBuf.baseAddress else {
                    return
                }
                vDSP_dotpr(refBase + refStart, 1, tgtBase + tgtStart, 1, &result, vDSP_Length(overlap))
            }
        }
        return result
    }

    static func normalizedWindowedCorrelation(
        reference: [Float],
        target: [Float],
        start: Int,
        length: Int,
        lag: Int
    ) -> Float {
        let refStart = max(0, start - min(0, lag))
        let tgtStart = refStart + lag
        guard tgtStart >= 0 else {
            return 0
        }
        let maxLength = min(length, min(reference.count - refStart, target.count - tgtStart))
        guard maxLength > 0 else {
            return 0
        }

        var dot: Float = 0
        var refEnergy: Float = 0
        var tgtEnergy: Float = 0
        reference.withUnsafeBufferPointer { refBuf in
            target.withUnsafeBufferPointer { tgtBuf in
                guard let refBase = refBuf.baseAddress, let tgtBase = tgtBuf.baseAddress else {
                    return
                }
                let count = vDSP_Length(maxLength)
                vDSP_dotpr(refBase + refStart, 1, tgtBase + tgtStart, 1, &dot, count)
                vDSP_svesq(refBase + refStart, 1, &refEnergy, count)
                vDSP_svesq(tgtBase + tgtStart, 1, &tgtEnergy, count)
            }
        }
        let norm = sqrt(refEnergy * tgtEnergy)
        return norm > 1e-6 ? dot / norm : 0
    }

    static func shiftSignal(_ samples: [Float], bySamples lag: Int) -> [Float] {
        guard lag != 0 else {
            return samples
        }

        var shifted = [Float](repeating: 0, count: samples.count)
        if lag > 0 {
            let copyCount = max(0, samples.count - lag)
            if copyCount > 0 {
                shifted.replaceSubrange(lag..<(lag + copyCount), with: samples[0..<copyCount])
            }
        } else {
            let sourceStart = -lag
            let copyCount = max(0, samples.count - sourceStart)
            if copyCount > 0 {
                shifted.replaceSubrange(
                    0..<copyCount,
                    with: samples[sourceStart..<(sourceStart + copyCount)]
                )
            }
        }
        return shifted
    }
}
