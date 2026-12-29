#if !arch(wasm32)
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

    func receivedBuffer() {
        lock.withLock { last = ProcessInfo.processInfo.systemUptime }
    }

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
    private var sessionActive = false
    private var generation = UUID()
    private var sessionID = UUID()
    private var lastStart = Date.distantPast
    private(set) var interrupted = false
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
        guard !sessionActive else { return }
        // Don't select a preferred input, change the sample rate, or override the output route.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .allowBluetoothHFP])
        try session.setActive(true)
        sessionActive = true
        observeAudio()
        try startRecognition()
    }

    private func startRecognition() throws {
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw PromptError("On-device speech recognition is unavailable.")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw PromptError("Mic unavailable") }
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
                let wasRunning = self.engine.isRunning
                let canRenew = wasRunning && Date().timeIntervalSince(self.lastStart) > 2
                self.endRecognition()
                if canRenew {
                    do { try self.startRecognition(); return } catch {}
                }
                self.hold()
            }
        }
        let pulse = AudioHeartbeat()
        heartbeat = pulse
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            pulse.receivedBuffer()
            request.append(buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        interrupted = false
        onAvailability?(true)
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        let id = sessionID
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                            queue: .main) { [weak self] note in
            let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, self.sessionActive, self.sessionID == id else { return }
                if value == AVAudioSession.InterruptionType.began.rawValue { self.hold() }
                else if value == AVAudioSession.InterruptionType.ended.rawValue,
                        AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    self.resumeIfInterrupted()
                }
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sessionActive, self.sessionID == id, !self.engine.isRunning else { return }
                self.hold()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sessionID == id else { return }
                self.hold()
            }
        })
    }

    func checkInput() {
        if heartbeat?.stalled == true { hold() }
    }

    private func hold() {
        guard sessionActive else { return }
        endRecognition()
        interrupted = true
        onAvailability?(false)
    }

    func resumeIfInterrupted() {
        guard sessionActive, interrupted else { return }
        do {
            try session.setActive(true)
            try startRecognition()
        } catch { hold() }
    }

    private func endRecognition() {
        generation = UUID()
        heartbeat = nil
        engine.stop()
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
        interrupted = false
        if sessionActive {
            sessionActive = false
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            engine = AVAudioEngine()
        }
    }
}
#endif
