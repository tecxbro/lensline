import Foundation
import Security

/// The camera app presents a self-signed certificate. Only this ephemeral client
/// may trust the first local certificate, and only for the lifetime of one take.
private final class PhoneEndpoint: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pin: Data?

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URL,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == "127.0.0.1", space.port == 4444,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let bytes = SecCertificateCopyData(leaf) as Data
        let matches = lock.withLock {
            if pin == nil { pin = bytes }
            return pin == bytes
        }
        guard matches else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

struct CameraHTTPError: Error { let status: Int }

/// No discovery, arbitrary hosts, redirects, recording controls or audio writes.
@MainActor
final class CameraControl {
    typealias Send = (_ path: String, _ body: Data?) async throws -> Data
    private let send: Send
    private let client: URLSession?
    private let log: (String) -> Void
    private var original: Data?
    private var selected = false
    private var startRequested = false
    private let platform = "Lensline Local SRT"
    private let active = "livestreams/0/activePlatform"
    private let destination = "srt://127.0.0.1:\(CameraStream.port)"

    init(log: @escaping (String) -> Void, transport: Send? = nil) {
        self.log = log
        if let transport {
            send = transport
            client = nil
            return
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 3
        let session = URLSession(configuration: configuration, delegate: PhoneEndpoint(), delegateQueue: nil)
        client = session
        send = { path, body in
            let base = URL(string: "https://127.0.0.1:4444/control/api/v1/")!
            var request = URLRequest(url: base.appendingPathComponent(path))
            if let body {
                request.httpMethod = "PUT"
                request.httpBody = body
                request.setValue(path.hasSuffix(".xml") ? "application/xml" : "application/json",
                                 forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { throw CameraHTTPError(status: code) }
            return data
        }
    }

    deinit { client?.invalidateAndCancel() }

    private struct Access: Decodable { let availability: String }
    private struct Stream: Decodable { let status: String }
    private struct Recording: Decodable { let recording: Bool }
    private struct Available: Decodable { let available: Bool }
    private struct Video: Decodable { let name: String }
    private struct Input: Decodable { let input: String }
    private struct Platform: Decodable, Equatable {
        let platform, server, quality: String
        let url, key, passphrase: String?
    }
    private struct Service: Decodable {
        struct Server: Decodable { let server, url: String }
        let servers: [Server]
    }

    private func read<T: Decodable>(_ type: T.Type, _ path: String) async throws -> T {
        try JSONDecoder().decode(type, from: await send(path, nil))
    }

    func connect() async throws {
        guard try await read(Access.self, "access/status").availability == "control-and-monitor" else {
            throw PromptError("Enable Control and Monitor")
        }
    }

    func isRecording() async throws -> Bool {
        try await read(Recording.self, "transports/0/record").recording
    }

    private func requireIdle() async throws {
        guard try await !isRecording(), try await read(Stream.self, "livestreams/0").status == "Idle" else {
            throw PromptError("Camera already busy")
        }
    }

    private func ownsDestination() async throws -> Bool {
        let current = try await read(Platform.self, active)
        return current.platform == platform && current.server == "This iPhone"
            && current.quality == "Lensline" && current.url == destination
            && (current.key ?? "").isEmpty && (current.passphrase ?? "").isEmpty
    }

    private func checkService() async throws {
        let service = try await read(Service.self, "livestreams/platforms/" + platform)
        guard service.servers.count == 1, service.servers.first?.url == destination,
              service.servers.first?.server == "This iPhone" else {
            throw PromptError("Local preset conflict")
        }
    }

    func start() async throws {
        try await requireIdle()
        let before = try await read(Video.self, "system/videoFormat")
        let input = try await read(Input.self, "audio/channel/0/input")
        guard !input.input.isEmpty, input.input != "None" else { throw PromptError("Select camera audio") }
        log(input.input == "iPhone Microphone" ? "Camera · iPhone mic" : "Camera · other input")
        let previous = try await send(active, nil)
        let previousConfig = try JSONDecoder().decode(Platform.self, from: previous)
        do { try await checkService() }
        catch let error as CameraHTTPError where error.status == 404 {
            try Task.checkCancellation()
            _ = try await send("livestreams/customPlatforms/Lensline.xml", Data(BlackmagicPreset.xml.utf8))
            try await checkService()
            log("Installed loopback preset")
        }
        if previousConfig.platform != platform {
            let selection = try JSONEncoder().encode(["platform": platform, "server": "This iPhone", "quality": "Lensline"])
            try await requireIdle()
            guard try await read(Platform.self, active) == previousConfig else {
                throw PromptError("Platform changed")
            }
            try Task.checkCancellation()
            original = previous
            selected = true
            _ = try await send(active, selection)
        }
        guard try await read(Available.self, "livestreams/0/available").available else {
            throw PromptError("Stream unavailable")
        }
        try await requireIdle()
        // The start endpoint acts on the current platform. Fail closed even if
        // the camera acknowledged a PUT or an existing service has our name.
        guard try await ownsDestination() else { throw PromptError("Check destination") }
        try Task.checkCancellation()
        startRequested = true
        let result = try await send("livestreams/0/start", Data())
        guard result.isEmpty || (try? JSONDecoder().decode(Bool.self, from: result)) == true else {
            throw PromptError("Stream start declined")
        }
        log("Local stream requested")
        guard try await read(Video.self, "system/videoFormat").name == before.name,
              try await read(Input.self, "audio/channel/0/input").input == input.input else {
            throw PromptError("Check camera settings")
        }
    }

    // Call from a fresh task so a cancelled startup can still clean up.
    func finish() async -> Bool {
        defer { original = nil; startRequested = false; selected = false }
        guard selected || startRequested else { return true }
        do {
            guard try await ownsDestination(), try await !isRecording() else { return false }
            if startRequested, try await read(Stream.self, "livestreams/0").status != "Idle" {
                _ = try await send("livestreams/0/stop", Data())
            }
            try await requireIdle()
            if let original {
                guard try await ownsDestination() else { return false }
                let expected = try JSONDecoder().decode(Platform.self, from: original)
                _ = try await send(active, original)
                guard try await read(Platform.self, active) == expected else { return false }
                log("Previous platform restored")
            }
            return true
        } catch { return false }
    }
}
