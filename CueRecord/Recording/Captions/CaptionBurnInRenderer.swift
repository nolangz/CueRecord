//
//  CaptionBurnInRenderer.swift
//  CueRecord
//
//  Draws captions onto an already rendered video: bottom centre, white text on
//  a translucent dark box, sized from the video's resolution. It works on any
//  finished export and knows nothing about how the picture was composed.
//

import AppKit
import AVFoundation
import CoreText

nonisolated enum CaptionBurnInError: LocalizedError {
    case noVideoTrack
    case readerFailed(String)
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "The video has no video track"
        case .readerFailed(let reason):
            return "The video could not be read: \(reason)"
        case .writerFailed(let reason):
            return "The captioned video could not be written: \(reason)"
        }
    }
}

/// Lays out and draws caption text at one font size.
nonisolated struct CaptionTextRenderer {
    let style: CaptionStyle
    private let font: CTFont
    private let attributes: [NSAttributedString.Key: Any]

    init(style: CaptionStyle) {
        self.style = style
        let font = NSFont.systemFont(ofSize: CGFloat(style.fontSize), weight: .semibold) as CTFont
        self.font = font
        attributes = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]
    }

    private func line(_ text: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    func width(of text: String) -> Double {
        Double(CTLineGetTypographicBounds(line(text), nil, nil, nil))
    }

    /// The caption box with its text, on a transparent background.
    func image(for cue: CaptionCue) -> CGImage? {
        let lines = cue.lines.map(line)
        guard !lines.isEmpty else { return nil }

        let widths = lines.map { CTLineGetTypographicBounds($0, nil, nil, nil) }
        let ascent = CTFontGetAscent(font)
        let lineHeight = (ascent + CTFontGetDescent(font)).rounded(.up)
        let lineSpacing = CGFloat(style.lineSpacing)
        let horizontalPadding = CGFloat(style.horizontalPadding)
        let verticalPadding = CGFloat(style.verticalPadding)

        let boxWidth = ((widths.max() ?? 0) + horizontalPadding * 2).rounded(.up)
        let boxHeight = (CGFloat(lines.count) * lineHeight
            + CGFloat(lines.count - 1) * lineSpacing
            + verticalPadding * 2).rounded(.up)

        guard let context = CGContext(
            data: nil,
            width: Int(boxWidth),
            height: Int(boxHeight),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CaptionBurnInRenderer.colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            return nil
        }

        let box = CGRect(x: 0, y: 0, width: boxWidth, height: boxHeight)
        let radius = min(CGFloat(style.cornerRadius), boxHeight / 2, boxWidth / 2)
        context.setFillColor(CGColor(gray: 0, alpha: CGFloat(style.boxOpacity)))
        context.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()

        context.setShouldSmoothFonts(false)
        for (index, line) in lines.enumerated() {
            let baseline = boxHeight - verticalPadding - ascent - CGFloat(index) * (lineHeight + lineSpacing)
            context.textPosition = CGPoint(x: (boxWidth - widths[index]) / 2, y: baseline)
            CTLineDraw(line, context)
        }

        return context.makeImage()
    }
}

