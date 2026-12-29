import AVFAudio
import Foundation
import Testing
@testable import Lensline

struct CameraAudioDecoderTests {
    // Single AAC-LC frames from synthetic silence and a 1 kHz test tone (FFmpeg).
    private let silence = Data([0xff, 0xf1, 0x4c, 0x40, 0x01, 0x7f, 0xfc, 0x01, 0x18, 0x20, 0x07])

    @Test func changesRateAndDownmixesBothChannels() throws {
        let mono = try #require(Data(base64Encoded:
            "//FQQAjf/ADwMpJCfWK3Kqt88f/7P5//k41qTnHEY+GRbet3Ata7AwMDAwMLvitwwMDEiwxutM4ZUvURZihe9qpC9apF+A=="))
        let rightOnly = try #require(Data(base64Encoded:
            "//FMgBRf/CEYBGB8IbLezdGgXz9/085vc/4/6f/+fip3xXPtOYS4/JNC2baSpti8bJU0809GNPRjT0Y09pHjY3IJfnSD0OwqplNlhd3avcXZOxsRtqnZ6p2ep5jLDHDHyebydeGOGOGLs7O2GOGOGOGOGOGLs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7Ozs7OzsDAwMDAxK9e4"))
        let decoder = CameraAudioDecoder()
        for frame in [mono, silence, rightOnly, mono] {
            _ = try decoder.decode(frame)
            let pcm = try #require(try decoder.decode(frame))
            #expect(pcm.frameLength == 1024)
            #expect(pcm.format.sampleRate == (frame == mono ? 44_100 : 48_000))
            #expect(pcm.format.channelCount == 1)
            let data = try #require(pcm.floatChannelData)
            let samples = UnsafeBufferPointer(start: data[0], count: Int(pcm.frameLength))
            #expect(samples.allSatisfy { $0.isFinite })
            #expect(samples.contains { abs($0) > 0.01 } == (frame != silence))
        }
    }

    @Test func rejectsMalformedAndUnsupportedFrames() throws {
        let decoder = CameraAudioDecoder()
        for frame in [Data(), silence.prefix(6), silence.dropLast(), silence + silence] {
            #expect(throws: CameraAudioDecoder.Failure.invalidFrame) { try decoder.decode(frame) }
        }
        for (index, value) in [(2, UInt8(0xd0)), (2, 0x7c), (3, 0xc0), (6, 0xfd)] {
            var frame = silence
            frame[index] = value
            #expect(throws: CameraAudioDecoder.Failure.unsupportedFormat) { try decoder.decode(frame) }
        }
        let slice = (silence + silence).dropFirst(silence.count)
        #expect(try decoder.decode(slice)?.frameLength == 1024)
    }
}
