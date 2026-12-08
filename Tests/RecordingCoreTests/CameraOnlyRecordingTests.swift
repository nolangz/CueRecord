import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

// Checks for the "None" capture source: the camera and microphone recorded without the screen.

// MARK: - Fixtures

private typealias TestColor = (red: UInt8, green: UInt8, blue: UInt8)

private let testGray: TestColor = (128, 128, 128)
private let testBlack: TestColor = (0, 0, 0)

private func makeTestFrame(
    width: Int,
    height: Int,
    color: (_ x: Int, _ y: Int) -> TestColor
) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw TestFailure.failed("Could not create a test frame")
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
        throw TestFailure.failed("Test frame has no pixel data")
    }

    let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        for x in 0..<width {
            let pixel = color(x, y)
            let offset = y * bytesPerRow + x * 4
            bytes[offset] = pixel.blue
            bytes[offset + 1] = pixel.green
            bytes[offset + 2] = pixel.red
            bytes[offset + 3] = 255
        }
    }

    return pixelBuffer
}

/// Float PCM tone, timed the way a capture session stamps its buffers: sample position on a running clock.
private func makeTestAudioBuffer(
    startFrame: Int64,
    frameCount: Int = 1024,
    sampleRate: Double = 48_000,
    channels: Int = 1,
    nonInterleaved: Bool = false,
    clockStart: CMTime
) throws -> CMSampleBuffer {
    // Some microphones flag their samples as non-interleaved. With one channel the bytes are the same.
    precondition(!nonInterleaved || channels == 1, "Non-interleaved test audio is mono only")
    let layoutFlags: AudioFormatFlags = nonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0
    var streamDescription = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | layoutFlags,
        mBytesPerPacket: UInt32(4 * channels),
        mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(4 * channels),
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32,
        mReserved: 0
    )

    var formatDescription: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &streamDescription,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDescription
    ) == noErr, let formatDescription else {
        throw TestFailure.failed("Could not describe the test audio format")
    }

    var samples = [Float](repeating: 0, count: frameCount * channels)
    for frame in 0..<frameCount {
        let position = Double(startFrame + Int64(frame)) / sampleRate
        let value = Float(0.5 * sin(2 * Double.pi * 440 * position))
        for channel in 0..<channels {
            samples[frame * channels + channel] = value
        }
    }

    let byteCount = samples.count * MemoryLayout<Float>.size
    var blockBuffer: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: byteCount,
        blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: byteCount,
        flags: kCMBlockBufferAssureMemoryNowFlag,
        blockBufferOut: &blockBuffer
    ) == kCMBlockBufferNoErr, let blockBuffer else {
        throw TestFailure.failed("Could not allocate test audio")
    }

    let copyStatus = samples.withUnsafeBytes { bytes in
        CMBlockBufferReplaceDataBytes(
            with: bytes.baseAddress!,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: byteCount
        )
    }
    guard copyStatus == kCMBlockBufferNoErr else {
        throw TestFailure.failed("Could not fill test audio")
    }

    var sampleBuffer: CMSampleBuffer?
    let presentationTime = CMTimeAdd(clockStart, CMTime(value: startFrame, timescale: CMTimeScale(sampleRate)))
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault,
        dataBuffer: blockBuffer,
        formatDescription: formatDescription,
        sampleCount: frameCount,
        presentationTimeStamp: presentationTime,
        packetDescriptions: nil,
        sampleBufferOut: &sampleBuffer
    ) == noErr, let sampleBuffer else {
        throw TestFailure.failed("Could not create a test audio buffer")
    }

    return sampleBuffer
}

