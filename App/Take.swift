import AVKit
import SwiftUI

enum PromptSource: String {
    case microphone, blackmagic, recorder
}

@MainActor
final class Take: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate,
                  @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    enum Phase { case idle, preparing, island, floating, recording, saving }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    @Published private(set) var resumableText: String?
    @Published private(set) var clip: URL?
    private(set) var recorder: LocalRecorder?
    private var sourceText = ""
    @Published private(set) var inputName: String?
    @Published private(set) var events: [String] = []
    private var startedAt = 0.0
    private var background = false
    private var advancedInBackground = false
    private var lastMatch: TimeInterval?
    private var lastResult: TimeInterval?
    private var leftAt = 0.0
    private var pipSuspended = false
    private var streamStatus: String?

    private func summarizeBackgroundAudio() {
        guard background else { return }
        func stamp(_ time: TimeInterval?) -> String {
            guard let time, time >= leftAt else { return "–" }
            return "+\(Int(time - startedAt))s"
        }
        log("Last signal \(stamp(speech.lastSignal)) · speech \(stamp(lastResult)) · match \(stamp(lastMatch))")
    }

    private func log(_ event: String) {
        let seconds = Int(ProcessInfo.processInfo.systemUptime - startedAt)
        if events.count >= 80 { events.removeFirst() }
        events.append("+\(seconds)s  \(event)")
    }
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

    func clearMessage() { message = nil }

    func start(_ text: String, source: PromptSource, useIsland: Bool, preferPhone: Bool, resume: Bool = false) {
        let cameraStream = source == .blackmagic
        let recordHere = source == .recorder
        guard phase == .idle else { return }
        if !resume || resumableText != text { script = ScriptFollower(text) }
        sourceText = text
        resumableText = nil
        guard !script.isEmpty else { message = "Enter a script with a few words."; return }
        phase = .preparing
        message = nil
        inputName = nil
        events = []
        startedAt = ProcessInfo.processInfo.systemUptime
        background = false
        advancedInBackground = false
        pipSuspended = false
        lastMatch = nil
        lastResult = nil
        streamStatus = nil
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        log("Build \(build) · iOS \(UIDevice.current.systemVersion)")
        log(recordHere ? "Front camera · local movie" : cameraStream ? "Blackmagic · no mic requested" : (preferPhone ? "Requested iPhone mic" : "Automatic input"))
        speech.onStreamStatus = { [weak self] status in
            guard let self, self.streamStatus != status else { return }
            self.streamStatus = status
            self.message = status
            self.render()
        }
        speech.onStreamFailure = { [weak self] message in self?.stop(message, savePlace: true) }
        speech.onRoute = { [weak self] in self?.inputName = $0 }
        speech.onEvent = { [weak self] in self?.log($0) }
        speech.onNewUtterance = { [weak self] in self?.script.beginUtterance() }
        speech.onTranscript = { [weak self] transcript in
            guard let self, !self.paused, self.phase != .saving else { return }
            if self.lastResult == nil { self.log("First speech result") }
            self.lastResult = ProcessInfo.processInfo.systemUptime
            let old = self.script.position
            self.script.follow(transcript)
            if old != self.script.position {
                if self.lastMatch == nil { self.log("First script match") }
                self.lastMatch = self.lastResult
                if self.background && !self.advancedInBackground {
                    self.advancedInBackground = true
                    self.log("Matched speech in background")
                }
                self.render()
            }
        }
        speech.onAvailability = { [weak self] available in
            guard let self, self.phase != .idle, !self.paused else { return }
            self.busy = !available
            self.message = available ? nil : "Mic interrupted. Your place is saved."
            self.render()
        }

        startup = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.speech.authorize(needsMicrophone: recordHere || !cameraStream)
                try Task.checkCancellation()
                if recordHere {
                    guard await AVCaptureDevice.requestAccess(for: .video) else {
                        throw PromptError("Allow Camera for Lensline in Settings.")
                    }
                    try Task.checkCancellation()
                    let recorder = LocalRecorder(receive: try self.speech.localAudio()) { [weak self] issue in
                        self?.stop(issue, savePlace: true)
                    }
                    self.recorder = recorder
                    try await recorder.prepare()
                    try Task.checkCancellation()
                    self.phase = .recording
                    recorder.begin()
                    self.log("Local recording requested")
                } else if cameraStream { try self.speech.startCameraStream() }
                else { try await self.speech.start(preferPhone: preferPhone) }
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
                if recordHere { return }
                if useIsland && !cameraStream {
                    if self.island.start(self.currentCue, dismissed: { [weak self] in
                        self?.stop("Live Activity ended.", savePlace: true)
                    }) {
                        self.log("Island started")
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

    private func tick() {
        speech.checkInput()
        if let controller, phase == .floating, controller.isPictureInPictureSuspended != pipSuspended {
            pipSuspended = controller.isPictureInPictureSuspended
            log(pipSuspended ? "PiP suspended" : "PiP restored")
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
                log("PiP start requested")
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
        guard phase != .saving, phase != .idle else { return }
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
        summarizeBackgroundAudio()
        background = false
        if let recorder {
            self.recorder = nil
            phase = .saving
            message = "Saving…"
            let backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Finish movie")
            Task {
                let url = await recorder.finish()
                self.speech.stop()
                if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID) }
                self.clip = url
                self.phase = .idle
                let result: String
                if let url {
                    result = url.deletingLastPathComponent().standardizedFileURL.path == URL.documentsDirectory.standardizedFileURL.path
                        ? "Saved in Files → On My iPhone → Lensline."
                        : "Temporary movie. Share it now to save a copy."
                } else { result = "No movie saved." }
                self.log(result)
                self.message = [reason, result].compactMap { $0 }.joined(separator: " ")
            }
        } else {
            let verifyCamera = speech.cameraLinkActive
            speech.stop()
            log("Stopped")
            phase = .idle
            message = verifyCamera ? "Check that Live Stream is off in Blackmagic." : reason
        }
        inputName = nil
        display.clear()
        paused = false
        busy = false
        openingWindow = false
    }

    func becameActive() {
        summarizeBackgroundAudio()
        if background && phase != .idle { log("Returned to Lensline") }
        background = false
        speech.setBackground(false)
        if phase == .floating || phase == .island { speech.resumeIfInterrupted() }
    }

    func enteredBackground() {
        guard phase != .idle, phase != .saving else { return }
        if phase == .recording {
            stop("Camera closed in background.", savePlace: true)
            return
        }
        background = true
        leftAt = ProcessInfo.processInfo.systemUptime
        advancedInBackground = false
        log("Left Lensline")
        if phase == .floating || phase == .island { speech.setBackground(true) }
        if phase == .preparing && !openingWindow {
            stop("Wait for the prompt to open before switching apps.", savePlace: true)
        }
    }

    private var currentCue: PromptCue {
        let status: String?
        if busy { status = "Mic unavailable" }
        else if paused { status = "Paused" }
        else if let streamStatus { status = streamStatus }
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
        log(error)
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
        if pip === controller { log("PiP opening"); openingWindow = true }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller, phase == .preparing else { return }
        island.stop()
        log("PiP started")
        if background { speech.setBackground(true) }
        phase = .floating
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        log("PiP closed")
        pipFailed("Picture in Picture closed.")
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if pip === controller {
            log("PiP failed (\((error as NSError).code))")
            pipFailed(error.localizedDescription)
        }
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
        log(playing ? "PiP requested play" : "PiP requested pause")
        busy = false
        message = streamStatus
        speech.setPaused(paused)
        render()
        pip.invalidatePlaybackState()
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}
