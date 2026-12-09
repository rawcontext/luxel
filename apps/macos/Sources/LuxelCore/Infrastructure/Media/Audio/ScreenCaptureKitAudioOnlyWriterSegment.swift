@preconcurrency import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

final class ScreenCaptureKitAudioOnlyWriterSegment: @unchecked Sendable {
    private let outputFileURL: URL
    private let fileManager: FileManager
    private let writer: AVAssetWriter
    private let systemAudioInput: AVAssetWriterInput?
    private let microphoneAudioInput: AVAssetWriterInput?
    private let audioLevelHandler: (@Sendable (AudioLevelSample) -> Void)?
    private var audioLevelMixer: RecordingAudioLevelMixer
    private var didStartWriting = false
    private var sessionStartTime: CMTime?
    private var hasAppendedSystemAudio = false
    private var hasAppendedMicrophoneAudio = false
    private var pendingError: (any Error)?

    init(
        request: AudioRecordingRequest,
        outputFileURL: URL,
        fileManager: FileManager,
        audioLevelHandler: (@Sendable (AudioLevelSample) -> Void)?
    ) throws {
        let writer = try AVAssetWriter(outputURL: outputFileURL, fileType: .m4a)
        AVAssetWriterCrashRecovery.configure(writer)
        let systemAudioInput = try Self.makeAudioInput(
            for: writer,
            enabled: request.audio.capturesSystemAudio,
            kind: .system,
            format: request.format
        )
        let microphoneAudioInput = try Self.makeAudioInput(
            for: writer,
            enabled: request.audio.capturesMicrophone,
            kind: .microphone,
            format: request.format
        )

        self.outputFileURL = outputFileURL
        self.fileManager = fileManager
        self.writer = writer
        self.systemAudioInput = systemAudioInput
        self.microphoneAudioInput = microphoneAudioInput
        self.audioLevelHandler = audioLevelHandler
        audioLevelMixer = RecordingAudioLevelMixer(audio: request.audio)
    }

    func append(_ sampleBuffer: CMSampleBuffer, outputType: SCStreamOutputType) {
        guard pendingError == nil, CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }

        updateAudioLevel(sampleBuffer, outputType: outputType)

        guard let input = input(for: outputType) else {
            return
        }

        if !didStartWriting {
            startWritingIfNeeded(for: sampleBuffer)
        }

        guard didStartWriting else {
            return
        }

        guard writer.status == .writing else {
            pendingError =
                writer.error
                ?? ScreenCaptureKitAudioOnlyRecorderError.finishFailed(
                    String(describing: writer.status))
            return
        }

        guard input.isReadyForMoreMediaData else {
            return
        }

        // M4A omits empty edit-list offsets for late-starting tracks, which shifts a delayed
        // track earlier to t=0. Prepend silence from session start so dual tracks stay in sync.
        if !hasAppended(for: outputType) {
            appendLeadingSilenceIfNeeded(before: sampleBuffer, to: input, outputType: outputType)
            guard pendingError == nil, input.isReadyForMoreMediaData else {
                return
            }
        }

        if !input.append(sampleBuffer) {
            if let error = writer.error {
                pendingError = error
            }
            return
        }

        markAppended(for: outputType)
    }

    func finish(on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                finish(continuation: continuation)
            }
        }
    }

    func cancel(on queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                writer.cancelWriting()
                try? fileManager.removeItem(at: outputFileURL)
                continuation.resume()
            }
        }
    }

    private func finish(
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch (pendingError, didStartWriting) {
        case (let pendingError?, _):
            writer.cancelWriting()
            try? fileManager.removeItem(at: outputFileURL)
            continuation.resume(throwing: pendingError)
            return
        case (nil, false):
            writer.cancelWriting()
            try? fileManager.removeItem(at: outputFileURL)
            continuation.resume(throwing: ScreenCaptureKitAudioOnlyRecorderError.noAudioSamples)
            return
        case (nil, true):
            break
        }

        systemAudioInput?.markAsFinished()
        microphoneAudioInput?.markAsFinished()

        let finishCompletion = AudioOnlyWriterFinishCompletion(
            segment: self,
            writer: writer,
            outputFileURL: outputFileURL,
            fileManager: fileManager,
            continuation: continuation
        )
        writer.finishWriting {
            finishCompletion.resume()
        }
    }

    private func startWritingIfNeeded(for sampleBuffer: CMSampleBuffer) {
        pendingError = ScreenCaptureKitAssetWriterSession.startIfNeeded(
            writer: writer,
            sampleBuffer: sampleBuffer,
            didStartWriting: &didStartWriting,
            fallbackError: ScreenCaptureKitAudioOnlyRecorderError.startFailed(
                "Cannot start asset writer"
            )
        )
        if didStartWriting, sessionStartTime == nil {
            sessionStartTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        }
    }

    private func hasAppended(for outputType: SCStreamOutputType) -> Bool {
        switch outputType {
        case .audio:
            hasAppendedSystemAudio
        case .microphone:
            hasAppendedMicrophoneAudio
        case .screen:
            true
        @unknown default:
            true
        }
    }

    private func markAppended(for outputType: SCStreamOutputType) {
        switch outputType {
        case .audio:
            hasAppendedSystemAudio = true
        case .microphone:
            hasAppendedMicrophoneAudio = true
        case .screen:
            break
        @unknown default:
            break
        }
    }

    private func appendLeadingSilenceIfNeeded(
        before sampleBuffer: CMSampleBuffer,
        to input: AVAssetWriterInput,
        outputType: SCStreamOutputType
    ) {
        guard let sessionStartTime else {
            return
        }

        let result = AudioOnlyTrackLeadingSilencePadder.pad(
            from: sessionStartTime,
            before: sampleBuffer,
            to: input,
            writer: writer
        )
        if result.appendedAny {
            markAppended(for: outputType)
        }
        if let error = result.error {
            pendingError = error
        }
    }

    private func input(for outputType: SCStreamOutputType) -> AVAssetWriterInput? {
        switch outputType {
        case .audio:
            systemAudioInput
        case .microphone:
            microphoneAudioInput
        case .screen:
            nil
        @unknown default:
            nil
        }
    }

    private func updateAudioLevel(_ sampleBuffer: CMSampleBuffer, outputType: SCStreamOutputType) {
        audioLevelMixer.publish(sampleBuffer, outputType: outputType, to: audioLevelHandler)
    }

    private static func makeAudioInput(
        for writer: AVAssetWriter,
        enabled: Bool,
        kind: AudioTrackKind,
        format: AudioRecordingFormat
    ) throws -> AVAssetWriterInput? {
        guard enabled else {
            return nil
        }

        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: audioOutputSettings(for: format)
        )
        input.expectsMediaDataInRealTime = true
        input.metadata = AVFoundationAudioTrackMetadata.writerMetadata(for: kind)

        guard writer.canAdd(input) else {
            throw ScreenCaptureKitAudioOnlyRecorderError.writerSetupFailed(
                "Cannot add \(kind.rawValue) audio input"
            )
        }

        writer.add(input)
        return input
    }

    private static func audioOutputSettings(for format: AudioRecordingFormat) -> [String: Any] {
        switch format {
        case .aac:
            [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000
            ]
        case .alac:
            [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2
            ]
        }
    }
}
