#if arch(wasm32)
import SwiftUI

// The WebAssembly preview has no microphone or AVKit window. Feed partial
// transcripts into the same follower used by the on-device recognizer.
final class Take: ObservableObject {
    enum Phase { case idle, prompting }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    @Published private(set) var script = ScriptFollower("")
    @Published var transcript = ""

    func start(_ text: String) {
        script = ScriptFollower(text)
        guard !script.isEmpty else { message = "Enter a script with a few words."; return }
        message = nil
        transcript = ""
        phase = .prompting
    }

    func stop() {
        message = nil
        phase = .idle
    }

    func match() {
        let previous = script.position
        script.follow(transcript)
        message = previous == script.position ? "No new words matched. Try the next word." : nil
    }

    func readNext() {
        guard let word = nextWord else { return }
        script.beginUtterance()
        transcript = word
        match()
    }

    var line: String { script.lines.first ?? "" }

    var highlight: Range<String.Index>? {
        guard let active = script.activeWord else { return nil }
        return Range(active, in: line)
    }

    var nextWord: String? {
        highlight.map { String(line[$0]) }
    }
}
#else
import AVKit
import SwiftUI

@MainActor
final class Take: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate,
                  @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    enum Phase { case idle, preparing, floating }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    let display = PromptDisplay()
    private let speech = SpeechInput()
    private var script = ScriptFollower("")
    private var controller: AVPictureInPictureController?
    private var startup: Task<Void, Never>?
    private var frames: Timer?
    private var paused = false
    private var busy = false
    private var openingWindow = false

    func start(_ text: String) {
        guard phase == .idle else { return }
        script = ScriptFollower(text)
        guard !script.isEmpty else { message = "Enter a script with a few words."; return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            message = "Picture in Picture is unavailable on this device."; return
        }
        phase = .preparing
        message = nil
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: display.layer,
                                                               playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        controller = pip
        pip.delegate = self
        pip.requiresLinearPlayback = true
        speech.onNewUtterance = { [weak self] in self?.script.beginUtterance() }
        speech.onTranscript = { [weak self] transcript in
            guard let self, !self.paused else { return }
            let old = self.script.position
            self.script.follow(transcript)
            if old != self.script.position { self.render() }
        }
        speech.onAvailability = { [weak self] available in
            self?.busy = !available
            self?.render()
        }

        startup = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.speech.authorize()
                try Task.checkCancellation()
                try self.speech.start()
                try Task.checkCancellation()
                let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.phase != .idle else { return }
                        self.speech.checkInput()
                        if !self.display.enqueue() { self.stop("Couldn’t display the script.") }
                    }
                }
                self.frames = timer
                RunLoop.main.add(timer, forMode: .common)
                for _ in 0..<60 {
                    if pip.isPictureInPicturePossible { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                try Task.checkCancellation()
                guard pip.isPictureInPicturePossible else {
                    throw PromptError("Picture in Picture couldn’t start. Return to Lensline and try again.")
                }
                self.openingWindow = true
                pip.startPictureInPicture()
                try await Task.sleep(nanoseconds: 6_000_000_000)
                if self.phase == .preparing { self.stop("The floating window didn’t open. Try again.") }
            } catch {
                if !Task.isCancelled { self.stop(error.localizedDescription) }
            }
        }
    }

    func stop(_ reason: String? = nil) {
        startup?.cancel()
        startup = nil
        frames?.invalidate()
        frames = nil
        let pip = controller
        controller = nil
        pip?.delegate = nil
        pip?.stopPictureInPicture()
        pip?.contentSource = nil
        speech.stop()
        display.clear()
        phase = .idle
        message = reason
        paused = false
        busy = false
        openingWindow = false
    }

    func becameActive() {
        if phase == .floating && !paused { speech.resumeIfInterrupted() }
    }

    func enteredBackground() {
        if phase == .preparing && !openingWindow { stop() }
    }

    private func render() {
        let status: String?
        if busy { status = "Mic unavailable" }
        else if paused { status = "Paused" }
        else if script.finished { status = "End of script" }
        else { status = nil }
        guard display.draw(lines: script.lines, activeWord: script.activeWord, status: status),
              display.enqueue() else {
            stop("Couldn’t display the script.")
            return
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        phase = .floating
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        if pip === controller { stop() }
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if pip === controller { stop(error.localizedDescription) }
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        done(true)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool { paused }

    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        guard pip === controller, paused == playing else { return }
        paused = !playing
        if playing {
            do { try speech.start() } catch { speech.stop(); busy = true }
        } else {
            speech.stop()
            busy = false
        }
        render()
        pip.invalidatePlaybackState()
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}
#endif
