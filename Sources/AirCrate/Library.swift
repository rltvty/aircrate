import AVFoundation
import Observation

struct SavedTrack: Identifiable, Equatable {
    let url: URL
    let title: String
    let modified: Date
    let partial: Bool
    var id: URL { url }

    init(url: URL, modified: Date) {
        self.url = url
        self.modified = modified
        let stem = url.deletingPathExtension().lastPathComponent
        // Early builds used the station, ISO timestamp and nonce without a partial label.
        let suffix = stem.range(of: #" · (partial · )?.+ \d{4}-\d\d-\d\dT\d\d-\d\d-\d\dZ [0-9A-Fa-f]{8}$"#,
                                options: .regularExpression)
        partial = suffix != nil
        var name = suffix.map { String(stem[..<$0.lowerBound]) } ?? stem
        if !name.contains(" — "), let dash = name.range(of: " - ") {
            name.replaceSubrange(dash, with: " — ")
        }
        title = name.replacingOccurrences(of: "∕", with: "/").replacingOccurrences(of: "꞉", with: ":")
    }

    static func scan(_ folder: URL, excluding current: URL?) throws -> [SavedTrack] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path) else { return [] }
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                     options: .skipsHiddenFiles)
        return files.compactMap { url -> SavedTrack? in
            guard url.pathExtension.lowercased() == "mp3", url.lastPathComponent != current?.lastPathComponent,
                  let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                  info.isSymbolicLink != true, (info.fileSize ?? 0) > 0 else { return nil }
            let item = SavedTrack(url: url, modified: info.contentModificationDate ?? .distantPast)
            return item.partial ? nil : item
        }.sorted { $0.modified > $1.modified }
    }
}

/// AVAudioPlayer estimates seek offsets in variable-bitrate MP3 files.
/// Index the original packets once and start each preview at a frame boundary.
private struct Preview {
    let bytes: Data
    let offsets: [Int]
    let secondsPerFrame: Double
    var duration: Double { Double(offsets.count) * secondsPerFrame }

    init(_ url: URL) throws {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        bytes = Data(file.dropFirst(try ID3.audioOffset(file)))
        var parser = MP3()
        let frames = try parser.append(bytes)
        guard let first = frames.first else { throw RadioError("Empty MP3 recording.") }
        secondsPerFrame = Double(MP3.samples) / Double(first.format.sampleRate)
        var offset = 0
        offsets = frames.map { frame in
            defer { offset += frame.bytes.count }
            return offset
        }
        guard offset == bytes.count else { throw RadioError("Incomplete MP3 recording.") }
    }

    func player(at seconds: Double) throws -> (AVAudioPlayer, Double) {
        // Leave enough packets at the end for the system decoder to prime.
        let frame = min(max(0, offsets.count - 10), Int(min(duration, max(0, seconds)) / secondsPerFrame))
        let player = try AVAudioPlayer(data: bytes.dropFirst(offsets[frame]))
        return (player, Double(frame) * secondsPerFrame)
    }
}

/// Recent previews temporarily replace the station monitor.
@Observable @MainActor
final class Library: NSObject, @preconcurrency AVAudioPlayerDelegate {
    private(set) var stations: [Station] = []
    private(set) var catalogError: String?
    private(set) var tracks: [SavedTrack] = []
    private(set) var current: SavedTrack?
    let monitor = Monitor()
    @ObservationIgnored private var outputObserver: DefaultOutputObserver?
    private var filePaused = false
    private var streamWasPaused = false
    var canResumeStream: Bool { current != nil && monitor.paused }
    enum PlaybackMode { case stopped, connecting, live, delayed, preview }
    var mode: PlaybackMode {
        if current != nil { return .preview }
        if !enabled { return .stopped }
        if monitor.paused { return .delayed }
        guard monitor.playing else { return .connecting }
        return monitor.delayed ? .delayed : .live
    }
    var paused: Bool { current == nil ? monitor.paused : filePaused }
    var playing: Bool { current != nil || monitor.playing }
    var title: String { current?.title ?? monitor.title ?? "" }
    private(set) var error: String?
    private(set) var enabled = false
    private var player: AVAudioPlayer?
    @ObservationIgnored private var previewRecovery: Task<Void, Never>?
    private var preview: Preview?
    private var offset = 0.0
    let radio: Radio
    var volume: Float {
        didSet {
            applyVolume()
            radio.history.defaults.set(volume, forKey: "playerVolume")
        }
    }
    var muted: Bool {
        didSet {
            applyVolume()
            radio.history.defaults.set(muted, forKey: "playerMuted")
        }
    }
    private var outputVolume: Float { muted ? 0 : volume }
    private func applyVolume() {
        player?.volume = outputVolume
        monitor.volume = outputVolume
    }

    var showRemaining: Bool {
        didSet { radio.history.defaults.set(showRemaining, forKey: "showRemaining") }
    }

