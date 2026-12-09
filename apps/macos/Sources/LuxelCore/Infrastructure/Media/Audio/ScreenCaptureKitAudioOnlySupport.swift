@preconcurrency import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

final class AudioOnlyWriterFinishCompletion: @unchecked Sendable {
    private let segment: ScreenCaptureKitAudioOnlyWriterSegment
    private let writer: AVAssetWriter
    private let outputFileURL: URL
    private let fileManager: FileManager
    private let continuation: CheckedContinuation<Void, any Error>

    init(
        segment: ScreenCaptureKitAudioOnlyWriterSegment,
        writer: AVAssetWriter,
        outputFileURL: URL,
        fileManager: FileManager,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        self.segment = segment
        self.writer = writer
        self.outputFileURL = outputFileURL
        self.fileManager = fileManager
        self.continuation = continuation
    }

    func resume() {
        withExtendedLifetime(segment) {
            switch writer.status {
            case .completed:
                continuation.resume()
            case .failed, .cancelled:
                try? fileManager.removeItem(at: outputFileURL)
                let message =
                    writer.error.map(String.init(describing:)) ?? String(describing: writer.status)
                continuation.resume(
                    throwing: ScreenCaptureKitAudioOnlyRecorderError.finishFailed(message)
                )
            case .unknown, .writing:
                try? fileManager.removeItem(at: outputFileURL)
                continuation.resume(
                    throwing: ScreenCaptureKitAudioOnlyRecorderError.finishFailed(
                        String(describing: writer.status)
                    ))
            @unknown default:
                try? fileManager.removeItem(at: outputFileURL)
                continuation.resume(
                    throwing: ScreenCaptureKitAudioOnlyRecorderError.finishFailed(
                        String(describing: writer.status)
                    ))
            }
        }
    }
}

enum AudioOnlyTrackLeadingSilencePadder {
    struct Result {
        let appendedAny: Bool
        let error: (any Error)?
    }

    static func pad(
        from sessionStartTime: CMTime,
        before sampleBuffer: CMSampleBuffer,
        to input: AVAssetWriterInput,
        writer: AVAssetWriter
    ) -> Result {
        let firstPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let gapSeconds = CMTimeSubtract(firstPTS, sessionStartTime).seconds
        guard gapSeconds.isFinite, gapSeconds >= 0.001, gapSeconds <= 60,
            let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee,
            asbd.mFormatID == kAudioFormatLinearPCM,
            asbd.mSampleRate > 0
        else {
            return Result(appendedAny: false, error: nil)
        }

        let timescale = CMTimeScale(asbd.mSampleRate.rounded())
        var remainingFrames = Int((gapSeconds * asbd.mSampleRate).rounded(.down))
        var cursorPTS = sessionStartTime
        var appendedAny = false

        while remainingFrames > 0, input.isReadyForMoreMediaData {
            let chunkFrames = min(remainingFrames, 4_096)
            guard
                let silentBuffer = makeSilentSampleBuffer(
                    formatDescription: formatDescription,
                    sampleRate: asbd.mSampleRate,
                    frameCount: chunkFrames,
                    presentationTimeStamp: cursorPTS
                )
            else {
                return Result(appendedAny: appendedAny, error: nil)
            }

            if !input.append(silentBuffer) {
                return Result(appendedAny: appendedAny, error: writer.error)
            }

            appendedAny = true
            remainingFrames -= chunkFrames
            cursorPTS = CMTimeAdd(
                cursorPTS,
                CMTime(value: CMTimeValue(chunkFrames), timescale: timescale)
            )
        }

        return Result(appendedAny: appendedAny, error: nil)
    }

    private static func makeSilentSampleBuffer(
        formatDescription: CMAudioFormatDescription,
        sampleRate: Double,
        frameCount: Int,
        presentationTimeStamp: CMTime
    ) -> CMSampleBuffer? {
        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard
            let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            )
        else {
            return nil
        }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        let bufferList = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        for index in bufferList.indices {
            if let data = bufferList[index].mData {
                memset(data, 0, Int(bufferList[index].mDataByteSize))
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate.rounded())),
            presentationTimeStamp: presentationTimeStamp,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sampleBuffer else {
            return nil
        }

        let attachStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: pcmBuffer.audioBufferList
        )
        return attachStatus == noErr ? sampleBuffer : nil
    }
}
