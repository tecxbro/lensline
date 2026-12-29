import SwiftUI

@main
struct LenslineApp: App {
    var body: some Scene { WindowGroup { ScriptScreen() } }
}

struct ScriptScreen: View {
    @AppStorage("script") private var script = ""
    @AppStorage("useIsland") private var useIsland = false
    @AppStorage("preferPhoneMic") private var preferPhone = false
    @AppStorage("promptSource") private var source = PromptSource.microphone
    private var cameraStream: Bool { source == .blackmagic }
    private var recordHere: Bool { source == .recorder }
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
                    HStack {
                        Menu {
                            Button("Microphone") { source = .microphone; take.clearMessage() }
                            Button("Record in Lensline") { source = .recorder; take.clearMessage() }
                            Button("Blackmagic link…") { showSetup = true }
                        } label: {
                            Label(recordHere ? "Record in Lensline" : cameraStream ? "Blackmagic link" : "Microphone",
                                  systemImage: recordHere ? "video" : cameraStream ? "link" : "mic")
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                        Spacer()
                        if cameraStream {
                            Button("Setup") { showSetup = true }
                        } else if !recordHere {
                            Picker("Display", selection: $useIsland) {
                                Text("Picture in Picture").tag(false)
                                Text("Dynamic Island").tag(true)
                            }
                            .labelsHidden()
                        }
                    }
                    .tint(accent).frame(minHeight: 44)
                    if recordHere {
                        Text("Records a portrait video with the front camera. Stay in Lensline and tap Stop to save in Files.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if cameraStream {
                        Text("Experimental · Starts a local stream when you open Blackmagic.")
                            .font(.footnote).foregroundStyle(.secondary)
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
                    if take.phase == .recording, let recorder = take.recorder {
                        CameraPreview(session: recorder.session)
                            .overlay(alignment: .topLeading) {
                                Label("REC", systemImage: "record.circle.fill")
                                    .font(.caption.bold()).foregroundStyle(.red)
                                    .padding(8).background(.black.opacity(0.8), in: Capsule()).padding(8)
                            }
                    } else if take.phase == .saving {
                        ProgressView()
                    } else if take.phase == .island {
                        Text("Hold the Dynamic Island for two lines.")
                            .foregroundStyle(.secondary)
                        Button("Switch to Picture in Picture") { take.switchToPiP() }
                            .tint(accent)
                    } else {
                        Text(take.phase == .preparing ? "Starting…" : cameraStream
                             ? "Check the format and mic. Record only after speech highlights."
                             : "Another app may interrupt the mic. Use Blackmagic link for camera audio.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 12)
            }

            if let message = take.message {
                Text(message).font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            }
            if idle, let clip = take.clip, !editing {
                ShareLink(item: clip) { Label("Share last movie", systemImage: "square.and.arrow.up") }
                    .tint(accent).frame(minHeight: 44)
            }
            if idle && take.resumableText == script {
                Button(recordHere ? "Record from last word" : "Resume from last word") {
                    take.start(script, source: source, useIsland: useIsland, preferPhone: preferPhone, resume: true)
                }
                .tint(accent)
                .frame(minHeight: 44)
            }
            Button {
                editing = false
                if idle {
                    take.start(script, source: source, useIsland: useIsland, preferPhone: preferPhone)
                } else { take.stop() }
            } label: {
                Label(idle ? (recordHere ? "Record" : "Start") : take.phase == .saving ? "Saving…" : "Stop",
                      systemImage: idle ? (recordHere ? "record.circle" : useIsland && !cameraStream ? "waveform" : "pip.enter") : "stop.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(idle && empty ? Color(white: 0.18) : accent, in: Capsule())
                    .foregroundStyle(idle && empty ? Color(white: 0.72) : .black)
            }
            .buttonStyle(.plain)
            .disabled((idle && empty) || take.phase == .saving)
            .padding(.vertical, 10)
        }
        .padding(.horizontal, 20)
        .background(Color(red: 0.056, green: 0.064, blue: 0.072).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSetup) { BlackmagicSetup { source = .blackmagic; take.clearMessage() } }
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
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        ShareLink(item: take.events.joined(separator: "\n"))
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Done") { showAudio = false }
                    }
                }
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
