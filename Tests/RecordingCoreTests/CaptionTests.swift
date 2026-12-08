import CoreGraphics
import Foundation

/// Spoken words as the recogniser would report them, one every `step` seconds.
private func heard(_ text: String, step: Double = 0.4) -> [CaptionSpokenWord] {
    var end = 0.0
    return text.split(separator: " ").map { word in
        end += step
        let text = String(word)
        return CaptionSpokenWord(
            text: text,
            key: CaptionText.key(for: text),
            isCJK: text.unicodeScalars.contains { $0.isCJK },
            end: end
        )
    }
}

/// Captions for speech that fills the audio from the start to the last word.
private func captions(script: String, spoken: String) -> [CaptionWord] {
    let spokenWords = heard(spoken)
    let speechEnd = spokenWords.last?.end ?? 0
    let voice = CaptionVoiceActivity(intervals: [0...speechEnd], duration: speechEnd + 2)
    return CaptionAligner.captionWords(
        spoken: spokenWords,
        script: CaptionText.scriptWords(from: script),
        voice: voice
    )
}

private func text(_ words: [CaptionWord]) -> String {
    words.map(\.text).joined(separator: " ")
}

private func tone(frequency: Double, seconds: Double, sampleRate: Double, amplitude: Float = 0.3) -> [Float] {
    (0..<Int(seconds * sampleRate)).map { index in
        amplitude * Float(sin(2 * Double.pi * frequency * Double(index) / sampleRate))
    }
}

func testCaptionScriptWords() throws {
    let words = CaptionText.scriptWords(
        from: "# Intro\nHello [pause] world, this | is -- a ››test.\n- Use **bold** [links](https://example.com)!"
    )
    try expect(
        words.map(\.text) == ["Intro", "Hello", "world,", "this", "is", "a", "test.", "Use", "bold", "links!"],
        "Script words should drop cue markers, speaker notes and Markdown structure, got \(words.map(\.text))"
    )
    try expect(words.map(\.key)[1...2] == ["hello", "world"], "Script keys should be lowercased letters only")
    try expect(words[0].endsClause && !words[0].endsSentence, "A script line break should count as a clause end")
    try expect(words[2].endsClause && !words[2].endsSentence, "A comma should end a clause")
    try expect(words[3].endsClause, "A cue line-break marker should count as a clause end")
    try expect(words[6].endsSentence && words[9].endsSentence, "Full stops and exclamation marks should end sentences")
    try expect(!words[4].endsClause && !words[5].endsClause, "Pace cues should leave no trace")

    let chinese = CaptionText.scriptWords(from: "你好，世界！用 CueRecord 录制。")
    try expect(
        chinese.map(\.text) == ["你", "好，", "世", "界！", "用", "CueRecord", "录", "制。"],
        "Chinese should split per character with punctuation attached, got \(chinese.map(\.text))"
    )
    try expect(chinese[0].isCJK && !chinese[5].isCJK, "CJK characters should be flagged")
    try expect(chinese[1].endsClause && chinese[3].endsSentence && chinese[7].endsSentence, "Chinese punctuation should set clause and sentence ends")
    try expect(chinese[0].key == "ni" && chinese[1].key == "hao", "Chinese keys should be toneless pinyin")
    try expect(CaptionText.key(for: "他") == CaptionText.key(for: "她"), "Homophones should share a key")

    let mixed = CaptionText.scriptWords(from: "第二种叫 always，always 什么意思？礼拜二，the day")
    try expect(
        mixed.map(\.text) == ["第", "二", "种", "叫", "always，", "always", "什", "么", "意", "思？", "礼", "拜", "二，", "the", "day"],
        "Chinese punctuation should separate the words on either side of it, got \(mixed.map(\.text))"
    )
    try expect(mixed[4].key == "always" && mixed[4].endsClause && mixed[13].key == "the", "Words split at Chinese punctuation should keep their own keys")

    try expect(CaptionText.scriptWords(from: "Dr. Smith vs. Jones.").map(\.endsSentence) == [false, false, false, true], "Common abbreviations should not end a sentence")
}

func testCaptionSpokenWordJoining() throws {
    let pieces = ["wel@@", "come", "it", "'s", "i", "'m", "<unk>", "你", "好", "light"].enumerated().map {
        CaptionSpokenPiece(text: $0.element, end: Double($0.offset + 1) * 0.3)
    }
    let words = CaptionText.spokenWords(from: pieces)

    try expect(
        words.map(\.text) == ["welcome", "it's", "I'm", "你", "好", "light"],
        "Word pieces should join into words, got \(words.map(\.text))"
    )
    try expect(words.map(\.key) == ["welcome", "its", "im", "ni", "hao", "light"], "Spoken keys should match script keys")
    try expect(abs(words[0].end - 0.6) < 1e-9, "A joined word should end when its last piece ends")
    try expect(words[3].isCJK && !words[5].isCJK, "CJK pieces should be flagged")
}

func testCaptionAlignmentUsesScriptWording() throws {
    let script = "After early nightfall the yellow lamps would light up, here and there, the squalid quarter of the brothels."

    // Misheard words ("ghup", "in", "broffles") and a dropped one ("would").
    let misheard = captions(
        script: script,
        spoken: "after early nightfall the yellow lamps light ghup here in there the squalid quarter of the broffles"
    )
    try expect(text(misheard) == script, "Misheard and dropped words should come out in the script's wording, got \(text(misheard))")
    try expect(misheard.allSatisfy(\.isFromScript), "Every caption word should come from the script")

    for (previous, next) in zip(misheard, misheard.dropFirst()) {
        try expect(previous.start <= previous.end && previous.end <= next.start + 1e-9, "Caption words should stay in time order")
    }
    try expect(misheard[0].start >= 0 && (misheard.last?.end ?? 0) <= 7.21, "Caption words should stay inside the speech")

    let numbers = captions(
        script: "In 2024 we shipped version 2 to 50% of users.",
        spoken: "in twenty twenty four we shipped version two to fifty percent of users"
    )
    try expect(text(numbers) == "In 2024 we shipped version 2 to 50% of users.", "Numbers should keep the script's digits, got \(text(numbers))")

    let chinese = captions(script: "今天我们介绍导出功能。", spoken: "今 天 我 们 介 绍 倒 出 功 能")
    try expect(
        chinese.map(\.text).joined() == "今天我们介绍导出功能。",
        "A homophone should come out as the script's character, got \(chinese.map(\.text).joined())"
    )
}