nonisolated enum CaptionBurnInRenderer {
    fileprivate static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Captions laid out for a video of the given size: the same cues are
    /// burned in and written to the .srt.
    static func cues(for words: [CaptionWord], videoSize: CGSize, duration: Double?) -> [CaptionCue] {
        let style = CaptionStyle(videoSize: videoSize)
        let renderer = CaptionTextRenderer(style: style)
        var builder = CaptionCueBuilder(maxLineWidth: style.maxLineWidth, measure: renderer.width(of:))
        builder.mediaDuration = duration
        return builder.cues(from: words)
    }

    static func videoGeometry(of videoURL: URL) async throws -> (size: CGSize, duration: Double) {
        let asset = AVURLAsset(url: videoURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CaptionBurnInError.noVideoTrack
        }

        // CueRecord stores its exports upright, so the stored frame is the
        // frame the viewer sees and captions are laid out for it directly.
        let naturalSize = try await track.load(.naturalSize)
        let duration = try await asset.load(.duration)
        return (naturalSize, duration.seconds)
    }

    /// Re-encodes `sourceURL` with the cues drawn in, writing the result to
    /// `outputURL`. The audio is not decoded: its packets are copied across as
    /// they are stored.
    static func burn(
        _ cues: [CaptionCue],
        into sourceURL: URL,
        outputURL: URL,
        exportSettings: RecordingExportSettings
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw CaptionBurnInError.noVideoTrack
        }
        let (naturalSize, transform, frameRate, videoRange) = try await videoTrack.load(
            .naturalSize,
            .preferredTransform,
            .nominalFrameRate,
            .timeRange
        )

        var audio: [AudioSource] = []
        var endTime = videoRange.end
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
            audio.append(AudioSource(track: track, format: formats.first))
            if range.end.isNumeric {
                endTime = CMTimeMaximum(endTime, range.end)
            }
        }

        try render(
            asset: asset,
            videoTrack: videoTrack,
            naturalSize: naturalSize,
            transform: transform,
            frameRate: frameRate,
            audio: audio,
            endTime: endTime,
            cues: cues,
            outputURL: outputURL,
            exportSettings: exportSettings
        )
    }

    private struct AudioSource {
        let track: AVAssetTrack
        let format: CMFormatDescription?
    }

    private struct AudioCopy {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        var isFinished = false
    }

    private static func render(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        naturalSize: CGSize,
        transform: CGAffineTransform,
        frameRate: Float,
        audio: [AudioSource],
        endTime: CMTime,
        cues: [CaptionCue],
        outputURL: URL,
        exportSettings: RecordingExportSettings
    ) throws {
        let width = Int(naturalSize.width.rounded())
        let height = Int(naturalSize.height.rounded())
        let renderer = CaptionTextRenderer(style: CaptionStyle(videoSize: naturalSize))

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        // The frames are drawn on in place, so they must be our own copies.
        readerOutput.alwaysCopiesSampleData = true
        guard reader.canAdd(readerOutput) else {
            throw CaptionBurnInError.readerFailed("unsupported video track")
        }
        reader.add(readerOutput)

        let expectedFrameRate = frameRate >= 1 ? Int(frameRate.rounded()) : 60
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: exportSettings.averageBitRate(for: naturalSize),
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: expectedFrameRate,
                AVVideoQualityKey: exportSettings.bitRatePreset.compressionQuality
            ]
        ])
        writerInput.expectsMediaDataInRealTime = false
        writerInput.transform = transform

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
        )
        guard writer.canAdd(writerInput) else {
            throw CaptionBurnInError.writerFailed("unsupported video settings")
        }
        writer.add(writerInput)

        // Each audio track gets a reader of its own, so that it can be read at
        // whatever pace the writer asks for it.
        var audioCopies: [AudioCopy] = []
        for source in audio {
            let audioReader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: source.format)
            input.expectsMediaDataInRealTime = false
            guard audioReader.canAdd(output), writer.canAdd(input) else {
                throw CaptionBurnInError.writerFailed("unsupported audio track")
            }
            audioReader.add(output)
            writer.add(input)
            audioCopies.append(AudioCopy(reader: audioReader, output: output, input: input))
        }

        let readers = [reader] + audioCopies.map(\.reader)
        for reader in readers {
            guard reader.startReading() else {
                readers.forEach { $0.cancelReading() }
                throw CaptionBurnInError.readerFailed(reader.error?.localizedDescription ?? "reader failed to start")
            }
        }
        guard writer.startWriting() else {
            readers.forEach { $0.cancelReading() }
            throw CaptionBurnInError.writerFailed(writer.error?.localizedDescription ?? "writer failed to start")
        }
        writer.startSession(atSourceTime: .zero)

        var cueIndex = 0
        var drawnCueIndex: Int?
        var drawnImage: CGImage?
        var videoFinished = false
        var appendFailed = false

        // The writer says which track it wants next, to keep picture and sound
        // interleaved in the file.
        while writer.status == .writing, !appendFailed,
              !videoFinished || audioCopies.contains(where: { !$0.isFinished }) {
            var madeProgress = false

            if !videoFinished, writerInput.isReadyForMoreMediaData {
                madeProgress = true
                if let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                    if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                        let seconds = time.seconds

                        while cueIndex < cues.count, cues[cueIndex].end <= seconds {
                            cueIndex += 1
                        }
                        if cueIndex < cues.count, cues[cueIndex].start <= seconds {
                            if drawnCueIndex != cueIndex {
                                drawnImage = renderer.image(for: cues[cueIndex])
                                drawnCueIndex = cueIndex
                            }
                            if let drawnImage {
                                draw(drawnImage, onto: pixelBuffer, style: renderer.style)
                            }
                        }

                        appendFailed = !adaptor.append(pixelBuffer, withPresentationTime: time)
                    }
                } else {
                    writerInput.markAsFinished()
                    videoFinished = true
                }
            }

            for index in audioCopies.indices where !audioCopies[index].isFinished && !appendFailed {
                let copy = audioCopies[index]
                guard copy.input.isReadyForMoreMediaData else { continue }

                madeProgress = true
                if let sampleBuffer = copy.output.copyNextSampleBuffer() {
                    appendFailed = !copy.input.append(sampleBuffer)
                } else {
                    copy.input.markAsFinished()
                    audioCopies[index].isFinished = true
                }
            }

            if !madeProgress {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        let readerError = readers.first { $0.status == .failed }?.error
        readers.forEach { $0.cancelReading() }

        guard !appendFailed, readerError == nil, writer.status == .writing else {
            let writerError = writer.error
            writer.cancelWriting()
            if let readerError {
                throw CaptionBurnInError.readerFailed(readerError.localizedDescription)
            }
            throw CaptionBurnInError.writerFailed(writerError?.localizedDescription ?? "writing stopped early")
        }

        // Without this the last frame would be given a duration of its own
        // and the video would no longer end where it did.
        if endTime.isNumeric {
            writer.endSession(atSourceTime: endTime)
        }

        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finished.signal()
        }
        finished.wait()

        guard writer.status == .completed else {
            throw CaptionBurnInError.writerFailed(writer.error?.localizedDescription ?? "writing stopped early")
        }
    }

    /// Draws the caption straight onto the frame's pixels, bottom centre.
    private static func draw(_ image: CGImage, onto pixelBuffer: CVPixelBuffer, style: CaptionStyle) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
              ) else {
            return
        }

        // A single word too long for the frame is scaled down rather than cut off.
        let scale = min(1, CGFloat(style.maxBoxWidth) / CGFloat(image.width))
        let drawWidth = (CGFloat(image.width) * scale).rounded()
        let drawHeight = (CGFloat(image.height) * scale).rounded()
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: ((CGFloat(width) - drawWidth) / 2).rounded(),
            y: CGFloat(style.bottomMargin),
            width: drawWidth,
            height: drawHeight
        ))
    }
}
