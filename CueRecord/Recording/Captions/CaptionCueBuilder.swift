//
//  CaptionCueBuilder.swift
//  CueRecord
//
//  Groups timed words into captions of at most two lines, and writes them out
//  as SubRip (.srt).
//

import CoreGraphics
import Foundation

/// One caption: up to two lines shown from `start` to `end` (seconds).
nonisolated struct CaptionCue: Equatable, Sendable {
    var start: Double
    var end: Double
    var lines: [String]
}

/// Sizes of the burned-in caption for a given video, in pixels.
nonisolated struct CaptionStyle: Equatable, Sendable {
    var fontSize: Double
    var maxLineWidth: Double
    var lineSpacing: Double
    var horizontalPadding: Double
    var verticalPadding: Double
    var cornerRadius: Double
    var bottomMargin: Double
    /// Widest the whole box may be before it is scaled down to fit.
    var maxBoxWidth: Double
    var boxOpacity = 0.62

    init(videoSize: CGSize) {
        let width = Double(videoSize.width)
        let height = Double(videoSize.height)
        let fontSize = max(12, (min(width, height) * 0.044).rounded())

        self.fontSize = fontSize
        lineSpacing = (fontSize * 0.18).rounded()
        horizontalPadding = (fontSize * 0.6).rounded()
        verticalPadding = (fontSize * 0.32).rounded()
        cornerRadius = (fontSize * 0.3).rounded()
        bottomMargin = (height * 0.05).rounded()
        maxBoxWidth = (width * 0.94).rounded()
        // About 42 Latin characters or 21 Chinese ones per line, less on
        // narrow videos.
        maxLineWidth = max(fontSize * 4, min(width * 0.86 - 2 * horizontalPadding, fontSize * 21))
    }
}