func testCaptionAlignmentFallsBackOffScript() throws {
    let adLib = captions(
        script: "Welcome to the tour. Today we look at the export panel. It has three settings.",
        spoken: "welcome to the tour okay so before we start thanks for watching today we look at the export panel it has three settings"
    )
    try expect(
        text(adLib) == "Welcome to the tour. okay so before we start thanks for watching Today we look at the export panel. It has three settings.",
        "An ad-lib should be kept as heard between the script's sentences, got \(text(adLib))"
    )
    try expect(adLib.filter { !$0.isFromScript }.map(\.text) == ["okay", "so", "before", "we", "start", "thanks", "for", "watching"], "Only the ad-lib should come from the recogniser")

    // A stretch between matches that takes as long as the script's words is
    // the script, however it was heard.
    let misheardStretch = captions(
        script: "Welcome to this short tour of CueRecord. Today we look at the export panel.",
        spoken: "welcome to our review hue record today we look at the export panel"
    )
    try expect(
        text(misheardStretch) == "Welcome to this short tour of CueRecord. Today we look at the export panel.",
        "Words heard wrongly between matched words should keep the script's wording, got \(text(misheardStretch))"
    )

    // A whole sentence said instead of the script's, and heard in full.
    let replaced = captions(
        script: "Welcome to the tour. Today we look at the export panel and its three settings. It has a toggle for captions.",
        spoken: "welcome to the tour i want to show you something completely different now it has a toggle for captions"
    )
    try expect(
        text(replaced) == "Welcome to the tour. i want to show you something completely different now It has a toggle for captions.",
        "A sentence said in place of the script's should be shown as spoken, got \(text(replaced))"
    )

    let skipped = captions(
        script: "Welcome to the tour. This sentence is skipped entirely by the speaker. Today we look at the export panel.",
        spoken: "welcome to the tour today we look at the export panel"
    )
    try expect(
        text(skipped) == "Welcome to the tour. Today we look at the export panel.",
        "A sentence the speaker skipped should not be captioned, got \(text(skipped))"
    )

    let unrelated = captions(
        script: "Welcome to the tour. Today we look at the export panel.",
        spoken: "so the weather is really nice and i think we should go for a walk in the park"
    )
    try expect(unrelated.allSatisfy { !$0.isFromScript }, "Speech unrelated to the script should be captioned as heard")
    try expect(unrelated.count == 18, "Every heard word should be kept when nothing matches the script")

    let partial = captions(
        script: "First page nobody reads. Second sentence here. Today we look at the export panel and its three settings. Then we finish with a summary.",
        spoken: "today we look at the export panel and its three settings"
    )
    try expect(
        text(partial) == "Today we look at the export panel and its three settings.",
        "Script before and after what was read should be left out, got \(text(partial))"
    )

    // The script's last words before an ad-lib were misheard: they are still
    // the script's, and only the ad-lib is the speaker's own.
    let adLibAfterSlip = captions(
        script: "Open the settings panel and pick the list. Then close the window again.",
        spoken: "open the settings panel and pick a list so yeah that works fine then close the window again"
    )
    try expect(
        text(adLibAfterSlip) == "Open the settings panel and pick the list. so yeah that works fine Then close the window again.",
        "Script words next to an ad-lib should keep the script's wording, got \(text(adLibAfterSlip))"
    )

    let chatBeforeScript = captions(
        script: "Welcome to this short tour of the export panel.",
        spoken: "okay we are recording now well come too this short tour of the export panel"
    )
    try expect(
        text(chatBeforeScript) == "okay we are recording now Welcome to this short tour of the export panel.",
        "Talk before the script starts should be kept and the script's opening restored, got \(text(chatBeforeScript))"
    )

    let noScript = CaptionAligner.captionWords(
        spoken: heard("hello there i am here"),
        script: [],
        voice: .everything(duration: 4)
    )
    try expect(text(noScript) == "hello there i am here", "Without a script the recognised words are used as they are")
}

