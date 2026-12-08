import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

nonisolated enum CameraOnlyRecordingError: Error, LocalizedError {
    case cameraNotRunning
    case microphonePermissionDenied
    case microphoneNotFound
    case microphoneSetupFailed
    case writerSetupFailed

    var errorDescription: String? {
        switch self {
        case .cameraNotRunning:
            return "The camera is not delivering video"
        case .microphonePermissionDenied:
            return "Microphone permission denied"
        case .microphoneNotFound:
            return "No microphone found"
        case .microphoneSetupFailed:
            return "Failed to set up the microphone"
        case .writerSetupFailed:
            return "Failed to set up video writer"
        }
    }
}

/// Counters for one camera only take. They feed the take's metrics file.
nonisolated struct CameraOnlyRecordingSummary: Equatable, Sendable {
    var width = 0
    var height = 0
    var hasAudioTrack = false
    var videoFramesAppended: Int64 = 0
    var videoFramesDropped: Int64 = 0
    var audioBuffersAppended: Int64 = 0
    var audioBuffersHeldBeforeVideo: Int64 = 0
    var audioBuffersDroppedBeforeVideo: Int64 = 0
    var audioBuffersDroppedWriterNotReady: Int64 = 0
    var audioBuffersRejected: Int64 = 0
    var audioBuffersAppendFailed: Int64 = 0
}

/// Writes a camera only take: the camera picture and the microphone go into one movie file.
/// Used by the "None" capture source, where nothing is captured from the screen.
///
/// The movie starts at zero on the first camera frame. Audio that arrives earlier is held until that
/// frame is known, then everything that starts before it is dropped, so picture and sound share one
/// time base. Callers pass video times and audio buffers that are already on the same clock.
@MainActor
final class CameraOnlyMovieWriter {
    private static let maximumHeldAudioBuffers = 256
    private static let audioOrderTolerance = CMTime(value: 1, timescale: 1000)

    let outputURL: URL

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let sourceSize: CGSize
    private let cropRect: CGRect
    private let outputExtent: CGRect
    private let ciContext = CIContext()
    private let renderColorSpace = CGColorSpaceCreateDeviceRGB()

    private var firstVideoTime: CMTime?
    private var lastVideoPresentationTime: CMTime?
    private var heldAudio: [CMSampleBuffer] = []
    private var lastAudioEndTime: CMTime?
    private var audioFormat: AudioStreamBasicDescription?
    private var isAudioRejected = false
    private var isFinishing = false

    private(set) var summary = CameraOnlyRecordingSummary()

