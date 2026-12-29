import AVKit
import SwiftUI

@MainActor
final class Take: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate,
                  @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    enum Phase { case idle, preparing, island, floating }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    @Published private(set) var resumableText: String?
    private var sourceText = ""
    private var playbackOnly = false
    let display = PromptDisplay()
    private let speech = SpeechInput()
    private let island = IslandSession()
    private var script = ScriptFollower("")
    private var controller: AVPictureInPictureController?
    private var startup: Task<Void, Never>?
    private var frames: Timer?
    private var paused = false
    private var busy = false
    private var openingWindow = false

    override init() {
        super.init()
        IslandSession.clearOrphans()
    }

    func start(_ text: String, useIsland: Bool, resume: Bool = false) {
        guard phase == .idle else { return }
        if !resume || resumableText != text { script = ScriptFollower(text) }
        sourceText = text
        resumableText = nil
        guard !script.isEmpty else { message = "Enter a script with a few words."; return }
        phase = .preparing
        message = nil
        speech.onNewUtterance = { [weak self] in self?.script.beginUtterance() }
        speech.onTranscript = { [weak self] transcript in
            guard let self, !self.paused else { return }
            let old = self.script.position
            self.script.follow(transcript)
            if old != self.script.position { self.render() }
        }
        speech.onAvailability = { [weak self] available in
            guard let self, self.phase != .idle, !self.paused else { return }
            self.busy = !available
            if !available && self.phase == .floating && self.speech.systemInterrupted {
                try? self.enablePlayback()
            } else if available {
                self.playbackOnly = false
            }
            self.message = available ? nil : "Mic interrupted. Your place is saved."
            self.render()
        }

        startup = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.speech.authorize()
                try Task.checkCancellation()
                try self.speech.start()
                try Task.checkCancellation()
                self.render()
                let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.phase != .idle else { return }
                        self.tick()
                    }
                }
                self.frames = timer
                RunLoop.main.add(timer, forMode: .common)
                if useIsland {
                    if self.island.start(self.currentCue, dismissed: { [weak self] in
                        self?.stop("Live Activity ended.", savePlace: true)
                    }) {
                        self.phase = .island
                        return
                    }
                    self.message = "Live Activities unavailable. Using Picture in Picture."
                }
                try await self.openPiP()
            } catch {
                if !Task.isCancelled { self.stop(error.localizedDescription, savePlace: true) }
            }
        }
    }

    private func enablePlayback() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try session.setActive(true)
        playbackOnly = true
    }

    private func tick() {
        speech.checkInput()
        // The camera may briefly flush the display layer. Never end a Live
        // Activity because a separate inline video preview missed a frame.
        if phase != .island, !display.enqueue() { render() }
    }

    func switchToPiP() {
        guard phase == .island else { return }
        phase = .preparing
        startup = Task { [weak self] in
            guard let self else { return }
            do { try await self.openPiP() }
            catch { if !Task.isCancelled { self.pipFailed(error.localizedDescription) } }
        }
    }

    private func openPiP() async throws {
        try Task.checkCancellation()
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            throw PromptError("Picture in Picture is unavailable on this device.")
        }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: display.layer,
                                                               playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        controller = pip
        pip.delegate = self
        pip.requiresLinearPlayback = true
        // AVKit can report possible during controller initialization, before
        // the system PiP window can accept a request. Wait for a rendered
        // preview and stable eligibility across separate main-loop turns.
        var gate = PiPStartup()
        for _ in 0..<120 {
            try Task.checkCancellation()
            guard controller === pip, phase == .preparing else { return }
            if pip.isPictureInPictureActive {
                pictureInPictureControllerDidStartPictureInPicture(pip)
                return
            }
            let ready = display.readyForPiP && pip.isPictureInPicturePossible
                && UIApplication.shared.applicationState == .active
            if !openingWindow && gate.shouldRequest(ready: ready, at: ProcessInfo.processInfo.systemUptime) {
                pip.startPictureInPicture()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard controller === pip, phase == .preparing else { return }
        if pip.isPictureInPictureActive {
            pictureInPictureControllerDidStartPictureInPicture(pip)
        } else {
            pipFailed(gate.requested ? "The floating window didn’t open. Try again."
                                     : "Picture in Picture isn’t ready. Return to Lensline and try again.")
        }
    }

    func stop(_ reason: String? = nil, savePlace: Bool = false) {
        resumableText = savePlace && script.position > 0 && !script.finished ? sourceText : nil
        island.stop()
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
        if playbackOnly {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            playbackOnly = false
        }
        display.clear()
        phase = .idle
        message = reason
        paused = false
        busy = false
        openingWindow = false
    }

    func becameActive() {
        if (phase == .floating || phase == .island) && !paused { speech.resumeIfInterrupted() }
    }

    func enteredBackground() {
        if phase == .preparing && !openingWindow && controller == nil {
            stop("Wait for the prompt to open before switching apps.", savePlace: true)
        }
    }

    private var currentCue: PromptCue {
        let status: String?
        if busy { status = "Mic unavailable" }
        else if paused { status = "Paused" }
        else if script.finished { status = "End of script" }
        else { status = nil }
        return script.cue(status: status)
    }

    private func render() {
        let cue = currentCue
        island.update(cue)
        if display.draw(cue) { _ = display.enqueue() }
    }

    private func pipFailed(_ error: String) {
        if island.isActive {
            startup?.cancel()
            controller?.delegate = nil
            controller?.stopPictureInPicture()
            controller?.contentSource = nil
            controller = nil
            openingWindow = false
            phase = .island
            message = error
        } else {
            stop(error, savePlace: true)
        }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pip: AVPictureInPictureController) {
        if pip === controller { openingWindow = true }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller, phase == .preparing else { return }
        island.stop()
        phase = .floating
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        if pip === controller { pipFailed("Picture in Picture closed.") }
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if pip === controller { pipFailed(error.localizedDescription) }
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
            do {
                try speech.start()
                playbackOnly = false
                busy = false
            } catch {
                speech.stop()
                try? enablePlayback()
                busy = true
            }
        } else {
            speech.stop()
            try? enablePlayback()
            busy = false
            message = nil
        }
        render()
        pip.invalidatePlaybackState()
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}