func testCaptionRestoredWordTiming() throws {
    func spoken(_ words: [(String, Double)]) -> [CaptionSpokenWord] {
        words.map { CaptionSpokenWord(text: $0.0, key: CaptionText.key(for: $0.0), isCJK: false, end: $0.1) }
    }
    // Two phrases with a pause between them, from 1.6 s to 3.0 s.
    let voice = CaptionVoiceActivity(intervals: [0.1...1.6, 3.0...6.0], duration: 7)

    // "Wednesday" was not recognised. It ends the first sentence, so it
    // belongs before the pause.
    let endOfPhrase = CaptionAligner.captionWords(
        spoken: spoken([
            ("tomorrow", 0.6), ("is", 0.9),
            ("this", 3.3), ("is", 3.6), ("the", 3.8), ("first", 4.2), ("kind", 4.6), ("of", 4.8), ("thing", 5.2)
        ]),
        script: CaptionText.scriptWords(from: "Tomorrow is Wednesday. This is the first kind of thing."),
        voice: voice
    )
    try expect(text(endOfPhrase) == "Tomorrow is Wednesday. This is the first kind of thing.", "A dropped word should be restored, got \(text(endOfPhrase))")
    try expect(
        endOfPhrase[2].start >= 0.9 - 1e-9 && endOfPhrase[2].end <= 1.6 + 1e-9,
        "A restored word that ends a sentence should stay with it, got \(endOfPhrase[2].start) to \(endOfPhrase[2].end)"
    )

    // Here it opens the second sentence, so it belongs after the pause.
    let startOfPhrase = CaptionAligner.captionWords(
        spoken: spoken([
            ("tomorrow", 0.6), ("is", 0.9), ("fine", 1.4),
            ("is", 3.9), ("the", 4.1), ("first", 4.5), ("kind", 4.9), ("of", 5.1), ("thing", 5.5)
        ]),
        script: CaptionText.scriptWords(from: "Tomorrow is fine. Wednesday is the first kind of thing."),
        voice: voice
    )
    try expect(text(startOfPhrase) == "Tomorrow is fine. Wednesday is the first kind of thing.", "A dropped opening word should be restored, got \(text(startOfPhrase))")
    try expect(
        startOfPhrase[3].start >= 3.0 - 1e-9 && startOfPhrase[3].end <= 3.9 + 1e-9 && startOfPhrase[3].end > 3.0,
        "A restored word that opens a sentence should lead into it, got \(startOfPhrase[3].start) to \(startOfPhrase[3].end)"
    )

    for words in [endOfPhrase, startOfPhrase] {
        for (previous, next) in zip(words, words.dropFirst()) {
            try expect(previous.start <= previous.end && previous.end <= next.start + 1e-9, "Restored words should stay in time order")
        }
    }

    // "tour." was recognised, but reported only after the pause that follows
    // it, when the next sentence had begun.
    let lateWord = CaptionAligner.captionWords(
        spoken: spoken([
            ("welcome", 0.6), ("to", 0.8), ("the", 1.0), ("tour", 3.2),
            ("today", 3.6), ("we", 3.8), ("look", 4.1), ("at", 4.3), ("the", 4.5), ("panel", 5.0)
        ]),
        script: CaptionText.scriptWords(from: "Welcome to the tour. Today we look at the panel."),
        voice: voice
    )
    try expect(text(lateWord) == "Welcome to the tour. Today we look at the panel.", "Every word should be captioned, got \(text(lateWord))")
    try expect(
        abs(lateWord[3].end - 1.6) < 1e-9 && lateWord[3].start >= 1.0 - 1e-9 && lateWord[4].start >= 3.0 - 1e-9,
        "A sentence's last word reported after the pause should be put back before it, got \(lateWord[3].start) to \(lateWord[3].end)"
    )

    // A one-word sentence after the pause is where it belongs.
    let shortSentence = CaptionAligner.captionWords(
        spoken: spoken([
            ("welcome", 0.6), ("to", 0.8), ("the", 1.0), ("tour", 1.5),
            ("right", 3.3), ("today", 3.7), ("we", 3.9), ("look", 4.2), ("at", 4.4), ("the", 4.6), ("panel", 5.1)
        ]),
        script: CaptionText.scriptWords(from: "Welcome to the tour. Right. Today we look at the panel."),
        voice: voice
    )
    try expect(shortSentence[4].text == "Right." && shortSentence[4].end > 3.0, "A short sentence after a pause should stay after it, got \(shortSentence[4].end)")

    // "the" was reported late, close to the pause, and the model then dropped
    // the end of that sentence and the start of the next. The dropped words
    // still fall on their own sides of the pause.
    let acrossPause = CaptionAligner.captionWords(
        spoken: spoken([
            ("open", 0.5), ("the", 1.4),
            ("press", 3.6), ("the", 3.8), ("big", 4.1), ("button", 4.6)
        ]),
        script: CaptionText.scriptWords(from: "Open the editor now. Then press the big button."),
        voice: voice
    )
    try expect(text(acrossPause) == "Open the editor now. Then press the big button.", "Dropped words should be restored, got \(text(acrossPause))")
    try expect(
        acrossPause[2].end <= 1.6 + 1e-9 && acrossPause[3].end <= 1.6 + 1e-9 && acrossPause[3].end > acrossPause[2].end,
        "Words that end a sentence should stay before the pause, got \(acrossPause[2].end) and \(acrossPause[3].end)"
    )
    try expect(
        acrossPause[4].start >= 3.0 - 1e-9 && acrossPause[4].end <= 3.6 + 1e-9,
        "Words that open a sentence should stay after the pause, got \(acrossPause[4].start) to \(acrossPause[4].end)"
    )
    for (previous, next) in zip(acrossPause, acrossPause.dropFirst()) {
        try expect(previous.start <= previous.end && previous.end <= next.start + 1e-9, "Restored words should stay in time order")
    }

    // "the" was reported half a second late, which leaves too little time
    // after it for the three words the model then dropped. The sound before
    // it, more than "the" takes to say, makes up for that.
    let passage = "Welcome to this short tour of the export panel. When you are done, open the editor and switch Captions on. Then save the file."
    let opening: [(String, Double)] = [
        ("welcome", 0.86), ("to", 1.07), ("this", 1.42), ("short", 1.84), ("tour", 2.19), ("of", 2.4), ("the", 2.68),
        ("export", 3.17), ("panel", 3.59),
        ("when", 4.65), ("you", 4.93), ("are", 5.21), ("done", 5.56), ("open", 5.91)
    ]
    let lateMatch = CaptionAligner.captionWords(
        spoken: spoken(opening + [
            ("the", 6.73), ("switcaptions", 7.6), ("on", 7.8), ("then", 8.15), ("save", 8.5), ("the", 8.78), ("file", 9.13)
        ]),
        script: CaptionText.scriptWords(from: passage),
        voice: CaptionVoiceActivity(intervals: [0.3...3.6, 4.3...9.2], duration: 10)
    )
    try expect(text(lateMatch) == passage, "Words dropped after a late match should be restored, got \(text(lateMatch))")

    // Said without those words, in the time that takes, they stay out.
    let skippedWords = CaptionAligner.captionWords(
        spoken: spoken(opening + [
            ("the", 6.19), ("captions", 6.82), ("on", 7.03), ("then", 7.38), ("save", 7.73), ("the", 8.01), ("file", 8.36)
        ]),
        script: CaptionText.scriptWords(from: passage),
        voice: CaptionVoiceActivity(intervals: [0.3...3.6, 4.3...8.4], duration: 9)
    )
    try expect(
        text(skippedWords) == passage.replacingOccurrences(of: "editor and switch ", with: ""),
        "Words the speaker left out should not be captioned, got \(text(skippedWords))"
    )

    try expect(abs(voice.time(beforeVoiced: 0.5, until: 3.2, limit: 0) - 1.3) < 1e-9, "Sound should be measured backwards across a pause")
    try expect(abs(voice.time(beforeVoiced: 0.5, until: 3.2, limit: 1.5) - 1.5) < 1e-9, "Measuring backwards should stop at the limit")
    try expect(abs(voice.time(beforeVoiced: 0.4, until: 5.0, limit: 0) - 4.6) < 1e-9, "Sound inside one phrase should be measured directly")
}

