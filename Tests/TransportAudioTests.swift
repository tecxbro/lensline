import Foundation
import Testing
@testable import Lensline

struct TransportAudioTests {
    private func frame(_ count: Int, crc: Bool = false) -> Data {
        let length = count + (crc ? 9 : 7)
        var bytes = Data([0xff, crc ? 0xf0 : 0xf1, 0x4c, 0x80 | UInt8(length >> 11),
                          UInt8(truncatingIfNeeded: length >> 3), UInt8(length & 7) << 5 | 31, 0xfc])
        if crc { bytes.append(contentsOf: [0xab, 0xcd]) }
        bytes.append(Data(repeating: 0x32, count: count))
        return bytes
    }

    private func pes(_ data: Data, id: UInt8 = 0xc0) -> Data {
        let length = data.count + 8
        return Data([0, 0, 1, id, UInt8(length >> 8), UInt8(truncatingIfNeeded: length),
                     0x80, 0x80, 5, 0x21, 0, 1, 0, 1]) + data
    }

    private func packet(_ payload: Data, _ cc: UInt8, pid: Int = 257, start: Bool = true) -> Data {
        let stuffing = 184 - payload.count
        var result = Data([0x47, UInt8(pid >> 8) | (start ? 0x40 : 0),
                           UInt8(truncatingIfNeeded: pid), cc | (stuffing == 0 ? 0x10 : 0x30)])
        if stuffing > 0 {
            result.append(UInt8(stuffing - 1))
            if stuffing > 1 {
                result.append(0)
                result.append(Data(repeating: 0xff, count: stuffing - 2))
            }
        }
        return result + payload
    }

    @Test func arbitraryChunksAndSplitHeaders() {
        let a = frame(270)
        let b = frame(29, crc: true)
        let bytes = pes(a + b)
        var stream = Data([0, 1, 2]) + packet(pes(b, id: 0xe0), 0, pid: 256)
        stream += packet(bytes.prefix(3), 14)
        stream += packet(bytes[3..<11], 15, start: false)
        stream += packet(bytes[11..<195], 0, start: false)
        stream += packet(bytes.dropFirst(195), 1, start: false)
        for stride in [1, 17, 187, 188, 189, 1316] {
            var parser = TransportAudio()
            var output = [Data]()
            var pending = stream
            while !pending.isEmpty {
                output += parser.append(pending.prefix(stride))
                pending = pending.dropFirst(stride)
            }
            #expect(output == [a, b])
        }
    }

    @Test func frameAcrossPESAndDuplicatePackets() {
        let a = frame(32)
        let b = frame(20)
        var parser = TransportAudio()
        let first = packet(pes(a.prefix(5)), 4)
        let second = packet(pes(a.dropFirst(5) + b) + a, 5)
        // Trailing bytes beyond the declared PES length must be ignored.
        let output = parser.append(first + first + second + second)
        #expect(output == [a, b])
    }

    @Test func gapDropsPartialFrameUntilNewPES() {
        let lost = pes(frame(390))
        let good = frame(31)
        var parser = TransportAudio()
        let first = packet(lost.prefix(184), 0)
        let last = packet(lost.dropFirst(368), 2, start: false)
        let result = parser.append(first + last + packet(pes(good), 3))
        #expect(result == [good])
    }

    @Test func mapSelectsADTSAndSkipsOtherTracks() {
        let pat = Data([0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xf0, 0, 0, 0, 0, 0])
        let pmt = Data([0, 2, 0xb0, 23, 0, 1, 0xc1, 0, 0, 0xe1, 0, 0xf0, 0,
                        0x1b, 0xe1, 0, 0xf0, 0, 0x0f, 0xe1, 1, 0xf0, 0, 0, 0, 0, 0])
        var stream = packet(pat, 0, pid: 0)
        stream += packet(pmt.prefix(12), 0, pid: 4096)
        stream += packet(pmt.dropFirst(12), 1, pid: 4096, start: false)
        stream += packet(pes(frame(12), id: 0xe0), 0, pid: 256)
        stream += packet(pes(frame(21)), 0, pid: 258)
        let good = frame(40)
        stream += packet(pes(good), 0)
        var parser = TransportAudio()
        let output = parser.append(stream)
        #expect(output == [good])
    }

    @Test func damagedPacketsAndBadLengthsRecover() {
        let good = frame(42)
        var badAdaptation = packet(pes(good), 0)
        badAdaptation[4] = 255
        var error = packet(pes(good), 1)
        error[1] |= 0x80
        var badLength = pes(good)
        badLength[5] = 1
        let invalidADTS = Data([0xff, 0xf1, 0x4c, 0x80, 0, 0, 0])
        var parser = TransportAudio()
        var stream = Data(repeating: 0, count: 50_000)
        stream += badAdaptation + error + packet(badLength, 2)
        stream += packet(pes(invalidADTS + good), 3)
        let output = parser.append(stream)
        #expect(output == [good])
    }
}
