import AVFoundation
import Foundation
import Speech

struct PromptError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// A route change can leave an apparently running engine with no input callbacks.
private final class AudioHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ProcessInfo.processInfo.systemUptime

    private var current: SFSpeechAudioBufferRecognitionRequest?
    private var received = false
    private var signalTime: TimeInterval?

    func replace(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { current = request }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        // iOS can deliver valid frames containing only zeros. Keep just a
        // timestamp, never a copy of a sample or a recording.
        var signal = false
        if let data = buffer.floatChannelData {
            for channel in 0..<Int(buffer.format.channelCount) {
                for i in 0..<Int(buffer.frameLength) where data[channel][i * buffer.stride] != 0 {
                    signal = true
                    break
                }
                if signal { break }
            }
        }
        let request = lock.withLock {
            received = true
            last = ProcessInfo.processInfo.systemUptime
            if signal { signalTime = last }
            return current
        }
        request?.append(buffer)
    }

    func append(_ sample: CMSampleBuffer) {
        let request = lock.withLock {
            received = true
            last = ProcessInfo.processInfo.systemUptime
            return current
        }
        request?.appendAudioSampleBuffer(sample)
    }

    var hasAudio: Bool { lock.withLock { received } }
    var lastSignal: TimeInterval? { lock.withLock { signalTime } }

    var stalled: Bool {
        lock.withLock { ProcessInfo.processInfo.systemUptime - last > 3 }
    }
}

/// The audio thread only appends buffers to its own request. All lifecycle work
/// and transcription callbacks are serialized on the main actor.
@MainActor
final class SpeechInput {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var engine = AVAudioEngine()
    private var heartbeat: AudioHeartbeat?
    private let session = AVAudioSession.sharedInstance()
    private var task: SFSpeechRecognitionTask?
    private var tapInstalled = false
    private var monitoring = false
    private var local = false
    private var camera: CameraStream?
    private var cameraTask: Task<Void, Never>?
    private var bridge: Task<Void, Never>?
    private var listening = false
    private var connected = false
    private var background = false
    private var allowStreamAudio = false
    var cameraLinkActive: Bool { camera != nil && bridge != nil }
    private var cameraRate: Double = 0
    private var cameraRetryAt = 0.0
    var onStreamStatus: ((String?) -> Void)?
    var onStreamFailure: ((String) -> Void)?
    private var recovery = InputRecovery()
    private var preferPhone = false
    private var paused = false
    private var lastPort: AVAudioSession.Port?
    var onRoute: ((String?) -> Void)?
    var onEvent: ((String) -> Void)?
    private var engineObserver: NSObjectProtocol?
    private var startedAt = 0.0
    private var available = false
    private var generation = UUID()
    private var sessionID = UUID()
    private var lastStart = Date.distantPast
    private var waiting = false
    private var starting = false
    private var previousSignal: TimeInterval?
    var lastSignal: TimeInterval? { heartbeat?.lastSignal ?? previousSignal }
    private var observers: [NSObjectProtocol] = []
    var onTranscript: ((String) -> Void)?
    var onNewUtterance: (() -> Void)?
    var onAvailability: ((Bool) -> Void)?

