import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing

@testable import LuxelCore

@Suite("ScreenCaptureKit audio-only recorder")
struct ScreenCaptureKitAudioOnlyRecorderTests {
    @Test("stream configuration maps system and microphone audio")
    func streamConfigurationMapsSystemAndMicrophoneAudio() throws {
        let request = try AudioRecordingRequest(
            outputFileURL: URL(fileURLWithPath: "/tmp/luxel.m4a"),
            audio: .systemAndMicrophone(deviceID: "mic-1"),
            format: .aac
        )

        let configuration = ScreenCaptureKitAudioOnlyRecorder.makeStreamConfiguration(for: request)

        #expect(configuration.width == 2)
        #expect(configuration.height == 2)
        expectStandardAudioConfiguration(configuration, microphoneDeviceID: "mic-1")
    }

    @Test("stream configuration supports microphone only")
    func streamConfigurationSupportsMicrophoneOnly() throws {
        let request = try AudioRecordingRequest(
            outputFileURL: URL(fileURLWithPath: "/tmp/luxel.m4a"),
            audio: .microphone(deviceID: "mic-2"),
            format: .alac
        )

        let configuration = ScreenCaptureKitAudioOnlyRecorder.makeStreamConfiguration(for: request)

        #expect(!configuration.capturesAudio)
        #expect(configuration.captureMicrophone)
        #expect(configuration.microphoneCaptureDeviceID == "mic-2")
        #expect(!configuration.excludesCurrentProcessAudio)
    }

    @Test("stream configuration supports system audio only")
    func streamConfigurationSupportsSystemAudioOnly() throws {
        let request = try AudioRecordingRequest(
            outputFileURL: URL(fileURLWithPath: "/tmp/luxel.m4a"),
            audio: .system,
            format: .aac
        )

        let configuration = ScreenCaptureKitAudioOnlyRecorder.makeStreamConfiguration(for: request)

        #expect(configuration.capturesAudio)
        #expect(!configuration.captureMicrophone)
        #expect(configuration.microphoneCaptureDeviceID == nil)
        #expect(configuration.excludesCurrentProcessAudio)
    }