func testCaptionOffScriptAmongDroppedWords() throws {
    func spoken(_ words: [(String, Double)]) -> [CaptionSpokenWord] {
        words.map { CaptionSpokenWord(text: $0.0, key: CaptionText.key(for: $0.0), isCJK: false, end: $0.1) }
    }

    // Two sentences of the script were not said (cut out of the take, say),
    // and the speaker said something of their own of about the same length
    // instead. The model also dropped words on the way in. What was read is
    // captioned from the script and the rest as it was heard.
    let script = "Today we will look at the new captions option in the export panel. "
        + "First, record your screen with the teleprompter open. The script scrolls as you speak. "
        + "When you are done, open the editor."
    let words = CaptionAligner.captionWords(
        spoken: spoken([
            ("today", 0.62), ("we", 0.83), ("will", 1.18), ("captions", 2.93), ("panel", 4.82),
            ("oh", 6.19), ("and", 6.57), ("by", 6.85), ("the", 7.23), ("way", 7.61), ("part", 8.09),
            ("part", 8.57), ("is", 8.85), ("not", 9.23), ("in", 9.52), ("all", 9.9),
            ("when", 11.32), ("you", 11.58), ("are", 11.84), ("done", 12.17), ("open", 12.49), ("the", 12.75),
            ("editor", 13.2)
        ]),
        script: CaptionText.scriptWords(from: script),
        voice: CaptionVoiceActivity(intervals: [0.2...4.9, 5.9...9.9, 11.0...13.2], duration: 14)
    )
    try expect(
        text(words) == "Today we will look at the new captions option in the export panel. "
            + "oh and by the way part part is not in all When you are done, open the editor.",
        "Speech in place of the script should be captioned as heard, got \(text(words))"
    )
    try expect(
        words.filter { !$0.isFromScript }.count == 11,
        "Only the speaker's own words should come from the recogniser"
    )

    // Read, but heard as a few broken pieces: still the script.
    let garbled = CaptionAligner.captionWords(
        spoken: spoken([
            ("today", 0.62), ("we", 0.83), ("will", 1.18), ("captions", 2.93), ("panel", 4.82),
            ("redeopopen", 8.6), ("scribt", 9.3), ("speak", 9.9),
            ("when", 11.32), ("you", 11.58), ("are", 11.84), ("done", 12.17), ("open", 12.49), ("the", 12.75),
            ("editor", 13.2)
        ]),
        script: CaptionText.scriptWords(from: script),
        voice: CaptionVoiceActivity(intervals: [0.2...4.9, 5.9...9.9, 11.0...13.2], duration: 14)
    )
    try expect(text(garbled) == script, "A badly heard reading should keep the script's wording, got \(text(garbled))")
}

