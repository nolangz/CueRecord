//
//  RecordingCaptionSupport.swift
//  CueRecord
//
//  Where the captions pass meets the rest of the app: the model it shares
//  with the teleprompter, and the script snapshot taken when a take starts.
//

import Foundation

nonisolated extension RecordingCaptionExporter {
    /// Captions a freshly rendered export. `recordingURL` is the raw recording
    /// it was rendered from, which is where the take's script was saved.
    static func addCaptions(
        toRenderedVideoAt videoURL: URL,
        recordingURL: URL,
        sessionDirectory: URL,
        exportSettings: RecordingExportSettings
    ) async {
        guard let modelDirectory = await MainActor.run(body: { try? SherpaOnnxModelLocator.modelDirectory() }) else {
            print("⚠️  Captions skipped: speech model not found")
            return
        }

        let scriptURL = RecordingCaptionScript.existingURL(
            forRecordingAt: recordingURL,
            sessionDirectory: sessionDirectory
        )
        print("💬 Adding captions: \(videoURL.lastPathComponent)\(scriptURL == nil ? "" : " (with teleprompter script)")")

        let outcome = await addCaptions(
            toVideoAt: videoURL,
            scriptURL: scriptURL,
            modelDirectory: modelDirectory,
            exportSettings: exportSettings
        )

        switch outcome {
        case .captioned(let cueCount, let subtitleURL, _):
            print("✅ Captions added: \(cueCount) captions, \(subtitleURL.lastPathComponent)")
        case .skipped(let reason):
            print("ℹ️  Captions skipped: \(reason)")
        case .failed(let reason):
            print("❌ Captions failed, export left without them: \(reason)")
        }
    }
}

extension RecordingController {
    /// Keeps the script the speaker is about to read beside the raw recording.
    /// Call once the recording has started.
    func saveTeleprompterScriptForCaptions(_ script: String) {
        guard recordingState.isRecording else { return }
        RecordingCaptionScript.save(script, forRecordingAt: recordingState.outputURL)
    }
}
