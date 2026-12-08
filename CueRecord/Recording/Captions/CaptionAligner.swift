//
//  CaptionAligner.swift
//  CueRecord
//
//  Lines the words heard in a recording up against the teleprompter script, so
//  captions can use the script's wording where the speaker read it and the
//  recognised words where they did not.
//

import Foundation

nonisolated enum CaptionAligner {
    /// One step of the alignment: a script word, a spoken word, or both.
    nonisolated struct Column: Equatable, Sendable {
        nonisolated enum Match: Equatable, Sendable {
            case none
            case similar
            case exact
        }

        var script: Int?
        var spoken: Int?
        var match = Match.none

        var isMatch: Bool { match != .none }
    }

    /// Longer recordings are aligned in overlapping stretches of this many
    /// spoken words, to keep the working memory bounded.
    static let spokenWindow = 2_400
    static let spokenCommit = 1_600
    static let scriptWindow = 12_000

    /// Caption words for a recording. With an empty script these are simply
    /// the recognised words.
    static func captionWords(
        spoken: [CaptionSpokenWord],
        script: [CaptionScriptWord],
        voice: CaptionVoiceActivity
    ) -> [CaptionWord] {
        guard !spoken.isEmpty else { return [] }

        var words: [CaptionWord]
        if script.isEmpty {
            words = spoken.map(captionWord(forSpoken:))
        } else {
            let columns = alignmentColumns(spoken: spoken, script: script)
            words = Resolver(columns: columns, spoken: spoken, script: script, voice: voice).captionWords()
        }

        CaptionTiming.closeClausesBeforePauses(in: &words, voice: voice)
        CaptionTiming.assignStarts(to: &words, voice: voice)
        return words
    }

    fileprivate static func captionWord(forSpoken word: CaptionSpokenWord) -> CaptionWord {
        CaptionWord(text: word.text, isCJK: word.isCJK, start: word.end, end: word.end)
    }

    fileprivate static func captionWord(forScript word: CaptionScriptWord, end: Double) -> CaptionWord {
        CaptionWord(
            text: word.text,
            isCJK: word.isCJK,
            start: end,
            end: end,
            endsSentence: word.endsSentence,
            endsClause: word.endsClause,
            isFromScript: true
        )
    }

    // MARK: - Alignment

    /// Aligns every spoken word against the script. Script words before the
    /// first and after the last spoken word cost nothing, so a recording that
    /// covers only part of the script still lines up; they are returned as
    /// script-only columns.
    static func alignmentColumns(
        spoken: [CaptionSpokenWord],
        script: [CaptionScriptWord],
        spokenWindow: Int = CaptionAligner.spokenWindow,
        spokenCommit: Int = CaptionAligner.spokenCommit,
        scriptWindow: Int = CaptionAligner.scriptWindow
    ) -> [Column] {
        let scorer = Scorer(spoken: spoken, script: script)
        var columns: [Column] = []
        var spokenStart = 0
        var scriptStart = 0

        while spokenStart < spoken.count {
            let spokenEnd = min(spoken.count, spokenStart + spokenWindow)
            let scriptEnd = min(script.count, scriptStart + scriptWindow)

            guard scriptStart < scriptEnd else {
                columns += (spokenStart..<spoken.count).map { Column(script: nil, spoken: $0) }
                break
            }

            let window = scorer.align(spoken: spokenStart..<spokenEnd, script: scriptStart..<scriptEnd)

            if spokenEnd == spoken.count {
                columns += window.columns
                scriptStart = window.scriptEnd
                break
            }

            // Carry on from the end of the last solid run of matches in the
            // first part of the window; what follows it is aligned again with
            // more context.
            let limit = spokenStart + spokenCommit
            var cut: Int?
            for index in window.columns.indices.dropFirst(2) {
                guard let spokenIndex = window.columns[index].spoken, spokenIndex < limit else { continue }
                if window.columns[index].match == .exact,
                   window.columns[index - 1].match == .exact,
                   window.columns[index - 2].match == .exact {
                    cut = index
                }
            }

            if let cut, let spokenIndex = window.columns[cut].spoken, let scriptIndex = window.columns[cut].script {
                columns += window.columns[...cut]
                spokenStart = spokenIndex + 1
                scriptStart = scriptIndex + 1
            } else {
                // Nothing to hold on to: the speaker was off script here.
                columns += (spokenStart..<limit).map { Column(script: nil, spoken: $0) }
                spokenStart = limit
            }
        }

        columns += (scriptStart..<script.count).map { Column(script: $0, spoken: nil) }
        return columns
    }

    /// Scores word pairs and runs the alignment itself.
    private nonisolated struct Scorer {
        private static let diagonal: UInt8 = 0
        private static let up: UInt8 = 1
        private static let left: UInt8 = 2
        private static let gap: Int32 = -2
        private static let mismatch: Int32 = -4

        private let spokenIDs: [Int32]
        private let scriptIDs: [Int32]
        /// Score for pairing a key with itself, indexed by key ID.
        private let exactScores: [Int32]
        /// Dense numbering of the distinct spoken and script keys, for the
        /// similarity bitmap.
        private let spokenRow: [Int32]
        private let scriptBit: [Int32]
        private let scriptKeyCount: Int
        private let similarBits: [UInt64]

        init(spoken: [CaptionSpokenWord], script: [CaptionScriptWord]) {
            var ids: [String: Int32] = [:]
            var keys: [String] = []
            var isCJK: [Bool] = []

            func id(for key: String, cjk: Bool) -> Int32 {
                if let existing = ids[key] { return existing }
                let new = Int32(keys.count)
                ids[key] = new
                keys.append(key)
                isCJK.append(cjk)
                return new
            }

            scriptIDs = script.map { id(for: $0.key, cjk: $0.isCJK) }
            spokenIDs = spoken.map { id(for: $0.key, cjk: $0.isCJK) }

            // Longer words say more about where the speaker is than short ones.
            exactScores = keys.indices.map { index in
                isCJK[index] ? 6 : Int32(4 + min(keys[index].utf8.count, 6))
            }

            var spokenRow = [Int32](repeating: -1, count: keys.count)
            var scriptBit = [Int32](repeating: -1, count: keys.count)
            var distinctSpoken: [Int] = []
            var distinctScript: [Int] = []
            for id in spokenIDs where spokenRow[Int(id)] < 0 {
                spokenRow[Int(id)] = Int32(distinctSpoken.count)
                distinctSpoken.append(Int(id))
            }
            for id in scriptIDs where scriptBit[Int(id)] < 0 {
                scriptBit[Int(id)] = Int32(distinctScript.count)
                distinctScript.append(Int(id))
            }
            self.spokenRow = spokenRow
            self.scriptBit = scriptBit
            scriptKeyCount = distinctScript.count

            let wordsPerRow = (distinctScript.count + 63) / 64
            var bits = [UInt64](repeating: 0, count: max(1, distinctSpoken.count * wordsPerRow))
            let sounds = keys.map(CaptionSoundKey.init)
            for (row, spokenID) in distinctSpoken.enumerated() where !isCJK[spokenID] {
                for (bit, scriptID) in distinctScript.enumerated()
                where spokenID != scriptID && !isCJK[scriptID] && sounds[spokenID].soundsLike(sounds[scriptID]) {
                    bits[row * wordsPerRow + bit / 64] |= 1 << UInt64(bit % 64)
                }
            }
            similarBits = bits
        }

        private func isSimilar(spokenID: Int32, scriptID: Int32) -> Bool {
            let wordsPerRow = (scriptKeyCount + 63) / 64
            let bit = Int(scriptBit[Int(scriptID)])
            let word = similarBits[Int(spokenRow[Int(spokenID)]) * wordsPerRow + bit / 64]
            return word & (1 << UInt64(bit % 64)) != 0
        }

        private func match(spokenID: Int32, scriptID: Int32) -> Column.Match {
            if spokenID == scriptID { return .exact }
            return isSimilar(spokenID: spokenID, scriptID: scriptID) ? .similar : .none
        }

        func align(spoken: Range<Int>, script: Range<Int>) -> (columns: [Column], scriptEnd: Int) {
            let rowCount = spoken.count
            let columnCount = script.count
            let stride = columnCount + 1
            var trace = [UInt8](repeating: Self.up, count: (rowCount + 1) * stride)
            var previous = [Int32](repeating: 0, count: stride)
            var current = [Int32](repeating: 0, count: stride)

            for row in 1...rowCount {
                let spokenID = spokenIDs[spoken.lowerBound + row - 1]
                let exactScore = exactScores[Int(spokenID)]
                let similarScore = exactScore * 3 / 5
                current[0] = Int32(row) * Self.gap

                for column in 1...columnCount {
                    let scriptID = scriptIDs[script.lowerBound + column - 1]
                    let pairScore: Int32
                    switch match(spokenID: spokenID, scriptID: scriptID) {
                    case .exact: pairScore = exactScore
                    case .similar: pairScore = similarScore
                    case .none: pairScore = Self.mismatch
                    }

                    var best = previous[column - 1] + pairScore
                    var direction = Self.diagonal
                    let upScore = previous[column] + Self.gap
                    if upScore > best {
                        best = upScore
                        direction = Self.up
                    }
                    let leftScore = current[column - 1] + Self.gap
                    if leftScore > best {
                        best = leftScore
                        direction = Self.left
                    }

                    current[column] = best
                    trace[row * stride + column] = direction
                }

                swap(&previous, &current)
            }

            // The script may carry on after the last spoken word for free.
            var bestColumn = 0
            for column in 1...columnCount where previous[column] > previous[bestColumn] {
                bestColumn = column
            }

            var columns: [Column] = []
            var row = rowCount
            var column = bestColumn
            while row > 0 {
                let direction = column == 0 ? Self.up : trace[row * stride + column]
                let spokenIndex = spoken.lowerBound + row - 1
                let scriptIndex = script.lowerBound + column - 1

                switch direction {
                case Self.diagonal:
                    columns.append(Column(
                        script: scriptIndex,
                        spoken: spokenIndex,
                        match: match(spokenID: spokenIDs[spokenIndex], scriptID: scriptIDs[scriptIndex])
                    ))
                    row -= 1
                    column -= 1
                case Self.up:
                    columns.append(Column(script: nil, spoken: spokenIndex))
                    row -= 1
                default:
                    columns.append(Column(script: scriptIndex, spoken: nil))
                    column -= 1
                }
            }

            // Script before the first spoken word: free as well, and kept so
            // that a dropped opening can be restored.
            while column > 0 {
                columns.append(Column(script: script.lowerBound + column - 1, spoken: nil))
                column -= 1
            }

            columns.reverse()
            return (columns, script.lowerBound + bestColumn)
        }
    }

    // MARK: - Resolution

    /// Decides, stretch by stretch, whether captions take the script's words
    /// or the recognised ones.
    private nonisolated struct Resolver {
        let columns: [Column]
        let spoken: [CaptionSpokenWord]
        let script: [CaptionScriptWord]
        let voice: CaptionVoiceActivity

        /// A run of matches has to weigh this much before it is trusted to
        /// mean the speaker is on script at that point.
        private static let trustedRunWeight = 1.5
        /// How many unheard script words a lone match may lie from a trusted
        /// one and still be trusted, and how long its word has to be.
        private static let longestBridgedGap = 6
        private static let shortestBridgedKey = 4
        /// At the very start and end only the sentence in progress is
        /// considered, and not more than this many words of it.
        private static let longestEdgeSentence = 40
        /// A stretch of script no longer than this is also looked for at
        /// either end of a longer stretch of speech.
        private static let longestPartialScript = 12

        func captionWords() -> [CaptionWord] {
            let anchors = trustedAnchors()
            let rate = speakingRate(anchors: anchors)
            var output: [CaptionWord] = []
            var regionStart = 0
            var previousAnchor: Column?

            for index in 0...columns.count {
                guard index == columns.count || anchors[index] else { continue }

                if regionStart < index {
                    output += resolveRegion(
                        columns[regionStart..<index],
                        previous: previousAnchor,
                        next: index < columns.count ? columns[index] : nil,
                        rate: rate
                    )
                }

                if index < columns.count, let scriptIndex = columns[index].script, let spokenIndex = columns[index].spoken {
                    output.append(CaptionAligner.captionWord(forScript: script[scriptIndex], end: spoken[spokenIndex].end))
                    previousAnchor = columns[index]
                }
                regionStart = index + 1
            }

            return output
        }

        private func units(_ word: CaptionScriptWord) -> Double {
            CaptionText.speechUnits(forKey: word.key, isCJK: word.isCJK)
        }

        /// Marks the matched columns that can be relied on. A lone match on a
        /// short, common word says little; a run of matches says a lot.
        private func trustedAnchors() -> [Bool] {
            var anchors = [Bool](repeating: false, count: columns.count)
            var index = 0

            while index < columns.count {
                guard columns[index].isMatch else {
                    index += 1
                    continue
                }

                var end = index
                var weight = 0.0
                while end < columns.count, columns[end].isMatch, let scriptIndex = columns[end].script {
                    let word = script[scriptIndex]
                    let hasDigit = word.key.utf8.contains { (48...57).contains($0) }
                    var wordWeight = word.isCJK ? 0.6 : (hasDigit ? 1.5 : min(1.5, Double(word.key.utf8.count) * 0.25))
                    if columns[end].match == .similar {
                        wordWeight *= 0.6
                    }
                    weight += wordWeight
                    end += 1
                }

                if weight >= Self.trustedRunWeight {
                    for anchor in index..<end {
                        anchors[anchor] = true
                    }
                }
                index = max(end, index + 1)
            }

            // A clear match is also trusted when only unheard script words lie
            // between it and a trusted one: the two were heard one after the
            // other, and dropping words in between is what the model does.
            func extendTrust(along order: [Int]) {
                // Unheard script words passed since the last trusted match.
                var gap: Int?
                for index in order {
                    if anchors[index] {
                        gap = 0
                    } else if let passed = gap {
                        let column = columns[index]
                        if column.spoken == nil {
                            gap = passed < Self.longestBridgedGap ? passed + 1 : nil
                        } else if column.match == .exact, let scriptIndex = column.script,
                                  script[scriptIndex].key.utf8.count >= Self.shortestBridgedKey {
                            anchors[index] = true
                            gap = 0
                        } else {
                            gap = nil
                        }
                    }
                }
            }
            extendTrust(along: Array(columns.indices))
            extendTrust(along: columns.indices.reversed())

            return anchors
        }

        /// Seconds per speech unit, measured over the runs that matched.
        private func speakingRate(anchors: [Bool]) -> Double {
            var time = 0.0
            var unitCount = 0.0
            var index = 0

            while index < columns.count {
                guard anchors[index] else {
                    index += 1
                    continue
                }

                var end = index
                while end + 1 < columns.count, anchors[end + 1] {
                    end += 1
                }

                if end > index, let first = columns[index].spoken, let last = columns[end].spoken {
                    time += voice.voicedDuration(from: spoken[first].end, to: spoken[last].end)
                    for column in (index + 1)...end {
                        if let scriptIndex = columns[column].script {
                            unitCount += units(script[scriptIndex])
                        }
                    }
                }
                index = end + 1
            }

            guard unitCount >= 40, time > 0 else { return 0.07 }
            return min(0.14, max(0.035, time / unitCount))
        }

        private func resolveRegion(
            _ region: ArraySlice<Column>,
            previous: Column?,
            next: Column?,
            rate: Double
        ) -> [CaptionWord] {
            let spokenIndices = region.compactMap(\.spoken)
            var scriptIndices = region.compactMap(\.script)
            let spokenWords = { spokenIndices.map { CaptionAligner.captionWord(forSpoken: spoken[$0]) } }

            let previousEnd = previous?.spoken.map { spoken[$0].end }
            let nextEnd = next?.spoken.map { spoken[$0].end }
            let nextUnits = next?.script.map { units(script[$0]) } ?? 0

            guard previousEnd != nil || nextEnd != nil else {
                // Nothing in the recording matched the script.
                return spokenWords()
            }

            if previousEnd == nil {
                // Before the first match only the sentence being read counts;
                // anything earlier in the script was not read.
                if let sentenceEnd = scriptIndices.lastIndex(where: { script[$0].endsSentence }) {
                    scriptIndices.removeSubrange(...sentenceEnd)
                }
                scriptIndices = Array(scriptIndices.suffix(Self.longestEdgeSentence))
            } else if nextEnd == nil {
                // After the last match, only the rest of that sentence.
                if let scriptIndex = previous?.script, script[scriptIndex].endsSentence {
                    scriptIndices = []
                } else if let sentenceEnd = scriptIndices.firstIndex(where: { script[$0].endsSentence }) {
                    scriptIndices.removeSubrange((sentenceEnd + 1)...)
                }
                scriptIndices = Array(scriptIndices.prefix(Self.longestEdgeSentence))
            }

            let isInterior = previousEnd != nil && nextEnd != nil
            let scriptUnits = scriptIndices.reduce(0) { $0 + units(script[$1]) }
            let needed = (scriptUnits + nextUnits) * rate

            // The audio in which the script words would have to have been said.
            let windowStart: Double
            let windowEnd: Double
            if let previousEnd, let nextEnd {
                windowStart = previousEnd
                windowEnd = nextEnd
            } else if let nextEnd {
                windowStart = max(0, nextEnd - needed * 2 - 0.5)
                windowEnd = nextEnd
            } else {
                windowStart = previousEnd ?? 0
                windowEnd = min(voice.duration, windowStart + needed * 2 + 0.5)
            }
            let available = voice.voicedDuration(from: windowStart, to: windowEnd)
            let timeFits = available >= needed * 0.6

            // The spoken words that stand for the script words: all of them,
            // unless the speaker also said something of their own here.
            var scripted = 0..<spokenIndices.count

            let useScript: Bool
            if scriptIndices.isEmpty {
                useScript = false
            } else if spokenIndices.isEmpty {
                // Script words nobody heard. The model drops words, so restore
                // them if there was time to say them; otherwise the speaker
                // skipped them.
                let isSlip = isInterior && scriptIndices.count <= 2 && scriptUnits <= 12
                let owed = isInterior ? soundOwedByPrevious(previous, rate: rate) : 0
                useScript = isSlip || available + owed >= needed * 0.6
            } else {
                let scriptKey = scriptIndices.map { script[$0].key }.joined()
                let spokenKey = spokenIndices.map { spoken[$0].key }.joined()
                let isTiny = scriptKey.utf8.count <= 4 && spokenKey.utf8.count <= 6
                let isNumber = scriptIndices.count <= 3 && spokenIndices.count <= 8
                    && scriptIndices.contains { script[$0].key.utf8.contains { (48...57).contains($0) } }
                let similarity = CaptionText.similarity(scriptKey, spokenKey)
                let spokenUnits = spokenIndices.reduce(0) {
                    $0 + CaptionText.speechUnits(forKey: spoken[$1].key, isCJK: spoken[$1].isCJK)
                }

                // A couple of seconds of heard words, next to none of them the
                // script's, are the speaker's own: the model garbles what was
                // read into a few fragments, it does not make up a sentence.
                let matchCount = region.reduce(0) { $0 + ($1.isMatch ? 1 : 0) }
                let wasImprovised = spokenIndices.count >= 6 && spokenUnits * rate >= 2
                    && matchCount * 4 <= spokenIndices.count
                let wasLost = spokenKey.utf8.count * 2 < scriptKey.utf8.count && timeFits && !wasImprovised

                // Between two matches the speaker was reading. When the sound
                // there lasts about as long as these script words take to say,
                // they are what was said, however they were heard: the model
                // mishears far more often than a reader changes the words.
                // Not so if the stretch is too short to hold them (they were
                // skipped), much too long (something was added), long and
                // heard in full as something else (it was replaced), or the
                // speaker's own.
                var wasRead = false
                if isInterior {
                    let scriptTime = scriptUnits * rate
                    let soundTime = max(0, voice.voicedDuration(from: windowStart, to: windowEnd) - nextUnits * rate)
                    let wasSkipped = soundTime < scriptTime * 0.5 && scriptTime - soundTime > 1
                    let wasAddedTo = soundTime > scriptTime * 1.6 + 0.8
                    let wasReplaced = scriptIndices.count >= 5 && spokenUnits * rate >= soundTime * 0.6 && similarity < 0.3
                    wasRead = !wasSkipped && !wasAddedTo && !wasReplaced && !wasImprovised
                }

                if isTiny || isNumber || similarity >= 0.5 || wasLost || wasRead {
                    useScript = true
                } else if scriptIndices.count <= Self.longestPartialScript,
                          let part = scriptedPart(
                              of: spokenIndices,
                              scriptKey: scriptKey,
                              followsMatch: previousEnd != nil,
                              precedesMatch: nextEnd != nil
                          ) {
                    // A word or two left over between matches is treated like
                    // any other stray: the script stands for the whole stretch.
                    if !isInterior || spokenIndices.count - part.count >= 3 {
                        scripted = part
                    }
                    useScript = true
                } else {
                    useScript = false
                }
            }

            guard useScript else {
                // Off script. Between matches, a stray word or two that stands
                // for nothing in the script is far more often a recognition
                // artefact than something worth showing.
                if isInterior && scriptIndices.isEmpty && spokenIndices.count < 3 {
                    return []
                }
                return spokenWords()
            }

            // Script wording. Words that were recognised keep the time they
            // were heard at; the rest share the sound around them. A script
            // word merely lined up with some other word says nothing about
            // when it was said.
            let unscriptedBefore = spokenIndices[..<scripted.lowerBound]
            let unscriptedAfter = spokenIndices[scripted.upperBound...]
            let scriptedSpoken = (unscriptedBefore.last ?? -1) + 1..<(unscriptedAfter.first ?? Int.max)

            var heardEnds: [Int: Double] = [:]
            for column in region where column.isMatch {
                if let scriptIndex = column.script, let spokenIndex = column.spoken, scriptedSpoken.contains(spokenIndex) {
                    heardEnds[scriptIndex] = spoken[spokenIndex].end
                }
            }

            var output = unscriptedBefore.map { CaptionAligner.captionWord(forSpoken: spoken[$0]) }
            var cursor = max(windowStart, unscriptedBefore.last.map { spoken[$0].end } ?? windowStart)
            var cursorEndsClause = previous?.script.map { script[$0].endsClause } ?? true
            var waiting: [Int] = []

            /// Gives the unheard words in `waiting` a time before `end`, which
            /// is where the next heard word (taking `nextUnits`) finishes, or
            /// the end of the audio that could hold them.
            func place(until end: Double, nextUnits: Double, hasNext: Bool) {
                guard !waiting.isEmpty else { return }

                // Words up to a clause end finish the phrase already under
                // way; the rest lead into the next heard word. A pause in the
                // gap then falls where the script has its comma or full stop.
                let leadingCount: Int
                var finishesClause = false
                if !hasNext {
                    leadingCount = waiting.count
                } else if let clauseEnd = waiting.lastIndex(where: { script[$0].endsClause }) {
                    leadingCount = clauseEnd + 1
                    finishesClause = !cursorEndsClause
                } else {
                    leadingCount = cursorEndsClause ? 0 : waiting.count
                }
                let leading = waiting[..<leadingCount]
                let trailing = waiting[leadingCount...]

                let leadingNeed = leading.reduce(0) { $0 + units(script[$1]) } * rate
                let trailingNeed = (trailing.reduce(0) { $0 + units(script[$1]) } + nextUnits) * rate
                func fit(_ need: Double, into available: Double) -> Double {
                    need > available && need > 0 ? available / need : 1
                }

                // When the words finish a clause that was under way and the
                // speaker paused before the next heard word, that pause is
                // where the clause ended: its words keep to the sound before
                // it, however little is left, and the rest to the sound after.
                // Otherwise they all share the sound there is.
                var leadingLimit = end
                var trailingFloor = cursor
                let leadingScale: Double
                let trailingScale: Double
                if finishesClause, let pause = voice.lastPause(after: cursor, before: end) {
                    leadingLimit = pause.lowerBound
                    trailingFloor = pause.upperBound
                    leadingScale = fit(leadingNeed, into: voice.voicedDuration(from: cursor, to: leadingLimit))
                    trailingScale = fit(trailingNeed, into: voice.voicedDuration(from: trailingFloor, to: end))
                } else {
                    let need = leadingNeed + (hasNext ? trailingNeed : 0)
                    leadingScale = fit(need, into: voice.voicedDuration(from: cursor, to: end))
                    trailingScale = leadingScale
                }

                var used = 0.0
                var leadingEnd = cursor
                for scriptIndex in leading {
                    used += units(script[scriptIndex]) * rate * leadingScale
                    leadingEnd = voice.time(afterVoiced: used, from: cursor, limit: leadingLimit)
                    output.append(CaptionAligner.captionWord(forScript: script[scriptIndex], end: leadingEnd))
                }

                let trailingStart = voice.time(
                    beforeVoiced: trailingNeed * trailingScale,
                    until: end,
                    limit: max(leadingEnd, trailingFloor)
                )
                used = 0
                for scriptIndex in trailing {
                    used += units(script[scriptIndex]) * rate * trailingScale
                    let time = voice.time(afterVoiced: used, from: trailingStart, limit: end)
                    output.append(CaptionAligner.captionWord(forScript: script[scriptIndex], end: time))
                }
                waiting.removeAll()
            }

            for scriptIndex in scriptIndices {
                if let heardEnd = heardEnds[scriptIndex] {
                    let end = max(cursor, heardEnd)
                    place(until: end, nextUnits: units(script[scriptIndex]), hasNext: true)
                    output.append(CaptionAligner.captionWord(forScript: script[scriptIndex], end: end))
                    cursor = end
                    cursorEndsClause = script[scriptIndex].endsClause
                } else {
                    waiting.append(scriptIndex)
                }
            }
            if let following = unscriptedAfter.first {
                let word = spoken[following]
                let wordUnits = CaptionText.speechUnits(forKey: word.key, isCJK: word.isCJK)
                place(until: max(cursor, word.end), nextUnits: wordUnits, hasNext: true)
            } else {
                place(until: max(cursor, windowEnd), nextUnits: nextUnits, hasNext: next != nil)
            }

            return output + unscriptedAfter.map { CaptionAligner.captionWord(forSpoken: spoken[$0]) }
        }

        /// A heard word can be timed up to a decoding block late, which eats
        /// into the time left for the words after it. Sound between the match
        /// in `previous` and the word heard before it, beyond what the match
        /// itself takes to say, therefore counts towards what follows.
        private func soundOwedByPrevious(_ previous: Column?, rate: Double) -> Double {
            guard let spokenIndex = previous?.spoken, spokenIndex > 0, let scriptIndex = previous?.script else {
                return 0
            }
            let sound = voice.voicedDuration(from: spoken[spokenIndex - 1].end, to: spoken[spokenIndex].end)
            return min(CaptionSpeechTiming.blockDuration, max(0, sound - units(script[scriptIndex]) * rate))
        }

        /// When a stretch of speech as a whole is not the script, the script
        /// words may still be how it starts or ends, with the speaker's own
        /// words on the other side. Returns the positions of the spoken words
        /// that read like the script, if any do.
        private func scriptedPart(
            of spokenIndices: [Int],
            scriptKey: String,
            followsMatch: Bool,
            precedesMatch: Bool
        ) -> Range<Int>? {
            let length = scriptKey.utf8.count
            guard length >= 4 else { return nil }

            var best: (part: Range<Int>, similarity: Double)?
            func consider(_ part: Range<Int>, key: String) {
                // Nothing half as long or twice as long can be similar enough.
                guard key.utf8.count * 2 >= length else { return }
                let similarity = CaptionText.similarity(scriptKey, key)
                if similarity >= 0.5, similarity > best?.similarity ?? 0 {
                    best = (part, similarity)
                }
            }

            if followsMatch {
                var key = ""
                for count in 1..<spokenIndices.count {
                    key += spoken[spokenIndices[count - 1]].key
                    if key.utf8.count > length * 2 { break }
                    consider(0..<count, key: key)
                }
            }
            if precedesMatch {
                var key = ""
                for count in 1..<spokenIndices.count {
                    let start = spokenIndices.count - count
                    key = spoken[spokenIndices[start]].key + key
                    if key.utf8.count > length * 2 { break }
                    consider(start..<spokenIndices.count, key: key)
                }
            }
            return best?.part
        }
    }
}
