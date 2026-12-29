import Foundation

/// Only the visible text crosses into the widget. The script and audio stay in the app.
struct PromptCue: Codable, Hashable {
    let spoken: String
    let remaining: String
    let preview: String
    let status: String?

    var lastWord: String { String(spoken.split(separator: " ").last ?? "") }
    var nextWord: String {
        String((remaining.isEmpty ? preview : remaining).split(separator: " ").first ?? "")
    }
    var line: String { spoken + remaining }
    var atBreak: Bool { remaining.isEmpty && !preview.isEmpty }
    var micInterrupted: Bool { status == "Mic unavailable" }
    var secondLine: String { micInterrupted && !preview.isEmpty ? preview : status ?? preview }

    // Leave room for JSON escaping and long pasted tokens within ActivityKit's 4 KB budget.
    var compactPayload: Self {
        func bounded(_ text: String) -> String {
            guard text.utf8.count > 256 else { return text }
            var result = ""
            for c in text {
                if result.utf8.count + c.utf8.count > 253 { break }
                result.append(c)
            }
            return result + "…"
        }
        return Self(spoken: bounded(spoken), remaining: bounded(remaining),
                    preview: bounded(preview), status: status)
    }
}

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

@available(iOS 16.2, *)
struct PromptAttributes: ActivityAttributes {
    typealias ContentState = PromptCue
}
#endif