func testCaptionLongRecording() throws {
    // Long recordings are aligned in overlapping stretches. The stretches are
    // kept short here, so that a few hundred words cross many of the places
    // where they meet: nothing may be lost or repeated there.
    let vocabulary = [
        "open", "the", "export", "panel", "and", "choose", "a", "resolution", "then", "switch",
        "captions", "on", "before", "you", "save", "your", "recording", "to", "folder", "with",
        "script", "window", "camera", "overlay", "microphone", "audio", "system", "screen", "editor", "timeline",
        "press", "button", "wait", "for", "progress", "bar", "finish", "check", "result", "again",
        "every", "word", "appears", "once", "in", "order", "while", "speaker", "reads", "teleprompter"
    ]
    let asides = [
        "weather", "sunny", "garden", "holiday", "coffee", "morning", "river", "mountain", "bicycle", "kitchen",
        "dinner", "friends", "weekend", "music", "yesterday", "tomorrow", "probably", "anyway", "something", "nothing"
    ]
    var seed: UInt64 = 2_024
    func pick(_ words: [String]) -> String {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return words[Int(seed >> 33) % words.count]
    }
    func spokenWord(_ text: String, end: Double) -> CaptionSpokenWord {
        CaptionSpokenWord(text: text, key: CaptionText.key(for: text), isCJK: false, end: end)
    }
    func inStretches(_ spoken: [CaptionSpokenWord], _ script: [CaptionScriptWord]) -> [CaptionAligner.Column] {
        CaptionAligner.alignmentColumns(spoken: spoken, script: script, spokenWindow: 120, spokenCommit: 80, scriptWindow: 400)
    }

    // Read from start to finish. Now and then the recogniser drops a word or
    // hears something else.
    var scriptText: [String] = []
    var spoken: [CaptionSpokenWord] = []
    var time = 0.0
    for index in 0..<600 {
        let word = pick(vocabulary)
        scriptText.append(index % 9 == 8 ? word + "." : word)
        time += 0.1 + Double(word.count) * 0.06
        if index % 37 == 30 { continue }
        spoken.append(spokenWord(index % 37 == 11 ? "zzz" : word, end: time))
    }
    let scriptWords = CaptionText.scriptWords(from: scriptText.joined(separator: " "))

    let columns = inStretches(spoken, scriptWords)
    try expect(columns.compactMap(\.script) == Array(scriptWords.indices), "Every script word should be lined up once, in order")
    try expect(columns.compactMap(\.spoken) == Array(spoken.indices), "Every heard word should be lined up once, in order")
    try expect(
        columns == CaptionAligner.alignmentColumns(spoken: spoken, script: scriptWords),
        "Aligning in stretches should give what aligning in one go gives"
    )

    let words = CaptionAligner.captionWords(
        spoken: spoken,
        script: scriptWords,
        voice: CaptionVoiceActivity(intervals: [0...time], duration: time + 2)
    )
    let firstDifference = zip(words, scriptText).enumerated().first { $0.element.0.text != $0.element.1 }?.offset
    try expect(
        firstDifference == nil && words.count == scriptText.count,
        "A long reading should come out as the script, word for word; got \(words.count) words for \(scriptText.count), "
            + "first difference near \(text(Array(words.dropFirst(max(0, (firstDifference ?? 0) - 4)).prefix(10))))"
    )
    for (previous, next) in zip(words, words.dropFirst()) {
        try expect(previous.start <= previous.end && previous.end <= next.start + 1e-9, "Caption words should stay in time order")
    }
    try expect((words.last?.end ?? 0) <= time + 1e-9, "Caption words should stay inside the speech")

    // An aside that starts before one stretch is settled and runs on past
    // the end of the next, which then has nothing to hold on to.
    let readBefore = 70
    let asideLength = 130
    let shortScript = Array(scriptWords.prefix(400))
    var withAside = shortScript[..<readBefore].enumerated().map { spokenWord($0.element.key, end: Double($0.offset + 1) * 0.4) }
    withAside += (0..<asideLength).map { spokenWord(pick(asides), end: Double(readBefore + $0 + 1) * 0.4) }
    withAside += shortScript[readBefore...].enumerated().map {
        spokenWord($0.element.key, end: Double(readBefore + asideLength + $0.offset + 1) * 0.4)
    }
    let asideColumns = inStretches(withAside, shortScript)
    try expect(asideColumns.compactMap(\.script) == Array(shortScript.indices), "A long aside should not cost any script words")
    try expect(asideColumns.compactMap(\.spoken) == Array(withAside.indices), "A long aside should be lined up once, in order")
    try expect(
        asideColumns.allSatisfy { column in
            guard let spokenIndex = column.spoken else { return false }
            if spokenIndex < readBefore { return column.script == spokenIndex && column.match == .exact }
            if spokenIndex < readBefore + asideLength { return column.match != .exact }
            return column.script == spokenIndex - asideLength && column.match == .exact
        },
        "What was read on either side of a long aside should match the script exactly"
    )
    try expect(
        asideColumns == CaptionAligner.alignmentColumns(spoken: withAside, script: shortScript),
        "A long aside should line up in stretches as it does in one go"
    )

    // Nothing of the script for longer than a stretch, then the script.
    let chatLength = 100
    let lateScript = Array(scriptWords.prefix(250))
    var lateStart = (0..<chatLength).map { spokenWord(pick(asides), end: Double($0 + 1) * 0.4) }
    lateStart += lateScript.enumerated().map { spokenWord($0.element.key, end: Double(chatLength + $0.offset + 1) * 0.4) }
    let lateColumns = inStretches(lateStart, lateScript)
    try expect(
        lateColumns.count == lateStart.count && lateColumns.allSatisfy { column in
            guard let spokenIndex = column.spoken else { return false }
            return spokenIndex < chatLength
                ? column.match != .exact
                : column.script == spokenIndex - chatLength && column.match == .exact
        },
        "A script that starts late should still be matched from its first word"
    )
    try expect(
        lateColumns == CaptionAligner.alignmentColumns(spoken: lateStart, script: lateScript),
        "A late start should line up in stretches as it does in one go"
    )
}

func testCaptionVoiceActivityAndTiming() throws {
    var detector = CaptionVoiceActivityDetector()
    let silence = { (seconds: Double) in [Float](repeating: 0, count: Int(seconds * 16_000)) }
    // Fed in uneven pieces, as an audio reader would deliver it.
    let audio = silence(1) + tone(frequency: 220, seconds: 1, sampleRate: 16_000) + silence(1)
        + tone(frequency: 220, seconds: 0.5, sampleRate: 16_000) + silence(1)
    var offset = 0
    for size in [1_000, 333, 7_777, 20_000, 40_000, 2_890] {
        detector.append(Array(audio[offset..<min(audio.count, offset + size)]))
        offset += size
    }
    let voice = detector.activity()

    try expect(abs(voice.duration - 4.5) < 0.001, "Voice activity should cover the whole audio")
    try expect(voice.intervals.count == 2, "Two bursts of sound should give two voiced intervals, got \(voice.intervals)")
    try expect(abs(voice.intervals[0].lowerBound - 1.0) < 0.06 && abs(voice.intervals[0].upperBound - 2.0) < 0.06, "First interval should match the first burst")
    try expect(abs(voice.intervals[1].lowerBound - 3.0) < 0.06 && abs(voice.intervals[1].upperBound - 3.5) < 0.06, "Second interval should match the second burst")
    try expect(abs(voice.voicedDuration(from: 0, to: 4.5) - 1.5) < 0.2, "Voiced duration should add up the bursts, got \(voice.voicedDuration(from: 0, to: 4.5))")
    try expect(voice.isVoiced(at: 1.5) && !voice.isVoiced(at: 2.5), "Voiced lookup should follow the intervals")

    var constant = CaptionVoiceActivityDetector()
    constant.append(tone(frequency: 220, seconds: 2, sampleRate: 16_000))
    try expect(constant.activity().intervals == [0...2], "Audio with no quiet parts should count as voiced throughout")

    // The model reports pieces at the end of the 0.6 s block they finished in.
    let phrase = CaptionVoiceActivity(intervals: [1.0...2.0], duration: 4)
    let pieces = CaptionSpeechTiming.pieces(
        from: [
            .init(text: "hel@@", fedDuration: 1.83),
            .init(text: "lo", fedDuration: 1.83),
            .init(text: "world", fedDuration: 2.43)
        ],
        voice: phrase
    )
    try expect(pieces.map(\.text) == ["hel@@", "lo", "world"], "Timing should keep every piece in order")
    try expect(pieces[0].end > 1.2 && pieces[1].end < 1.8 && pieces[0].end < pieces[1].end, "Pieces should share the sound inside their block")
    try expect(abs(pieces[2].end - 2.0) < 1e-6, "The last piece of a phrase should end where the sound ends")

    // A piece reported in a silent block was finished in the block before.
    let late = CaptionSpeechTiming.pieces(
        from: [.init(text: "yes", fedDuration: 2.43)],
        voice: CaptionVoiceActivity(intervals: [1.3...1.6], duration: 4)
    )
    try expect(abs(late[0].end - 1.6) < 1e-6, "A late piece should be placed at the end of the sound before it")

    var words = [CaptionWord(text: "yes", isCJK: false, start: 0, end: 1.6)]
    CaptionTiming.assignStarts(to: &words, voice: CaptionVoiceActivity(intervals: [1.3...1.6], duration: 4))
    try expect(abs(words[0].start - 1.3) < 1e-6, "A word should start where its phrase starts, not in the silence before")
}