    init(radio: Radio) {
        self.radio = radio
        let defaults = radio.history.defaults
        let stored = defaults.object(forKey: "playerVolume") as? NSNumber
        volume = min(1, max(0, stored?.floatValue ?? 0.65))
        muted = defaults.bool(forKey: "playerMuted")
        showRemaining = defaults.bool(forKey: "showRemaining")
        super.init()
        outputObserver = DefaultOutputObserver { [weak self] in self?.outputChanged() }
        applyVolume()
        radio.onFinished = { [weak self] _ in self?.refresh() }
        monitor.onUnderrun = { [weak radio] in radio?.streamInterrupted() }
        radio.onAudio = { [weak monitor] in monitor?.append($0, title: $1) }
        radio.onReset = { [weak monitor] in
            let paused = monitor?.paused == true
            monitor?.reset()
            if paused { monitor?.togglePause() }
        }
    }

    func outputChanged() {
        monitor.outputChanged()
        guard let player else { return }
        // Recreate previews on the new default device once the route settles.
        // A seek or track change supersedes this retry.
        previewRecovery?.cancel()
        previewRecovery = Task { [weak self, weak player] in
            var delay = Duration.milliseconds(200)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, let player, self.player === player else { return }
                self.seek(to: self.position)
                if self.player !== player { return }
                delay = .seconds(1)
            }
        }
    }

    func refresh() {
        do {
            tracks = try SavedTrack.scan(radio.directory, excluding: nil)
            radio.history.refresh(tracks)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func loadStations() async {
        do {
            let config = try StationConfig.read()
            do {
                stations = try await config.load()
            } catch {
                guard !config.localStations.isEmpty else { throw error }
                stations = config.localStations
                catalogError = "Catalog unavailable. Using local stations."
            }
            try Task.checkCancellation()
            radio.updateStation(from: stations)
            start()
        } catch {
            if !Task.isCancelled { catalogError = error.localizedDescription }
        }
    }

    func start() {
        refresh()
        live()
    }

    func live() {
        stopFile()
        monitor.reset()
        enabled = true
        error = nil
        radio.monitor(true)
    }

    @discardableResult
    func play(_ track: SavedTrack) -> Bool {
        do {
            let preview = try Preview(track.url)
            let (audio, start) = try preview.player(at: 0)
            audio.volume = outputVolume
            audio.isMeteringEnabled = true
            audio.delegate = self
            guard audio.prepareToPlay() else { throw RadioError("Could not prepare this recording.") }
            // Keep the connection and the paused player node, including scheduled
            // PCM, across any number of file previews.
            let suspend = current == nil && enabled && !monitor.paused
            if current == nil { streamWasPaused = monitor.paused }
            if suspend { monitor.togglePause() }
            guard audio.play() else {
                if suspend { monitor.togglePause() }
                throw RadioError("Could not play this recording.")
            }
            player?.stop()
            self.preview = preview
            offset = start
            player = audio
            current = track
            enabled = true
            filePaused = false
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func resumeStream() {
        guard canResumeStream else { live(); return }
        stopFile()
        monitor.togglePause()
    }

    func stop() {
        enabled = false
        radio.monitor(false)
        monitor.reset()
        stopFile()
        error = nil
    }

    private func stopFile() {
        previewRecovery?.cancel()
        previewRecovery = nil
        player?.stop()
        player = nil
        preview = nil
        offset = 0
        current = nil
        filePaused = false
        error = nil
    }

    func togglePause() {
        guard enabled else { live(); return }
        guard let player else { monitor.togglePause(); return }
        if paused { filePaused = !player.play() }
        else { player.pause(); filePaused = true }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === self.player else { return }
        if canResumeStream && streamWasPaused { stopFile() }
        else { resumeStream() }
        if !flag { error = "Playback ended unexpectedly." }
    }

    var position: TimeInterval { player.map { $0.currentTime + offset } ?? monitor.elapsed }
    var duration: TimeInterval { preview?.duration ?? 0 }

    func seek(to seconds: TimeInterval) {
        guard let preview, seconds.isFinite else { return }
        do {
            let (audio, start) = try preview.player(at: seconds)
            audio.volume = outputVolume
            audio.isMeteringEnabled = true
            audio.delegate = self
            guard audio.prepareToPlay(), filePaused || audio.play() else { throw RadioError("Cannot seek.") }
            player?.stop()
            player = audio
            offset = start
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    var sampleRate: Int? { player.map { Int($0.format.sampleRate) } ?? monitor.sampleRate }

    func levels() -> [Float] {
        guard !paused else { return [] }
        guard let player else { return monitor.peaks }
        player.updateMeters()
        return (0..<player.numberOfChannels).map { pow(10, player.peakPower(forChannel: $0) / 20) }
    }
}
