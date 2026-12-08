//
//  RecordingCaptionScript.swift
//  CueRecord
//
//  The teleprompter script a take was recorded with, kept beside the raw
//  recording so that export captions can use its exact wording later, however
//  the pages are edited afterwards.
//

import Foundation

nonisolated enum RecordingCaptionScript {
    static let fileSuffix = "_script.txt"

    /// The script file belonging to a raw recording, in the same folder.
    static func url(forRecordingAt recordingURL: URL) -> URL {
        let baseName = recordingURL.deletingPathExtension().lastPathComponent
        return recordingURL
            .deletingLastPathComponent()
            .appendingPathComponent(baseName + fileSuffix)
    }

    /// The page being read and the pages after it, which the teleprompter
    /// moves on to during a take.
    static func text(pages: [String], startingAt pageIndex: Int) -> String {
        guard pageIndex >= 0, pageIndex < pages.count else { return "" }
        return pages[pageIndex...]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    @discardableResult
    static func save(_ script: String, forRecordingAt recordingURL: URL) -> URL? {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let scriptURL = url(forRecordingAt: recordingURL)
        do {
            try trimmed.write(to: scriptURL, atomically: true, encoding: .utf8)
            return scriptURL
        } catch {
            print("⚠️  Failed to save the teleprompter script for captions: \(error.localizedDescription)")
            return nil
        }
    }

    /// Finds the script of a recording wherever its raw files currently are:
    /// beside the recording, in the session folder or under `raw_data`.
    static func existingURL(
        forRecordingAt recordingURL: URL,
        sessionDirectory: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let fileName = url(forRecordingAt: recordingURL).lastPathComponent
        let directories = [
            recordingURL.deletingLastPathComponent(),
            sessionDirectory,
            sessionDirectory.appendingPathComponent(RecordingArtifactOrganizer.rawDataDirectoryName, isDirectory: true)
        ]

        for directory in directories {
            let candidate = directory.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