nonisolated struct CaptionCueBuilder {
    var maxLineWidth: Double
    /// Width of a piece of text at the caption's font size.
    var measure: (String) -> Double
    /// A silence this long always starts a new caption.
    var pauseBreak = 0.7
    var maxDuration = 7.0
    var minDuration = 1.0
    /// How long a caption stays up after its last word.
    var hold = 0.35
    var minGap = 1.0 / 30.0
    /// Captions never run past the end of the video.
    var mediaDuration: Double?

    func cues(from words: [CaptionWord]) -> [CaptionCue] {
        var widths: [String: Double] = [:]
        let spaceWidth = measure(" ")
        let items: [Item] = words.compactMap { word in
            guard !word.text.isEmpty else { return nil }
            let width: Double
            if let cached = widths[word.text] {
                width = cached
            } else {
                width = measure(word.text)
                widths[word.text] = width
            }
            return Item(word: word, width: width)
        }
        let layout = Layout(maxLineWidth: maxLineWidth, spaceWidth: spaceWidth)

        // A phrase runs until a pause or the end of a sentence of some length.
        // Each phrase is then divided into as few captions as will hold it.
        var groups: [[Item]] = []
        var phrase: [Item] = []
        for item in items {
            if let last = phrase.last,
               item.word.start - last.word.end >= pauseBreak
                || (last.word.endsSentence && isSubstantial(phrase, layout: layout)) {
                groups += captions(for: phrase, layout: layout)
                phrase = []
            }
            phrase.append(item)
        }
        groups += captions(for: phrase, layout: layout)

        var cues: [CaptionCue] = []
        for (index, group) in groups.enumerated() {
            guard let first = group.first, let last = group.last else { continue }

            var limit = mediaDuration ?? .greatestFiniteMagnitude
            if index + 1 < groups.count, let next = groups[index + 1].first {
                limit = min(limit, next.word.start - minGap)
            }

            let start = max(first.word.start, cues.last.map { $0.end + minGap } ?? 0)
            var end = last.word.end + hold
            if limit - end < 0.4 {
                // Run on to the next caption rather than blink off for a moment.
                end = limit
            }
            end = min(max(end, start + minDuration), limit)
            guard end > start else { continue }

            cues.append(CaptionCue(
                start: start,
                end: end,
                lines: layout.lines(for: group) ?? [layout.text(group[...])]
            ))
        }
        return cues
    }

    private func isSubstantial(_ items: [Item], layout: Layout) -> Bool {
        guard let first = items.first, let last = items.last else { return false }
        return layout.width(items[...]) >= maxLineWidth * 0.5 || last.word.end - first.word.start >= 1.2
    }

    /// Divides a phrase that is too long for one caption into several: few,
    /// evenly filled, and ending at commas and script line breaks where the
    /// phrase has them, so that no caption is left with a stray word.
    private func captions(for phrase: [Item], layout: Layout) -> [[Item]] {
        guard !phrase.isEmpty else { return [] }
        guard layout.lines(for: phrase) == nil || duration(of: phrase[...]) > maxDuration else {
            return [phrase]
        }

        let count = phrase.count
        let capacity = maxLineWidth * 2
        var bestCost = [Double](repeating: .infinity, count: count + 1)
        var bestStart = [Int](repeating: 0, count: count + 1)
        bestCost[0] = 0

        for end in 1...count {
            var start = end - 1
            while start >= 0 {
                let candidate = phrase[start..<end]
                // A single word always gets a caption, however long it is.
                let fits = candidate.count == 1
                    || (layout.lines(for: Array(candidate)) != nil && duration(of: candidate) <= maxDuration)
                guard fits else { break }

                // Every caption costs something, a half-empty one more. A
                // caption that stops in the middle of a clause costs as much
                // as an extra caption would, and one that would only flash by
                // costs more still.
                let shortfall = max(0, 1 - layout.width(candidate) / capacity)
                var cost = bestCost[start] + 1 + shortfall * shortfall
                if end < count {
                    if !phrase[end - 1].word.endsClause {
                        cost += 1
                    }
                    let shown = duration(of: candidate)
                    if shown < minDuration {
                        cost += 2 * (1 - shown / minDuration)
                    }
                }
                if cost < bestCost[end] {
                    bestCost[end] = cost
                    bestStart[end] = start
                }
                start -= 1
            }
        }

        var captions: [[Item]] = []
        var end = count
        while end > 0 {
            let start = bestStart[end]
            captions.append(Array(phrase[start..<end]))
            end = start
        }
        return captions.reversed()
    }

    private func duration(of items: ArraySlice<Item>) -> Double {
        guard let first = items.first, let last = items.last else { return 0 }
        return last.word.end - first.word.start
    }

    private nonisolated struct Item {
        var word: CaptionWord
        var width: Double
    }

    private nonisolated struct Layout {
        var maxLineWidth: Double
        var spaceWidth: Double

        /// Chinese is written without spaces, and its full-width punctuation
        /// already carries the gap that a space would add.
        private func needsSpace(between left: Item, and right: Item) -> Bool {
            if left.word.isCJK && right.word.isCJK {
                return false
            }
            if let last = left.word.text.unicodeScalars.last, CaptionText.isWidePunctuation(last) {
                return false
            }
            if let first = right.word.text.unicodeScalars.first, CaptionText.isWidePunctuation(first) {
                return false
            }
            return true
        }

        func text(_ items: ArraySlice<Item>) -> String {
            var text = ""
            var previous: Item?
            for item in items {
                if let previous, needsSpace(between: previous, and: item) {
                    text += " "
                }
                text += item.word.text
                previous = item
            }
            return text
        }

        func width(_ items: ArraySlice<Item>) -> Double {
            var width = 0.0
            var previous: Item?
            for item in items {
                if let previous, needsSpace(between: previous, and: item) {
                    width += spaceWidth
                }
                width += item.width
                previous = item
            }
            return width
        }

        /// One line if the words fit, otherwise the most even two-line split,
        /// preferring to break after a comma. Nil if two lines are not enough.
        func lines(for items: [Item]) -> [String]? {
            guard items.count > 1, width(items[...]) > maxLineWidth else {
                return items.isEmpty ? nil : [text(items[...])]
            }

            var best: (split: Int, cost: Double)?
            for split in 1..<items.count {
                let first = width(items[..<split])
                let second = width(items[split...])
                guard first <= maxLineWidth, second <= maxLineWidth else { continue }

                var cost = abs(first - second)
                if items[split - 1].word.endsClause {
                    cost -= maxLineWidth * 0.2
                }
                if best == nil || cost < (best?.cost ?? .infinity) {
                    best = (split, cost)
                }
            }

            guard let best else { return nil }
            return [text(items[..<best.split]), text(items[best.split...])]
        }
    }
}

nonisolated enum CaptionSRT {
    /// The subtitle file that belongs to a video: same folder, same name.
    static func url(forVideoAt videoURL: URL) -> URL {
        videoURL.deletingPathExtension().appendingPathExtension("srt")
    }

    static func string(from cues: [CaptionCue]) -> String {
        var output = ""
        for (index, cue) in cues.enumerated() {
            output += "\(index + 1)\n"
            output += "\(timestamp(cue.start)) --> \(timestamp(cue.end))\n"
            output += cue.lines.joined(separator: "\n")
            output += "\n\n"
        }
        return output
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int((seconds * 1000).rounded()))
        let milliseconds = total % 1000
        let wholeSeconds = total / 1000
        return String(
            format: "%02d:%02d:%02d,%03d",
            wholeSeconds / 3600,
            wholeSeconds / 60 % 60,
            wholeSeconds % 60,
            milliseconds
        )
    }
}