private func makeTestDirectory(_ name: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Feeds a take the way the recorder does: audio is already running when the first picture arrives.
@MainActor
private func recordTestTake(
    with writer: CameraOnlyMovieWriter,
    frame: CVPixelBuffer,
    seconds: Double = 2,
    audioChannels: Int? = 1,
    audioSampleRate sampleRate: Double = 48_000,
    nonInterleavedAudio: Bool = false,
    audioLeadIn: Double = 0.2
) async throws {
    // Capture clocks count from boot, not from zero.
    let clockStart = CMTime(value: 5_000 * 48_000, timescale: 48_000)
    let frameCount = Int(seconds * 30)
    var nextAudioFrame = Int64(-audioLeadIn * sampleRate)

    func feedAudio(until time: Double) throws {
        guard let audioChannels else { return }
        while Double(nextAudioFrame) / sampleRate < time {
            writer.appendAudio(try makeTestAudioBuffer(
                startFrame: nextAudioFrame,
                sampleRate: sampleRate,
                channels: audioChannels,
                nonInterleaved: nonInterleavedAudio,
                clockStart: clockStart
            ))
            nextAudioFrame += 1024
        }
    }

    for index in 0..<frameCount {
        let time = Double(index) / 30
        try feedAudio(until: time)
        writer.appendVideo(frame, at: CMTimeAdd(clockStart, CMTime(value: CMTimeValue(index), timescale: 30)))
        // The inputs expect real time data, so do not flood the encoder.
        try await Task.sleep(nanoseconds: 4_000_000)
    }

    try feedAudio(until: seconds)
}

private func rootMeanSquare(ofAudioIn asset: AVAsset, track: AVAssetTrack) throws -> Double {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    )
    reader.add(output)
    guard reader.startReading() else {
        throw TestFailure.failed("Could not read the recorded audio")
    }

    var sumOfSquares = 0.0
    var sampleCount = 0
    while let sampleBuffer = output.copyNextSampleBuffer() {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let status = samples.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { continue }
        for sample in samples {
            sumOfSquares += Double(sample) * Double(sample)
        }
        sampleCount += samples.count
    }

    guard sampleCount > 0 else { return 0 }
    return (sumOfSquares / Double(sampleCount)).squareRoot()
}

