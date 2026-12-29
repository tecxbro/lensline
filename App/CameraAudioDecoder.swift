import AudioToolbox
import AVFAudio
import Foundation

/// One AAC-LC stream, called serially. No microphone or audio session is involved.
final class CameraAudioDecoder {
    enum Failure: Error {
        case invalidFrame, unsupportedFormat, conversionFailed
    }

    private var converter: AVAudioConverter?

    func decode(_ adts: Data) throws -> AVAudioPCMBuffer? {
        // ADTS has a 7-byte header plus an optional 2-byte CRC.
        let h = Array(adts.prefix(7))
        guard h.count == 7, h[0] == 0xff, h[1] & 0xf6 == 0xf0 else { throw Failure.invalidFrame }
        let headerSize = h[1] & 1 == 0 ? 9 : 7
        let length = Int(h[3] & 3) << 11 | Int(h[4]) << 3 | Int(h[5] >> 5)
        guard length == adts.count, length > headerSize else { throw Failure.invalidFrame }

        let frequencyIndex = (h[2] >> 2) & 15
        let channels = UInt32(h[2] & 1) << 2 | UInt32(h[3] >> 6)
        guard h[2] >> 6 == 1, h[6] & 3 == 0, channels == 1 || channels == 2,
              frequencyIndex == 3 || frequencyIndex == 4 else { throw Failure.unsupportedFormat }
        let rate: Double = frequencyIndex == 3 ? 48_000 : 44_100
        if converter?.inputFormat.sampleRate != rate || converter?.inputFormat.channelCount != channels {
            var aac = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
                mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: channels,
                mBitsPerChannel: 0, mReserved: 0
            )
            guard let input = AVAudioFormat(streamDescription: &aac),
                  let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let decoder = AVAudioConverter(from: input, to: output) else {
                throw Failure.unsupportedFormat
            }
            decoder.downmix = true
            converter = decoder
        }

        guard let converter,
              let pcm = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 1024)
        else { throw Failure.conversionFailed }
        let size = length - headerSize
        let packet = AVAudioCompressedBuffer(format: converter.inputFormat,
                                             packetCapacity: 1, maximumPacketSize: size)
        adts.dropFirst(headerSize).copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self), count: size)
        packet.packetCount = 1
        packet.byteLength = UInt32(size)
        packet.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(size)
        )

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
            guard !supplied else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return packet
        }
        if status == .error {
            self.converter = nil
            throw error ?? Failure.conversionFailed
        }
        return pcm.frameLength > 0 ? pcm : nil
    }
}
