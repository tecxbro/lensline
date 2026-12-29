import SwiftUI

/// Matches Blackmagic Camera's custom streaming XML schema. Never substitute
/// a LAN address or a remote service when an on-phone connection fails.
enum BlackmagicPreset {
    static let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <streaming>
      <service>
        <name>Lensline Local</name>
        <servers><server>
          <name>This iPhone</name>
          <url>srt://127.0.0.1:\(CameraStream.port)</url>
        </server></servers>
        <profiles><profile>
          <name>Lensline</name>
          <low-latency/>
          <config resolution="1080p" fps="30">
            <bitrate>8000000</bitrate>
            <audio-bitrate>128000</audio-bitrate>
          </config>
        </profile></profiles>
      </service>
    </streaming>
    """
}

struct BlackmagicSetup: View {
    @Environment(\.dismiss) private var dismiss
    let enable: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("Before your first take") {
                    Text("In Blackmagic Camera, turn on Settings → Network Access → HTTP Server. Allow Control and Monitor. Only use a trusted network. Other devices may be able to control your camera.")
                    Text("Leave Live Stream off. Lensline uses the camera’s control API to add and select Lensline Local SRT and start a stream to this iPhone. Keep other controllers disconnected and don’t change the destination.")
                }
                Section("Test with a short clip") {
                    Text("Tap Start in Lensline, then open Blackmagic. Wait for your words to turn green. Check camera format, mic and meters before tapping Record.")
                    Text("After recording, keep Blackmagic open until the prompt says Take complete. Check Live Stream is off before switching apps. Turn off HTTP Server when finished.")
                }
                Section("Experimental") {
                    Text("This requires Blackmagic’s server to accept connections on this phone. Streaming can change camera settings. If interrupted, verify the selected destination and stop Live Stream manually.")
                    Link("SRT 1.5.7 · MPL 2.0", destination: URL(string: "https://github.com/Haivision/srt/tree/v1.5.7")!)
                }
                Button("Use Blackmagic link") { enable(); dismiss() }
            }
            .navigationTitle("Blackmagic link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}
