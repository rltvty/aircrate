import Foundation
import Observation
import CryptoKit

final class Recording {
    private(set) var url: URL
    private var bytes = Data()
    private var destination: URL?
    private var original: URL?
    private var candidates: [URL] = []
    private(set) var skipped = false
    var hasSkipMarker: Bool {
        // A recording put back from macOS Trash takes precedence over its marker.
        candidates.contains(where: TrackTrash.contains)
            && !candidates.contains { FileManager.default.fileExists(atPath: $0.path) }
    }
    private(set) var existing: URL?
    var byteCount: Int { bytes.count }

    init(directory: URL) {
        url = directory
    }

    func write(_ frames: [MP3.Frame]) {
        for frame in frames { bytes.append(frame.bytes) }
    }

    func label(_ title: String, retake: Bool = false) {
        let directory = url
        let safe = title.replacingOccurrences(of: "/", with: "∕")
            .replacingOccurrences(of: ":", with: "꞉")
        var prefix = ""
        for character in safe {
            guard prefix.utf8.count + String(character).utf8.count <= 116 else { break }
            prefix.append(character)
        }
        if prefix != safe {
            let hash = SHA256.hash(data: Data(title.utf8)).prefix(8)
            prefix += " " + hash.map { String(format: "%02x", $0) }.joined()
        }
        let complete = directory.appendingPathComponent(prefix + ".mp3")
        destination = complete
        let legacy = directory.appendingPathComponent(prefix.replacingOccurrences(of: " — ", with: " - ") + ".mp3")
        candidates = [complete, legacy]
        original = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        skipped = original == nil && hasSkipMarker
        if !retake { existing = original }
        url = existing ?? complete
    }

    func readTail(from offset: Int) -> Data { Data(bytes.dropFirst(offset)) }

    func discardPrefix(_ count: Int) { bytes = Data(bytes.dropFirst(count)) }

    func trim(to size: Int) { bytes.removeLast(bytes.count - size) }

    func finish(complete: Bool = false, retake: Bool = false, marks: TrackMarks = TrackMarks()) throws {
        defer { bytes = Data() }
        guard complete, !skipped, !hasSkipMarker, existing == nil, !bytes.isEmpty, let destination else { return }
        if let original, !retake {
            existing = original
            url = original
            return
        }
        let directory = destination.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Stage only a complete take and publish it without replacing another session's file.
        let staged = directory.appendingPathComponent("." + UUID().uuidString + ".complete")
        let header = try ID3().header(for: marks)
        if !header.isEmpty { bytes.insert(contentsOf: header, at: 0) }
        try bytes.write(to: staged, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: staged) }
        if retake, let original {
            let folder = directory.appendingPathComponent("Flagged")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let backup = folder.appendingPathComponent(UUID().uuidString + " · " + original.lastPathComponent)
            try manager.moveItem(at: original, to: backup)
            do { try manager.moveItem(at: staged, to: destination) }
            catch {
                try? manager.moveItem(at: backup, to: original)
                throw error
            }
        } else {
            do { try manager.linkItem(at: staged, to: destination) }
            catch CocoaError.fileWriteFileExists { existing = destination }
        }
    }
}

enum CaptureStatus: String {
    case disabled = "Recording disabled"
    case waiting = "Waiting for next track"
    case recording = "Recording"
    case saved = "Already saved"
    case skipped = "Skipped"
    case splitting = "Checking transition"
    case unavailable = "No track metadata"
    case connecting = "Connecting"
}

/// A single connection feeds both the monitor and the optional recorder.
@Observable @MainActor
final class Radio {
    private(set) var station: Station?
    private(set) var captureEnabled: Bool
    private var task: Task<Void, Never>?
    private var recording: TrackWriter?
    let directory: URL
    let history: History
    var onFinished: ((URL) -> Void)?
    var onAudio: (([MP3.Frame], String?) -> Void)?
    var onReset: (() -> Void)?
    private(set) var title: String?
    private(set) var hasMetadata: Bool?
    private(set) var recordedBytes = 0
    @ObservationIgnored private var lastAudio: ContinuousClock.Instant?
    private var startupUntil: ContinuousClock.Instant?
    private var writerStatus: CaptureStatus = .waiting
    private var recordingTitle: String?

    enum TrackControls { case none, recording, saved }