func testCaptionCueLayoutAndSRT() throws {
    // Ten units of width per character: 20 characters to a line.
    let builder = { (duration: Double?) -> CaptionCueBuilder in
        var builder = CaptionCueBuilder(maxLineWidth: 200, measure: { Double($0.count) * 10 })
        builder.mediaDuration = duration
        return builder
    }
    func word(_ text: String, _ start: Double, _ end: Double, sentence: Bool = false, clause: Bool = false) -> CaptionWord {
        CaptionWord(text: text, isCJK: false, start: start, end: end, endsSentence: sentence, endsClause: clause || sentence)
    }

    let run = ["aaaa", "bbbb", "cccc", "dddd", "eeee", "ffff", "gggg", "hhhh", "iiii"].enumerated().map {
        word($0.element, Double($0.offset) * 0.3, Double($0.offset + 1) * 0.3)
    }
    let runCues = builder(nil).cues(from: run)
    let runWordCounts = runCues.map { $0.lines.joined(separator: " ").split(separator: " ").count }
    try expect(runCues.count == 2, "Words that overflow two lines should carry on in a second caption, got \(runCues)")
    try expect(runWordCounts.reduce(0, +) == 9 && (runWordCounts.min() ?? 0) >= 4, "A long phrase should be divided evenly, not leave a stray word, got \(runWordCounts)")
    try expect(runCues.flatMap(\.lines).joined(separator: " ") == "aaaa bbbb cccc dddd eeee ffff gggg hhhh iiii", "Every word should appear once, in order")
    try expect(runCues[0].end <= runCues[1].start, "Captions should not overlap")
    try expect(runCues.allSatisfy { $0.lines.count <= 2 && $0.lines.allSatisfy { $0.count <= 20 } }, "No caption should exceed two lines of the maximum width")

    let full = builder(nil).cues(from: Array(run.prefix(8)))
    try expect(full.map(\.lines) == [["aaaa bbbb cccc dddd", "eeee ffff gggg hhhh"]], "A phrase that fills two lines should be one caption with even lines")

    let comma = [
        word("aaaa", 0, 0.3), word("bbbb,", 0.3, 0.6, clause: true), word("cccc", 0.6, 0.9),
        word("dddd", 0.9, 1.2), word("eeee", 1.2, 1.5)
    ]
    try expect(
        builder(nil).cues(from: comma).first?.lines == ["aaaa bbbb,", "cccc dddd eeee"],
        "A line break should prefer a nearby comma to an exactly even split"
    )

    let spoken = [
        word("Hello", 1.0, 1.4), word("world.", 1.4, 1.9, sentence: true),
        word("Next", 3.0, 3.3), word("one", 3.3, 3.6)
    ]
    let cues = builder(10).cues(from: spoken)
    try expect(cues.count == 2, "A pause should start a new caption")
    try expect(
        CaptionSRT.string(from: cues) == """
        1
        00:00:01,000 --> 00:00:02,250
        Hello world.

        2
        00:00:03,000 --> 00:00:04,000
        Next one


        """,
        "SRT output should number captions and use comma milliseconds, got \(CaptionSRT.string(from: cues))"
    )
    try expect(CaptionSRT.timestamp(3_723.4567) == "01:02:03,457", "SRT timestamps should carry hours")

    let mixed = [
        CaptionWord(text: "用", isCJK: true, start: 0, end: 0.2),
        CaptionWord(text: "CueRecord", isCJK: false, start: 0.2, end: 0.8),
        CaptionWord(text: "录", isCJK: true, start: 0.8, end: 1.0),
        CaptionWord(text: "制。", isCJK: true, start: 1.0, end: 1.2, endsSentence: true, endsClause: true)
    ]
    try expect(builder(nil).cues(from: mixed).first?.lines == ["用 CueRecord 录制。"], "Chinese characters should join without spaces")

    let widePunctuation = [
        CaptionWord(text: "二，", isCJK: true, start: 0, end: 0.3, endsClause: true),
        CaptionWord(text: "the", isCJK: false, start: 0.3, end: 0.5),
        CaptionWord(text: "day，", isCJK: false, start: 0.5, end: 0.9, endsClause: true),
        CaptionWord(text: "好", isCJK: true, start: 0.9, end: 1.2)
    ]
    try expect(
        builder(nil).cues(from: widePunctuation).first?.lines == ["二，the day，好"],
        "Full-width punctuation should not be followed by a space, got \(builder(nil).cues(from: widePunctuation))"
    )

    let hd = CaptionStyle(videoSize: CGSize(width: 1920, height: 1080))
    let uhd = CaptionStyle(videoSize: CGSize(width: 3840, height: 2160))
    try expect(hd.fontSize == 48 && uhd.fontSize == 95, "Caption text should scale with the export resolution")
    try expect(uhd.bottomMargin == hd.bottomMargin * 2, "Caption position should scale with the export resolution")
    try expect(CaptionStyle(videoSize: CGSize(width: 1080, height: 1920)).maxLineWidth < 1080, "Portrait captions should fit the width")
}

