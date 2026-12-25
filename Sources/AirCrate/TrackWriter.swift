import AVFoundation
import Foundation

enum SplitPoint {
    // Measured in seconds of incoming audio relative to the metadata update.
    static let padding = 3.0

    static func choose(levels: [Double], reported: Int, rate: Double) -> Int {
        let target = reported
        let fallback = min(max(0, target), levels.count)
        let radius = max(1, Int(0.055 * rate))
        let low = max(radius, reported - Int(padding * rate))
        let high = min(levels.count - radius, reported + Int(padding * rate))
        guard low < high else { return fallback }
        var best = Double.infinity
        var cut = fallback
        for i in low..<high {
            // Short-term RMS rejects individual quiet packets. Crossfades
            // may only dip to -28 dBFS, so also look for a fresh onset.
            let window = levels[(i-radius)...(i+radius)]
            let level = 10 * log10(window.reduce(0) { $0 + pow(10, $1 / 10) } / Double(window.count))
            guard level < -25 else { continue }
            let before = levels[max(0, i - Int(2 * rate))..<i].max() ?? level
            let after = levels[i..<min(levels.count, i + Int(0.7 * rate))].max() ?? level
            let distance = Double(abs(i - target)) / rate
            let silence = level < -38
            guard silence || (before - level > 8 && after - level > 12) else { continue }
            let score = max(-56, level) + distance * 3
            if score < best {
                best = score
                cut = i
            }
        }
        return cut
    }

    static func levels(_ bytes: Data) throws -> [Double] {
        let source = bytes as NSData
        // AudioFile callbacks read directly from the compressed in-memory window.
        return try withExtendedLifetime(source) {
            var file: AudioFileID?
            let status = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(source).toOpaque(),
                { context, offset, count, buffer, actual in
                    let data = Unmanaged<NSData>.fromOpaque(context).takeUnretainedValue()
                    let start = min(data.length, max(0, Int(offset)))
                    let length = min(data.length - start, Int(count))
                    data.getBytes(buffer, range: NSRange(location: start, length: length))
                    actual.pointee = UInt32(length)
                    return noErr
                }, nil, { context in
                    Int64(Unmanaged<NSData>.fromOpaque(context).takeUnretainedValue().length)
                }, nil, kAudioFileMP3Type, &file)
            guard status == noErr, let file else { throw RadioError("Could not open MP3 window.") }
            defer { AudioFileClose(file) }
            var extended: ExtAudioFileRef?
            guard ExtAudioFileWrapAudioFileID(file, false, &extended) == noErr, let extended else {
                throw RadioError("Could not decode MP3 window.")
            }
            defer { ExtAudioFileDispose(extended) }
            var format = AudioStreamBasicDescription()
            let size = UInt32(MemoryLayout.size(ofValue: format))
            var length = size
            guard ExtAudioFileGetProperty(extended, kExtAudioFileProperty_FileDataFormat, &length, &format) == noErr,
                  let pcm = AVAudioFormat(standardFormatWithSampleRate: format.mSampleRate,
                                          channels: format.mChannelsPerFrame),
                  let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: UInt32(MP3.samples)),
                  ExtAudioFileSetProperty(extended, kExtAudioFileProperty_ClientDataFormat, size, pcm.streamDescription) == noErr,
                  let channels = buffer.floatChannelData else { throw RadioError("Invalid MP3 format.") }
            var result = [Double]()
            while true {
                var count: UInt32 = UInt32(MP3.samples)
                buffer.frameLength = count
                guard ExtAudioFileRead(extended, &count, buffer.mutableAudioBufferList) == noErr,
                      count > 0 else { break }
                var sum: Float = 0
                for channel in 0..<Int(pcm.channelCount) {
                    for sample in UnsafeBufferPointer(start: channels[channel], count: Int(count)) {
                        sum += sample * sample
                    }
                }
                let mean = sum / Float(count * pcm.channelCount)
                result.append(10 * log10(max(1e-10, Double(mean))))
            }
            return result
        }
    }
}

// Hold compressed packets in RAM until both track boundaries are known.
@MainActor
final class TrackWriter {
    private let history: History?
    private var request: String?
    private let directory: URL
    private var current: Recording
    private(set) var title: String?
    private var pending: (title: String, frame: Int)?
    private var frameCount = 0
    // Keep a small index of known frame boundaries. Starting at an arbitrary
    // byte risks mistaking a compressed payload for an MP3 sync word.
    private var checkpoints = [0]
    private var rate = 44100.0 / Double(MP3.samples)
    private(set) var saved: URL?
    var onFinished: ((URL) -> Void)?
    var byteCount: Int { current.byteCount }
    var existing: URL? { current.existing }
    var isRepeat: Bool { current.existing != nil || current.skipped }
    private var beganAtBoundary = false
    private var waitingForFirstChange = true
    private var leadIn = [MP3.Frame]()
    var leadInCount: Int { leadIn.count }

