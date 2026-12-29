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

    func replace(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { current = request }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let request = lock.withLock {
            received = true
            last = ProcessInfo.processInfo.systemUptime
            return current
        }
        request?.append(buffer)
    }

    var hasAudio: Bool { lock.withLock { received } }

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
    private var recovery = InputRecovery()
    var systemInterrupted: Bool { recovery.blocked }
    private var engineObserver: NSObjectProtocol?
    private var startedAt = 0.0
    private var available = false
    private var generation = UUID()
    private var sessionID = UUID()
    private var lastStart = Date.distantPast
    private var waiting = false
    private var observers: [NSObjectProtocol] = []
    var onTranscript: ((String) -> Void)?
    var onNewUtterance: (() -> Void)?
    var onAvailability: ((Bool) -> Void)?

    func authorize() async throws {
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
        let mic = await withCheckedContinuation { continuation in
            session.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard mic else { throw PromptError("Allow Microphone for Lensline in Settings to follow your script.") }
    }

    func start() throws {
        guard !monitoring else { return }
        // Don't select a preferred input, change the sample rate, or override the output route.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        monitoring = true
        observeAudio()
        try startEngine()
    }

    private func startEngine() throws {
        guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty else {
            throw PromptError("Mic unavailable")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw PromptError("Mic unavailable") }
        let pulse = AudioHeartbeat()
        heartbeat = pulse
        try startRecognition(pulse)
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: nil) { [weak self] _ in
            // Never dismantle an engine synchronously on its notification thread.
            Task { @MainActor in
                guard let self, self.heartbeat === pulse, !self.engine.isRunning else { return }
                self.hold()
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
        onNewUtterance?()
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let words = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                if let words { self.onTranscript?(words) }
                guard self.generation == id, final || error != nil else { return }
                if self.engine.isRunning, Date().timeIntervalSince(self.lastStart) > 2 {
                    self.generation = UUID()
                    self.task?.cancel()
                    do { try self.startRecognition(pulse); return } catch {}
                }
                self.hold()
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
                if context?.source != .app { input.interruptionBegan() }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { input, note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                if context?.recommendation == .shouldResume { input.resumeIfInterrupted() }
            }
        } else {
            observe(AVAudioSession.interruptionNotification) { input, note in
                let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if value == AVAudioSession.InterruptionType.began.rawValue { input.interruptionBegan() }
                else if value == AVAudioSession.InterruptionType.ended.rawValue,
                        AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    input.resumeIfInterrupted()
                }
            }
        }
        observe(AVAudioSession.routeChangeNotification) { input, _ in
            if !input.waiting && !input.engine.isRunning { input.hold() }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { input, _ in
            input.interruptionBegan()
        }
    }

    private func interruptionBegan() {
        guard !recovery.blocked else { return }
        recovery.interruptionBegan()
        hold()
    }

    func checkInput() {
        guard monitoring else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if waiting {
            if recovery.retryDue(at: now) { restart() }
        } else if heartbeat?.stalled == true || !engine.isRunning {
            hold()
        } else if heartbeat?.hasAudio == true {
            if !available { available = true; onAvailability?(true) }
            if now - startedAt > 4 { recovery = InputRecovery() }
        }
    }

    private func hold() {
        guard monitoring else { return }
        endRecognition()
        waiting = true
        recovery.schedule(at: ProcessInfo.processInfo.systemUptime)
        available = false
        onAvailability?(false)
    }

    func resumeIfInterrupted() {
        guard monitoring, waiting else { return }
        recovery = InputRecovery()
        restart()
    }

    private func restart() {
        do {
            engine = AVAudioEngine()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            try startEngine()
        } catch { hold() }
    }

    private func endRecognition() {
        generation = UUID()
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        heartbeat?.replace(nil)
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
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        endRecognition()
        waiting = false
        available = false
        recovery = InputRecovery()
        if monitoring {
            monitoring = false
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            engine = AVAudioEngine()
        }
    }
}
