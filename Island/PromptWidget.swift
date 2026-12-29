import ActivityKit
import SwiftUI
import WidgetKit

private let green = Color(red: 0.32, green: 1, blue: 0.53)

@main
struct PromptWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PromptAttributes.self) { context in
            // Don't expose script text on a locked phone.
            HStack {
                Image(systemName: "text.viewfinder").foregroundStyle(green)
                Text("Lensline").bold()
                Spacer()
                Text(context.isStale ? "Open Lensline" : context.state.status ?? "Listening")
                    .foregroundStyle(.secondary)
            }
            .padding()
            .activityBackgroundTint(.black)
            .foregroundStyle(.white)
        } dynamicIsland: { context in
            let cue = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(coloredLine(cue))
                            .font(.system(size: 21, weight: .semibold))
                        if let status = cue.status {
                            Text(status).font(.subheadline).foregroundStyle(.yellow)
                        } else {
                            Text(cue.preview)
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(cue.atBreak ? Color.white : .gray)
                        }
                    }
                    .lineLimit(1).minimumScaleFactor(0.55)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 5)
                }
            } compactLeading: {
                if cue.status == "Mic unavailable" {
                    Image(systemName: "mic.slash.fill").foregroundStyle(.yellow)
                } else if cue.lastWord.isEmpty {
                    Image(systemName: "waveform").foregroundStyle(green)
                } else {
                    word(cue.lastWord, color: green)
                }
            } compactTrailing: {
                if cue.status == "Mic unavailable" {
                    word("Mic off", color: .yellow)
                } else if cue.nextWord.isEmpty {
                    Image(systemName: "checkmark").foregroundStyle(green)
                } else {
                    word(cue.nextWord, color: .white)
                }
            } minimal: {
                Image(systemName: cue.status == "Mic unavailable" ? "mic.slash.fill" :
                      (cue.nextWord.isEmpty ? "checkmark" : "waveform"))
                    .foregroundStyle(cue.status == "Mic unavailable" ? Color.yellow : green)
            }
        }
    }

    private func word(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.7)
            .foregroundStyle(color).frame(maxWidth: 60)
    }

    private func coloredLine(_ cue: PromptCue) -> AttributedString {
        var spoken = AttributedString(cue.spoken)
        spoken.foregroundColor = green
        var remaining = AttributedString(cue.remaining)
        remaining.foregroundColor = .white
        return spoken + remaining
    }
}
