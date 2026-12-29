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
            let compact = cue.compactWords
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(coloredLine(cue))
                            .font(.system(size: 21, weight: .semibold))
                        HStack(spacing: 5) {
                            if cue.micInterrupted { Image(systemName: "mic.slash.fill").foregroundStyle(.yellow) }
                            Text(cue.secondLine)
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
                if compact.leading.isEmpty {
                    Image(systemName: cue.micInterrupted ? "mic.slash.fill" : "waveform")
                        .foregroundStyle(cue.micInterrupted ? Color.yellow : green)
                } else {
                    word(compact.leading, color: cue.lastWord.isEmpty ? .white : green)
                }
            } compactTrailing: {
                if compact.trailing.isEmpty {
                    Image(systemName: "checkmark").foregroundStyle(green)
                } else {
                    word(compact.trailing, color: cue.micInterrupted ? .yellow : .white)
                }
            } minimal: {
                if cue.nextWord.isEmpty {
                    Image(systemName: "checkmark").foregroundStyle(green)
                } else {
                    Text(cue.nextWord).font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.65)
                        .foregroundStyle(cue.micInterrupted ? Color.yellow : .white)
                        .frame(maxWidth: 36)
                }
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
