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
