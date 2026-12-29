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
    private var clock: PromptClock?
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

    func start(_ text: String, useIsland: Bool, timedSpeed: Int? = nil, resume: Bool = false) {
        guard phase == .idle else { return }
        if !resume || resumableText != text { script = ScriptFollower(text) }
        sourceText = text
        resumableText = nil
        clock = useIsland ? nil : timedSpeed.map { PromptClock(wordsPerMinute: $0) }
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
            guard let self, self.phase != .idle, self.clock == nil, !self.paused else { return }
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
                if self.clock == nil {
                    try await self.speech.authorize()
                    try Task.checkCancellation()
                    try self.speech.start()
                } else {
                    try self.enablePlayback()
                }
                try Task.checkCancellation()
                self.render()
                let timer = Timer(timeInterval: self.clock == nil ? 0.4 : 0.1, repeats: true) { [weak self] _ in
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
        if clock == nil {
            speech.checkInput()
        } else if phase == .floating, !paused, !script.finished {
            let countdown = clock?.leadIn.rounded(.up)
            if clock?.tick(at: ProcessInfo.processInfo.systemUptime) == true {
                script.advancePrintedWord()
                render()
                return
            } else if countdown != clock?.leadIn.rounded(.up) {
                render()
                return
            }
        }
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
        if self.phase == .preparing { self.pipFailed("The floating window didn’t open. Try again.") }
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
        clock = nil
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
        else if let clock, clock.leadIn > 0 { status = "Starting in \(Int(ceil(clock.leadIn)))…" }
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

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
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
        if clock != nil {
            clock?.resetTick()
        } else if playing {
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
