import AVFoundation
import SwiftUI

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        let layer = surface.layer as! AVCaptureVideoPreviewLayer
        layer.videoGravity = .resizeAspect
        layer.session = session
        return surface
    }

    func updateUIView(_ view: Surface, context: Context) {}
}

/// Both tracks keep the same capture clock. Don't start a movie on an audio
/// packet before the first video frame, or publish a file without both tracks.
struct MovieTimeline {
    private(set) var start: CMTime?
    private(set) var hasAudio = false
    mutating func accept(_ timestamp: CMTime, video: Bool) -> Bool {
        guard timestamp.isNumeric else { return false }
        if start == nil && video { start = timestamp }
        guard let start, timestamp >= start else { return false }
        if !video { hasAudio = true }
        return true
    }
}

/// Session operations, output delegates and writer inputs share one serial queue.
/// SwiftUI attaches the preview only after configuration.
final class LocalRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                           AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "Lensline.Capture", qos: .userInitiated)
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private var videoTrack: AVAssetWriterInput?
    private var audioTrack: AVAssetWriterInput?
    private var writer: AVAssetWriter?
    private var timeline = MovieTimeline()
    private var ending = false
    private var failed = false
    private var wroteAudio = false
    private var wroteVideo = false
    private let receive: (CMSampleBuffer) -> Void
    private let problem: @MainActor (String) -> Void
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("Lensline-\(UUID().uuidString).mov")

    init(receive: @escaping (CMSampleBuffer) -> Void, problem: @escaping @MainActor (String) -> Void) {
        self.receive = receive
        self.problem = problem
    }

    func prepare() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.configure()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func configure() throws {
        guard let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let mic = AVCaptureDevice.default(for: .audio) else {
            throw PromptError("Front camera or mic unavailable.")
        }
        session.automaticallyConfiguresApplicationAudioSession = false
        session.sessionPreset = .high
        for device in [front, mic] {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw PromptError("Camera input unavailable.") }
            session.addInput(input)
        }
        video.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(video) else { throw PromptError("Video unavailable.") }
        session.addOutput(video)
        guard session.canAddOutput(audio) else { throw PromptError("Audio unavailable.") }
        session.addOutput(audio)
        video.connection(with: .video)?.videoOrientation = .portrait
        video.setSampleBufferDelegate(self, queue: queue)
        audio.setSampleBufferDelegate(self, queue: queue)
        guard let vs = video.recommendedVideoSettingsForAssetWriter(writingTo: .mov),
              let settings = audio.recommendedAudioSettingsForAssetWriter(writingTo: .mov) else {
            throw PromptError("Unsupported recording format.")
        }
        let movie = try AVAssetWriter(outputURL: url, fileType: .mov)
        let v = AVAssetWriterInput(mediaType: .video, outputSettings: vs)
        let a = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        for track in [v, a] {
            track.expectsMediaDataInRealTime = true
            guard movie.canAdd(track) else { throw PromptError("Cannot create movie tracks.") }
            movie.add(track)
        }
        videoTrack = v
        audioTrack = a
        writer = movie
    }

    func begin() {
        queue.async {
            guard !self.ending, let writer = self.writer, writer.startWriting() else {
                self.fail("Couldn’t start the movie.")
                return
            }
            self.session.startRunning()
            if !self.session.isRunning { self.fail("Camera failed to start.") }
        }
    }

    private func fail(_ message: String) {
        guard !ending, !failed else { return }
        failed = true
        Task { @MainActor in problem(message) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !ending, !failed, let writer, CMSampleBufferDataIsReady(sample) else { return }
        guard writer.status == .writing else { fail("Movie writer stopped."); return }
        let isVideo = output === video
        if !isVideo { receive(sample) }
        guard let track = isVideo ? videoTrack : audioTrack else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let first = timeline.start == nil
        guard timeline.accept(time, video: isVideo) else { return }
        if first { writer.startSession(atSourceTime: time) }
        guard track.isReadyForMoreMediaData else {
            if !isVideo { fail("Audio couldn’t be saved in time.") }
            return
        }
        guard track.append(sample) else { fail("Couldn’t write movie data."); return }
        if isVideo { wroteVideo = true } else { wroteAudio = true }
    }

    func finish() async -> URL? {
        let completed: Bool = await withCheckedContinuation { continuation in
            queue.async {
                self.ending = true
                self.session.stopRunning()
                guard let movie = self.writer, movie.status == .writing, self.wroteVideo, self.wroteAudio else {
                    if self.writer?.status == .writing { self.writer?.cancelWriting() }
                    continuation.resume(returning: false)
                    return
                }
                self.videoTrack?.markAsFinished()
                self.audioTrack?.markAsFinished()
                movie.finishWriting {
                    continuation.resume(returning: movie.status == .completed)
                }
            }
        }
        guard completed else { return nil }
        let destination = URL.documentsDirectory.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        } catch {
            // A completed movie is still shareable if moving it into Files fails.
            return url
        }
    }
}
