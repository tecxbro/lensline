import SwiftUI

@main
struct LenslineApp: App {
    var body: some Scene { WindowGroup { ScriptScreen() } }
}

struct ScriptScreen: View {
    @AppStorage("script") private var script = ""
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
#if arch(wasm32)
                if idle && empty {
                    Button("Use sample") {
                        script = "Ready set.\nHere we go.\nLook into the lens.\nTell your story."
                    }
                }
#else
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
#endif
            }
            .tint(accent)
            .frame(minHeight: 48)
            .padding(.top, 4)
            Divider().padding(.vertical, 10)

            if idle {
                editor
            } else {
                VStack(spacing: 14) {
#if arch(wasm32)
                    PromptPreview(take: take, accent: accent)
#else
                    PromptPreview(display: take.display.layer)
                        .aspectRatio(768.0 / 216.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Teleprompter preview")
                    Text(take.phase == .preparing ? "Starting…" : "Open your camera app to record.")
                        .foregroundStyle(.secondary)
#endif
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 12)
            }

            if let message = take.message {
                Text(message).font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            }
            Button {
                editing = false
                if idle { take.start(script) } else { take.stop() }
            } label: {
                Label(idle ? "Start prompt" : "Stop", systemImage: idle ? "pip.enter" : "stop.fill")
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
#if !arch(wasm32)
        .onChange(of: scenePhase) { phase in
            if phase == .active { take.becameActive() }
            if phase == .background { take.enteredBackground() }
        }
#endif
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
