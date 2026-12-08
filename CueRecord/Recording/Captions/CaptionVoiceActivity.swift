//
//  CaptionVoiceActivity.swift
//  CueRecord
//
//  Where the sound is in a recording, and how that turns the speech model's
//  coarse output into word timings for captions.
//

import Foundation

/// The stretches of a recording that contain sound above the noise floor.
nonisolated struct CaptionVoiceActivity: Equatable, Sendable {
    /// Sorted and non-overlapping, in seconds from the start of the audio.
    var intervals: [ClosedRange<Double>]
    var duration: Double

    /// Used when the audio gives no usable quiet/loud contrast (music under
    /// the voice, for example): every moment counts as sound.
    static func everything(duration: Double) -> CaptionVoiceActivity {
        CaptionVoiceActivity(intervals: duration > 0 ? [0...duration] : [], duration: duration)
    }

    /// Index of the first interval that ends after `time`.
    private func firstIndex(endingAfter time: Double) -> Int {
        var low = 0
        var high = intervals.count
        while low < high {
            let middle = (low + high) / 2
            if intervals[middle].upperBound > time {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }

    func voicedDuration(from start: Double, to end: Double) -> Double {
        guard end > start else { return 0 }

        var total = 0.0
        var index = firstIndex(endingAfter: start)
        while index < intervals.count, intervals[index].lowerBound < end {
            total += min(end, intervals[index].upperBound) - max(start, intervals[index].lowerBound)
            index += 1
        }
        return max(0, total)
    }

    /// The moment by which `amount` seconds of sound have gone by after
    /// `start`, never later than `limit`.
    func time(afterVoiced amount: Double, from start: Double, limit: Double) -> Double {
        var remaining = max(0, amount)
        var reached = start
        var index = firstIndex(endingAfter: start)

        while index < intervals.count, intervals[index].lowerBound < limit {
            let lower = max(start, intervals[index].lowerBound)
            let upper = min(limit, intervals[index].upperBound)
            if upper - lower >= remaining {
                return lower + remaining
            }
            remaining -= upper - lower
            reached = upper
            index += 1
        }
        return reached
    }

    /// The moment from which `amount` seconds of sound go by before `end`,
    /// never earlier than `limit`.
    func time(beforeVoiced amount: Double, until end: Double, limit: Double) -> Double {
        var remaining = max(0, amount)
        var reached = end
        var index = min(firstIndex(endingAfter: end), intervals.count - 1)

        while index >= 0, intervals[index].upperBound > limit {
            let lower = max(limit, intervals[index].lowerBound)
            let upper = min(end, intervals[index].upperBound)
            if upper > lower {
                if upper - lower >= remaining {
                    return upper - remaining
                }
                remaining -= upper - lower
                reached = lower
            }
            index -= 1
        }
        return reached
    }

    func interval(containing time: Double) -> ClosedRange<Double>? {
        let index = firstIndex(endingAfter: time)
        if index < intervals.count, intervals[index].lowerBound <= time {
            return intervals[index]
        }
        // `time` may sit exactly on the end of an interval.
        if index > 0, intervals[index - 1].upperBound == time {
            return intervals[index - 1]
        }
        return nil
    }

    /// The last interval that has ended by `time`.
    func lastInterval(endingBy time: Double) -> ClosedRange<Double>? {
        let index = firstIndex(endingAfter: time)
        return index > 0 ? intervals[index - 1] : nil
    }

    /// The last silence that begins after `start` and is over before `end`.
    func lastPause(after start: Double, before end: Double) -> ClosedRange<Double>? {
        // The interval `end` falls in, or else the one before it.
        var index = firstIndex(endingAfter: end)
        if index >= intervals.count || intervals[index].lowerBound >= end {
            index -= 1
        }
        guard index > 0, intervals[index - 1].upperBound > start else { return nil }
        return intervals[index - 1].upperBound...intervals[index].lowerBound
    }

    func isVoiced(at time: Double) -> Bool {
        interval(containing: time) != nil
    }
}

/// Finds the voiced stretches of 16 kHz mono audio from its loudness alone.
/// Audio can be appended in pieces of any size.
nonisolated struct CaptionVoiceActivityDetector: Sendable {
    static let sampleRate = 16_000.0
    private static let frameSampleCount = 160
    private static let frameDuration = Double(frameSampleCount) / sampleRate

    /// Mean square of each 10 ms frame.
    private var frameEnergies: [Float] = []
    private var partialEnergy: Float = 0
    private var partialCount = 0

    var duration: Double {
        (Double(frameEnergies.count) * Double(Self.frameSampleCount) + Double(partialCount)) / Self.sampleRate
    }

    mutating func append(_ samples: [Float]) {
        for sample in samples {
            partialEnergy += sample * sample
            partialCount += 1
            if partialCount == Self.frameSampleCount {
                frameEnergies.append(partialEnergy / Float(Self.frameSampleCount))
                partialEnergy = 0
                partialCount = 0
            }
        }
    }

    func activity() -> CaptionVoiceActivity {
        let duration = duration
        let frameCount = frameEnergies.count
        guard frameCount > 0 else {
            return CaptionVoiceActivity(intervals: [], duration: duration)
        }

        // Loudness over a 30 ms window, in decibels.
        var levels = [Float](repeating: -100, count: frameCount)
        for index in 0..<frameCount {
            let lower = max(0, index - 1)
            let upper = min(frameCount - 1, index + 1)
            var sum: Float = 0
            for neighbour in lower...upper {
                sum += frameEnergies[neighbour]
            }
            levels[index] = 10 * log10(max(sum / Float(upper - lower + 1), 1e-10))
        }

        let sorted = levels.sorted()
        let noise = max(-80, sorted[Int(Double(frameCount - 1) * 0.05)])
        let loud = sorted[Int(Double(frameCount - 1) * 0.99)]
        guard loud - noise >= 15 else {
            return .everything(duration: duration)
        }
        let threshold = max(noise + 10, loud - 35)

        // Runs of frames above the threshold, as [start, end) frame indices.
        var runs: [(start: Int, end: Int)] = []
        var runStart: Int?
        for index in 0..<frameCount {
            if levels[index] > threshold {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                runs.append((start, index))
                runStart = nil
            }
        }
        if let start = runStart {
            runs.append((start, frameCount))
        }

        // Bridge the short gaps inside a phrase, then drop clicks.
        let bridgedGapFrames = 25
        let shortestRunFrames = 8
        var merged: [(start: Int, end: Int)] = []
        for run in runs {
            if let last = merged.last, run.start - last.end < bridgedGapFrames {
                merged[merged.count - 1].end = run.end
            } else {
                merged.append(run)
            }
        }

        let intervals = merged
            .filter { $0.end - $0.start >= shortestRunFrames }
            .map { run -> ClosedRange<Double> in
                let start = max(0, Double(run.start) * Self.frameDuration - 0.03)
                let end = min(duration, Double(run.end) * Self.frameDuration + 0.04)
                return start...max(start, end)
            }

        return CaptionVoiceActivity(intervals: intervals, duration: duration)
    }
}

/// Turns the speech model's output into timed word pieces.
///
/// The bundled streaming model gives no timestamps. It decodes the audio in
/// blocks of 0.6 s and reports each piece once the block in which the piece
/// was finished has been decoded, so the amount of audio fed in when a piece
/// first appears places it to within a block. The sound inside that block
/// then narrows it down.
nonisolated enum CaptionSpeechTiming {
    static let blockDuration = 0.6
    /// Audio the model wants beyond the end of a block before it decodes it.
    static let decodeDelay = 0.03

    nonisolated struct Emission: Equatable, Sendable {
        var text: String
        /// Seconds of audio the model had been given when the piece appeared.
        var fedDuration: Double
    }

    private nonisolated struct Block {
        var start: Double
        var end: Double
        var texts: [String]
    }

    static func pieces(from emissions: [Emission], voice: CaptionVoiceActivity) -> [CaptionSpokenPiece] {
        var blocks: [Block] = []
        for emission in emissions {
            let end = max(0, min(voice.duration, emission.fedDuration - decodeDelay))
            let start = max(0, end - blockDuration)
            if let last = blocks.last, abs(last.end - end) < 0.005 {
                blocks[blocks.count - 1].texts.append(emission.text)
            } else {
                blocks.append(Block(start: start, end: end, texts: [emission.text]))
            }
        }

        // A block with no sound in it cannot have finished a word: the model
        // reported the last pieces of the phrase before it one block late.
        var index = 0
        while index < blocks.count {
            let block = blocks[index]
            if voice.voicedDuration(from: block.start, to: block.end) < 0.02 {
                let earlierEnd = block.start
                let earlierStart = max(0, earlierEnd - blockDuration)
                if voice.voicedDuration(from: earlierStart, to: earlierEnd) >= 0.02 {
                    if index > 0, abs(blocks[index - 1].end - earlierEnd) < 0.05 {
                        blocks[index - 1].texts += block.texts
                        blocks.remove(at: index)
                        continue
                    }
                    blocks[index].start = earlierStart
                    blocks[index].end = earlierEnd
                }
            }
            index += 1
        }

        var pieces: [CaptionSpokenPiece] = []
        var previousEnd = 0.0
        for block in blocks {
            for (text, end) in zip(block.texts, pieceEnds(in: block, voice: voice)) {
                previousEnd = max(previousEnd, end)
                pieces.append(CaptionSpokenPiece(text: text, end: previousEnd))
            }
        }
        return pieces
    }

    /// Shares the sound in a block between the pieces finished in it.
    private static func pieceEnds(in block: Block, voice: CaptionVoiceActivity) -> [Double] {
        let units = block.texts.map(pieceUnits)
        let voiced = voice.voicedDuration(from: block.start, to: block.end)

        guard voiced >= 0.02 else {
            let step = (block.end - block.start) / Double(block.texts.count)
            return block.texts.indices.map { block.start + step * Double($0 + 1) }
        }

        // If speech was already under way when the block began, part of the
        // first piece lies in the block before; if it carries on past the end,
        // the start of the next piece lies in this one.
        let startsInside = !voice.isVoiced(at: block.start - 0.01)
        let endsInside = !voice.isVoiced(at: block.end + 0.01)
        let meanUnits = units.reduce(0, +) / Double(units.count)
        var shares = units
        if !startsInside {
            shares[0] *= 0.5
        }
        let total = shares.reduce(0, +) + (endsInside ? 0 : meanUnits * 0.5)

        var ends: [Double] = []
        var used = 0.0
        for share in shares {
            used += share
            ends.append(voice.time(afterVoiced: voiced * used / total, from: block.start, limit: block.end))
        }
        return ends
    }

    private static func pieceUnits(_ text: String) -> Double {
        var units = 0.0
        for character in text {
            guard let scalar = character.unicodeScalars.first else { continue }
            if scalar.isCJK {
                units += 3
            } else if character.isLetter || character.isNumber {
                units += 1
            }
        }
        return max(1, units)
    }
}

nonisolated enum CaptionTiming {
    /// The model sometimes reports the last word of a clause a moment late,
    /// by which time the speaker has paused and begun the next one. Where the
    /// script's punctuation shows this has happened, the word is put back
    /// before the pause, which is where the clause ended.
    static func closeClausesBeforePauses(in words: inout [CaptionWord], voice: CaptionVoiceActivity) {
        guard words.count > 2 else { return }

        for index in 1..<(words.count - 1) where words[index].endsClause && !words[index - 1].endsClause {
            let previousEnd = words[index - 1].end
            guard let interval = voice.interval(containing: words[index].end),
                  // Timed within one decoding block of the pause…
                  words[index].end - interval.lowerBound <= CaptionSpeechTiming.blockDuration,
                  // …with the rest of its clause on the far side of it…
                  let earlier = voice.lastInterval(endingBy: interval.lowerBound),
                  previousEnd >= earlier.lowerBound, previousEnd <= earlier.upperBound,
                  // …and the next clause already under way on this side.
                  words[index + 1].end <= interval.upperBound
            else { continue }

            // Leave the word a little time of its own at the end of the sound.
            let wanted = 0.035 * CaptionText.speechUnits(forText: words[index].text)
            let previousStart = index > 1 ? max(words[index - 2].end, earlier.lowerBound) : earlier.lowerBound
            words[index - 1].end = min(previousEnd, max((previousStart + previousEnd) / 2, earlier.upperBound - wanted))
            words[index].end = earlier.upperBound
        }
    }

    /// Gives every word a start. A word begins where the one before it ended,
    /// but never in the silence before the phrase it belongs to, and never
    /// implausibly long before its own end.
    static func assignStarts(to words: inout [CaptionWord], voice: CaptionVoiceActivity) {
        var previousEnd = 0.0

        for index in words.indices {
            var end = max(words[index].end, previousEnd)
            var start = previousEnd

            if let interval = voice.interval(containing: end) {
                start = max(start, interval.lowerBound)
            } else if let interval = voice.lastInterval(endingBy: end), end - interval.upperBound < 0.7 {
                // The estimate landed just after the phrase; pull it back in.
                end = max(previousEnd, interval.upperBound)
                start = max(start, min(end, interval.lowerBound))
            }

            let longest = 0.3 + 0.12 * CaptionText.speechUnits(forText: words[index].text)
            start = min(end, max(start, end - longest))

            words[index].start = start
            words[index].end = end
            previousEnd = end
        }
    }
}
