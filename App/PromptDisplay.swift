#if arch(wasm32)
import SwiftUI

struct PromptPreview: View {
    @ObservedObject var take: Take
    let accent: Color

    private var currentLine: Text {
        let line = take.line
        guard let range = take.highlight else { return Text(line) }
        return Text(String(line[..<range.lowerBound]))
            + Text(String(line[range])).foregroundColor(accent)
            + Text(String(line[range.upperBound...]))
    }

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                if bounds.size.width > 540 && bounds.size.height < 420 {
                    HStack(alignment: .top, spacing: 16) {
                        prompt.frame(width: bounds.size.width * 0.42)
                        input
                    }
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        prompt
                        input
                    }
                }
            }
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            currentLine.font(.title2.bold())
            if take.script.finished {
                Text("End of script").foregroundStyle(accent)
            } else {
                Text(take.script.lines.dropFirst().first ?? "").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading)
        .padding(16)
        .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var input: some View {
        if !take.script.finished {
            VStack(alignment: .leading, spacing: 12) {
                Text("Simulated speech").font(.headline)
                Text("Type a transcript or tap Read next word to step through the script.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("Type what you said", text: $take.transcript)
                    .textFieldStyle(.roundedBorder)
                    .padding(6)
                    .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 10))
                    .onSubmit { take.match() }
                HStack(spacing: 12) {
                    Button("Match") { take.match() }.disabled(take.transcript.isEmpty)
                    Button("Read next word") { take.readNext() }
                }
                .buttonStyle(.bordered)
                .tint(accent)
            }
        }
    }
}
#else
import AVFoundation
import SwiftUI
import UIKit

struct PromptPreview: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer

    final class Surface: UIView {
        let display: AVSampleBufferDisplayLayer

        init(display: AVSampleBufferDisplayLayer) {
            self.display = display
            super.init(frame: .zero)
            backgroundColor = .black
            layer.addSublayer(display)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            display.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface { Surface(display: display) }
    func updateUIView(_ uiView: Surface, context: Context) {}
}

/// PiP presents actual video frames. Both the inline preview and PiP use this layer.
@MainActor
final class PromptDisplay {
    let layer = AVSampleBufferDisplayLayer()
    private let width = 768
    private let height = 216
    private var lastFrame: CVPixelBuffer?

    init() { layer.videoGravity = .resizeAspect }

    func draw(lines: [String], activeWord: NSRange?, status: String?) -> Bool {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { return false }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout)
        else { return false }
        ctx.setFillColor(UIColor(white: 0.06, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let current = lines.first ?? ""
        drawLine(current, y: 30, size: 54, weight: .semibold, color: .white, highlight: activeWord)
        drawLine(status ?? lines.dropFirst().first ?? "", y: 120, size: 44, weight: .medium,
                 color: status == nil ? UIColor(white: 0.72, alpha: 1) : .systemYellow)
        lastFrame = buffer
        return true
    }

    private func drawLine(_ text: String, y: CGFloat, size: CGFloat, weight: UIFont.Weight,
                          color: UIColor, highlight: NSRange? = nil) {
        let string = text as NSString
        let available = CGFloat(width - 56)
        let font = UIFont.systemFont(ofSize: size, weight: weight)
        let extent = string.size(withAttributes: [.font: font]).width
        let fitted = font.withSize(size * min(1, available / max(extent, 1)))
        let line = NSMutableAttributedString(string: text, attributes: [.font: fitted, .foregroundColor: color])
        if let highlight {
            line.addAttribute(.foregroundColor, value: UIColor(red: 0.66, green: 0.98, blue: 0.69, alpha: 1),
                              range: highlight)
        }
        line.draw(at: CGPoint(x: 28, y: y))
    }

    func enqueue() -> Bool {
        guard let lastFrame else { return false }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        guard layer.isReadyForMoreMediaData else { return true }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: lastFrame,
                                                          formatDescriptionOut: &format) == noErr,
              let format else { return false }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 2),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: lastFrame,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample else { return false }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(item, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        layer.enqueue(sample)
        return true
    }

    func clear() { lastFrame = nil; layer.flushAndRemoveImage() }
}
#endif