    // Keep the outgoing take rateable while collecting its post-roll.
    var recordingTitle: String? { beganAtBoundary && !isRepeat ? title : nil }

    var status: CaptureStatus {
        if pending != nil { return .splitting }
        guard beganAtBoundary else { return .waiting }
        if current.skipped { return .skipped }
        return isRepeat ? .saved : .recording
    }

    init(directory: URL, history: History? = nil) {
        self.history = history
        self.directory = directory
        current = Recording(directory: directory)
    }

    func metadata(_ value: String) throws {
        guard !value.isEmpty, value != (pending?.title ?? title) else { return }
        if title == nil {
            // The join title is a baseline only. Never assign it a file.
            title = value
        } else {
            if waitingForFirstChange {
                waitingForFirstChange = false
                current.write(leadIn)
                frameCount = leadIn.count
                leadIn.removeAll()
            }
            // A second marker before enough post-roll invalidates this take.
            if pending != nil {
                beganAtBoundary = false
                request = nil
            }
            pending = (value, frameCount)
        }
    }

    func append(_ frames: [MP3.Frame]) throws -> (String, Double)? {
        if let first = frames.first { rate = Double(first.format.sampleRate) / Double(MP3.samples) }
        if waitingForFirstChange {
            // The acoustic cut can land three seconds before ICY. Retain
            // another three seconds before that earliest possible cut.
            let limit = 2 * Int(ceil(rate * SplitPoint.padding))
            leadIn.append(contentsOf: frames.suffix(limit))
            if leadIn.count > limit { leadIn.removeFirst(leadIn.count - limit) }
            return nil
        }
        if byteCount - (checkpoints.last ?? 0) >= 65536 {
            checkpoints.append(byteCount)
            if checkpoints.count > 17 { checkpoints.removeFirst() }
        }
        // Cap memory when a station stops reporting changes. Retain the tail
        // for analysis but never publish the truncated take.
        if current.byteCount >= 64 * 1024 * 1024 {
            beganAtBoundary = false
        }
        if (!beganAtBoundary || isRepeat) && checkpoints.count > 16 {
            let offset = checkpoints[8]
            current.discardPrefix(offset)
            checkpoints = checkpoints.dropFirst(8).map { $0 - offset }
        }
        current.write(frames)
        frameCount += frames.count
        if let pending, frameCount - pending.frame >= 2 * Int(ceil(rate * SplitPoint.padding)) {
            return try split()
        }
        return nil
    }

    private func split() throws -> (String, Double)? {
        guard let pending else { return nil }
        self.pending = nil
        // One MiB covers over 25 seconds even at 320 kbps.
        let data = current.readTail(from: checkpoints.first ?? 0)
        var parser = MP3()
        let frames = try parser.append(data)
        guard let first = frames.first else { return nil }
        let reported = frames.count - (frameCount - pending.frame)
        var window = Data()
        let start = max(0, reported - Int(5 * rate))
        for frame in frames.dropFirst(start) { window.append(frame.bytes) }
        let levels = (try? SplitPoint.levels(window)) ?? []
        let index = levels.isEmpty ? reported
            : start + SplitPoint.choose(levels: levels, reported: reported - start, rate: rate)
        guard index < frames.count, frameCount - frames.count + index > 0 else { return nil }
        let pad = Int(ceil(rate * SplitPoint.padding))
        let startFrame = max(0, index - pad)
        let endFrame = min(frames.count, index + pad)
        let suffix = Array(frames[startFrame...])
        let next = Recording(directory: directory)
        // Only a new track captured from its beginning can satisfy a flag.
        let nextRequest = history?.request(for: pending.title)
        next.label(pending.title, retake: nextRequest != nil)
        next.write(suffix)
        if beganAtBoundary, index + pad <= frames.count, let title,
           !current.skipped, !current.hasSkipMarker {
            current.trim(to: byteCount - frames[endFrame...].reduce(0) { $0 + $1.bytes.count })
            let retake = request != nil && request == history?.request(for: title)
            var marks = history?.marks(for: title) ?? TrackMarks()
            if retake { marks.flagged = false }
            try current.finish(complete: true, retake: retake, marks: marks)
            saved = current.url
            if current.existing == nil {
                history?.published(current.url, title: title, marks: marks)
            }
            onFinished?(current.url)
        }
        request = nextRequest
        beganAtBoundary = index >= pad
        current = next
        title = pending.title
        checkpoints = [0]
        frameCount = suffix.count
        return (pending.title, Double(suffix.count * MP3.samples) / Double(first.format.sampleRate))
    }

    func finish() throws {
        leadIn.removeAll()
        try current.finish()
    }
}
