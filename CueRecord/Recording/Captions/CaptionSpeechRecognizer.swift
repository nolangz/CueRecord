//
//  CaptionSpeechRecognizer.swift
//  CueRecord
//
//  Runs the bundled sherpa-onnx model over the audio of a finished video, on
//  the Mac, and returns the words it heard with their timing.
//

import AVFoundation
import Foundation

nonisolated struct CaptionSpeech: Sendable {
    var words: [CaptionSpokenWord]
    var voice: CaptionVoiceActivity
    /// Where the audio begins on the video's timeline. Word and voice times
    /// are measured from this point.
    var audioStart: Double
}

nonisolated enum CaptionSpeechRecognizerError: LocalizedError {
    case recognizerUnavailable
    case audioUnreadable(String)

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable:
            return "The speech model could not be loaded"
        case .audioUnreadable(let reason):
            return "The audio could not be read: \(reason)"
        }
    }
}

nonisolated enum CaptionSpeechRecognizer {
    private static let sampleRate = 16_000
    /// Audio is handed to the model in steps this small so that the moment a
    /// word piece appears can be read off to within 10 ms.
    private static let feedSampleCount = 160
    /// Silence added after the audio so the model finishes its last words.
    private static let tailPaddingSeconds = 0.8

    /// Returns nil if the video has no audio track.
    ///
    /// - Parameter englishOnly: Limit the bilingual model to English words.
    static func recognize(
        audioIn videoURL: URL,
        modelDirectory: URL,
        englishOnly: Bool = false
    ) async throws -> CaptionSpeech? {
        let asset = AVURLAsset(url: videoURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return nil }
        return try transcribe(
            asset: asset,
            audioTracks: audioTracks,
            modelDirectory: modelDirectory,
            englishOnly: englishOnly
        )
    }

    private static func transcribe(
        asset: AVAsset,
        audioTracks: [AVAssetTrack],
        modelDirectory: URL,
        englishOnly: Bool
    ) throws -> CaptionSpeech {
        let reader = try AVAssetReader(asset: asset)
        // Decode only: the sample rate and channels are left as they are and
        // converted below (see CaptionAudioResampler for why).
        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw CaptionSpeechRecognizerError.audioUnreadable("unsupported audio track")
        }
        reader.add(output)

        var decoderURL = modelDirectory.appendingPathComponent("decoder.int8.onnx")
        var temporaryDecoderURL: URL?
        defer { temporaryDecoderURL.map { try? FileManager.default.removeItem(at: $0) } }
        if englishOnly {
            decoderURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cuerecord-english-decoder-\(UUID().uuidString).onnx")
            temporaryDecoderURL = decoderURL
            try CaptionEnglishDecoder.write(from: modelDirectory, to: decoderURL)
        }

        guard let session = Session(modelDirectory: modelDirectory, decoderURL: decoderURL) else {
            throw CaptionSpeechRecognizerError.recognizerUnavailable
        }

        guard reader.startReading() else {
            throw CaptionSpeechRecognizerError.audioUnreadable(reader.error?.localizedDescription ?? "reader failed to start")
        }

        var detector = CaptionVoiceActivityDetector()
        var resampler: CaptionAudioResampler?
        var audioStart: Double?
        var pending: [Float] = []

        func recognize(_ samples: [Float]) {
            detector.append(samples)
            pending += samples
            let usable = pending.count - pending.count % feedSampleCount
            if usable > 0 {
                session.feed(pending[..<usable])
                pending.removeFirst(usable)
            }
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
                  let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee
            else { continue }

            if audioStart == nil {
                let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                audioStart = time.isNumeric ? max(0, time.seconds) : 0
            }

            let byteCount = CMBlockBufferGetDataLength(blockBuffer)
            var samples = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
            guard !samples.isEmpty else { continue }
            let status = samples.withUnsafeMutableBytes { bytes -> OSStatus in
                guard let baseAddress = bytes.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: bytes.count,
                    destination: baseAddress
                )
            }
            guard status == kCMBlockBufferNoErr else { continue }

            // Mix the channels down to one, then bring it to the model's rate.
            let channelCount = max(1, Int(format.mChannelsPerFrame))
            var mono = [Float](repeating: 0, count: samples.count / channelCount)
            for frame in mono.indices {
                var sum: Float = 0
                for channel in 0..<channelCount {
                    sum += samples[frame * channelCount + channel]
                }
                mono[frame] = sum / Float(channelCount)
            }

            if resampler == nil {
                resampler = CaptionAudioResampler(inputRate: format.mSampleRate, outputRate: Double(sampleRate))
            }
            if let converted = resampler?.process(mono) {
                recognize(converted)
            }
        }

        guard reader.status == .completed else {
            throw CaptionSpeechRecognizerError.audioUnreadable(reader.error?.localizedDescription ?? "reading stopped early")
        }

        if let remainder = resampler?.finish() {
            recognize(remainder)
        }
        if !pending.isEmpty {
            session.feed(pending[...])
        }
        session.finish(paddingSampleCount: Int(tailPaddingSeconds * Double(sampleRate)))

        let voice = detector.activity()
        let pieces = CaptionSpeechTiming.pieces(from: session.emissions, voice: voice)
        return CaptionSpeech(
            words: CaptionText.spokenWords(from: pieces),
            voice: voice,
            audioStart: audioStart ?? 0
        )
    }

    /// One pass of the streaming recogniser, driven through the C API so it
    /// can run off the main actor.
    private nonisolated final class Session {
        private let recognizer: OpaquePointer
        private let stream: OpaquePointer
        private var fedSampleCount = 0
        /// Pieces already collected from the utterance in progress.
        private var utterancePieceCount = 0
        private(set) var emissions: [CaptionSpeechTiming.Emission] = []

        init?(modelDirectory: URL, decoderURL: URL) {
            // The C API copies the configuration, so the strings only have to
            // outlive the call that creates the recogniser.
            var strings: [UnsafeMutablePointer<CChar>] = []
            defer { strings.forEach { free($0) } }
            func cString(_ value: String) -> UnsafePointer<CChar>? {
                guard let pointer = strdup(value) else { return nil }
                strings.append(pointer)
                return UnsafePointer(pointer)
            }

            var config = SherpaOnnxOnlineRecognizerConfig()
            config.feat_config.sample_rate = Int32(CaptionSpeechRecognizer.sampleRate)
            config.feat_config.feature_dim = 80
            config.model_config.tokens = cString(modelDirectory.appendingPathComponent("tokens.txt").path)
            config.model_config.paraformer.encoder = cString(modelDirectory.appendingPathComponent("encoder.int8.onnx").path)
            config.model_config.paraformer.decoder = cString(decoderURL.path)
            config.model_config.num_threads = 2
            config.model_config.provider = cString("cpu")
            config.model_config.debug = 0
            config.model_config.model_type = cString("paraformer")
            config.model_config.modeling_unit = cString("cjkchar")
            config.decoding_method = cString("greedy_search")
            config.max_active_paths = 4
            // Start a new utterance at a pause, as live tracking does, but
            // never in mid-sentence: a forced restart loses a word each time.
            config.enable_endpoint = 1
            config.rule1_min_trailing_silence = 2.4
            config.rule2_min_trailing_silence = 1.2
            config.rule3_min_utterance_length = 1_000_000
            config.hotwords_score = 1.5

            guard let recognizer = SherpaOnnxCreateOnlineRecognizer(&config) else { return nil }
            guard let stream = SherpaOnnxCreateOnlineStream(recognizer) else {
                SherpaOnnxDestroyOnlineRecognizer(recognizer)
                return nil
            }
            self.recognizer = recognizer
            self.stream = stream
        }

        deinit {
            SherpaOnnxDestroyOnlineStream(stream)
            SherpaOnnxDestroyOnlineRecognizer(recognizer)
        }

        func feed(_ samples: ArraySlice<Float>) {
            samples.withUnsafeBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let count = min(CaptionSpeechRecognizer.feedSampleCount, buffer.count - offset)
                    SherpaOnnxOnlineStreamAcceptWaveform(
                        stream,
                        Int32(CaptionSpeechRecognizer.sampleRate),
                        baseAddress + offset,
                        Int32(count)
                    )
                    offset += count
                    fedSampleCount += count
                    decodeAvailable()
                }
            }
        }

        func finish(paddingSampleCount: Int) {
            feed([Float](repeating: 0, count: paddingSampleCount)[...])
            SherpaOnnxOnlineStreamInputFinished(stream)
            decodeAvailable()
        }

        private func decodeAvailable() {
            var didDecode = false
            while SherpaOnnxIsOnlineStreamReady(recognizer, stream) != 0 {
                SherpaOnnxDecodeOnlineStream(recognizer, stream)
                didDecode = true
            }
            guard didDecode else { return }

            let fedDuration = Double(fedSampleCount) / Double(CaptionSpeechRecognizer.sampleRate)
            if let result = SherpaOnnxGetOnlineStreamResult(recognizer, stream) {
                let pieceCount = Int(result.pointee.count)
                if pieceCount > utterancePieceCount, let pieces = result.pointee.tokens_arr {
                    for index in utterancePieceCount..<pieceCount {
                        guard let piece = pieces[index] else { continue }
                        emissions.append(CaptionSpeechTiming.Emission(
                            text: String(cString: piece),
                            fedDuration: fedDuration
                        ))
                    }
                }
                utterancePieceCount = pieceCount
                SherpaOnnxDestroyOnlineRecognizerResult(result)
            }

            if SherpaOnnxOnlineStreamIsEndpoint(recognizer, stream) != 0 {
                SherpaOnnxOnlineStreamReset(recognizer, stream)
                utterancePieceCount = 0
            }
        }
    }
}
