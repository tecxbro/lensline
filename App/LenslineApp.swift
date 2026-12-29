import SwiftUI

@main
struct LenslineApp: App {
    var body: some Scene { WindowGroup { ScriptScreen() } }
}

struct ScriptScreen: View {
    @AppStorage("script") private var script = ""
    @AppStorage("useIsland") private var useIsland = true
    @AppStorage("preferPhoneMic") private var preferPhone = false
    @AppStorage("blackmagicInput") private var cameraStream = true
    @State private var showSetup = false
    @State private var showAudio = false
    @StateObject private var take = Take()
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editing: Bool

    private let accent = Color(red: 0.66, green: 0.98, blue: 0.69)
    private var idle: Bool { take.phase == .idle }
    private var empty: Bool { script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.viewfinder")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text("Lensline").font(.title3.bold())
                Spacer()
                if !editing && !take.events.isEmpty {
                    Button { showAudio = true } label: {
                        Image(systemName: "waveform").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Audio details")
                }
                if editing {
                    Button("Done") { editing = false }
                        .frame(minHeight: 44)
                } else if idle && empty {
                    PasteButton(payloadType: String.self) { items in
                        script = items.joined(separator: "\n")
                    }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                }
            }
            .tint(accent)
            .frame(minHeight: 48)
            .padding(.top, 4)
            Divider().padding(.vertical, 10)

            if idle {
                editor
                if !editing {
                    Picker("Audio source", selection: $cameraStream) {
                        Text("Blackmagic").tag(true)
                        Text("Microphone").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if cameraStream {
                        Button { showSetup = true } label: {
                            Label("Set up Blackmagic on this iPhone", systemImage: "slider.horizontal.3")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }.tint(accent)
                    } else {
                        HStack {
                            Text("Lensline mic")
                            Spacer()
                            Picker("Lensline mic", selection: $preferPhone) {
                                Text("Automatic").tag(false)
                                Text("iPhone mic").tag(true)
                            }
                            .labelsHidden().tint(accent)
                        }
                        if preferPhone {
                            Text("This requests the iPhone mic and may change audio routing. Check the input in Blackmagic before recording.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Picker("Display", selection: $useIsland) {
                            Text("Dynamic Island").tag(true)
                            Text("Picture in Picture").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .padding(.top, 10)
                    }
                }
            } else {
                VStack(spacing: 14) {
                    PromptPreview(display: take.display.layer)
                        .aspectRatio(768.0 / 216.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Teleprompter preview")
                    if let input = take.inputName {
                        Label("Lensline input · " + input, systemImage: cameraStream ? "waveform" : "mic")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if take.phase == .island {
                        Text("Hold the Dynamic Island for two lines.")
                            .foregroundStyle(.secondary)
                        Button("Switch to Picture in Picture") { take.switchToPiP() }
                            .tint(accent)
                    } else {
                        Text(take.phase == .preparing ? "Starting…" : cameraStream
                             ? "In Blackmagic, select Lensline Local before turning on Live Stream."
                             : "Open your camera app to record.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 12)
            }

            if let message = take.message {
                Text(message).font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            }
            if idle && take.resumableText == script {
                Button("Resume from last word") {
                    take.start(script, useIsland: useIsland, preferPhone: preferPhone, cameraStream: cameraStream, resume: true)
                }
                .tint(accent)
                .frame(minHeight: 44)
            }
            Button {
                editing = false
                if idle { take.start(script, useIsland: useIsland, preferPhone: preferPhone, cameraStream: cameraStream) } else { take.stop() }
            } label: {
                Label(idle ? "Start prompt" : "Stop",
                      systemImage: idle ? (useIsland && !cameraStream ? "waveform" : "pip.enter") : "stop.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(idle && empty ? Color(white: 0.18) : accent, in: Capsule())
                    .foregroundStyle(idle && empty ? Color(white: 0.72) : .black)
            }
            .buttonStyle(.plain)
            .disabled(idle && empty)
            .padding(.vertical, 10)
        }
        .padding(.horizontal, 20)
        .background(Color(red: 0.056, green: 0.064, blue: 0.072).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSetup) { BlackmagicSetup() }
        .sheet(isPresented: $showAudio) {
            NavigationStack {
                List {
                    Section {
                        ForEach(Array(take.events.enumerated()), id: \.offset) { _, event in
                            Text(event).font(.callout.monospacedDigit())
                        }
                    } footer: {
                        Text("Times are from Start. Signal means nonzero audio samples, speech means a recognition result, and match means the script advanced. A dash means none was observed while away. Lensline can’t check the audio saved by Blackmagic.")
                    }
                }
                .navigationTitle("Audio details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { showAudio = false } }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { take.becameActive() }
            if phase == .background { take.enteredBackground() }
        }
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            if script.isEmpty {
                Text("Paste or type your script…")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 8)
                    .accessibilityHidden(true)
            }
            TextEditor(text: $script)
                .focused($editing)
                .accessibilityLabel("Script")
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .tint(accent)
        }
        .font(.title2)
        .lineSpacing(6)
        .padding(.vertical, 6)
    }
}
