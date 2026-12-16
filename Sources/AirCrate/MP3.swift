import Foundation

struct RadioError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// MPEG-1 Layer III. Keep complete frames including sync, CRC and side information.
struct MP3 {
    static let samples = 1152
    private static let bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let rates = [44100, 48000, 32000, 0]

    struct Format: Equatable {
        let sampleRate: Int
        let channels: Int
    }

    struct Frame {
        let format: Format
        let bitrate: Int
        let bytes: Data
    }

    private var pending = [UInt8]()
    private var format: Format?

    mutating func append(_ data: Data) throws -> [Frame] {
        pending.append(contentsOf: data)
        var frames = [Frame]()
        var i = 0
        while pending.count - i >= 4 {
            let code = pending[i + 2]
            let bitrate = Self.bitrates[Int(code >> 4)]
            let rate = Self.rates[Int(code >> 2 & 3)]
            guard pending[i] == 0xff, pending[i + 1] & 0xfe == 0xfa, bitrate > 0, rate > 0 else {
                if format != nil { throw RadioError("Lost MP3 frame synchronization.") }
                i += 1
                continue
            }
            let length = 144000 * bitrate / rate + Int(code >> 1 & 1)
            guard pending.count - i >= length else { break }
            let next = Format(sampleRate: rate, channels: pending[i + 3] >> 6 == 3 ? 1 : 2)
            if let format, format != next { throw RadioError("MP3 format changed during playback.") }
            format = next
            frames.append(Frame(format: next, bitrate: bitrate, bytes: Data(pending[i..<i+length])))
            i += length
        }
        pending.removeFirst(i)
        return frames
    }
}
