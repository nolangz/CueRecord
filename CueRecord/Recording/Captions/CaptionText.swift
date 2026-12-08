//
//  CaptionText.swift
//  CueRecord
//
//  Words for export captions: the teleprompter script as it should be shown,
//  the speech model's word pieces joined back into words, and the keys used to
//  compare the two.
//

import Foundation

/// One word of the teleprompter script, spelled exactly as the script has it.
nonisolated struct CaptionScriptWord: Equatable, Sendable {
    var text: String
    /// Lowercased letters and digits (pinyin for Chinese), used for matching.
    var key: String
    var isCJK: Bool
    var endsSentence: Bool
    var endsClause: Bool
}

/// A word piece as the speech model emitted it.
nonisolated struct CaptionSpokenPiece: Equatable, Sendable {
    var text: String
    /// Estimated time the piece was finished, in seconds from the start of the audio.
    var end: Double
}

/// One word heard in the recording.
nonisolated struct CaptionSpokenWord: Equatable, Sendable {
    var text: String
    var key: String
    var isCJK: Bool
    /// Estimated time the word was finished, in seconds from the start of the audio.
    var end: Double
}

/// A word ready to be laid out in a caption.
nonisolated struct CaptionWord: Equatable, Sendable {
    var text: String
    var isCJK: Bool
    var start: Double
    var end: Double
    var endsSentence = false
    var endsClause = false
    var isFromScript = false
}

