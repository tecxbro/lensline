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

    var readyForPiP: Bool {
        guard layer.superlayer != nil, !layer.bounds.isEmpty, lastFrame != nil else { return false }
        if #available(iOS 17.4, *) { return layer.isReadyForDisplay }
        return layer.status == .rendering
    }

    func draw(_ cue: PromptCue) -> Bool {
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
        drawLine(cue.line, y: 30, size: 54, weight: .semibold, color: .white,
                 highlight: NSRange(location: 0, length: cue.spoken.utf16.count))
        let previewColor = cue.atBreak ? UIColor.white : UIColor(white: 0.65, alpha: 1)
        let warning = cue.micInterrupted && !cue.preview.isEmpty ? "Mic off · " : ""
        drawLine(warning + cue.secondLine, y: 120, size: 44, weight: .medium,
                 color: cue.status == nil ? previewColor : .systemYellow)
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
        if let highlight, highlight.length > 0 {
            line.addAttribute(.foregroundColor, value: UIColor(red: 0.32, green: 1, blue: 0.53, alpha: 1),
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
