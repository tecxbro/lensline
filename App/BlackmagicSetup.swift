import SwiftUI
import UniformTypeIdentifiers

/// Matches Blackmagic Camera's custom streaming XML schema. Never substitute
/// a LAN address or a remote service when an on-phone connection fails.
struct BlackmagicPreset: FileDocument {
    static let readableContentTypes: [UTType] = [.xml]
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
    init() {}
    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(Self.xml.utf8))
    }
}

struct BlackmagicSetup: View {
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var feedback: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Blackmagic records the take. Lensline listens to its local stream in Picture in Picture without opening the mic.")
                    Button { exporting = true } label: {
                        Label("Save Lensline preset", systemImage: "square.and.arrow.down")
                    }
                    if let feedback { Text(feedback).font(.footnote) }
                } header: { Text("One-time setup") }
                Section {
                    Text("1. Save the XML file under On My iPhone.")
                    Text("2. In Blackmagic Camera, open Settings → Live Stream → Platform → Import Stream Settings. Pick the XML file.")
                    Text("3. Select Lensline Local and leave Live Stream off until the prompt is open.")
                } header: { Text("Import in Blackmagic") }
                Section {
                    Text("Start the prompt in Lensline. Wait for the floating window, then return to Blackmagic.")
                    Text("Check that Lensline Local is selected before turning on Live Stream. Other platforms can broadcast publicly.")
                    Text("When the waiting message clears, speak a line and tap Record for the take. Stop recording and turn Live Stream off before closing Lensline.")
                } header: { Text("Each take") }
                Section {
                    Text("Experimental. This preset targets only this iPhone. Lensline discards video and processes speech on device. If audio stops, the script holds its place.")
                    Link("SRT 1.5.7 · source and MPL 2.0 license", destination: URL(string: "https://github.com/Haivision/srt/tree/v1.5.7")!)
                } header: { Text("About this mode") }
            }
            .navigationTitle("Blackmagic setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .fileExporter(isPresented: $exporting, document: BlackmagicPreset(), contentType: .xml,
                      defaultFilename: "Lensline Local") { result in
            switch result {
            case .success: feedback = "Preset saved. Import it once in Blackmagic Camera."
            case .failure(let error): feedback = error.localizedDescription
            }
        }
    }
}