    /// - Parameters:
    ///   - firstFrame: A frame from the running camera. It fixes the picture size and crop of the take.
    ///   - audioChannelCount: Channels of the microphone, or nil to write a movie without sound.
    init(outputURL: URL, firstFrame: CVPixelBuffer, audioChannelCount: Int?) throws {
        self.outputURL = outputURL

        let contentRect = CameraFrameProcessor.stableContentRect(in: firstFrame)
        let dimensions = CameraFrameProcessor.evenDimensions(for: contentRect.size)
        sourceSize = CGSize(
            width: CVPixelBufferGetWidth(firstFrame),
            height: CVPixelBufferGetHeight(firstFrame)
        )
        // Keep the crop on even dimensions so frames are copied, not resampled.
        cropRect = CGRect(
            x: contentRect.minX,
            y: contentRect.minY,
            width: CGFloat(dimensions.width),
            height: CGFloat(dimensions.height)
        )
        outputExtent = CGRect(x: 0, y: 0, width: dimensions.width, height: dimensions.height)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

        // This file is the source every export is rendered from, so it gets more headroom
        // than the picture in picture camera track of the screen modes.
        let pixelCount = dimensions.width * dimensions.height
        let bitRate = min(max(8_000_000, pixelCount * 8), 60_000_000)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: dimensions.width,
            AVVideoHeightKey: dimensions.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoQualityKey: 0.9
            ]
        ]

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: dimensions.width,
                kCVPixelBufferHeightKey as String: dimensions.height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
        )

        guard writer.canAdd(videoInput) else {
            throw CameraOnlyRecordingError.writerSetupFailed
        }
        writer.add(videoInput)

        if let audioChannelCount {
            // Same AAC settings as the microphone track of the screen modes.
            let channels = min(2, max(1, audioChannelCount))
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: channels == 1 ? 128_000 : 192_000
                ]
            )
            input.expectsMediaDataInRealTime = true

            guard writer.canAdd(input) else {
                throw CameraOnlyRecordingError.writerSetupFailed
            }
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }

        guard writer.startWriting() else {
            throw CameraOnlyRecordingError.writerSetupFailed
        }

        summary.width = dimensions.width
        summary.height = dimensions.height
        summary.hasAudioTrack = audioInput != nil
    }

    // MARK: - Video

    func appendVideo(_ pixelBuffer: CVPixelBuffer, at timestamp: CMTime) {
        guard !isFinishing, writer.status == .writing, timestamp.isNumeric else { return }

        let presentationTime: CMTime
        if let firstVideoTime {
            presentationTime = CMTimeSubtract(timestamp, firstVideoTime)
            if presentationTime < .zero {
                summary.videoFramesDropped += 1
                return
            }
            if let lastVideoPresentationTime, presentationTime <= lastVideoPresentationTime {
                summary.videoFramesDropped += 1
                return
            }
        } else {
            presentationTime = .zero
        }

        guard videoInput.isReadyForMoreMediaData else {
            summary.videoFramesDropped += 1
            return
        }

        if firstVideoTime == nil {
            // The pixel buffer pool only exists once the session has started.
            firstVideoTime = timestamp
            writer.startSession(atSourceTime: .zero)
        }

        guard let renderedFrame = render(pixelBuffer),
              pixelBufferAdaptor.append(renderedFrame, withPresentationTime: presentationTime) else {
            summary.videoFramesDropped += 1
            drainHeldAudio()
            return
        }

        summary.videoFramesAppended += 1
        lastVideoPresentationTime = presentationTime
        drainHeldAudio()
    }

    private func render(_ pixelBuffer: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pixelBufferPool = pixelBufferAdaptor.pixelBufferPool else { return nil }

        var renderedFrame: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &renderedFrame)
        guard status == kCVReturnSuccess, let renderedFrame else { return nil }

        // Frames keep the size of the first one. Should the camera change format mid take,
        // fall back to the whole frame and let the aspect fill below absorb the difference.
        let frameSize = CGSize(
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        let sourceRect = frameSize == sourceSize ? cropRect : CGRect(origin: .zero, size: frameSize)
        // The self view on screen is a mirror. The recording is not: it shows what a viewer would see,
        // so writing in the picture reads the right way round.
        let processedFrame = CameraFrameProcessor.croppedImage(from: pixelBuffer, cropRect: sourceRect)
        guard processedFrame.extent.width > 0, processedFrame.extent.height > 0 else { return nil }

        var image = processedFrame.image
        if processedFrame.extent.size != outputExtent.size {
            let scale = max(
                outputExtent.width / processedFrame.extent.width,
                outputExtent.height / processedFrame.extent.height
            )
            let offsetX = ((outputExtent.width - processedFrame.extent.width * scale) / 2).rounded()
            let offsetY = ((outputExtent.height - processedFrame.extent.height * scale) / 2).rounded()
            image = image
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
        }

        ciContext.render(image, to: renderedFrame, bounds: outputExtent, colorSpace: renderColorSpace)
        return renderedFrame
    }

    // MARK: - Audio

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard audioInput != nil, !isAudioRejected, !isFinishing, writer.status == .writing else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0,
              CMSampleBufferGetPresentationTimeStamp(sampleBuffer).isNumeric else {
            summary.audioBuffersRejected += 1
            return
        }
        guard acceptsFormat(of: sampleBuffer) else {
            summary.audioBuffersRejected += 1
            return
        }

        if heldAudio.count >= Self.maximumHeldAudioBuffers {
            heldAudio.removeFirst()
            if firstVideoTime == nil {
                summary.audioBuffersDroppedBeforeVideo += 1
            } else {
                summary.audioBuffersDroppedWriterNotReady += 1
            }
        }

        if firstVideoTime == nil {
            summary.audioBuffersHeldBeforeVideo += 1
        }
        heldAudio.append(sampleBuffer)
        drainHeldAudio()
    }

    /// One failed append takes the whole file with it, picture included, so nothing reaches the
    /// writer unless it is plain PCM in a layout the AAC encoder can take, and it never changes mid take.
    private func acceptsFormat(of sampleBuffer: CMSampleBuffer) -> Bool {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee else {
            return false
        }

        if let audioFormat {
            let isUnchanged = format.mSampleRate == audioFormat.mSampleRate
                && format.mFormatID == audioFormat.mFormatID
                && format.mFormatFlags == audioFormat.mFormatFlags
                && format.mChannelsPerFrame == audioFormat.mChannelsPerFrame
                && format.mBitsPerChannel == audioFormat.mBitsPerChannel
            if !isUnchanged {
                isAudioRejected = true
                heldAudio.removeAll()
                print("⚠️  Camera only recording: microphone format changed, audio stops here")
            }
            return isUnchanged
        }

        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mSampleRate > 0,
              (1...2).contains(format.mChannelsPerFrame) else {
            isAudioRejected = true
            print("⚠️  Camera only recording: unsupported microphone format, recording without audio")
            return false
        }

        audioFormat = format
        return true
    }

    private func drainHeldAudio() {
        guard let audioInput, let firstVideoTime else { return }

        while let sampleBuffer = heldAudio.first {
            let startTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            if startTime < firstVideoTime {
                heldAudio.removeFirst()
                summary.audioBuffersDroppedBeforeVideo += 1
                continue
            }

            if let lastAudioEndTime, startTime < CMTimeSubtract(lastAudioEndTime, Self.audioOrderTolerance) {
                heldAudio.removeFirst()
                summary.audioBuffersRejected += 1
                continue
            }

            guard audioInput.isReadyForMoreMediaData else { return }

            heldAudio.removeFirst()
            guard let retimedBuffer = Self.retimed(sampleBuffer, subtracting: firstVideoTime) else {
                summary.audioBuffersRejected += 1
                continue
            }

            guard audioInput.append(retimedBuffer) else {
                summary.audioBuffersAppendFailed += 1
                heldAudio.removeAll()
                print("❌ Camera only recording: audio append failed: \(writer.error?.localizedDescription ?? "unknown error")")
                return
            }

            summary.audioBuffersAppended += 1
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            lastAudioEndTime = duration.isNumeric ? CMTimeAdd(startTime, duration) : startTime
        }
    }

    private static func retimed(_ sampleBuffer: CMSampleBuffer, subtracting offset: CMTime) -> CMSampleBuffer? {
        var entryCount: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &entryCount
        ) == noErr, entryCount > 0 else {
            return nil
        }

        var timing = [CMSampleTimingInfo](
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: entryCount
        )
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: entryCount,
            arrayToFill: &timing,
            entriesNeededOut: nil
        ) == noErr else {
            return nil
        }

        for index in timing.indices {
            if timing[index].presentationTimeStamp.isValid {
                timing[index].presentationTimeStamp = CMTimeSubtract(timing[index].presentationTimeStamp, offset)
            }
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, offset)
            }
        }

        var retimedBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: entryCount,
            sampleTimingArray: &timing,
            sampleBufferOut: &retimedBuffer
        ) == noErr else {
            return nil
        }

        return retimedBuffer
    }

    // MARK: - Finishing

    /// Finishes the movie. Returns false when no picture was written, in which case no file is left behind.
    func finish() async -> Bool {
        guard !isFinishing else { return false }

        drainHeldAudio()
        isFinishing = true
        heldAudio.removeAll()

        guard summary.videoFramesAppended > 0, writer.status == .writing else {
            if writer.status == .writing {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: outputURL)
            }
            return false
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()

        if writer.status != .completed {
            print("❌ Camera only recording failed: \(writer.error?.localizedDescription ?? "unknown error")")
        }
        return writer.status == .completed
    }

    func cancel() {
        guard !isFinishing else { return }

        isFinishing = true
        heldAudio.removeAll()
        if writer.status == .writing {
            writer.cancelWriting()
        }
        try? FileManager.default.removeItem(at: outputURL)
    }
}