nonisolated enum CaptionText {
    // MARK: - Script

    /// The words of a teleprompter script as captions should show them: cue
    /// markers, speaker notes and Markdown structure removed, punctuation kept
    /// with the word it belongs to.
    static func scriptWords(from script: String) -> [CaptionScriptWord] {
        var words: [CaptionScriptWord] = []
        var pendingPrefix = ""

        for token in splitTextIntoWords(cleanedScript(script)).flatMap(splitAtWidePunctuation) {
            if TeleprompterLineBreak.isBreakToken(token) {
                if !words.isEmpty {
                    words[words.count - 1].endsClause = true
                }
                continue
            }

            if TeleprompterPaceCue.isCueToken(token) {
                continue
            }

            let key = key(for: token)
            guard !key.isEmpty else {
                // Punctuation standing on its own, as Chinese punctuation does
                // after the script is split per character.
                if words.isEmpty || token.allSatisfy({ openingPunctuation.contains($0) }) {
                    pendingPrefix += token
                } else {
                    let last = words.count - 1
                    let needsSpace = !words[last].isCJK && token.allSatisfy { spacedSymbols.contains($0) }
                    words[last].text += (needsSpace ? " " : "") + token
                    let flags = punctuationFlags(for: words[last].text)
                    words[last].endsSentence = flags.endsSentence
                    words[last].endsClause = words[last].endsClause || flags.endsClause
                }
                continue
            }

            let text = pendingPrefix + token
            pendingPrefix = ""
            let flags = punctuationFlags(for: text)
            words.append(CaptionScriptWord(
                text: text,
                key: key,
                isCJK: token.unicodeScalars.contains { $0.isCJK },
                endsSentence: flags.endsSentence,
                endsClause: flags.endsClause
            ))
        }

        return words
    }

    /// Chinese punctuation is written without spaces around it, so in mixed
    /// text it can sit between two Latin words ("always，always") that the
    /// tokeniser would otherwise keep as one.
    private static func splitAtWidePunctuation(_ token: String) -> [String] {
        guard token.unicodeScalars.contains(where: isWidePunctuation) else { return [token] }

        var parts: [String] = []
        var buffer = ""
        var bufferIsPunctuation = false
        for character in token {
            let isPunctuation = character.unicodeScalars.first.map(isWidePunctuation) ?? false
            if !buffer.isEmpty, isPunctuation != bufferIsPunctuation {
                parts.append(buffer)
                buffer = ""
            }
            buffer.append(character)
            bufferIsPunctuation = isPunctuation
        }
        if !buffer.isEmpty {
            parts.append(buffer)
        }
        return parts
    }

    /// Full-width punctuation, which brings its own spacing. The iteration
    /// mark and the ideographic zero share its block but are parts of words.
    static func isWidePunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x3004, 0x3008...0x3020, 0x3030, 0x303D...0x303F,
             0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65:
            return true
        default:
            return false
        }
    }

    static func cleanedScript(_ script: String) -> String {
        var text = script.replacingOccurrences(of: "\r\n", with: "\n")
        // A Markdown link keeps its label. Anything else in square brackets is
        // a note to the speaker, which the teleprompter does not track either.
        text = text.replacingOccurrences(
            of: #"\[([^\[\]\n]*)\]\([^()\n]*\)"#,
            with: "$1",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: #"\[[^\[\]\n]*\]"#, with: " ", options: .regularExpression)
        // Markdown structure that would otherwise appear as stray symbols.
        text = text.replacingOccurrences(
            of: #"(?m)^[ \t]{0,3}(#{1,6}[ \t]+|>[ \t]+|[-*+][ \t]+)"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: #"[*`]"#, with: "", options: .regularExpression)
        return text
    }

    private static let openingPunctuation: Set<Character> = [
        "(", "[", "{", "“", "‘", "«", "（", "【", "《", "「", "『", "〈", "#", "@", "$", "£", "€", "¥"
    ]
    private static let spacedSymbols: Set<Character> = ["-", "–", "—", "―", "~", "&", "+", "=", "/", "|"]
    private static let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
    private static let clauseEnders: Set<Character> = [",", ";", ":", "，", "、", "；", "：", "—", "–"]
    private static let trailingClosers: Set<Character> = [
        "\"", "'", "”", "’", ")", "]", "}", "»", "）", "】", "》", "」", "』", "〉"
    ]
    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "vs", "eg", "ie"]

    static func punctuationFlags(for text: String) -> (endsSentence: Bool, endsClause: Bool) {
        var characters = Substring(text)
        while let last = characters.last, trailingClosers.contains(last) {
            characters.removeLast()
        }

        guard let last = characters.last else { return (false, false) }

        if sentenceEnders.contains(last) {
            if last == ".", abbreviations.contains(key(for: String(characters))) {
                return (false, false)
            }
            return (true, true)
        }

        return (false, clauseEnders.contains(last))
    }

    // MARK: - Speech

    /// Joins the model's word pieces into words. A piece ending in "@@" runs
    /// into the next one, contractions arrive as their own piece ("it", "'s")
    /// and Chinese arrives one character at a time.
    static func spokenWords(from pieces: [CaptionSpokenPiece]) -> [CaptionSpokenWord] {
        var words: [(text: String, isCJK: Bool, end: Double)] = []
        var joinsNext = false

        for piece in pieces {
            var text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("<"), text.hasSuffix(">") {
                joinsNext = false
                continue
            }

            let continues = text.hasSuffix("@@")
            if continues {
                text.removeLast(2)
            }

            for (index, part) in scriptRuns(in: text).enumerated() {
                let last = words.count - 1
                let canAttach = !part.isCJK && last >= 0 && !words[last].isCJK
                let isContraction = (part.text.hasPrefix("'") || part.text.hasPrefix("’")) && part.text.count <= 4
                if canAttach && ((index == 0 && joinsNext) || isContraction) {
                    words[last].text += part.text
                    words[last].end = piece.end
                } else {
                    words.append((part.text, part.isCJK, piece.end))
                }
            }

            joinsNext = continues
        }

        return words.compactMap { word in
            let key = key(for: word.text)
            guard !key.isEmpty else { return nil }
            return CaptionSpokenWord(text: displayText(forSpoken: word.text), key: key, isCJK: word.isCJK, end: word.end)
        }
    }

    /// Splits text into single CJK characters and runs of everything else.
    private static func scriptRuns(in text: String) -> [(text: String, isCJK: Bool)] {
        var runs: [(text: String, isCJK: Bool)] = []
        var buffer = ""

        for character in text {
            if character.unicodeScalars.first?.isCJK == true {
                if !buffer.isEmpty {
                    runs.append((buffer, false))
                    buffer = ""
                }
                runs.append((String(character), true))
            } else {
                buffer.append(character)
            }
        }

        if !buffer.isEmpty {
            runs.append((buffer, false))
        }
        return runs
    }

    /// The model writes everything in lower case; "i" is the one word that
    /// reads as a mistake when left that way.
    private static func displayText(forSpoken text: String) -> String {
        let lowercased = text.lowercased()
        if lowercased == "i" {
            return "I"
        }
        if lowercased.hasPrefix("i'") || lowercased.hasPrefix("i’") {
            return "I" + text.dropFirst()
        }
        return text
    }

    // MARK: - Keys

    /// A comparison key: lowercased letters and digits, with Chinese characters
    /// written as toneless pinyin so that homophones match.
    static func key(for text: String) -> String {
        var key = ""

        for character in text {
            guard let scalar = character.unicodeScalars.first else { continue }

            if scalar.isCJK {
                key += CaptionLatinCache.shared.latin(for: character)
            } else if scalar.isASCII {
                if character.isLetter || character.isNumber {
                    key += character.lowercased()
                }
            } else if character.isLetter || character.isNumber {
                key += String(character)
                    .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                    .lowercased()
            }
        }

        return key
    }

    /// How long a word takes to say, in rough units of one letter.
    static func speechUnits(forKey key: String, isCJK: Bool) -> Double {
        if isCJK {
            return 3
        }

        var units = 1.0
        for byte in key.utf8 {
            units += (48...57).contains(byte) ? 4 : 1
        }
        return units
    }

    static func speechUnits(forText text: String) -> Double {
        var units = 1.0
        for character in text {
            guard let scalar = character.unicodeScalars.first else { continue }
            if scalar.isCJK {
                units += 3
            } else if character.isNumber {
                units += 4
            } else if character.isLetter {
                units += 1
            }
        }
        return units
    }

    // MARK: - Similarity

    static func editDistance(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let above = row[j]
                row[j] = a[i - 1] == b[j - 1] ? diagonal : min(diagonal, above, row[j - 1]) + 1
                diagonal = above
            }
        }
        return row[b.count]
    }

    /// 1 for identical keys, 0 for keys with nothing in common.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a.utf8)
        let b = Array(b.utf8)
        let longer = max(a.count, b.count)
        guard longer > 0 else { return 1 }
        // Long stretches are never a mishearing of each other; skip the work.
        guard a.count * b.count <= 400_000 else { return 0 }
        return 1 - Double(editDistance(a, b)) / Double(longer)
    }
}

