import AVFoundation
import Observation

/// Keep one decoder for the life of a stream so the MP3 bit reservoir survives buffer boundaries.
private final class Decoder {
    let output: AVAudioFormat
    let converter: AVAudioConverter
    let input: AVAudioFormat

    init(_ format: MP3.Format) throws {
        let rate = Double(format.sampleRate)
        let channels = AVAudioChannelCount(format.channels)
        var desc = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatMPEGLayer3,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(MP3.samples), mBytesPerFrame: 0,
            mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &desc),
              let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels),
              let converter = AVAudioConverter(from: input, to: output) else {
            throw RadioError("Unable to create the MP3 decoder.")
        }
        self.input = input
        self.output = output
        self.converter = converter
    }

    func decode(_ frames: [MP3.Frame]) throws -> AVAudioPCMBuffer {
        let count = AVAudioPacketCount(frames.count)
        let compressed = AVAudioCompressedBuffer(format: input, packetCapacity: count,
                                                  maximumPacketSize: frames.map { $0.bytes.count }.max()!)
        var offset = 0
        for (i, frame) in frames.enumerated() {
            let payload = frame.bytes
            payload.copyBytes(to: compressed.data.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                              count: payload.count)
            compressed.packetDescriptions![i] = AudioStreamPacketDescription(
                mStartOffset: Int64(offset), mVariableFramesInPacket: UInt32(MP3.samples), mDataByteSize: UInt32(payload.count))
            offset += payload.count
        }
        compressed.packetCount = count
        compressed.byteLength = UInt32(offset)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: count * UInt32(MP3.samples)) else {
            throw RadioError("Unable to allocate stream buffer.")
        }
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, flag in
            flag.pointee = .haveData
            return compressed
        }
        if let error { throw error }
        guard status != .error, pcm.frameLength == count * UInt32(MP3.samples) else { throw RadioError("MP3 decoding failed.") }
        return pcm
    }
}

@Observable @MainActor
final class Monitor {
    private struct Batch {
        let frames: [MP3.Frame]
        let title: String?
    }
    @ObservationIgnored private var backlog = [Batch]()
    private var queued = 0
    private var scheduled = 0
    private var generation = 0
    private var decoder: Decoder?
    private var engine: AVAudioEngine?
    private let node = AVAudioPlayerNode()
    private var started: ContinuousClock.Instant?
    private var running = false
    var onUnderrun: (() -> Void)?
    private(set) var title: String?
    private(set) var elapsed = 0.0
    private(set) var bitrate: Int?
    private(set) var peaks = [Float]()
    private(set) var error: String?
    private(set) var paused = false
    private(set) var delayed = false
    var volume: Float = 0.65 { didSet { node.volume = volume } }
    var sampleRate: Int? { decoder.map { Int($0.output.sampleRate) } }
    var buffered: Double { Double(queued + scheduled) * Double(MP3.samples) / Double(sampleRate ?? 44100) }
    var playing: Bool { running }

    func reset() {
        generation += 1
        node.stop()
        engine?.stop()
        engine?.detach(node)
        engine = nil
        decoder = nil
        backlog.removeAll()
        queued = 0
        scheduled = 0
        started = nil
        running = false
        title = nil
        bitrate = nil
        peaks = []
        elapsed = 0
        error = nil
        paused = false
        delayed = false
    }

    func append(_ frames: [MP3.Frame], title: String?) {
        guard !frames.isEmpty, error == nil else { return }
        bitrate = frames.first?.bitrate
        let first = started ?? .now
        started = first
        for start in stride(from: 0, to: frames.count, by: 6) {
            backlog.append(Batch(frames: Array(frames[start..<min(start + 6, frames.count)]), title: title))
        }
        queued += frames.count
        // Discard the server's initial fast burst for listening only.
        if !paused && !running && scheduled == 0 && first.duration(to: .now) < ICY.startupWindow {
            while queued > 100 { queued -= backlog.removeFirst().frames.count }
            return
        }
        // Bounded time shift. A long pause retains the most recent half hour.
        while queued > 1800 * (sampleRate ?? 44100) / MP3.samples { queued -= backlog.removeFirst().frames.count }
        pump()
    }

    func togglePause() {
        paused.toggle()
        if paused {
            delayed = true
            if running { node.pause() }
        }
        else {
            if running { node.play() }
            pump()
        }
    }

    private func pump() {
        guard !paused, error == nil else { return }
        do {
            while scheduled < 70 && !backlog.isEmpty {
                let batch = backlog.removeFirst()
                queued -= batch.frames.count
                if decoder == nil {
                    let decoder = try Decoder(batch.frames[0].format)
                    let engine = AVAudioEngine()
                    engine.attach(node)
                    engine.connect(node, to: engine.mainMixerNode, format: decoder.output)
                    self.engine = engine
                    self.decoder = decoder
                    node.volume = volume
                    try engine.start()
                }
                guard let decoder else { return }
                let pcm = try decoder.decode(batch.frames)
                let levels = (0..<Int(pcm.format.channelCount)).map { channel in
                    UnsafeBufferPointer(start: pcm.floatChannelData![channel], count: Int(pcm.frameLength))
                        .reduce(Float.zero) { max($0, abs($1)) }
                }
                let count = batch.frames.count
                let token = generation
                let rate = decoder.output.sampleRate
                scheduled += count
                node.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token else { return }
                        self.scheduled -= count
                        if self.running && !self.paused && self.scheduled == 0 && self.queued == 0 {
                            self.onUnderrun?()
                            self.delayed = false
                        }
                        if self.title != batch.title { self.elapsed = 0 }
                        self.title = batch.title
                        self.elapsed += Double(count * MP3.samples) / rate
                        self.peaks = levels
                        self.pump()
                    }
                }
            }
            if !running && scheduled >= 40 {
                node.play()
                running = true
            }
        } catch {
            reset()
            self.error = error.localizedDescription
        }
    }
}
