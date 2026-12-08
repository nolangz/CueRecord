@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Foundation

/// Result of a finished camera only take.
nonisolated struct CameraOnlyRecordingResult: Sendable {
    let outputURL: URL
    let isComplete: Bool
    let summary: CameraOnlyRecordingSummary
}

/// Records the "None" capture source: frames from the shared `CameraManager` plus the selected
/// microphone, written into one movie by `CameraOnlyMovieWriter`.
///
/// Nothing here touches ScreenCaptureKit, so a take needs Camera and Microphone permission only.
@MainActor
final class CameraOnlyRecorder {
    private let cameraManager: CameraManager
    private var movieWriter: CameraOnlyMovieWriter?
    private var microphone: CameraOnlyMicrophoneCapture?

    init(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
    }

    var outputDimensions: (width: Int, height: Int)? {
        movieWriter.map { ($0.summary.width, $0.summary.height) }
    }

    /// Starts writing. The camera must already be running, so the picture size is known up front
    /// and a broken setup fails here instead of in the middle of a take.
    func start(outputURL: URL, microphoneEnabled: Bool, microphoneDeviceID: String?) async throws {
        guard movieWriter == nil else {
            throw RecordingError.invalidState
        }
        guard cameraManager.isCapturing else {
            throw CameraOnlyRecordingError.cameraNotRunning
        }

        var microphone: CameraOnlyMicrophoneCapture?
        if microphoneEnabled {
            let capture = CameraOnlyMicrophoneCapture()
            try await capture.start(deviceID: microphoneDeviceID) { [weak self] sampleBuffer in
                self?.movieWriter?.appendAudio(sampleBuffer)
            }
            microphone = capture
        }

        do {
            // Read the frame after the microphone is up: the camera has had longer to settle.
            guard cameraManager.isCapturing, let firstFrame = cameraManager.getCurrentFrame() else {
                throw CameraOnlyRecordingError.cameraNotRunning
            }

            movieWriter = try CameraOnlyMovieWriter(
                outputURL: outputURL,
                firstFrame: firstFrame,
                audioChannelCount: microphone?.channelCount
            )
        } catch {
            microphone?.stop()
            throw error
        }

        self.microphone = microphone
        cameraManager.setRecordingFrameHandler { [weak self] frame in
            self?.appendCameraFrame(frame)
        }
    }

    func stop() async -> CameraOnlyRecordingResult? {
        guard let movieWriter else { return nil }

        cameraManager.setRecordingFrameHandler(nil)
        microphone?.stop()

        let isComplete = await movieWriter.finish()
        let result = CameraOnlyRecordingResult(
            outputURL: movieWriter.outputURL,
            isComplete: isComplete,
            summary: movieWriter.summary
        )

        self.movieWriter = nil
        microphone = nil
        return result
    }

    func cancel() {
        if movieWriter != nil {
            cameraManager.setRecordingFrameHandler(nil)
        }
        microphone?.stop()
        movieWriter?.cancel()
        movieWriter = nil
        microphone = nil
    }

    private func appendCameraFrame(_ frame: CameraFrameSample) {
        movieWriter?.appendVideo(frame.pixelBuffer, at: recordingTime(forCameraTime: frame.timestamp))
    }

    /// With a microphone, its capture clock is the time base of the take and camera times are converted
    /// to it, as a single capture session with both devices would do. Audio buffers then go to the file
    /// with their own timestamps, so the sound stays gapless and cannot drift against the picture.
    private func recordingTime(forCameraTime timestamp: CMTime) -> CMTime {
        guard let audioClock = microphone?.synchronizationClock else { return timestamp }

        let cameraClock = cameraManager.synchronizationClock ?? CMClockGetHostTimeClock()
        return CMSyncConvertTime(timestamp, from: cameraClock, to: audioClock)
    }
}

/// Audio only capture session for the camera only recorder.
@MainActor
final class CameraOnlyMicrophoneCapture {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let sampleQueue = DispatchQueue(label: "cuerecord.cameraOnly.microphone", qos: .userInitiated)
    private var forwarder: MicrophoneSampleForwarder?

    /// Channels written to the movie: the microphone's own layout, capped at stereo.
    private(set) var channelCount = 1

    /// Clock the audio buffer timestamps are measured against.
    var synchronizationClock: CMClock? {
        session.synchronizationClock
    }

    /// - Parameter deviceID: `AVCaptureDevice.uniqueID` of the microphone, or nil for the system default.
    func start(deviceID: String?, handler: @escaping @MainActor (CMSampleBuffer) -> Void) async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw CameraOnlyRecordingError.microphonePermissionDenied
        }
        guard let device = deviceID.flatMap({ AVCaptureDevice(uniqueID: $0) })
                ?? AVCaptureDevice.default(for: .audio) else {
            throw CameraOnlyRecordingError.microphoneNotFound
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            print("❌ Camera only recording: microphone input failed: \(error.localizedDescription)")
            throw CameraOnlyRecordingError.microphoneSetupFailed
        }

        let format = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee
        let deviceChannels = Int(format?.mChannelsPerFrame ?? 1)
        channelCount = min(2, max(1, deviceChannels))

        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw CameraOnlyRecordingError.microphoneSetupFailed
        }
        session.addInput(input)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CameraOnlyRecordingError.microphoneSetupFailed
        }
        if deviceChannels > 2 {
            // Mono and stereo microphones are recorded in their own format. Interfaces with more
            // inputs are folded down to stereo here, which is the most the movie's audio track takes.
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format?.mSampleRate ?? 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        }
        let forwarder = MicrophoneSampleForwarder(handler: handler)
        output.setSampleBufferDelegate(forwarder, queue: sampleQueue)
        session.addOutput(output)
        session.commitConfiguration()
        self.forwarder = forwarder

        // startRunning blocks until the device is up, so keep it off the main thread.
        let session = self.session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                session.startRunning()
                continuation.resume()
            }
        }

        guard session.isRunning else {
            stop()
            throw CameraOnlyRecordingError.microphoneSetupFailed
        }

        print("🎤 Camera only recording: microphone started: \(device.localizedName), \(channelCount) ch")
    }

    func stop() {
        output.setSampleBufferDelegate(nil, queue: nil)
        forwarder = nil

        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }
}

private nonisolated final class MicrophoneSampleForwarder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let handler: @MainActor (CMSampleBuffer) -> Void

    init(handler: @escaping @MainActor (CMSampleBuffer) -> Void) {
        self.handler = handler
        super.init()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let handler = self.handler
        // The buffer is handed over once and not touched here again.
        nonisolated(unsafe) let sampleBuffer = sampleBuffer
        // The main queue runs these in the order they were captured.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handler(sampleBuffer)
            }
        }
    }
}
