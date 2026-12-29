import ActivityKit
import Foundation

@MainActor
final class IslandSession {
    private var submit: ((PromptCue) -> Void)?
    private var finish: (() -> Void)?
    private var observer: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var pending: PromptCue?
    private var last: PromptCue?
    var isActive: Bool { finish != nil }

    func start(_ cue: PromptCue, dismissed: @escaping () -> Void) -> Bool {
        guard #available(iOS 16.2, *), ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        let initial = cue.compactPayload
        guard let activity = try? Activity.request(
            attributes: PromptAttributes(),
            content: ActivityContent(state: initial, staleDate: nil),
            pushType: nil
        ) else { return false }
        last = initial
        finish = { Task { await activity.end(nil, dismissalPolicy: .immediate) } }
        observer = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard !Task.isCancelled, self != nil else { return }
                if state == .ended || state == .dismissed { dismissed(); return }
            }
        }
        // Deliver the latest partial result in order, coalescing updates during a write.
        submit = { [weak self] next in
            guard let self, self.last != next else { return }
            self.last = next
            self.pending = next
            guard self.writer == nil else { return }
            self.writer = Task { [weak self] in
                while let self, !Task.isCancelled, let current = self.pending {
                    self.pending = nil
                    await activity.update(ActivityContent(state: current, staleDate: nil))
                }
                if !Task.isCancelled { self?.writer = nil }
            }
        }
        return true
    }

    func update(_ cue: PromptCue) { submit?(cue.compactPayload) }

    func stop() {
        observer?.cancel()
        observer = nil
        writer?.cancel()
        writer = nil
        pending = nil
        last = nil
        submit = nil
        finish?()
        finish = nil
    }

    static func clearOrphans() {
        guard #available(iOS 16.2, *) else { return }
        for old in Activity<PromptAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