    @Test("stream outputs consume screen frames for every audio source combination")
    func streamOutputsConsumeScreenFrames() throws {
        let requestsAndOutputs: [(AudioRecordingRequest, [SCStreamOutputType])] = [
            (
                try AudioRecordingRequest(
                    outputFileURL: URL(fileURLWithPath: "/tmp/system.m4a"),
                    audio: .system
                ),
                [.screen, .audio]
            ),
            (
                try AudioRecordingRequest(
                    outputFileURL: URL(fileURLWithPath: "/tmp/microphone.m4a"),
                    audio: .microphone(deviceID: "mic-1")
                ),
                [.screen, .microphone]
            ),
            (
                try AudioRecordingRequest(
                    outputFileURL: URL(fileURLWithPath: "/tmp/combined.m4a"),
                    audio: .systemAndMicrophone(deviceID: "mic-1")
                ),
                [.screen, .audio, .microphone]
            )
        ]

        for (request, expectedOutputs) in requestsAndOutputs {
            #expect(
                ScreenCaptureKitAudioOnlyCaptureSession.streamOutputTypes(for: request)
                    == expectedOutputs
            )
        }
    }

    @Test("screen frames stop before the audio writer")
    func screenFramesStopBeforeAudioWriter() {
        #expect(!ScreenCaptureKitAudioOnlyCaptureSession.shouldForwardToWriter(.screen))
        #expect(ScreenCaptureKitAudioOnlyCaptureSession.shouldForwardToWriter(.audio))
        #expect(ScreenCaptureKitAudioOnlyCaptureSession.shouldForwardToWriter(.microphone))
    }

    @Test("audio-only M4A writer pads leading silence so a delayed microphone track stays aligned")
    func writerPadsLeadingSilenceForDelayedMicrophoneTrack() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "LuxelAudioSync-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appending(path: "dual-track.m4a")
        defer { try? FileManager.default.removeItem(at: directory) }

        let request = try AudioRecordingRequest(
            outputFileURL: outputURL,
            audio: .systemAndMicrophone(deviceID: nil),
            format: .aac
        )
        let segment = try ScreenCaptureKitAudioOnlyWriterSegment(
            request: request,
            outputFileURL: outputURL,
            fileManager: .default,
            audioLevelHandler: nil
        )

        let queue = DispatchQueue(label: "test.audio-only-sync")
        // System audio starts at t = 100.0s with a 440 Hz tone at t = 101.0s (offset 1.0s).
        // Microphone audio starts 0.5s later at t = 100.5s with a 440 Hz tone also at t = 101.0s.
        for chunkIndex in 0..<20 {
            let pts = 100.0 + Double(chunkIndex) * 0.1
            let amplitude: Float = (chunkIndex >= 10 && chunkIndex < 15) ? 0.5 : 0
            let systemBuffer = try makePCMSampleBuffer(ptsSeconds: pts, frameCount: 4_800, amplitude: amplitude)
            queue.sync {
                segment.append(systemBuffer, outputType: .audio)
            }
            if chunkIndex >= 5 {
                let micBuffer = try makePCMSampleBuffer(ptsSeconds: pts, frameCount: 4_800, amplitude: amplitude)
                queue.sync {
                    segment.append(micBuffer, outputType: .microphone)
                }
            }
        }

        try await segment.finish(on: queue)

        let asset = AVURLAsset(url: outputURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 2)
        let systemOnset = try await firstLoudTime(in: asset, track: tracks[0])
        let microphoneOnset = try await firstLoudTime(in: asset, track: tracks[1])
        #expect(abs(systemOnset - 1.0) < 0.08)
        #expect(abs(microphoneOnset - 1.0) < 0.08)
        #expect(abs(microphoneOnset - systemOnset) < 0.05)
    }

    private func makePCMSampleBuffer(
        ptsSeconds: Double,
        frameCount: Int,
        amplitude: Float
    ) throws -> CMSampleBuffer {
        let pcmBuffer = try makeStereoPCMBuffer(frameCount: frameCount, amplitude: amplitude)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 48_000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: pcmBuffer.format.formatDescription,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else {
            throw TestSyncError.bufferCreationFailed
        }
        let attachStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: pcmBuffer.audioBufferList
        )
        guard attachStatus == noErr else {
            throw TestSyncError.bufferCreationFailed
        }
        return sampleBuffer
    }

    private func makeStereoPCMBuffer(
        frameCount: Int,
        amplitude: Float
    ) throws -> AVAudioPCMBuffer {
        let sampleRate = 48_000.0
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
            ),
            let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            )
        else {
            throw TestSyncError.bufferCreationFailed
        }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        if let channelData = pcmBuffer.floatChannelData {
            for frame in 0..<frameCount {
                let value =
                    amplitude == 0
                    ? Float(0)
                    : amplitude * sin(2 * .pi * 440 * Float(frame) / Float(sampleRate))
                channelData[0][frame] = value
                channelData[1][frame] = value
            }
        }
        return pcmBuffer
    }

    private func firstLoudTime(in asset: AVURLAsset, track: AVAssetTrack) async throws -> TimeInterval {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        )
        reader.add(output)
        guard reader.startReading() else {
            throw TestSyncError.bufferCreationFailed
        }

        var frameOffset = 0
        while let sampleBuffer = output.copyNextSampleBuffer() {
            let count = CMSampleBufferGetNumSamples(sampleBuffer)
            var samples = [Float](repeating: 0, count: count)
            samples.withUnsafeMutableBytes { rawBuffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(rawBuffer.count),
                        mData: rawBuffer.baseAddress
                    )
                )
                CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sampleBuffer,
                    at: 0,
                    frameCount: Int32(count),
                    into: &list
                )
            }
            for (index, value) in samples.enumerated() where abs(value) > 0.1 {
                reader.cancelReading()
                return Double(frameOffset + index) / 48_000.0
            }
            frameOffset += count
        }

        throw TestSyncError.toneNotFound
    }

    private enum TestSyncError: Error {
        case bufferCreationFailed
        case toneNotFound
    }
}