/// A word key prepared for "does this sound like that" comparisons.
nonisolated struct CaptionSoundKey: Sendable {
    let bytes: [UInt8]
    let skeleton: [UInt8]
    let hasDigit: Bool

    init(_ key: String) {
        bytes = Array(key.utf8)
        hasDigit = bytes.contains { (48...57).contains($0) }
        skeleton = Self.consonantSkeleton(bytes)
    }

    /// Whether two different keys are close enough to be the same word misheard.
    func soundsLike(_ other: CaptionSoundKey) -> Bool {
        let shorter = min(bytes.count, other.bytes.count)
        let longer = max(bytes.count, other.bytes.count)
        guard shorter >= 4, !hasDigit, !other.hasDigit else { return false }

        if longer <= shorter * 2, bytes.starts(with: other.bytes) || other.bytes.starts(with: bytes) {
            return true
        }

        let allowed = longer * 2 / 5
        if longer - shorter <= allowed, CaptionText.editDistance(bytes, other.bytes) <= allowed {
            return true
        }

        if skeleton.count >= 3, other.skeleton.count >= 3,
           abs(skeleton.count - other.skeleton.count) <= 1,
           CaptionText.editDistance(skeleton, other.skeleton) <= 1 {
            return true
        }

        return false
    }

    /// The consonants of a word with easily confused sounds folded together
    /// ("brothels" and "broffles" both come out close to "prtls").
    private static func consonantSkeleton(_ bytes: [UInt8]) -> [UInt8] {
        func letter(_ character: Character) -> UInt8 { character.asciiValue ?? 0 }

        var skeleton: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let next: UInt8? = index + 1 < bytes.count ? bytes[index + 1] : nil
            defer { index += 1 }

            if index > 0, bytes[index - 1] == byte {
                continue
            }

            switch byte {
            case letter("a"), letter("e"), letter("i"), letter("o"), letter("u"), letter("y"), letter("h"):
                continue
            case letter("p"):
                skeleton.append(next == letter("h") ? letter("f") : letter("p"))
            case letter("b"):
                skeleton.append(letter("p"))
            case letter("d"), letter("t"):
                skeleton.append(letter("t"))
            case letter("g"):
                if next == letter("h") { continue }
                skeleton.append(letter("k"))
            case letter("c"), letter("q"), letter("x"), letter("k"):
                if byte == letter("k"), index == 0, next == letter("n") { continue }
                skeleton.append(letter("k"))
            case letter("v"), letter("f"):
                skeleton.append(letter("f"))
            case letter("z"), letter("s"):
                skeleton.append(letter("s"))
            case letter("w"):
                if next == letter("r") { continue }
                skeleton.append(byte)
            default:
                skeleton.append(byte)
            }
        }
        return skeleton
    }
}

/// Romanised readings of CJK characters, cached because the transform is slow
/// and scripts repeat the same characters constantly.
private nonisolated final class CaptionLatinCache: @unchecked Sendable {
    static let shared = CaptionLatinCache()

    private let lock = NSLock()
    private var cache: [Character: String] = [:]

    func latin(for character: Character) -> String {
        lock.lock()
        defer { lock.unlock() }

        if let cached = cache[character] {
            return cached
        }

        let source = String(character)
        let latin = source.applyingTransform(.toLatin, reverse: false) ?? source
        let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        var key = String(plain.lowercased().filter { $0.isASCII && $0.isLetter })

        // Fold the pairs Mandarin speakers and speech models most often swap.
        for prefix in ["zh", "ch", "sh"] where key.hasPrefix(prefix) {
            key.remove(at: key.index(after: key.startIndex))
        }
        if key.hasSuffix("ng") {
            key.removeLast()
        }

        let result = key.isEmpty ? source : key
        cache[character] = result
        return result
    }
}
