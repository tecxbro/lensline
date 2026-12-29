import Foundation

/// Incremental demuxer for a single-program, 188-byte MPEG-TS camera feed.
/// Use one instance per connection. No video or complete PES is buffered.
struct TransportAudio {
    private var packet = [UInt8]()
    private var pat = Section()
    private var pmt = Section()
    private var mapPID: Int?
    private var receivedMap = false
    private var audioPID: Int?
    private var counter: UInt8?
    private var header = [UInt8]()
    private var remaining = 0 // -1 while reading the optional-length PES header
    private var elementary = [UInt8]()

    mutating func append(_ bytes: Data) -> [Data] {
        var frames = [Data]()
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if packet.isEmpty {
                guard let sync = bytes[index...].firstIndex(of: 0x47) else { break }
                index = sync
            }
            let end = min(index + (188 - packet.count), bytes.endIndex)
            packet.append(contentsOf: bytes[index..<end])
            index = end
            guard packet.count == 188 else { break }
            if consume(packet, into: &frames) {
                packet.removeAll(keepingCapacity: true)
            } else {
                // Invalid packet framing. Keep a potential next sync across calls.
                packet.removeFirst(packet.dropFirst().firstIndex(of: 0x47) ?? 188)
            }
        }
        return frames
    }

    private mutating func consume(_ ts: [UInt8], into frames: inout [Data]) -> Bool {
        let pid = Int(ts[1] & 0x1f) << 8 | Int(ts[2])
        let start = ts[1] & 0x40 != 0
        let cc = ts[3] & 15
        let hasPayload = ts[3] & 0x10 != 0
        let hasAdaptation = ts[3] & 0x20 != 0
        let offset = hasAdaptation ? 5 + Int(ts[4]) : 4
        guard hasPayload ? offset < 188 : offset == 188 else {
            reset(pid)
            return false
        }
        guard ts[1] & 0x80 == 0, ts[3] & 0xc0 == 0 else {
            reset(pid) // transport error or scrambled payload
            return true
        }
        if hasAdaptation && ts[4] > 0 && ts[5] & 0x80 != 0 { reset(pid) }
        guard hasPayload, pid != 0x1fff else { return true }
        let payload = ts[offset...]
        if pid == 0 {
            if let table = pat.read(payload, start: start, counter: cc),
               let next = Self.firstProgram(table), next != mapPID {
                mapPID = next
                pmt = Section()
                receivedMap = false
            }
        } else if pid == mapPID {
            if let table = pmt.read(payload, start: start, counter: cc),
               let next = Self.firstAAC(table) {
                receivedMap = true
                let selected: Int? = next == 0x1fff ? nil : next
                if audioPID != selected {
                    resetAudio()
                    audioPID = selected
                }
            }
        } else {
            // A listener can join between repetitions of the program tables.
            if audioPID == nil && !receivedMap && start && pid >= 0x10 {
                let prefix = [UInt8](payload.prefix(4))
                if prefix.starts(with: [0, 0, 1].prefix(prefix.count)),
                   prefix.count < 4 || prefix[3] & 0xe0 == 0xc0 {
                    audioPID = pid
                }
            }
            guard pid == audioPID, cc != counter else { return true }
            if let counter, cc != (counter + 1) & 15 { resetAudio() }
            counter = cc
            readPES(payload, start: start, into: &frames)
        }
        return true
    }

    private mutating func reset(_ pid: Int) {
        if pid == audioPID { resetAudio() }
        if pid == 0 { pat = Section() }
        if pid == mapPID { pmt = Section() }
    }

    private mutating func resetAudio() {
        counter = nil
        header.removeAll(keepingCapacity: true)
        remaining = 0
        elementary.removeAll(keepingCapacity: true)
    }

    private mutating func readPES(_ payload: ArraySlice<UInt8>, start: Bool, into frames: inout [Data]) {
        var body = payload
        if start {
            // A complete PES can end half way through an ADTS frame.
            if remaining != 0 && remaining != Int.max { elementary.removeAll(keepingCapacity: true) }
            remaining = -1
            header.removeAll(keepingCapacity: true)
        }
        if remaining == -1 {
            let fixed = body.prefix(9 - min(9, header.count))
            header.append(contentsOf: fixed)
            body = body.dropFirst(fixed.count)
            guard header.count >= 9 else { return }
            let length = Int(header[4]) << 8 | Int(header[5])
            let optional = Int(header[8])
            guard header.starts(with: [0, 0, 1]), header[6] & 0xc0 == 0x80,
                  receivedMap || header[3] & 0xe0 == 0xc0,
                  length == 0 || length >= 3 + optional else {
                resetAudio()
                if !receivedMap { audioPID = nil }
                return
            }
            let extra = body.prefix(9 + optional - header.count)
            header.append(contentsOf: extra)
            body = body.dropFirst(extra.count)
            guard header.count == 9 + optional else { return }
            remaining = length == 0 ? Int.max : length - 3 - optional
        }
        guard remaining > 0 else { return }
        let audio = body.prefix(remaining)
        if remaining != Int.max { remaining -= audio.count }
        elementary.append(contentsOf: audio)
        extractFrames(into: &frames)
    }

    private mutating func extractFrames(into frames: inout [Data]) {
        var i = 0
        while elementary.count - i >= 7 {
            let flags = elementary[i + 1]
            let size = Int(elementary[i + 3] & 3) << 11
                | Int(elementary[i + 4]) << 3 | Int(elementary[i + 5] >> 5)
            let headerSize = flags & 1 == 1 ? 7 : 9
            guard elementary[i] == 0xff, flags & 0xf6 == 0xf0,
                  (elementary[i + 2] >> 2) & 15 <= 12, size > headerSize else {
                i += 1
                continue
            }
            guard elementary.count - i >= size else { break }
            frames.append(Data(elementary[i..<(i + size)]))
            i += size
        }
        // A 13-bit ADTS length bounds the retained partial frame to 8190 bytes.
        if i > 0 { elementary.removeFirst(i) }
    }

    private struct Section {
        var bytes = [UInt8]()
        var last: UInt8?

        mutating func read(_ payload: ArraySlice<UInt8>, start: Bool, counter: UInt8) -> [UInt8]? {
            guard counter != last else { return nil }
            defer { last = counter }
            if let last, counter != (last + 1) & 15 { bytes.removeAll() }
            if start {
                let pointer = Int(payload[payload.startIndex])
                bytes = Array(payload.dropFirst(1 + pointer))
            } else if !bytes.isEmpty {
                bytes.append(contentsOf: payload)
            }
            guard bytes.count >= 3 else { return nil }
            let size = 3 + (Int(bytes[1] & 15) << 8 | Int(bytes[2]))
            guard size <= 1024 else { bytes.removeAll(); return nil }
            guard bytes.count >= size else { return nil }
            defer { bytes.removeAll() }
            return Array(bytes.prefix(size))
        }
    }

    private static func firstProgram(_ table: [UInt8]) -> Int? {
        guard table.count >= 16, table[0] == 0, table[5] & 1 == 1 else { return nil }
        for i in stride(from: 8, through: table.count - 8, by: 4) {
            if table[i] == 0 && table[i + 1] == 0 { continue }
            return Int(table[i + 2] & 31) << 8 | Int(table[i + 3])
        }
        return nil
    }

    // A null PID distinguishes a valid map without ADTS from a malformed map.
    private static func firstAAC(_ table: [UInt8]) -> Int? {
        guard table.count >= 16, table[0] == 2, table[5] & 1 == 1 else { return nil }
        let end = table.count - 4
        var i = 12 + (Int(table[10] & 15) << 8 | Int(table[11]))
        var selected = 0x1fff
        while i + 5 <= end {
            if table[i] == 0x0f && selected == 0x1fff {
                selected = Int(table[i + 1] & 31) << 8 | Int(table[i + 2])
            }
            i += 5 + (Int(table[i + 3] & 15) << 8 | Int(table[i + 4]))
        }
        return i == end ? selected : nil
    }
}
