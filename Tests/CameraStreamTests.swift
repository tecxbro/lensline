import CoreMedia
import Foundation
import Testing
@testable import Lensline

struct CameraStreamTests {
    @Test func presetHasExactlyOneLocalDestination() {
        let xml = BlackmagicPreset.xml
        let parser = XMLParser(data: Data(xml.utf8))
        #expect(parser.parse() == true)
        #expect(xml.components(separatedBy: "<url>").count == 2)
        #expect(xml.contains("<url>srt://127.0.0.1:\(CameraStream.port)</url>"))
        #expect(!xml.contains("<credentials>"))
        #expect(xml.contains("<name>Lensline Local</name>"))
    }

    @Test func receiverStopsWithoutAnyCameraOrMicrophone() async {
        let receiver = CameraStream()
        var opened = false
        for await event in receiver.events() {
            if case .listening = event { opened = true }
            receiver.stop()
        }
        #expect(opened)
    }
}

@MainActor
private final class CameraFixture {
    var active = #"{"platform":"Previous","server":"Home","quality":"HD"}"#
    var url = "srt://127.0.0.1:19873"
    var status = "Idle"
    var recording = false
    var installed = false
    var incorrectSelection = false
    var changeFormat = false
    var ignoreRestore = false
    var ignoreStop = false
    var writes: [String] = []

    func send(_ path: String, _ body: Data?) async throws -> Data {
        if let body {
            writes.append(path)
            switch path {
            case "livestreams/customPlatforms/Lensline.xml":
                #expect(body == Data(BlackmagicPreset.xml.utf8))
                installed = true
            case "livestreams/0/activePlatform":
                let text = String(decoding: body, as: UTF8.self)
                if text.contains("Previous") { if !ignoreRestore { active = text } }
                else if !incorrectSelection {
                    active = #"{"platform":"Lensline Local SRT","server":"This iPhone","quality":"Lensline","url":"\#(url)"}"#
                }
            case "livestreams/0/start": status = "Streaming"
            case "livestreams/0/stop": if !ignoreStop { status = "Idle" }
            default: Issue.record("Unexpected write")
            }
            return Data()
        }
        let response: String
        switch path {
        case "access/status": response = #"{"availability":"control-and-monitor"}"#
        case "transports/0/record": response = #"{"recording":\#(recording)}"#
        case "livestreams/0": response = #"{"status":"\#(status)"}"#
        case "system/videoFormat":
            if changeFormat && status == "Streaming" { return Data(#"{"name":"3840x2160p60"}"#.utf8) }
            response = #"{"name":"1920x1080p30"}"#
        case "audio/channel/0/input": response = #"{"input":"USB"}"#
        case "livestreams/0/activePlatform": response = active
        case "livestreams/0/available": response = #"{"available":true}"#
        case "livestreams/platforms/Lensline Local SRT":
            guard installed else { throw CameraHTTPError(status: 404) }
            response = #"{"servers":[{"server":"This iPhone","url":"\#(url)"}]}"#
        default: throw CameraHTTPError(status: 400)
        }
        return Data(response.utf8)
    }
}

extension CameraStreamTests {
    @MainActor @Test func configuresVerifiesAndRestoresLocalStream() async throws {
        let camera = CameraFixture()
        let original = camera.active
        let control = CameraControl(log: { _ in }, transport: camera.send)
        try await control.connect()
        try await control.start()
        #expect(camera.status == "Streaming")
        let ok = await control.finish()
        #expect(ok && camera.active == original)
        #expect(camera.writes == ["livestreams/customPlatforms/Lensline.xml", "livestreams/0/activePlatform",
                                  "livestreams/0/start", "livestreams/0/stop", "livestreams/0/activePlatform"])
    }

    @MainActor @Test func failsClosedBeforeStartingStream() async {
        for scenario in 0...3 {
            let camera = CameraFixture()
            camera.installed = true
            switch scenario {
            case 0: camera.recording = true
            case 1: camera.status = "Streaming"
            case 2: camera.url = "srt://example.org:19873"
            default: camera.incorrectSelection = true
            }
            let control = CameraControl(log: { _ in }, transport: camera.send)
            do { try await control.start(); Issue.record("Should have declined") }
            catch {}
            _ = await control.finish()
            #expect(!camera.writes.contains("livestreams/0/start"))
            if scenario < 3 { #expect(camera.writes.isEmpty) }
        }
    }

    @MainActor @Test func neverStopsAnUnrelatedStreamOrAnOngoingTake() async throws {
        for recording in [true, false] {
            let camera = CameraFixture()
            let control = CameraControl(log: { _ in }, transport: camera.send)
            try await control.start()
            camera.recording = recording
            if !recording { camera.active = #"{"platform":"Other","server":"Custom","quality":"HD"}"# }
            let ok = await control.finish()
            #expect(!ok)
            #expect(camera.writes.last == "livestreams/0/start")
        }
    }
}

extension CameraStreamTests {
    @MainActor @Test func rejectsCameraFormatChangeAndRestoresPlatform() async throws {
        let camera = CameraFixture()
        camera.changeFormat = true
        let previous = camera.active
        let control = CameraControl(log: { _ in }, transport: camera.send)
        do { try await control.start(); Issue.record("Format changed") }
        catch let error as PromptError { #expect(error.message == "Check camera settings") }
        let restored = await control.finish()
        #expect(restored && camera.active == previous && camera.status == "Idle")
    }

    @MainActor @Test func verifiesActualStopAndRestoreAfterAcknowledgement() async throws {
        for ignoreStop in [false, true] {
            let camera = CameraFixture()
            camera.ignoreStop = ignoreStop
            camera.ignoreRestore = !ignoreStop
            let control = CameraControl(log: { _ in }, transport: camera.send)
            try await control.start()
            let clean = await control.finish()
            #expect(!clean)
            if ignoreStop { #expect(camera.writes.last == "livestreams/0/stop") }
        }
    }

    @Test func movieNeedsBothTracksOnTheSameTimeline() {
        var timeline = MovieTimeline()
        let start = CMTime(value: 30, timescale: 30)
        #expect(timeline.accept(.zero, video: false) == false)
        #expect(timeline.accept(.invalid, video: true) == false)
        #expect(timeline.start == nil)
        #expect(timeline.accept(start, video: true) == true)
        #expect(timeline.accept(.zero, video: false) == false)
        #expect(!timeline.hasAudio)
        #expect(timeline.accept(CMTime(value: 48001, timescale: 48000), video: false) == true)
        #expect(timeline.hasAudio)
        #expect(timeline.start == start)
    }
}

extension CameraStreamTests {
    @Test func cameraClientDeclinesHTTPRedirects() throws {
        let delegate: URLSessionTaskDelegate = PhoneEndpoint()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = try #require(URL(string: "https://127.0.0.1:4444/control/api/v1/access/status"))
        let other = try #require(URL(string: "https://example.org/"))
        let response = try #require(HTTPURLResponse(url: original, statusCode: 307, httpVersion: "HTTP/1.1",
                                                    headerFields: ["Location": other.absoluteString]))
        // The task is never resumed. Call through the optional delegate method
        // so a signature mismatch cannot silently enable default redirection.
        let called: Void? = delegate.urlSession?(session, task: session.dataTask(with: original),
                                                 willPerformHTTPRedirection: response,
                                                 newRequest: URLRequest(url: other)) { redirect in
            #expect(redirect == nil)
        }
        #expect(called != nil)
    }
}