    func controls(for track: String) -> TrackControls {
        if history.hasRecording(track) { return .saved }
        return recordingTitle == track ? .recording : .none
    }

    var captureStatus: CaptureStatus {
        if !captureEnabled { return .disabled }
        guard let hasMetadata else { return .connecting }
        return hasMetadata ? writerStatus : .unavailable
    }
    private(set) var error: String?
    var active: Bool { task != nil }
    private var listening = false

    init(directory: URL = URL.musicDirectory.appending(path: "AirCrate", directoryHint: .isDirectory),
         history: History = History()) {
        self.directory = directory
        self.history = history
        let defaults = history.defaults
        captureEnabled = defaults.object(forKey: "captureEnabled") as? Bool ?? true
    }

    func updateStation(from catalog: [Station]) {
        let defaults = history.defaults
        // Honor the previous selection only if the station is still configured.
        let savedID = defaults.string(forKey: "selectedStationID") ?? defaults.data(forKey: "selectedStation").flatMap {
            try? JSONDecoder().decode(Station.self, from: $0).id
        }
        if let next = catalog.first(where: { $0.id == savedID }) ?? catalog.first {
            select(next)
        }
    }

    func select(_ next: Station) {
        guard station != next else { return }
        disconnect()
        station = next
        history.defaults.set(next.id, forKey: "selectedStationID")
        history.defaults.removeObject(forKey: "selectedStation")
        reconcile()
    }

    func monitor(_ enabled: Bool) {
        listening = enabled
        reconcile()
    }

    func start() { setCapture(true) }
    func stop() { setCapture(false) }

    private func setCapture(_ enabled: Bool) {
        captureEnabled = enabled
        history.defaults.set(enabled, forKey: "captureEnabled")
        if !enabled { resetRecording() }
        reconcile()
    }

    // A stalled connection can resume without closing. Discard both the take
    // and its overlap, then treat the resumed audio like a fresh stream join.
    func streamInterrupted(now: ContinuousClock.Instant = .now) {
        lastAudio = nil
        resetRecording()
        startupUntil = now + ICY.startupWindow
    }

    func receive(_ event: ICY.Event, now: ContinuousClock.Instant = .now) throws {
        if case .availability(let available) = event {
            streamInterrupted(now: now)
            title = nil
            hasMetadata = available
            return
        }
        // Check before accepting a title or a batch that might finalize a split.
        // Paused listening and saved-file previews have no underrun callback.
        if let lastAudio, now - lastAudio >= .seconds(3) {
            streamInterrupted(now: now)
        }
        if case .frames(let frames) = event, !frames.isEmpty { lastAudio = now }
        if captureEnabled && hasMetadata == true && recording == nil {
            let writer = TrackWriter(directory: directory, history: history)
            writer.onFinished = { [weak self] url in self?.onFinished?(url) }
            if startupUntil == nil, let title { try writer.metadata(title) }
            recording = writer
        }
        // Keep startup audio for pre-roll, but collapse its titles into one
        // baseline. Only subsequent ICY changes can start a complete take.
        if let deadline = startupUntil, now >= deadline {
            startupUntil = nil
            if let title {
                history.heard(title)
                try recording?.metadata(title)
            }
        }
        switch event {
        case .availability: break
        case .title(let value):
            title = value
            guard startupUntil == nil else { return }
            history.heard(value)
            try recording?.metadata(value)
        case .frames(let frames):
            if listening { onAudio?(frames, title) }
            _ = try recording?.append(frames)
            recordedBytes = recording?.byteCount ?? 0
        }
        writerStatus = recording?.status ?? .waiting
        recordingTitle = recording?.recordingTitle
    }

    private func reconcile() {
        guard listening || captureEnabled else { disconnect(); return }
        guard !active, let station else { return }
        task = Task {
            while !Task.isCancelled {
                do {
                    try await station.stream { event in
                        try Task.checkCancellation()
                        try self.receive(event)
                        self.error = nil
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
                reset()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func resetRecording() {
        recording = nil
        recordingTitle = nil
        recordedBytes = 0
        writerStatus = .waiting
    }

    private func reset() {
        resetRecording()
        lastAudio = nil
        startupUntil = nil
        hasMetadata = nil
        title = nil
        onReset?()
    }

    private func disconnect() {
        task?.cancel()
        task = nil
        reset()
        error = nil
    }

    func shutdown() {
        listening = false
        disconnect()
    }
}