/// Red and blue levels at a point of a decoded frame, with x and y as fractions of the picture.
private func redAndBlue(in image: CGImage, x: Double, y: Double) throws -> (red: Int, blue: Int) {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(
            data: bytes.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else {
        throw TestFailure.failed("Could not read the decoded frame")
    }

    let offset = (Int(Double(height) * y) * width + Int(Double(width) * x)) * 4
    return (Int(pixels[offset]), Int(pixels[offset + 2]))
}

// MARK: - Mode, naming and export size

func testCameraOnlyRecordingMode() throws {
    let display = RecordingDisplayGeometry(
        id: 1,
        frame: CGRect(x: 0, y: 0, width: 100, height: 100),
        name: "Internal",
        index: 0
    )
    let target = ResolvedRecordingTarget.resolve(mode: .cameraOnly, selectedDisplayID: 1, displays: [display])
    try expect(target == nil, "A camera only recording should not resolve to anything on screen")

    try expect(RecordingCaptureMode.allCases.contains(.cameraOnly), "None should be one of the capture sources")
    try expect(RecordingCaptureMode.cameraOnly.displayName == "None", "The camera only source should be labelled None")

    func output(_ path: String) -> CapturedRecordingOutput {
        CapturedRecordingOutput(outputURL: URL(fileURLWithPath: path), cameraURL: nil, overlayMetadataURL: nil)
    }

    try expect(
        output("/tmp/Talk - Intro/CameraRecord_2026-12-08_10-00-00.mov").isCameraOnlyRecording,
        "A CameraRecord file should be recognised as a camera only take"
    )
    try expect(
        output("/tmp/Talk - Intro/raw_data/CameraRecord_2026-12-08_10-00-00.mov").isCameraOnlyRecording,
        "A camera only take should still be recognised once it moved to raw_data"
    )
    for name in ["ScreenRecord", "AreaRecord", "WindowRecord"] {
        try expect(
            !output("/tmp/Talk - Intro/\(name)_2026-12-08_10-00-00.mov").isCameraOnlyRecording,
            "\(name) takes should not be treated as camera only"
        )
    }
}

func testCameraOnlyExportSizes() throws {
    func size(_ preset: RecordingExportResolutionPreset, _ width: CGFloat, _ height: CGFloat) -> CGSize {
        RecordingExportSettings(resolutionPreset: preset, bitRatePreset: .medium)
            .outputSize(for: CGSize(width: width, height: height))
    }

    try expect(size(.p720, 1920, 1080) == CGSize(width: 1280, height: 720), "720p should scale a 1080p camera down")
    try expect(size(.p1080, 1920, 1080) == CGSize(width: 1920, height: 1080), "1080p should keep a 1080p camera as it is")
    try expect(size(.p4K, 1920, 1080) == CGSize(width: 1920, height: 1080), "4K should not upscale a 1080p camera")
    try expect(size(.p1080, 3840, 2160) == CGSize(width: 1920, height: 1080), "1080p should scale a 4K camera down")
    try expect(size(.p720, 1280, 720) == CGSize(width: 1280, height: 720), "720p should keep a 720p camera as it is")
    try expect(size(.p720, 1920, 1440) == CGSize(width: 1280, height: 960), "A 4:3 camera should keep its aspect")
    try expect(size(.p720, 1080, 1920) == CGSize(width: 720, height: 1280), "A portrait camera should keep its aspect")
}

func testCameraOnlyTakeDiscovery() throws {
    let fileManager = FileManager.default
    let project = try makeTestDirectory("CueRecordCameraOnlyTakes")
    defer { try? fileManager.removeItem(at: project) }

    let session = project.appendingPathComponent("Talk - Intro", isDirectory: true)
    let rawData = session.appendingPathComponent(RecordingArtifactOrganizer.rawDataDirectoryName, isDirectory: true)
    try fileManager.createDirectory(at: rawData, withIntermediateDirectories: true)

    let cameraOnlyTake = rawData.appendingPathComponent("CameraRecord_2026-12-08_10-00-00.mov")
    let screenTake = rawData.appendingPathComponent("ScreenRecord_2026-12-08_09-00-00.mov")
    let generatedFiles = [
        session.appendingPathComponent("CameraRecord_2026-12-08_10-00-00_edited.mov"),
        rawData.appendingPathComponent("CameraRecord_2026-12-08_10-00-00_metrics.json"),
        rawData.appendingPathComponent("ScreenRecord_2026-12-08_09-00-00_camera.mov")
    ]
    for url in [cameraOnlyTake, screenTake] + generatedFiles {
        try Data(url.lastPathComponent.utf8).write(to: url)
    }

    let takes = RecordingTakeDiscovery.takes(projectURL: project, projectTitle: "Talk", markdownTitle: "Intro")
    let names = Set(takes.map { $0.capturedOutput.outputURL.lastPathComponent })

    try expect(
        names == [cameraOnlyTake.lastPathComponent, screenTake.lastPathComponent],
        "Camera only takes should be listed next to screen takes, without their exports"
    )
    try expect(
        takes.filter { $0.capturedOutput.isCameraOnlyRecording }.count == 1,
        "Exactly one of the listed takes should be camera only"
    )
}

// MARK: - Crop fixed once per take

func testCameraFrameStableContentRect() throws {
    let width = 640
    let height = 360
    let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
    // Bar edges are found on a coarse grid, so allow a few pixels either way.
    let tolerance: CGFloat = 6

    let plain = try makeTestFrame(width: width, height: height) { _, _ in testGray }
    try expect(CameraFrameProcessor.stableContentRect(in: plain) == fullRect, "A frame without bars should stay whole")

    let allBlack = try makeTestFrame(width: width, height: height) { _, _ in testBlack }
    try expect(CameraFrameProcessor.stableContentRect(in: allBlack) == fullRect, "A black frame should stay whole")

    let pillarboxed = try makeTestFrame(width: width, height: height) { x, _ in
        x < 80 || x >= 560 ? testBlack : testGray
    }
    let pillarboxRect = CameraFrameProcessor.stableContentRect(in: pillarboxed)
    try expect(
        abs(pillarboxRect.minX - 80) <= tolerance && abs(pillarboxRect.maxX - 560) <= tolerance,
        "Side bars should be trimmed, got \(pillarboxRect)"
    )
    try expect(pillarboxRect.minY == 0 && pillarboxRect.height == CGFloat(height), "Side bars should not change the height")
    try expect(pillarboxRect.minX >= 80 && pillarboxRect.maxX <= 560, "The crop should not keep any part of a bar")

    let letterboxed = try makeTestFrame(width: width, height: height) { _, y in
        y < 45 || y >= 315 ? testBlack : testGray
    }
    let letterboxRect = CameraFrameProcessor.stableContentRect(in: letterboxed)
    try expect(
        abs(letterboxRect.minY - 45) <= tolerance && abs(letterboxRect.maxY - 315) <= tolerance,
        "Top and bottom bars should be trimmed, got \(letterboxRect)"
    )
    try expect(letterboxRect.minX == 0 && letterboxRect.width == CGFloat(width), "Top and bottom bars should not change the width")

    let oneSided = try makeTestFrame(width: width, height: height) { x, _ in
        x >= 520 ? testBlack : testGray
    }
    try expect(
        CameraFrameProcessor.stableContentRect(in: oneSided) == fullRect,
        "A dark area on one side only is part of the picture, not a bar"
    )

    // An unlit background is dark too, but it has texture where a bar is flat.
    let darkScene = try makeTestFrame(width: width, height: height) { x, y in
        guard x < 80 || x >= 560 else { return testGray }
        let noise = UInt8((x * 7 + y * 13) % 17)
        return (noise, noise, noise)
    }
    try expect(
        CameraFrameProcessor.stableContentRect(in: darkScene) == fullRect,
        "Dark but textured edges should stay in the picture"
    )

    let unevenBars = try makeTestFrame(width: width, height: height) { x, _ in
        x < 40 || x >= 520 ? testBlack : testGray
    }
    try expect(
        CameraFrameProcessor.stableContentRect(in: unevenBars) == fullRect,
        "Bars of clearly different widths should not be trimmed"
    )
}

// MARK: - Movie writer

@MainActor
func testCameraOnlyMovieWriter() async throws {
    let directory = try makeTestDirectory("CueRecordCameraOnlyWriter")
    defer { try? FileManager.default.removeItem(at: directory) }

    // Red on the left third only, so a mirrored picture is easy to tell apart.
    let frame = try makeTestFrame(width: 640, height: 360) { x, _ in
        x < 213 ? (220, 30, 30) : (30, 30, 220)
    }
    let outputURL = directory.appendingPathComponent("CameraRecord_2026-12-08_10-00-00.mov")
    let writer = try CameraOnlyMovieWriter(outputURL: outputURL, firstFrame: frame, audioChannelCount: 1)
    try await recordTestTake(with: writer, frame: frame)
    let finished = await writer.finish()
    let summary = writer.summary

    try expect(finished, "The take should finish cleanly")
    try expect(summary.width == 640 && summary.height == 360, "The take should keep the camera frame size")
    try expect(summary.videoFramesAppended >= 50, "Most frames should be written, got \(summary.videoFramesAppended) of 60")
    try expect(summary.audioBuffersAppended >= 80, "Audio should be written, got \(summary.audioBuffersAppended) buffers")
    try expect(summary.audioBuffersHeldBeforeVideo >= 9, "Audio ahead of the first frame should be held, not written early")
    try expect(
        summary.audioBuffersDroppedBeforeVideo >= 9,
        "Audio from before the first frame should be dropped, got \(summary.audioBuffersDroppedBeforeVideo)"
    )
    try expect(summary.audioBuffersAppendFailed == 0 && summary.audioBuffersRejected == 0, "No audio should be refused")

    let asset = AVURLAsset(url: outputURL)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    try expect(videoTracks.count == 1, "The movie should have one video track")
    try expect(audioTracks.count == 1, "The movie should carry the microphone in the same file")

    let videoSize = try await videoTracks[0].load(.naturalSize)
    let videoRange = try await videoTracks[0].load(.timeRange)
    let audioRange = try await audioTracks[0].load(.timeRange)
    try expect(videoSize == CGSize(width: 640, height: 360), "The video track should be 640 x 360, got \(videoSize)")
    try expect(abs(videoRange.start.seconds) < 0.001, "The picture should start at zero")
    try expect((1.8...2.1).contains(videoRange.duration.seconds), "The picture should run about 2 s, got \(videoRange.duration.seconds)")
    try expect(
        audioRange.start.seconds >= 0 && audioRange.start.seconds < 0.03,
        "Sound should start with the first frame, got \(audioRange.start.seconds)"
    )
    try expect((1.8...2.1).contains(audioRange.duration.seconds), "Sound should run about 2 s, got \(audioRange.duration.seconds)")

    let level = try rootMeanSquare(ofAudioIn: asset, track: audioTracks[0])
    try expect((0.25...0.45).contains(level), "The recorded tone should keep its level, got \(level)")

    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
    let image = try await generator.image(at: CMTime(value: 1, timescale: 1)).image
    let leftSide = try redAndBlue(in: image, x: 0.1, y: 0.5)
    let rightSide = try redAndBlue(in: image, x: 0.9, y: 0.5)
    try expect(leftSide.blue > leftSide.red + 60, "The picture should be mirrored like the preview: left side blue")
    try expect(rightSide.red > rightSide.blue + 60, "The picture should be mirrored like the preview: right side red")
}

@MainActor
func testCameraOnlyMovieWriterVariants() async throws {
    let directory = try makeTestDirectory("CueRecordCameraOnlyWriterVariants")
    defer { try? FileManager.default.removeItem(at: directory) }

    let frame = try makeTestFrame(width: 640, height: 360) { _, _ in testGray }

    // Microphone switched off: picture only.
    let silentURL = directory.appendingPathComponent("CameraRecord_silent.mov")
    let silentWriter = try CameraOnlyMovieWriter(outputURL: silentURL, firstFrame: frame, audioChannelCount: nil)
    try await recordTestTake(with: silentWriter, frame: frame, seconds: 1, audioChannels: nil)
    let silentFinished = await silentWriter.finish()
    try expect(silentFinished, "A take without a microphone should finish cleanly")
    let silentAsset = AVURLAsset(url: silentURL)
    let silentVideoTracks = try await silentAsset.loadTracks(withMediaType: .video)
    let silentAudioTracks = try await silentAsset.loadTracks(withMediaType: .audio)
    try expect(silentVideoTracks.count == 1, "A silent take should have its video track")
    try expect(silentAudioTracks.isEmpty, "A silent take should have no audio track")

    // Microphone enabled but it never delivers: the picture must still be usable.
    let quietURL = directory.appendingPathComponent("CameraRecord_quiet.mov")
    let quietWriter = try CameraOnlyMovieWriter(outputURL: quietURL, firstFrame: frame, audioChannelCount: 1)
    try await recordTestTake(with: quietWriter, frame: frame, seconds: 1, audioChannels: nil)
    let quietFinished = await quietWriter.finish()
    try expect(quietFinished, "A take whose microphone stayed quiet should still finish")
    let quietAsset = AVURLAsset(url: quietURL)
    let quietVideoTracks = try await quietAsset.loadTracks(withMediaType: .video)
    try expect(quietVideoTracks.count == 1, "The picture should survive a quiet microphone")
    let quietDuration = try await quietAsset.load(.duration)
    try expect((0.8...1.1).contains(quietDuration.seconds), "The picture should keep its length, got \(quietDuration.seconds)")

    // Stereo microphone: both channels are kept.
    let stereoURL = directory.appendingPathComponent("CameraRecord_stereo.mov")
    let stereoWriter = try CameraOnlyMovieWriter(outputURL: stereoURL, firstFrame: frame, audioChannelCount: 2)
    try await recordTestTake(with: stereoWriter, frame: frame, seconds: 1, audioChannels: 2)
    let stereoFinished = await stereoWriter.finish()
    try expect(stereoFinished, "A stereo take should finish cleanly")
    let stereoTracks = try await AVURLAsset(url: stereoURL).loadTracks(withMediaType: .audio)
    try expect(stereoTracks.count == 1, "A stereo take should have one audio track")
    let stereoFormats = try await stereoTracks[0].load(.formatDescriptions)
    let stereoChannels = stereoFormats.first.flatMap {
        CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame
    }
    try expect(stereoChannels == 2, "A stereo microphone should be recorded in stereo, got \(String(describing: stereoChannels))")

    // Microphones differ in how they deliver sound: wireless headsets run at 24 kHz,
    // and some devices flag their samples as non-interleaved. Both must come out as normal sound.
    let microphoneFormats: [(name: String, sampleRate: Double, nonInterleaved: Bool)] = [
        ("24 kHz", 24_000, false),
        ("non-interleaved", 48_000, true)
    ]
    for microphoneFormat in microphoneFormats {
        let formatURL = directory.appendingPathComponent("CameraRecord_\(microphoneFormat.name).mov")
        let formatWriter = try CameraOnlyMovieWriter(outputURL: formatURL, firstFrame: frame, audioChannelCount: 1)
        try await recordTestTake(
            with: formatWriter,
            frame: frame,
            seconds: 1,
            audioSampleRate: microphoneFormat.sampleRate,
            nonInterleavedAudio: microphoneFormat.nonInterleaved
        )
        let formatFinished = await formatWriter.finish()
        let formatSummary = formatWriter.summary
        try expect(formatFinished, "A take from a \(microphoneFormat.name) microphone should finish cleanly")
        try expect(
            formatSummary.audioBuffersAppendFailed == 0 && formatSummary.audioBuffersRejected == 0,
            "Sound from a \(microphoneFormat.name) microphone should not be refused"
        )
        let formatAsset = AVURLAsset(url: formatURL)
        let formatTracks = try await formatAsset.loadTracks(withMediaType: .audio)
        try expect(formatTracks.count == 1, "A \(microphoneFormat.name) microphone should be recorded")
        let formatRange = try await formatTracks[0].load(.timeRange)
        try expect(
            (0.8...1.1).contains(formatRange.duration.seconds),
            "Sound from a \(microphoneFormat.name) microphone should run about 1 s, got \(formatRange.duration.seconds)"
        )
        let formatLevel = try rootMeanSquare(ofAudioIn: formatAsset, track: formatTracks[0])
        try expect(
            (0.25...0.45).contains(formatLevel),
            "Sound from a \(microphoneFormat.name) microphone should keep its level, got \(formatLevel)"
        )
    }

    // Bars around the picture are trimmed once, so the take keeps the aspect of what the camera shows.
    let pillarboxed = try makeTestFrame(width: 640, height: 360) { x, _ in
        x < 80 || x >= 560 ? testBlack : testGray
    }
    let trimmedURL = directory.appendingPathComponent("CameraRecord_trimmed.mov")
    let trimmedWriter = try CameraOnlyMovieWriter(outputURL: trimmedURL, firstFrame: pillarboxed, audioChannelCount: nil)
    try await recordTestTake(with: trimmedWriter, frame: pillarboxed, seconds: 1, audioChannels: nil)
    let trimmedFinished = await trimmedWriter.finish()
    try expect(trimmedFinished, "A take from a letterboxed camera should finish cleanly")
    let trimmedSummary = trimmedWriter.summary
    try expect(
        (470...480).contains(trimmedSummary.width) && trimmedSummary.width % 2 == 0 && trimmedSummary.height == 360,
        "Side bars should be left out of the take, got \(trimmedSummary.width) x \(trimmedSummary.height)"
    )

    // Nothing recorded: no file is left behind.
    let emptyURL = directory.appendingPathComponent("CameraRecord_empty.mov")
    let emptyWriter = try CameraOnlyMovieWriter(outputURL: emptyURL, firstFrame: frame, audioChannelCount: 1)
    let emptyFinished = await emptyWriter.finish()
    try expect(!emptyFinished, "A take without any frame should not count as recorded")
    try expect(!FileManager.default.fileExists(atPath: emptyURL.path), "A take without any frame should leave no file")
}

@MainActor
func testCameraOnlyMovieWriterKeepsFileWhenAudioMisbehaves() async throws {
    let directory = try makeTestDirectory("CueRecordCameraOnlyWriterAudio")
    defer { try? FileManager.default.removeItem(at: directory) }

    let frame = try makeTestFrame(width: 640, height: 360) { _, _ in testGray }
    let clockStart = CMTime(value: 5_000 * 48_000, timescale: 48_000)
    let outputURL = directory.appendingPathComponent("CameraRecord_audio.mov")
    let writer = try CameraOnlyMovieWriter(outputURL: outputURL, firstFrame: frame, audioChannelCount: 1)

    writer.appendVideo(frame, at: clockStart)
    for index in 0..<20 {
        writer.appendAudio(try makeTestAudioBuffer(startFrame: Int64(index) * 1024, clockStart: clockStart))
    }

    // A buffer from the past must never reach the encoder: one bad append would fail the whole file.
    writer.appendAudio(try makeTestAudioBuffer(startFrame: 2 * 1024, clockStart: clockStart))
    try expect(writer.summary.audioBuffersRejected == 1, "Audio that goes back in time should be refused")

    // The same goes for a microphone that changes format half way through.
    writer.appendAudio(try makeTestAudioBuffer(startFrame: 20 * 1024, sampleRate: 44_100, clockStart: clockStart))
    writer.appendAudio(try makeTestAudioBuffer(startFrame: 21 * 1024, clockStart: clockStart))
    try expect(writer.summary.audioBuffersRejected == 2, "A changed audio format should be refused, and audio should stop there")

    for index in 1..<15 {
        writer.appendVideo(frame, at: CMTimeAdd(clockStart, CMTime(value: CMTimeValue(index), timescale: 30)))
        try await Task.sleep(nanoseconds: 4_000_000)
    }

    let finished = await writer.finish()
    try expect(finished, "The take should still finish after refusing audio")
    try expect(writer.summary.audioBuffersAppendFailed == 0, "No append should have failed")
    let asset = AVURLAsset(url: outputURL)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    try expect(videoTracks.count == 1, "The picture should be intact")
    try expect(audioTracks.count == 1, "The audio recorded so far should be kept")
}
