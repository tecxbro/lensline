import AVFAudio
import CSRT
import Foundation

/// One receiver per take. All sockets and the decoder are confined to the worker.
/// The only endpoint is the IPv4 loopback interface, including in release builds.
final class CameraStream: @unchecked Sendable {
    static let port: UInt16 = 19873
    enum Event {
        case listening, connected, disconnected, invalidAudio
        case samples(AVAudioPCMBuffer)
        case failure(String)
    }
    private static let worker = DispatchQueue(label: "Lensline.CameraStream", qos: .userInitiated)
    private static let startup = srt_startup()
    private let lock = NSLock()
    private var cancelled = false
    private var stopped: Bool { lock.withLock { cancelled } }
    func stop() { lock.withLock { cancelled = true } }

    func events() -> AsyncStream<Event> {
        AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            continuation.onTermination = { [weak self] _ in self?.stop() }
            Self.worker.async {
                self.listen { continuation.yield($0) }
                continuation.finish()
            }
        }
    }

    private func listen(_ output: (Event) -> Void) {
        guard !stopped else { return }
        guard Self.startup >= 0 else { output(.failure("Couldn’t start SRT.")); return }
        let server = srt_create_socket()
        guard server >= 0 else { output(.failure("Couldn’t create the receiver.")); return }
        defer { srt_close(server) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        guard option(server, SRTO_RCVSYN, false), option(server, SRTO_REUSEADDR, false),
              option(server, SRTO_LATENCY, Int32(40)) else {
            output(.failure("Couldn’t configure the receiver."))
            return
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                srt_bind(server, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, srt_listen(server, 1) == 0 else {
            output(.failure("Local stream port busy. Stop streaming and retry."))
            return
        }
        output(.listening)
        let ok = poll(server) {
            let peer = srt_accept(server, nil, nil)
            guard peer >= 0 else { return self.wouldBlock }
            defer { srt_close(peer) }
            guard self.option(peer, SRTO_RCVSYN, false) else { return false }
            output(.connected)
            self.receive(peer, output: output)
            if !self.stopped { output(.disconnected) }
            return true
        }
        if !ok && !stopped { output(.failure("Local receiver stopped. Restart the prompt.")) }
    }

    private func option<T>(_ socket: SRTSOCKET, _ key: SRT_SOCKOPT, _ value: T) -> Bool {
        withUnsafeBytes(of: value) {
            srt_setsockflag(socket, key, $0.baseAddress, Int32($0.count)) == 0
        }
    }

    private var wouldBlock: Bool { srt_getlasterror(nil) == Int32(SRT_EASYNCRCV.rawValue) }

    // Wait off the UI thread. A short timeout bounds cancellation even if the
    // camera never connects. Only this thread closes or reads the sockets.
    private func poll(_ socket: SRTSOCKET, read: () -> Bool) -> Bool {
        let poller = srt_epoll_create()
        guard poller >= 0 else { return false }
        defer { srt_epoll_release(poller) }
        var mask = Int32(SRT_EPOLL_IN.rawValue | SRT_EPOLL_ERR.rawValue)
        guard srt_epoll_add_usock(poller, socket, &mask) == 0 else { return false }
        var event = SRT_EPOLL_EVENT()
        while !stopped {
            let count = srt_epoll_uwait(poller, &event, 1, 100)
            if count == 0 { continue }
            guard count > 0, event.events & Int32(SRT_EPOLL_ERR.rawValue) == 0, read() else { return false }
        }
        return true
    }

    private func receive(_ peer: SRTSOCKET, output: (Event) -> Void) {
        var demux = TransportAudio()
        let decoder = CameraAudioDecoder()
        var bytes = [CChar](repeating: 0, count: 2048)
        var reported = false
        _ = poll(peer) {
            while !self.stopped {
                let count = srt_recvmsg(peer, &bytes, 2048)
                guard count > 0 else { return count < 0 && self.wouldBlock }
                autoreleasepool {
                    let data = bytes.withUnsafeBytes { Data($0.prefix(Int(count))) }
                    for frame in demux.append(data) {
                        do {
                            if let pcm = try decoder.decode(frame) {
                                output(.samples(pcm))
                                reported = false
                            }
                        } catch {
                            if !reported { output(.invalidAudio) }
                            reported = true
                        }
                    }
                }
            }
            return false
        }
    }
}
