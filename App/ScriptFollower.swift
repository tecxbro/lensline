import Foundation

/// Each partial result replaces the previous transcript for the same recognition task.
/// Track its cursor history so repeated callbacks and revised words don't advance twice.
struct ScriptFollower {
    private let words: [String]
    private let phrases: [String]
    private let phraseForWord: [Int]
    private let wordRanges: [NSRange]
    private var previousTranscript: [String] = []
    private var positions: [Int] = [0]
    private(set) var position = 0

    init(_ script: String) {
        var vocabulary: [String] = []
        var rows: [String] = []
        var indices: [Int] = []
        var ranges: [NSRange] = []
        var row = ""
        for line in script.components(separatedBy: .newlines) {
            for printed in line.split(whereSeparator: { $0.isWhitespace }) {
                let tokens = Self.tokens(String(printed))
                guard !tokens.isEmpty else { continue }
                if !row.isEmpty && row.count + printed.count > 24 {
                    rows.append(row)
                    row = ""
                }
                if !row.isEmpty { row += " " }
                let range = NSRange(location: row.utf16.count, length: printed.utf16.count)
                ranges.append(contentsOf: Array(repeating: range, count: tokens.count))
                row += printed
                vocabulary.append(contentsOf: tokens)
                indices.append(contentsOf: Array(repeating: rows.count, count: tokens.count))
                if printed.last.map({ ".!?;:".contains($0) }) == true {
                    rows.append(row)
                    row = ""
                }
            }
            if !row.isEmpty { rows.append(row); row = "" }
        }
        words = vocabulary
        phrases = rows
        phraseForWord = indices
        wordRanges = ranges
    }

    var isEmpty: Bool { words.isEmpty }
    var finished: Bool { !isEmpty && position == words.count }
    func cue(status: String? = nil) -> PromptCue {
        guard !isEmpty else {
            return PromptCue(spoken: "", remaining: "", preview: "", status: status)
        }
        // Keep the last spoken word visible until the first word on the new line arrives.
        let row = phraseForWord[max(0, position - 1)]
        let text = phrases[row] as NSString
        let cut: Int
        if position == 0 { cut = 0 }
        else if !finished && phraseForWord[position] == row {
            // One printed word may have multiple speech tokens (e.g. "on-device").
            cut = wordRanges[position].location
        } else { cut = text.length }
        return PromptCue(spoken: text.substring(to: cut), remaining: text.substring(from: cut),
                         preview: row + 1 < phrases.count ? phrases[row + 1] : "", status: status)
    }

    var activeWord: NSRange? { position < wordRanges.count ? wordRanges[position] : nil }
    var lines: [String] {
        guard !words.isEmpty else { return [] }
        let row = phraseForWord[min(position, words.count - 1)]
        return Array(phrases[row..<min(row + 2, phrases.count)])
    }

    mutating func beginUtterance() {
        positions = [position]
        previousTranscript = []
    }

    mutating func advancePrintedWord() {
        guard position < words.count else { return }
        let row = phraseForWord[position]
        let range = wordRanges[position]
        repeat { position += 1 }
        while position < words.count && phraseForWord[position] == row && wordRanges[position] == range
        beginUtterance()
    }

    mutating func follow(_ transcript: String) {
        let incoming = Self.tokens(transcript)
        guard incoming != previousTranscript else { return }
        var shared = zip(incoming, previousTranscript).prefix(while: { $0.0 == $0.1 }).count
        // Some recognizers discard the previous segment after a long silence.
        if (shared == 0 || positions[shared] < position), position > positions[0], incoming.count >= 2,
           words.dropFirst(position).starts(with: incoming.prefix(2)) {
            beginUtterance()
            shared = 0
        }
        // Re-evaluate the last shared word: new context may complete a two-word anchor.
        let start = max(0, shared - 1)
        positions.removeSubrange((start + 1)..<positions.count)
        var cursor = positions[start]
        for i in start..<incoming.count {
            if cursor < words.count && incoming[i] == words[cursor] {
                cursor += 1
            } else if i + 1 < incoming.count && cursor + 2 < words.count {
                // Allow a short omission, but require two adjacent words to reacquire.
                let last = min(cursor + 5, words.count - 2)
                if let anchor = ((cursor + 1)...last).first(where: {
                    words[$0] == incoming[i] && words[$0 + 1] == incoming[i + 1]
                }) {
                    cursor = anchor + 1
                }
            }
            positions.append(cursor)
        }
        position = max(position, cursor)
        previousTranscript = incoming
    }

    private static func tokens(_ text: String) -> [String] {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                      locale: Locale(identifier: "en_US"))
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
        return normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}

/// A route reconfiguration can stop the engine without interrupting the session.
/// Only retry those transient failures. A system interruption takes precedence.
struct InputRecovery {
    private(set) var blocked = false
    private(set) var deadline: TimeInterval?
    private var attempts = 0

    mutating func interruptionBegan() {
        blocked = true
        deadline = nil
    }

    mutating func schedule(at now: TimeInterval) {
        guard !blocked, deadline == nil, attempts < 3 else { return }
        deadline = now + [0.35, 0.8, 1.6][attempts]
    }

    mutating func retryDue(at now: TimeInterval) -> Bool {
        guard !blocked, let deadline, now >= deadline else { return false }
        self.deadline = nil
        attempts += 1
        return true
    }
}

/// Only used when the user explicitly selects microphone-free PiP.
struct PromptClock {
    let wordsPerMinute: Int
    var leadIn: TimeInterval = 5
    private var elapsed: TimeInterval = 0
    private var last: TimeInterval?

    init(wordsPerMinute: Int) { self.wordsPerMinute = min(240, max(60, wordsPerMinute)) }

    mutating func resetTick() { last = nil }

    mutating func tick(at now: TimeInterval) -> Bool {
        defer { last = now }
        guard let last else { return false }
        // Never fast-forward through the script after suspension or a pause.
        let delta = max(0, min(now - last, 0.5))
        if leadIn > 0 {
            leadIn = max(0, leadIn - delta)
            return false
        }
        elapsed += delta
        let interval = 60 / Double(wordsPerMinute)
        guard elapsed >= interval else { return false }
        elapsed -= interval
        return true
    }
}