    func authorize(needsMicrophone: Bool) async throws {
        guard recognizer?.supportsOnDeviceRecognition == true else {
            throw PromptError("On-device English recognition is unavailable on this iPhone.")
        }
        let authorized = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard authorized == .authorized else {
            throw PromptError("Allow Speech Recognition for Lensline in Settings to follow your script.")
        }
        try Task.checkCancellation()
        guard needsMicrophone else { return }
        let mic = await withCheckedContinuation { continuation in
            session.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard mic else { throw PromptError("Allow Microphone for Lensline in Settings to follow your script.") }
    }

    // Blackmagic is the only recording client. The app's session supports the
    // PiP video only. Never try to take the mic if streaming is interrupted.
    func startCameraStream() throws {
        guard !monitoring else { return }
        guard bridge == nil else { throw PromptError("Finishing previous take. Try again in a moment.") }
        try configure(.playback, mode: .moviePlayback)
        monitoring = true
        previousSignal = nil
        cameraRetryAt = 0
        cameraRate = 0
        let stream = CameraStream()
        camera = stream
        onStreamStatus?("Open Blackmagic Camera")
        observeAudio()
        cameraTask = Task { [weak self] in
            for await event in stream.events() {
                guard let self, self.camera === stream, !Task.isCancelled else { return }
                switch event {
                case .listening:
                    self.onEvent?("Listening on iPhone loopback")
                    self.listening = true
                    self.beginHandoffIfReady()
                case .connected:
                    self.connected = true
                    self.onEvent?("Local stream connected")
                    if self.allowStreamAudio { self.resetStream("Waiting for audio") }
                case .disconnected:
                    self.connected = false
                    self.onEvent?("Stream disconnected")
                    if self.allowStreamAudio { self.resetStream("Stream disconnected") }
                case .invalidAudio:
                    self.onEvent?("AAC decoding failed")
                    if self.allowStreamAudio { self.resetStream("Check audio format") }
                case .failure(let message):
                    self.onEvent?(message)
                    self.onStreamFailure?(message)
                    return
                case .samples(let pcm):
                    if self.allowStreamAudio && !self.paused { self.acceptCameraAudio(pcm) }
                }
            }
        }
    }

    func setBackground(_ value: Bool) {
        background = value
        if value { beginHandoffIfReady() }
        else if bridge != nil { bridge?.cancel() }
    }

    private func beginHandoffIfReady() {
        guard background, listening, let camera, bridge == nil else { return }
        listening = false // One handoff per Start, including after cleanup or failure.
        let id = sessionID
        let control = CameraControl { [weak self] event in
            if self?.sessionID == id { self?.onEvent?(event) }
        }
        bridge = Task { [weak self] in
            guard let self else { return }
            var status = "Take complete"
            do {
                self.onStreamStatus?("Connecting to camera…")
                for attempt in 0..<20 {
                    try Task.checkCancellation()
                    do { try await control.connect(); break }
                    catch let error as URLError where [.cannotConnectToHost, .timedOut, .networkConnectionLost].contains(error.code) && attempt < 19 {
                        try await Task.sleep(nanoseconds: 600_000_000)
                    }
                }
                try Task.checkCancellation()
                self.onEvent?("Camera control connected")
                try await control.start()
                try Task.checkCancellation()
                self.allowStreamAudio = true
                self.onStreamStatus?(self.connected ? "Waiting for audio" : "Starting stream…")
                var recorded = false
                var failures = 0
                var missingSince: TimeInterval?
                while true {
                    try await Task.sleep(nanoseconds: 750_000_000)
                    if self.cameraRate == 0 && !self.paused && !recorded {
                        let now = ProcessInfo.processInfo.systemUptime
                        if let missingSince, now - missingSince > 12 { throw PromptError("No camera audio") }
                        if missingSince == nil { missingSince = now }
                    } else { missingSince = nil }
                    do {
                        let recording = try await control.isRecording()
                        try Task.checkCancellation()
                        failures = 0
                        if recording && !recorded { self.onEvent?("Camera reports recording") }
                        if recorded && !recording {
                            self.onEvent?("Camera reports recording ended")
                            break
                        }
                        recorded = recording
                    } catch {
                        failures += 1
                        // A dropped control connection must not kill a working feed.
                        if failures == 3 { self.onEvent?("Camera control lost") }
                        if failures >= 3 && self.cameraRate == 0 && !self.paused { throw error }
                    }
                }
            } catch {
                if Task.isCancelled { status = "Camera link ended" }
                else if let issue = error as? PromptError { status = issue.message }
                else if let issue = error as? CameraHTTPError { status = "Camera HTTP \(issue.status)" }
                else if error is URLError { status = "Check HTTP Server" }
                else { status = "Camera API unavailable" }
                if self.sessionID == id {
                    let ns = error as NSError
                    self.onEvent?("\(status) (\(ns.domain) \(ns.code))")
                }
            }
            if self.camera === camera {
                self.allowStreamAudio = false
                self.resetStream("Closing camera link…")
            }
            let clean = await Task { await control.finish() }.value
            camera.stop()
            if self.sessionID == id {
                let result = clean ? status : "Check Live Stream"
                self.onEvent?(clean ? "Camera link closed" : "Verify Live Stream is off and check platform")
                self.onStreamStatus?(result)
            }
            self.bridge = nil
        }
    }

    private func resetStream(_ status: String) {
        endRecognition()
        cameraRate = 0
        onRoute?(nil)
        onStreamStatus?(status)
    }

    private func acceptCameraAudio(_ pcm: AVAudioPCMBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= cameraRetryAt else { return }
        if heartbeat == nil || cameraRate != pcm.format.sampleRate {
            endRecognition()
            let pulse = AudioHeartbeat()
            do { try startRecognition(pulse) }
            catch {
                cameraRetryAt = now + 2
                onEvent?("Speech recognition unavailable")
                onStreamStatus?("Speech unavailable")
                return
            }
            heartbeat = pulse
            cameraRate = pcm.format.sampleRate
            onRoute?("Blackmagic stream")
            onEvent?("Camera audio · \(Int(cameraRate)) Hz")
            onStreamStatus?(nil)
        }
        heartbeat?.append(pcm)
    }

    func localAudio() throws -> (CMSampleBuffer) -> Void {
        try configure(.playAndRecord, mode: .videoRecording)
        local = true
        monitoring = true
        previousSignal = nil
        observeAudio()
        reportRoute()
        let pulse = AudioHeartbeat()
        heartbeat = pulse
        try startRecognition(pulse)
        return { sample in pulse.append(sample) }
    }

    func start(preferPhone: Bool) async throws {
        guard !monitoring else { return }
        self.preferPhone = preferPhone
        try activate()
        monitoring = true
        starting = true
        previousSignal = nil
        let id = sessionID
        observeAudio()
        do {
            // Only the foreground Start button may request a route change.
            // Never reassert it over the camera on a background retry.
            if preferPhone {
                guard let phone = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
                    throw PromptError("iPhone mic unavailable. Choose Automatic or check the connected mic.")
                }
                try session.setPreferredInput(phone)
                // Changing the preference can return before the route settles.
                for _ in 0..<20 {
                    if session.currentRoute.inputs.first?.portType == .builtInMic || recovery.blocked { break }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            } else if session.preferredInput != nil {
                try session.setPreferredInput(nil)
            }
            try Task.checkCancellation()
            guard sessionID == id, !recovery.blocked else { throw PromptError("Mic interrupted during startup.") }
            starting = false
            try startEngine()
        } catch {
            if sessionID == id { stop() }
            throw error
        }
    }

    private func activate() throws {
        try configure(.playAndRecord, mode: .default)
        recovery.activated()
    }

    private func configure(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode) throws {
        do {
            try session.setCategory(category, mode: mode, options: [.mixWithOthers])
            try session.setActive(true)
            onEvent?("Active · \(category.rawValue) · \(Int(session.sampleRate)) Hz")
        } catch {
            let ns = error as NSError
            onEvent?("Activation failed (\(ns.domain) \(ns.code))")
            throw error
        }
    }

    private func reportRoute() {
        let port = session.currentRoute.inputs.first?.portType
        guard port != lastPort else { return }
        lastPort = port
        // Avoid logging user-assigned accessory names or device identifiers.
        let name: String?
        switch port {
        case .builtInMic: name = "iPhone mic"
        case .bluetoothHFP, .bluetoothLE: name = "Bluetooth mic"
        case .usbAudio: name = "USB audio"
        case .headsetMic: name = "Headset mic"
        case nil: name = nil
        default: name = "External input"
        }
        onRoute?(name)
        onEvent?(name ?? "No input route")
    }

    private func startEngine() throws {
        reportRoute()
        guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty else {
            throw PromptError("Mic unavailable")
        }
        guard !preferPhone || lastPort == .builtInMic else {
            throw PromptError("iOS routed a different mic. Select Automatic to follow that input.")
        }
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              format.sampleRate > 0, format.channelCount > 0 else { throw PromptError("Mic unavailable") }
        let pulse = AudioHeartbeat()
        heartbeat = pulse
        try startRecognition(pulse)
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: nil) { [weak self] _ in
            // Never dismantle an engine synchronously on its notification thread.
            Task { @MainActor in
                guard let self, self.heartbeat === pulse, !self.engine.isRunning else { return }
                self.hold("Engine configuration changed")
            }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            pulse.append(buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        startedAt = ProcessInfo.processInfo.systemUptime
        waiting = false
    }

    // Speech tasks can finish while the hardware is still healthy. Rotate the
    // request in place so we don't release and reacquire the mic in the background.
    private func startRecognition(_ pulse: AudioHeartbeat) throws {
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw PromptError("On-device speech recognition is unavailable.")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        let id = UUID()
        generation = id
        lastStart = Date()
        onEvent?("On-device speech started")
        onNewUtterance?()
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let words = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                if let words { self.onTranscript?(words) }
                if final { self.onEvent?("Speech final") }
                guard self.generation == id, final || error != nil else { return }
                if let error = error as NSError? { self.onEvent?("Speech error (\(error.domain) \(error.code))") }
                if self.local {
                    if Date().timeIntervalSince(self.lastStart) > 1 {
                        do { try self.startRecognition(pulse); return } catch {}
                    }
                    self.onStreamFailure?("Speech stopped. Check your clip.")
                    return
                }
                if self.camera != nil {
                    if error != nil && Date().timeIntervalSince(self.lastStart) < 2 {
                        self.cameraRetryAt = ProcessInfo.processInfo.systemUptime + 2
                        self.resetStream("Restarting speech")
                    } else {
                        self.endRecognition()
                    }
                    return
                }
                if self.engine.isRunning, Date().timeIntervalSince(self.lastStart) > 2 {
                    self.generation = UUID()
                    self.task?.cancel()
                    do { try self.startRecognition(pulse); return } catch {}
                }
                self.hold("Speech task ended")
            }
        }
        pulse.replace(request)
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        let id = sessionID
        func observe(_ name: Notification.Name, _ handle: @escaping @MainActor (SpeechInput, Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: session, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self, self.monitoring, self.sessionID == id else { return }
                    handle(self, note)
                }
            })
        }
        if #available(iOS 27, *) {
            observe(AVAudioSession.didBecomeInactiveNotification) { input, note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                if context?.source != .app {
                    input.interruptionBegan(reason: context?.interruptionContext?.reason.rawValue)
                }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { input, note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                if context?.recommendation == .shouldResume {
                    input.onEvent?("iOS recommends resume")
                    input.resumeIfInterrupted()
                }
            }
        } else {
            observe(AVAudioSession.interruptionNotification) { input, note in
                let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if value == AVAudioSession.InterruptionType.began.rawValue {
                    input.interruptionBegan(reason: note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
                }
                else if value == AVAudioSession.InterruptionType.ended.rawValue,
                        AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    input.resumeIfInterrupted()
                }
            }
        }
        observe(AVAudioSession.routeChangeNotification) { input, note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            input.onEvent?("Route changed (\(reason)) · \(Int(input.session.sampleRate)) Hz")
            guard input.camera == nil else { return }
            let previous = input.lastPort
            input.reportRoute()
            guard !input.local, !input.starting, !input.paused else { return }
            if input.waiting {
                if previous != input.lastPort, input.lastPort != nil,
                   !input.preferPhone || input.lastPort == .builtInMic {
                    input.recovery.inputReturned(at: ProcessInfo.processInfo.systemUptime)
                }
            } else if input.preferPhone && input.lastPort != .builtInMic {
                input.hold("iPhone mic route lost")
            } else if !input.engine.isRunning {
                input.hold("Route stopped engine")
            }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { input, _ in
            input.interruptionBegan(reason: nil)
        }
    }

    private func interruptionBegan(reason: UInt?) {
        guard !recovery.blocked else { return }
        recovery.interruptionBegan()
        let event = reason.map { "iOS interruption (\($0))" } ?? "iOS deactivated audio"
        if local {
            onEvent?(event)
            onStreamFailure?("Recording interrupted.")
            return
        }
        if paused || starting || camera != nil { onEvent?(event) } else { hold(event) }
    }

    func checkInput() {
        guard monitoring, !paused else { return }
        if local {
            if heartbeat?.hasAudio == true && !available {
                available = true
                onEvent?("Camera audio buffers arriving")
            }
            if heartbeat?.stalled == true { onStreamFailure?("Camera audio stopped.") }
            return
        }
        if camera != nil {
            if heartbeat?.stalled == true {
                onEvent?("Camera audio stalled")
                resetStream("Waiting for audio")
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if waiting {
            if !background && recovery.retryDue(at: now) { restart() }
        } else if heartbeat?.stalled == true || !engine.isRunning {
            hold(engine.isRunning ? "Audio buffers stopped" : "Engine stopped")
        } else if heartbeat?.hasAudio == true {
            if !available {
                available = true
                onEvent?("Receiving audio buffers")
                onAvailability?(true)
            }
            if now - startedAt > 4 { recovery = InputRecovery() }
        }
    }

    private func hold(_ cause: String) {
        guard monitoring, !paused else { return }
        onEvent?(cause)
        endRecognition()
        waiting = true
        recovery.schedule(at: ProcessInfo.processInfo.systemUptime)
        available = false
        onAvailability?(false)
    }

    // A PiP pause stops the tap. Keep the category and observers intact so
    // pause/play doesn't tear down and reclaim the camera's hardware route.
    func setPaused(_ value: Bool) {
        guard monitoring, paused != value else { return }
        paused = value
        if camera != nil {
            if allowStreamAudio { resetStream(connected ? "Waiting for audio" : "Stream disconnected") }
            return
        }
        if paused {
            endRecognition()
            waiting = true
            available = false
        } else if recovery.blocked {
            onAvailability?(false)
        } else {
            restart()
        }
    }

    func resumeIfInterrupted() {
        guard monitoring, camera == nil, waiting else { return }
        recovery.allowResume()
        if !paused { restart() }
    }

    private func restart() {
        // A competing recorder may now own input. Recover only in Lensline.
        guard !background else { onAvailability?(false); return }
        guard !recovery.blocked else { return }
        do {
            engine = AVAudioEngine()
            if recovery.needsActivation { try activate() }
            try startEngine()
        } catch {
            let ns = error as NSError
            hold("Restart failed (\(ns.domain) \(ns.code))")
        }
    }

    private func endRecognition() {
        generation = UUID()
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        heartbeat?.replace(nil)
        previousSignal = lastSignal
        heartbeat = nil
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        task?.cancel()
        task = nil
    }

    func stop() {
        sessionID = UUID()
        bridge?.cancel()
        cameraRate = 0
        background = false
        listening = false
        connected = false
        allowStreamAudio = false
        camera?.stop()
        cameraTask?.cancel()
        cameraTask = nil
        camera = nil
        local = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        endRecognition()
        waiting = false
        starting = false
        available = false
        recovery = InputRecovery()
        paused = false
        lastPort = nil
        if monitoring {
            monitoring = false
            do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
            catch { onEvent?("Deactivation failed (\((error as NSError).code))") }
            engine = AVAudioEngine()
        }
    }
}
