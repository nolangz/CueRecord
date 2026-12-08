//
//  RecordingCaptionExporter.swift
//  CueRecord
//
//  The captions step of an export: a separate pass over a finished video that
//  burns captions in and saves a matching .srt beside it. Nothing leaves the
//  Mac; timing comes from the bundled speech model run over the video's own
//  audio.
//

import Foundation

nonisolated enum RecordingCaptionOutcome: Equatable, Sendable {
    case captioned(cueCount: Int, subtitleURL: URL, usedScript: Bool)
    case skipped(String)
    case failed(String)
}

nonisolated enum RecordingCaptionExporter {
    /// Adds captions to the video at `videoURL` in place. If anything goes
    /// wrong the video is left exactly as it was.
    ///
    /// - Parameter scriptURL: The teleprompter script the take was read from,
    ///   if there was one. Captions then use its wording wherever the speaker
    ///   followed it.
    @discardableResult
    static func addCaptions(
        toVideoAt videoURL: URL,
        scriptURL: URL?,
        modelDirectory: URL,
        exportSettings: RecordingExportSettings
    ) async -> RecordingCaptionOutcome {
        do {
            let script = scriptURL
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                .map(CaptionText.scriptWords(from:)) ?? []
            // Unless the script has Chinese in it, assume the take is in English.
            guard let speech = try await CaptionSpeechRecognizer.recognize(
                audioIn: videoURL,
                modelDirectory: modelDirectory,
                englishOnly: CaptionEnglishDecoder.applies(to: script)
            ) else {
                return .skipped("the video has no audio")
            }
            guard !speech.words.isEmpty else {
                return .skipped("no speech was recognised")
            }

            var words = CaptionAligner.captionWords(spoken: speech.words, script: script, voice: speech.voice)
            for index in words.indices {
                words[index].start += speech.audioStart
                words[index].end += speech.audioStart
            }

            let geometry = try await CaptionBurnInRenderer.videoGeometry(of: videoURL)
            let cues = CaptionBurnInRenderer.cues(
                for: words,
                videoSize: geometry.size,
                duration: geometry.duration.isFinite ? geometry.duration : nil
            )
            guard !cues.isEmpty else {
                return .skipped("no captions could be made")
            }

            // Render beside nothing the app watches, then swap the finished
            // file in, so a failed pass never leaves a half-written export.
            let fileManager = FileManager.default
            let workDirectory = try fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: videoURL,
                create: true
            )
            defer { try? fileManager.removeItem(at: workDirectory) }

            let captionedURL = workDirectory.appendingPathComponent(videoURL.lastPathComponent)
            try await CaptionBurnInRenderer.burn(
                cues,
                into: videoURL,
                outputURL: captionedURL,
                exportSettings: exportSettings
            )

            // The subtitle file goes first: if it cannot be saved the video
            // has not been touched, and if the swap fails it is taken back.
            let subtitleURL = CaptionSRT.url(forVideoAt: videoURL)
            try CaptionSRT.string(from: cues).write(to: subtitleURL, atomically: true, encoding: .utf8)
            do {
                _ = try fileManager.replaceItemAt(videoURL, withItemAt: captionedURL)
            } catch {
                try? fileManager.removeItem(at: subtitleURL)
                throw error
            }

            let usedScript = words.contains { $0.isFromScript }
            return .captioned(cueCount: cues.count, subtitleURL: subtitleURL, usedScript: usedScript)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