func testCaptionAudioResampler() throws {
    let source = tone(frequency: 440, seconds: 1, sampleRate: 48_000, amplitude: 0.5)

    var whole = CaptionAudioResampler(inputRate: 48_000)
    let expected = whole.process(source) + whole.finish()
    try expect(expected.count == 16_000, "One second at 48 kHz should become 16,000 samples, got \(expected.count)")

    // The same audio in uneven chunks must give exactly the same result.
    var chunked = CaptionAudioResampler(inputRate: 48_000)
    var output: [Float] = []
    var offset = 0
    for size in [1, 999, 4_438, 682, 8_192, 20_000, 13_688] {
        output += chunked.process(Array(source[offset..<min(source.count, offset + size)]))
        offset += size
    }
    output += chunked.finish()
    try expect(output == expected, "Resampling should not depend on how the audio is chunked")

    let ideal = tone(frequency: 440, seconds: 1, sampleRate: 16_000, amplitude: 0.5)
    let error = zip(expected[200..<15_800], ideal[200..<15_800]).map { abs($0 - $1) }.max() ?? 1
    try expect(error < 0.01, "A tone should survive resampling unchanged, worst error \(error)")

    var aliasing = CaptionAudioResampler(inputRate: 48_000)
    let rejected = aliasing.process(tone(frequency: 12_000, seconds: 0.5, sampleRate: 48_000, amplitude: 0.5)) + aliasing.finish()
    try expect((rejected[200..<7_800].map { abs($0) }.max() ?? 1) < 0.02, "Sound above the new Nyquist frequency should be filtered out")

    var cd = CaptionAudioResampler(inputRate: 44_100)
    let fromCD = cd.process(tone(frequency: 440, seconds: 1, sampleRate: 44_100, amplitude: 0.5)) + cd.finish()
    try expect(fromCD.count == 16_000, "One second at 44.1 kHz should become 16,000 samples, got \(fromCD.count)")
    let cdError = zip(fromCD[200..<15_800], ideal[200..<15_800]).map { abs($0 - $1) }.max() ?? 1
    try expect(cdError < 0.01, "Fractional rate conversion should keep a tone intact, worst error \(cdError)")
}

func testRecordingCaptionFiles() throws {
    try expect(!RecordingExportSettings.default.captionsEnabled, "Captions should be off by default")
    try expect(
        RecordingExportSettings(resolutionPreset: .p1080, bitRatePreset: .low, captionsEnabled: true).captionsEnabled,
        "Captions should be switchable per export"
    )

    try expect(
        RecordingCaptionScript.text(pages: ["one", "  ", "two\n", "three"], startingAt: 0) == "one\n\ntwo\n\nthree",
        "The script should cover the current page and the non-empty pages after it"
    )
    try expect(RecordingCaptionScript.text(pages: ["one", "two"], startingAt: 1) == "two", "The script should start at the page being read")
    try expect(RecordingCaptionScript.text(pages: ["one"], startingAt: 3).isEmpty, "An out-of-range page should give no script")

    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("CueRecordCaptionFiles-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

    let recordingURL = root.appendingPathComponent("ScreenRecord_2026-06-10_17-33-36.mov")
    let editedURL = root.appendingPathComponent("ScreenRecord_2026-06-10_17-33-36_edited.mov")
    for url in [recordingURL, editedURL] {
        try Data(url.lastPathComponent.utf8).write(to: url)
    }

    try expect(RecordingCaptionScript.save("  \n", forRecordingAt: recordingURL) == nil, "An empty script should not be saved")
    try expect(
        RecordingCaptionScript.existingURL(forRecordingAt: recordingURL, sessionDirectory: root) == nil,
        "A take recorded without a script should have none"
    )

    let scriptURL = RecordingCaptionScript.save("Hello world.", forRecordingAt: recordingURL)
    try expect(scriptURL?.lastPathComponent == "ScreenRecord_2026-06-10_17-33-36_script.txt", "The script should be saved beside the raw recording")
    try expect(
        RecordingCaptionScript.existingURL(forRecordingAt: recordingURL, sessionDirectory: root) == scriptURL,
        "The script should be found beside the raw recording"
    )

    // A take deleted before it was ever exported takes its script with it.
    let discardedURL = root.appendingPathComponent("ScreenRecord_2026-06-10_18-02-11.mov")
    try Data(discardedURL.lastPathComponent.utf8).write(to: discardedURL)
    let discardedScriptURL = RecordingCaptionScript.save("Never exported.", forRecordingAt: discardedURL)
    try RecordingArtifactOrganizer.deleteArtifacts(
        for: CapturedRecordingOutput(outputURL: discardedURL, cameraURL: nil, overlayMetadataURL: nil)
    )
    try expect(
        discardedScriptURL.map { !fileManager.fileExists(atPath: $0.path) } ?? false,
        "Deleting a take that was never exported should remove its saved script"
    )
    try expect(fileManager.fileExists(atPath: scriptURL?.path ?? ""), "Deleting one take should leave another take's script alone")

    // An export moves the raw files, script included, into raw_data.
    try RecordingArtifactOrganizer.moveRawArtifacts(in: root, keeping: editedURL)
    let rawDataURL = root.appendingPathComponent(RecordingArtifactOrganizer.rawDataDirectoryName, isDirectory: true)
    let movedRecordingURL = rawDataURL.appendingPathComponent(recordingURL.lastPathComponent)
    let movedScriptURL = RecordingCaptionScript.existingURL(forRecordingAt: movedRecordingURL, sessionDirectory: root)
    try expect(movedScriptURL?.deletingLastPathComponent().lastPathComponent == RecordingArtifactOrganizer.rawDataDirectoryName, "The script should follow the raw recording into raw_data")
    try expect(
        RecordingCaptionScript.existingURL(forRecordingAt: recordingURL, sessionDirectory: root)?.path == movedScriptURL?.path,
        "The script should still be found from the recording's original location"
    )
    try expect((try? String(contentsOf: movedScriptURL ?? root, encoding: .utf8)) == "Hello world.", "The saved script should keep its text")

    let subtitleURL = CaptionSRT.url(forVideoAt: editedURL)
    try expect(subtitleURL.lastPathComponent == "ScreenRecord_2026-06-10_17-33-36_edited.srt", "The .srt should sit beside the video with the same name")
    try Data("1\n".utf8).write(to: subtitleURL)

    // Deleting the take removes its script and subtitles with everything else.
    try RecordingArtifactOrganizer.deleteArtifacts(
        for: CapturedRecordingOutput(outputURL: movedRecordingURL, cameraURL: nil, overlayMetadataURL: nil)
    )
    try expect(!fileManager.fileExists(atPath: subtitleURL.path), "Deleting a take should remove its .srt")
    try expect(movedScriptURL.map { !fileManager.fileExists(atPath: $0.path) } ?? false, "Deleting a take should remove its saved script")
}

/// A protobuf length delimited field, for a stand-in model.
private func protobufField(_ number: Int, _ payload: Data) -> Data {
    var data = Data()
    func varint(_ value: Int) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }
    varint(number << 3 | 2)
    varint(payload.count)
    data.append(payload)
    return data
}

