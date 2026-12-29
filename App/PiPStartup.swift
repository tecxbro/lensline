import Foundation

/// One gate per user action. A transient true during AVKit setup is insufficient.
/// The caller stops polling on willStart, cancellation or a terminal callback.
struct PiPStartup {
    private var readySince: TimeInterval?
    private var lastRequest: TimeInterval?
    private var retried = false
    var requested: Bool { lastRequest != nil }

    mutating func shouldRequest(ready: Bool, at now: TimeInterval) -> Bool {
        guard ready else { readySince = nil; return false }
        guard let readySince else { readySince = now; return false }
        guard now - readySince >= 0.12, !retried else { return false }
        if let lastRequest {
            // A silent rejection has no callback. Retry just once, and only
            // while the same controller is still eligible and unacknowledged.
            guard now - lastRequest >= 1 else { return false }
            retried = true
        }
        lastRequest = now
        return true
    }
}