func testCaptionEnglishDecoder() throws {
    let tokens = "<blank> 0\nand@@ 1\n筑 2\nthe 3\n。 4\n' 5\n"
    let excluded = CaptionEnglishDecoder.excludedTokenIDs(tokens: tokens)
    try expect(excluded == [2, 4], "Only tokens that are not plain ASCII should be excluded: \(excluded)")

    func tensor(_ name: String, _ values: [Float]) -> Data {
        let raw = values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return protobufField(8, Data(name.utf8)) + protobufField(9, raw)
    }
    func model(biasName: String) -> Data {
        let other = protobufField(5, tensor("other.weight", [1, 1, 1, 1, 1, 1]))
        let bias = protobufField(5, tensor(biasName, [0.5, 0.5, 0.5, 0.5, 0.5, 0.5]))
        // Field 1 is a varint, which the reader has to step over.
        return Data([0x08, 0x07]) + protobufField(7, other + bias)
    }

    let original = model(biasName: "decoder.model.output_layer.bias")
    var patched = original
    try CaptionEnglishDecoder.exclude(excluded, from: &patched)
    try expect(patched.count == original.count, "The model should keep its size")
    let bias = [UInt8](patched.suffix(24))
    let values = stride(from: 0, to: 24, by: 4).map { offset in
        Float(bitPattern: (0..<4).reduce(UInt32(0)) { $0 | UInt32(bias[offset + $1]) << (8 * $1) })
    }
    try expect(values[2] < -1e29 && values[4] < -1e29, "The excluded tokens should be pushed far down")
    try expect([values[0], values[1], values[3], values[5]] == [0.5, 0.5, 0.5, 0.5], "Other tokens should be left alone")
    try expect(patched.prefix(original.count - 24) == original.prefix(original.count - 24), "Nothing else should change")

    for (input, ids) in [(model(biasName: "something.else"), excluded), (original, [6]), (Data("junk".utf8), excluded)] {
        var data = input
        var refused = false
        do { try CaptionEnglishDecoder.exclude(ids, from: &data) } catch { refused = true }
        try expect(refused && data == input, "An unexpected model should be refused and left as it was")
    }
}

func testCaptionEnglishOnlyRule() throws {
    func englishOnly(_ script: String) -> Bool {
        CaptionEnglishDecoder.applies(to: CaptionText.scriptWords(from: script))
    }

    for script in ["", "Hello world.", "Today we’re moving on — 50% done, café included。", "Hello [看镜头] world."] {
        try expect(englishOnly(script), "A script with no spoken Chinese should be heard as English only: \(script)")
    }
    for script in ["今天我们介绍导出功能。", "Today we look at 导出 settings.", "[pause] 好"] {
        try expect(!englishOnly(script), "A script with Chinese in it should keep both languages: \(script)")
    }
}

func runCaptionTests() throws {
    let tests: [(String, () throws -> Void)] = [
        ("CaptionScriptWords", testCaptionScriptWords),
        ("CaptionSpokenWordJoining", testCaptionSpokenWordJoining),
        ("CaptionAlignmentUsesScriptWording", testCaptionAlignmentUsesScriptWording),
        ("CaptionAlignmentFallsBackOffScript", testCaptionAlignmentFallsBackOffScript),
        ("CaptionRestoredWordTiming", testCaptionRestoredWordTiming),
        ("CaptionOffScriptAmongDroppedWords", testCaptionOffScriptAmongDroppedWords),
        ("CaptionLongRecording", testCaptionLongRecording),
        ("CaptionVoiceActivityAndTiming", testCaptionVoiceActivityAndTiming),
        ("CaptionCueLayoutAndSRT", testCaptionCueLayoutAndSRT),
        ("CaptionAudioResampler", testCaptionAudioResampler),
        ("RecordingCaptionFiles", testRecordingCaptionFiles),
        ("CaptionEnglishDecoder", testCaptionEnglishDecoder),
        ("CaptionEnglishOnlyRule", testCaptionEnglishOnlyRule)
    ]

    for (name, test) in tests {
        do {
            try test()
        } catch {
            throw TestFailure.failed("\(name): \(error)")
        }
    }
}
