import Foundation
import Testing
import AVFoundation
@testable import AirCrate

// MPEG-1 Layer III stereo, 256 kbps at 44.1 kHz. Zero side data encodes silence.
private func silentFrame(padded: Bool = false) -> Data {
    Data([0xff, 0xfb, padded ? 0xd2 : 0xd0, 0x00]) + Data(repeating: 0, count: padded ? 832 : 831)
}

@Test func packetBoundaries() throws {
    let packet = silentFrame()
    var parser = MP3()
    #expect(try parser.append(Data([0, 1]) + packet.prefix(6)).isEmpty)
    let frames = try parser.append(packet.dropFirst(6) + silentFrame(padded: true) + packet.prefix(8))
    #expect(frames.map(\.bytes) == [packet, silentFrame(padded: true)])
    #expect(frames.first?.format == MP3.Format(sampleRate: 44100, channels: 2))
    #expect(try parser.append(packet.dropFirst(8)).count == 1)
}

@Test func recordingFiles() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let a = Recording(directory: folder)
    let b = Recording(directory: folder)
    a.label("First")
    b.label("Second")
    let bytes = silentFrame()
    var parser = MP3()
    try a.write(parser.append(bytes + bytes.prefix(4)))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    try a.finish(complete: true)
    try b.finish()
    #expect(try Data(contentsOf: a.url) == bytes)
    #expect(!FileManager.default.fileExists(atPath: b.url.path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["AIRCRATE_LIVE"] == "1"))
@MainActor func liveRadio() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let radio = Radio(directory: folder, history: History(defaults: defaults))
    defer {
        radio.stop()
        try? FileManager.default.removeItem(at: folder)
    }
    let list = try await StationConfig.read().load()
    radio.updateStation(from: list)
    #expect(radio.station == list.first)
    let library = Library(radio: radio)
    library.volume = 0
    library.start()
    #expect(library.enabled && library.current == nil)
    radio.start()
    for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(100))
        if let message = radio.error { throw RadioError(message) }
        if let message = library.monitor.error { throw RadioError(message) }
        if library.position > 0.3 && !library.title.isEmpty && library.levels().contains(where: { $0 > 0 }) { break }
    }
    if radio.captureStatus == .waiting { #expect(radio.recordedBytes == 0) }
    #expect(radio.title != nil)
    #expect((library.monitor.bitrate ?? 0) > 0)
    #expect((library.sampleRate ?? 0) > 0)
    #expect(library.position > 0)
    #expect(!library.title.isEmpty)
    #expect(library.levels().contains(where: { $0 > 0 }))
    library.togglePause()
    try await Task.sleep(for: .milliseconds(350))
    let frozen = library.position
    let name = library.title
    let buffer = library.monitor.buffered
    try await Task.sleep(for: .seconds(2))
    #expect(library.position == frozen && library.title == name)
    #expect(library.monitor.buffered > buffer)
    library.togglePause()
    try await Task.sleep(for: .seconds(1))
    #expect(library.position != frozen)
    #expect(library.mode == .delayed)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
    defer { try? FileManager.default.removeItem(at: url) }
    try Array(repeating: silentFrame(), count: 250).reduce(Data(), +).write(to: url)
    let preview = SavedTrack(url: url, modified: .now)
    library.muted = true
    library.volume = 0.41
    #expect(library.monitor.volume == 0)
    #expect(library.play(preview))
    #expect(library.mode == .preview && library.canResumeStream)
    try await Task.sleep(for: .milliseconds(350))
    let point = library.monitor.elapsed
    let queued = library.monitor.buffered
    library.outputChanged()
    try await Task.sleep(for: .seconds(2))
    #expect(library.position > 1 && library.current == preview)
    #expect(library.muted && radio.active)
    #expect(library.monitor.elapsed == point && library.monitor.buffered > queued)
    #expect(library.play(preview))
    library.togglePause()
    let filePosition = library.position
    library.outputChanged()
    try await Task.sleep(for: .milliseconds(400))
    #expect(library.paused && abs(library.position - filePosition) < 0.05)
    library.resumeStream()
    #expect(library.mode == .delayed && !library.paused)
    #expect(library.position == point)
    try await Task.sleep(for: .milliseconds(600))
    #expect(library.position != point)
    library.togglePause()
    #expect(library.play(preview))
    library.seek(to: library.duration)
    try await Task.sleep(for: .seconds(1))
    #expect(library.current == nil && library.paused)
    #expect(library.play(preview))
    library.live()
    #expect(!library.canResumeStream && library.monitor.buffered == 0)
    #expect(library.mode == .connecting)
    try await Task.sleep(for: .seconds(3))
    #expect(library.mode == .live)
    #expect(library.muted && library.volume == 0.41 && library.monitor.volume == 0)
    library.volume = 0
    library.muted = false
    radio.stop()
    #expect(radio.captureStatus == .disabled)
    #expect(radio.active && !radio.captureEnabled && library.playing)
    radio.start()
    #expect(library.current == nil)
    library.stop()
    #expect(radio.active && radio.captureEnabled)
    #expect(radio.captureStatus == .waiting && radio.recordedBytes == 0)
    radio.stop()
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test @MainActor func interestsPersistWithoutRecentHistory() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("A.mp3")
    try silentFrame().write(to: url)
    let history = History(defaults: defaults)
    let tracks = try SavedTrack.scan(folder, excluding: nil)
    history.refresh(tracks)
    history.heard("A")
    history.toggleInterest("A", .bassline)
    history.toggleInterest("A", .drums)
    history.heard("B")
    history.heard("A")
    let restored = History(defaults: defaults)
    #expect(defaults.object(forKey: "ratings") == nil)
    restored.refresh(tracks)
    #expect(history.recent == ["A", "B"])
    #expect(restored.recent.isEmpty)
    #expect(restored.marks(for: "A") == TrackMarks(stars: 4, interests: [.bassline, .drums]))
    restored.toggleInterest("A", .drums)
    restored.toggleInterest("A", .bassline)
    #expect(restored.marks(for: "A") == TrackMarks())
    #expect(try Data(contentsOf: url) == silentFrame())
}

@Test func silenceAndFallback() {
    var levels = [Double](repeating: -14, count: 1200)
    let fallback = SplitPoint.choose(levels: levels, reported: 400, rate: 50)
    #expect(fallback == 400)
    levels[450] = -90
    levels.replaceSubrange(543...558, with: repeatElement(-60, count: 16))
    #expect((543...558).contains(SplitPoint.choose(levels: levels, reported: 400, rate: 50)))
}

@Test func fadeIntoBeat() {
    var levels = [Double](repeating: -15, count: 1000)
    levels.replaceSubrange(425...440, with: repeatElement(-29, count: 16))
    levels[441] = -6
    let cut = SplitPoint.choose(levels: levels, reported: 400, rate: 50)
    #expect((425...440).contains(cut))
}

@Test @MainActor func splitLongRecordingWithoutLosingPackets() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let bytes = (0..<3500).reduce(into: Data()) { data, index in
        var frame = silentFrame(padded: index % 2 == 0)
        // Distinguish frames using their unused ancillary bytes.
        frame[830] = UInt8(truncatingIfNeeded: index >> 8)
        frame[831] = UInt8(truncatingIfNeeded: index)
        data.append(frame)
    }
    let levels = try SplitPoint.levels(bytes.prefix(83550))
    #expect(levels.count == 100)
    let writer = TrackWriter(directory: folder)
    var completed = [URL]()
    writer.onFinished = { completed.append($0) }
    try writer.metadata("Startup")
    var parser = MP3()
    var total = 0
    var announced = false
    var began = false
    var firstFrame = 0
    for start in stride(from: 0, to: bytes.count, by: 4096) {
        let frames = try parser.append(bytes[start..<min(bytes.count, start + 4096)])
        if !began && total >= 10 * 44100 / 1152 {
            try writer.metadata("First")
            began = true
        }
        if !announced && total >= 79 * 44100 / 1152 {
            try writer.metadata("Second")
            announced = true
        }
        total += frames.count
        if let (title, delay) = try writer.append(frames), title == "First" {
            firstFrame = total - Int((delay * 44100 / 1152).rounded())
            #expect(writer.saved == nil)
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("First.mp3").path))
        }
    }
    let first = try #require(writer.saved)
    #expect(first.lastPathComponent == "First.mp3")
    #expect(completed == [first])
    try writer.finish()
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Startup.mp3").path))
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Second.mp3").path))
    let prefix = try Data(contentsOf: first)
    var verify = MP3()
    let kept = try verify.append(prefix)
    let padding = Int(ceil(3.0 * 44100 / 1152))
    #expect((6.9...7.3).contains(Double(firstFrame * 1152) / 44100))
    let cut = Double((firstFrame + kept.count - padding) * 1152) / 44100
    #expect((78.9...79.3).contains(cut))
    var original = MP3()
    let reference = try original.append(bytes)
    #expect(kept.map(\.bytes) == reference[firstFrame..<(firstFrame + kept.count)].map(\.bytes))
    let decoded = try AVAudioFile(forReading: first)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: 44100))
    try decoded.read(into: pcm)
    #expect(pcm.frameLength > 0)

    // Check both sides of a single cut, including the shared six seconds.
    let pairs = TrackWriter(directory: folder)
    try pairs.metadata("Join")
    _ = try pairs.append(Array(reference.prefix(500)))
    for (name, start) in [("A", 500), ("B", 1100), ("C", 1700)] {
        try pairs.metadata(name)
        _ = try pairs.append(Array(reference[start..<(start + 600)]))
    }
    var shared = MP3()
    let a = try shared.append(Data(contentsOf: folder.appendingPathComponent("A.mp3")))
    let b = try shared.append(Data(contentsOf: folder.appendingPathComponent("B.mp3")))
    #expect(a.count == 600 + 2 * padding)
    #expect(b.count == 600 + 2 * padding)
    #expect(a.suffix(2 * padding).map(\.bytes) == b.prefix(2 * padding).map(\.bytes))
    try pairs.metadata("D")
    _ = try pairs.append(Array(reference[2300..<2400]))
    try pairs.finish()
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("C.mp3").path))

    // Retry an archived track across sessions. A partial repeat must leave
    // both the existing recording and the request intact.
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = folder.appendingPathComponent("Bad take.mp3")
    try prefix.write(to: old, options: .withoutOverwriting)
    let initial = History(defaults: defaults)
    let files = try SavedTrack.scan(folder, excluding: nil)
    initial.refresh(files)
    for tag in [Interest.voice, .melody, .other] { initial.toggleInterest("Bad take", tag) }
    initial.toggleFlag("Bad take")
    let flagged = try Data(contentsOf: old)
    #expect(defaults.object(forKey: "retakes") == nil)
    let history = History(defaults: defaults)
    history.refresh(files)
    let partial = TrackWriter(directory: folder, history: history)
    try partial.metadata("Bad take")
    var replay = MP3()
    let packets = try replay.append(bytes)
    _ = try partial.append(Array(packets.prefix(50)))
    try partial.finish()
    #expect(history.request(for: "Bad take") != nil)
    #expect(try Data(contentsOf: old) == flagged)

    let retry = TrackWriter(directory: folder, history: history)
    try retry.metadata("Lead in")
    _ = try retry.append(Array(packets.prefix(500)))
    try retry.metadata("Bad take")
    _ = try retry.append(Array(packets[500..<1500]))
    #expect(!retry.isRepeat)
    try retry.metadata("Following track")
    _ = try retry.append(Array(packets[1500..<2100]))
    try retry.finish()
    #expect(history.request(for: "Bad take") == nil)
    #expect(try ID3.read(old).marks == TrackMarks(stars: 5, interests: [.voice, .melody, .other]))
    let backups = try FileManager.default.contentsOfDirectory(
        at: folder.appendingPathComponent("Flagged"), includingPropertiesForKeys: nil)
    let backup = try #require(backups.first)
    #expect(try Data(contentsOf: backup) == flagged)
    #expect(try Data(contentsOf: old) != prefix)

    let repeatWriter = TrackWriter(directory: folder)
    repeatWriter.onFinished = { completed.append($0) }
    try repeatWriter.metadata("First")
    #expect(repeatWriter.status == .waiting)
    _ = try repeatWriter.append(Array(packets.prefix(500)))
    try repeatWriter.metadata("Next")
    _ = try repeatWriter.append(Array(packets[500..<1100]))
    #expect(completed == [first])
    #expect(try Data(contentsOf: first) == prefix)

    // Start from an empty archive, then feed the player two finished files.
    let archive = folder.appendingPathComponent("Library")
    let capture = Radio(directory: archive, history: history)
    capture.select(Station(id: "test", name: "Test", url: URL(string: "https://example.org/live")!))
    let library = Library(radio: capture)
    library.volume = 0
    #expect(library.current == nil)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    let one = archive.appendingPathComponent("One.mp3")
    let two = archive.appendingPathComponent("Two.mp3")
    try prefix.write(to: one)
    try ID3.update(one, marks: TrackMarks(stars: 3, flagged: true))
    capture.onFinished?(one)
    #expect(library.current == nil)
    #expect(library.play(try #require(library.tracks.first)))
    #expect(library.duration > 20)
    library.seek(to: 12)
    #expect(abs(library.position - 12) < 0.25)
    library.togglePause()
    library.seek(to: 5)
    #expect(library.paused && abs(library.position - 5) < 0.25)
    library.seek(to: -5)
    #expect(library.position == 0)
    library.seek(to: library.duration + 1)
    #expect(library.position <= library.duration && library.position > library.duration - 1)
    try prefix.write(to: two)
    capture.onFinished?(two)
    #expect(library.paused && library.current?.title == "One")
    let second = try #require(library.tracks.first(where: { $0.title == "Two" }))
    #expect(library.play(second))
    #expect(library.current?.title == "Two")
    library.live()
    #expect(library.current == nil && capture.active)
    library.stop()
    capture.shutdown()
}

@Test func repeatNeverReplacesOriginal() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    var parser = MP3()
    let bytes = silentFrame()
    let frames = try parser.append(bytes)
    func take() throws -> Recording {
        let file = Recording(directory: folder)
        file.label("Artist — Title")
        file.write(frames)
        return file
    }
    let partial = try take()
    try partial.finish()
    #expect(!FileManager.default.fileExists(atPath: partial.url.path))
    let first = try take()
    let concurrent = try take()
    #expect(first.existing == nil)
    try first.finish(complete: true)
    concurrent.write(frames)
    try concurrent.finish(complete: true)
    let repeatTake = try take()
    #expect(repeatTake.existing == first.url)
    repeatTake.write(frames)
    #expect(repeatTake.readTail(from: 0) == bytes + bytes)
    try repeatTake.finish(complete: true)
    #expect(try Data(contentsOf: first.url) == bytes)
    #expect(partial.byteCount == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
}

@Test @MainActor func interestEditsKeepAllTracksInOrder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("Flagged"), withIntermediateDirectories: true)
    for name in ["Artist — One.mp3", "Artist — Two.mp3", "Artist — Bad · partial · Station 2026-12-15T11-00-00Z 12345678.mp3",
                 "Flagged/Hidden.mp3", "Notes.txt", "Active.mp3"] {
        try silentFrame().write(to: folder.appendingPathComponent(name))
    }
    let scan = try SavedTrack.scan(folder, excluding: folder.appendingPathComponent("Active.mp3"))
    #expect(scan.count == 2)
    #expect(!scan.contains(where: { $0.partial }))
    let history = History(defaults: defaults)
    let library = Library(radio: Radio(directory: folder, history: history))
    library.refresh()
    for item in library.tracks { history.heard(item.title) }
    let original = history.recent
    #expect(original.count == 3)
    history.toggleInterest("Artist — Two", .drums)
    #expect(history.recent == original)
    history.toggleInterest("Artist — Two", .drums)
    #expect(history.recent == original)
}

@Test @MainActor func preferencesAcrossRestarts() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = Station(id: "first", name: "First", url: URL(string: "https://example.org/first")!)
    let station = Station(id: "other", name: "Other", url: URL(string: "https://example.org/live")!)
    func reopen() -> Library {
        let radio = Radio(history: History(defaults: defaults))
        radio.updateStation(from: [first, station])
        return Library(radio: radio)
    }
    let initial = reopen()
    #expect(initial.volume == 0.65)
    #expect(!initial.showRemaining)
    #expect(initial.radio.captureEnabled)
    initial.volume = 0
    initial.muted = true
    initial.showRemaining = true
    initial.radio.select(station)
    initial.radio.shutdown()

    let restored = reopen()
    #expect(restored.volume == 0)
    #expect(restored.showRemaining)
    #expect(restored.radio.station == station)
    #expect(restored.radio.active)
    #expect(restored.muted)
    restored.volume = 0.37
    #expect(restored.monitor.volume == 0)
    restored.muted = false
    #expect(restored.monitor.volume == 0.37)
    restored.radio.stop()
    restored.radio.shutdown()

    let stopped = reopen()
    #expect(!stopped.radio.active)
    #expect(stopped.volume == 0.37)
    #expect(stopped.radio.station == station)
    let fresh = Station(id: station.id, name: "Renamed", url: station.url)
    stopped.radio.updateStation(from: [fresh])
    #expect(!stopped.radio.active)
    #expect(stopped.radio.station == fresh)
}

@Test func icyInsidePacket() throws {
    let packet = silentFrame()
    var block = Data("StreamTitle='A - B';".utf8)
    block.append(Data(repeating: 0, count: 32 - block.count))
    var stream = Data()
    let interval = 600
    for chunk in [packet.prefix(interval), packet.dropFirst(interval) + packet.prefix(365), packet.dropFirst(365) + packet.prefix(130)] {
        stream.append(chunk)
        if stream.count == interval { stream.append(0) }
        else { stream.append(2); stream.append(block) }
    }
    for size in [1, 2, 7, 599, 600, 601, 835, stream.count] {
        var parser = ICY(interval: interval)
        var events = [String]()
        for i in stride(from: 0, to: stream.count, by: size) {
            for event in try parser.append(stream[i..<min(stream.count, i + size)]) {
                switch event {
                case .availability: break
                case .frames(let frames):
                    #expect(frames.map(\.bytes) == [packet])
                    events.append("audio")
                case .title(let title): events.append(title)
                }
            }
        }
        #expect(events == ["audio", "A — B", "audio"])
    }
}

@Test func stationConfigFiles() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(throws: RadioError.self) { try StationConfig.read(from: file) }
    for invalid in ["{}", "invalid", #"{"catalogURL":"file:///invalid"}"#,
                    #"{"stations":[{"id":"a","name":"A","url":"http://example.org"}]}"#] {
        try Data(invalid.utf8).write(to: file)
        #expect(throws: RadioError.self) { try StationConfig.read(from: file) }
    }
    let direct = #"{"stations":[{"id":"a","name":"A","url":"https://example.org/live"}]}"#
    try Data(direct.utf8).write(to: file)
    let list = try await StationConfig.read(from: file).load()
    #expect(list.map(\.id) == ["a"])
    try Data(#"{"catalogURL":"https://example.org/channels"}"#.utf8).write(to: file)
    #expect(try StationConfig.read(from: file).catalogURL?.host == "example.org")
}

@Test func catalogChoosesBestMP3() throws {
    let data = Data("""
    {"items":[{"channelId":"a","displayName":"A","streams":[
      {"encoding":"mp3","bitrate":128,"url":"https://example.org/low"},
      {"encoding":"mp3","bitrate":192,"url":"https://example.org/high"},
      {"encoding":"aac","bitrate":256,"url":"https://example.org/aac"}
    ]}]}
    """.utf8)
    let list = try StationConfig.decodeCatalog(data)
    #expect(list.map(\.url.lastPathComponent) == ["high"])
}

@Test @MainActor func cachedStationRequiresConfiguration() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "captureEnabled")
    let old = Station(id: "saved", name: "Saved", url: URL(string: "https://example.org/old")!)
    defaults.set(try JSONEncoder().encode(old), forKey: "selectedStation")
    let radio = Radio(history: History(defaults: defaults))
    radio.monitor(true)
    #expect(radio.station == nil && !radio.active)
    radio.shutdown()
    let fresh = Station(id: old.id, name: "New", url: URL(string: "https://example.org/new")!)
    let other = Station(id: "other", name: "Other", url: URL(string: "https://example.org/other")!)
    radio.updateStation(from: [other, fresh])
    #expect(radio.station == fresh)
    #expect(defaults.data(forKey: "selectedStation") == nil)
    radio.updateStation(from: [other])
    #expect(radio.station == other)
}

@Test @MainActor func tenRecentTracksPerSession() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["Yesterday"], forKey: "recent")
    let history = History(defaults: defaults)
    #expect(history.recent.isEmpty)
    history.heard("Live")
    #expect(history.recent == ["Live"])
    for index in 1...11 { history.heard("Track \(index)") }
    history.heard("Track 4")
    #expect(history.recent.count == 10)
    #expect(history.recent.first == "Track 4")
    #expect(history.recent.last == "Track 2")
    #expect(defaults.object(forKey: "recent") == nil)
    #expect(History(defaults: defaults).recent.isEmpty)
}

@Test func id3RoundTrip() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
    defer { try? FileManager.default.removeItem(at: url) }
    // Include a title frame belonging to another tag editor.
    let title = Data("TIT2".utf8) + Data([0,0,0,5,0,0,0]) + Data("Test".utf8)
    let original = Data([73,68,51,4,0,0,0,0,0,15]) + title + silentFrame()
    try original.write(to: url)
    for stars in 0...5 {
        for flagged in [true, false] {
            let value = TrackMarks(stars: stars, flagged: flagged)
            try ID3.update(url, marks: value)
            let bytes = try Data(contentsOf: url)
            #expect(try ID3.read(url).marks == value)
            #expect(bytes.range(of: title) != nil)
            #expect(try bytes.dropFirst(ID3.audioOffset(bytes)) == silentFrame())
        }
    }
    try ID3.update(url, marks: TrackMarks())
    #expect(try Data(contentsOf: url) == original)
    let broken = Data([73,68,51,4,0,0,127,127,127,127]) + silentFrame()
    try broken.write(to: url)
    #expect(throws: RadioError.self) { try ID3.update(url, marks: TrackMarks(stars: 2)) }
    #expect(try Data(contentsOf: url) == broken)
}

@Test @MainActor func marksDuringCaptureAndMigration() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    let history = History(defaults: defaults)
    let writer = TrackWriter(directory: folder, history: history)
    var parser = MP3()
    let frames = Array(repeating: try #require(parser.append(silentFrame()).first), count: 500)
    try writer.metadata("Join")
    _ = try writer.append(frames)
    #expect(writer.status == .waiting)
    #expect(writer.byteCount == 0)
    #expect(writer.leadInCount == 2 * Int(ceil(3.0 * 44100 / 1152)))
    try writer.metadata("Song")
    #expect(writer.status == .splitting)
    _ = try writer.append(frames)
    #expect(writer.status == .recording)
    history.toggleInterest("Song", .voice)
    history.toggleFlag("Song")
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(defaults.object(forKey: "ratings") == nil)
    #expect(defaults.object(forKey: "retakes") == nil)
    try writer.metadata("Next")
    _ = try writer.append(frames)
    let url = try #require(writer.saved)
    #expect(try ID3.read(url).marks == TrackMarks(stars: 3, flagged: true, interests: [.voice]))
    let old = folder.appendingPathComponent("Old.mp3")
    try silentFrame().write(to: old)
    defaults.set(["Old": 4], forKey: "ratings")
    defaults.set(["Old": UUID().uuidString], forKey: "retakes")
    let restored = History(defaults: defaults)
    restored.refresh(try SavedTrack.scan(folder, excluding: nil))
    #expect(try ID3.read(old).marks == TrackMarks(stars: 4, flagged: true))
    #expect(defaults.object(forKey: "ratings") == nil)
    #expect(defaults.object(forKey: "retakes") == nil)
}

@Test @MainActor func startupBurstDoesNotStartRecording() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try silentFrame().write(to: folder.appendingPathComponent("Repeat.mp3"))
    let radio = Radio(directory: folder, history: History(defaults: defaults))
    var finished = [String]()
    radio.onFinished = { finished.append($0.lastPathComponent) }
    let start = ContinuousClock.now
    var parser = MP3()
    let audio = Array(repeating: try #require(parser.append(silentFrame()).first), count: 500)
    try radio.receive(.availability(true), now: start)
    try radio.receive(.title("Previous"), now: start)
    try radio.receive(.frames(audio), now: start)
    try radio.receive(.title("Joined"), now: start + .milliseconds(50))
    try radio.receive(.frames(audio), now: start + .milliseconds(100))
    try radio.receive(.frames(audio), now: start + .seconds(2))
    #expect(radio.captureStatus == .waiting)
    #expect(radio.history.recent == ["Joined"])
    radio.history.refresh(try SavedTrack.scan(folder, excluding: nil))
    #expect(radio.controls(for: "Joined") == .none)
    #expect(radio.controls(for: "Repeat") == .saved)
    #expect(radio.recordedBytes == 0)
    try radio.receive(.title("First full"), now: start + .seconds(3))
    try radio.receive(.frames(audio), now: start + .seconds(4))
    #expect(radio.captureStatus == .recording)
    #expect(radio.controls(for: "First full") == .recording)
    #expect(radio.controls(for: "Joined") == .none)
    #expect(finished.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Joined.mp3").path))
    try radio.receive(.title("Repeat"), now: start + .seconds(5))
    #expect(radio.controls(for: "First full") == .recording)
    try radio.receive(.frames(audio), now: start + .seconds(6))
    #expect(radio.controls(for: "First full") == .saved)
    #expect(radio.captureStatus == .saved)
    #expect(finished == ["First full.mp3"])
    try radio.receive(.title("Interrupted"), now: start + .seconds(7))
    try radio.receive(.frames(audio), now: start + .seconds(8))
    #expect(radio.controls(for: "Interrupted") == .recording)
    radio.stop()
    #expect(radio.controls(for: "Interrupted") == .none)
    #expect(radio.controls(for: "First full") == .saved)
    let bytes = try Data(contentsOf: folder.appendingPathComponent("First full.mp3"))
    let pad = Int(ceil(3.0 * 44100 / 1152))
    #expect(try parser.append(bytes).count == 500 + 2 * pad)
}

@Test @MainActor func playerWindowPreferences() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let player = PlayerWindow(defaults: defaults)
    #expect(player.drawerOpen && player.selectedTab == .recent)
    #expect(!player.pinned)
    player.selectedTab = .stations
    player.toggleDrawer()
    player.pinned = true

    let restored = PlayerWindow(defaults: defaults)
    #expect(!restored.drawerOpen)
    #expect(restored.selectedTab == .stations)
    #expect(restored.pinned)
    restored.toggleDrawer()
    #expect(restored.selectedTab == .stations)
    #expect(PlayerWindow(defaults: defaults).drawerOpen)
}

@Test @MainActor func playbackUnderrunDiscardsTakeAndRecovers() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    let radio = Radio(directory: folder, history: History(defaults: defaults))
    let library = Library(radio: radio)
    var parser = MP3()
    let audio = Array(repeating: try #require(parser.append(silentFrame()).first), count: 500)
    let now = ContinuousClock.now
    try radio.receive(.availability(true), now: now - .seconds(2))
    try radio.receive(.title("Joined"), now: now)
    try radio.receive(.frames(audio), now: now)
    try radio.receive(.title("Interrupted"), now: now)
    try radio.receive(.frames(audio), now: now)
    #expect(radio.captureStatus == .recording)
    library.monitor.onUnderrun?()
    #expect(radio.captureEnabled && radio.captureStatus == .waiting)
    #expect(radio.recordedBytes == 0)
    #expect(radio.controls(for: "Interrupted") == .none)
    #expect(!FileManager.default.fileExists(atPath: folder.path))

    let resumed = ContinuousClock.now + .seconds(2)
    try radio.receive(.frames(audio), now: resumed)
    try radio.receive(.title("Clean"), now: resumed)
    try radio.receive(.frames(audio), now: resumed)
    #expect(radio.captureStatus == .recording)
    try radio.receive(.title("Next"), now: resumed + .seconds(1))
    try radio.receive(.frames(audio), now: resumed + .seconds(1))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Clean.mp3"])
}

@Test @MainActor func stallDuringSplitPreservesFlaggedFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("Original.mp3")
    try silentFrame().write(to: file)
    let history = History(defaults: defaults)
    history.refresh(try SavedTrack.scan(folder, excluding: nil))
    history.toggleFlag("Original")
    let original = try Data(contentsOf: file)
    let radio = Radio(directory: folder, history: history)
    var parser = MP3()
    let audio = Array(repeating: try #require(parser.append(silentFrame()).first), count: 500)
    let now = ContinuousClock.now
    try radio.receive(.availability(true), now: now - .seconds(2))
    try radio.receive(.title("Joined"), now: now)
    try radio.receive(.frames(audio), now: now)
    try radio.receive(.title("Original"), now: now)
    try radio.receive(.frames(audio), now: now + .seconds(1))
    #expect(radio.captureStatus == .recording)
    try radio.receive(.title("Next"), now: now + .seconds(2))
    #expect(radio.captureStatus == .splitting)
    // The first batch after the stall would otherwise publish the replacement.
    try radio.receive(.frames(audio), now: now + .seconds(4))
    #expect(radio.captureStatus == .waiting && radio.recordedBytes == 0)
    #expect(try Data(contentsOf: file) == original)
    #expect(history.request(for: "Original") != nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Original.mp3"])
}

@Test @MainActor func outputSwitchPreservesStream() async throws {
    var parser = MP3()
    let audio = Array(repeating: try #require(parser.append(silentFrame()).first), count: 250)
    var latest: AudioOutput?
    var attempts = 0
    var underruns = 0
    let monitor = Monitor { format, volume, changed in
        attempts += 1
        if attempts == 2 { throw RadioError("Output temporarily unavailable") }
        let output = try AudioOutput(format: format, volume: volume, changed: changed)
        latest = output
        return output
    }
    defer { monitor.reset() }
    monitor.volume = 0
    monitor.onUnderrun = { underruns += 1 }
    monitor.togglePause()
    monitor.append(audio, title: "First")
    monitor.togglePause()
    let original = try #require(latest)
    try await Task.sleep(for: .milliseconds(500))
    let point = monitor.elapsed
    let buffered = monitor.buffered
    #expect(point > 0 && monitor.title == "First")
    original.engine.stop()
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: original.engine)
    try await Task.sleep(for: .milliseconds(400))
    #expect(monitor.error != nil && monitor.elapsed == point)
    #expect(monitor.buffered == buffered)
    monitor.append(audio, title: "Next")
    #expect(monitor.buffered > buffered)
    for _ in 0..<40 where monitor.elapsed == point {
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(monitor.elapsed > point && monitor.title == "First")
    #expect(monitor.error == nil && latest !== original)
    #expect(latest?.node.volume == 0)
    #expect(monitor.delayed && underruns == 0)

    monitor.togglePause()
    monitor.outputChanged()
    monitor.outputChanged()
    let frozen = monitor.elapsed
    let remaining = monitor.buffered
    try await Task.sleep(for: .milliseconds(400))
    #expect(monitor.paused && monitor.elapsed == frozen && monitor.buffered == remaining)
    monitor.togglePause()
    try await Task.sleep(for: .milliseconds(500))
    #expect(monitor.elapsed > frozen && monitor.delayed)
    #expect(underruns == 0)
    monitor.outputChanged()
    monitor.reset()
    try await Task.sleep(for: .milliseconds(300))
    #expect(!monitor.playing && monitor.buffered == 0 && latest?.engine.isRunning == false)
}

@Test func interestRatingScale() throws {
    var marks = TrackMarks(stars: 2)
    for (index, tag) in Interest.allCases.enumerated() {
        marks.toggle(tag)
        #expect(marks.stars == [3, 4, 5, 5, 5][index])
        let header = try ID3().header(for: marks)
        #expect(try ID3(file: header + silentFrame()).marks == marks)
    }
    for (index, tag) in Interest.allCases.enumerated() {
        marks.toggle(tag)
        #expect(marks.stars == [5, 5, 4, 3, 0][index])
    }
}

@Test @MainActor func trashSurvivesRestartAndSkipsRepeats() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let fm = FileManager.default
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: folder)
    }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("Artist - Song.mp3")
    let kept = folder.appendingPathComponent("Keep.mp3")
    let moved = folder.appendingPathComponent("Trash.test")
    try silentFrame().write(to: url)
    try silentFrame().write(to: kept)
    try ID3.update(url, marks: TrackMarks(stars: 2, flagged: true))
    let title = "Artist — Song"
    let original = History(defaults: defaults)
    original.refresh(try SavedTrack.scan(folder, excluding: nil))
    original.toggleTrash(title)
    #expect(original.request(for: title) == nil)
    #expect(!TrackTrash.contains(url))
    #expect(try ID3.read(url).marks == TrackMarks(stars: 2, flagged: true, trashed: true))

    let history = History(defaults: defaults)
    let library = Library(radio: Radio(directory: folder, history: history))
    library.refresh()
    #expect(library.trashTracks.map(\.title) == [title])
    let confirmed = library.trashTracks
    history.toggleTrash(title)
    #expect(history.request(for: title) != nil)
    try library.emptyTrash(confirmed) { _ in Issue.record("Restored file was trashed") }
    #expect(fm.fileExists(atPath: url.path))
    history.toggleTrash(title)
    #expect(throws: RadioError.self) {
        try library.emptyTrash(library.trashTracks) { _ in throw RadioError("Mock Trash unavailable") }
    }
    #expect(!TrackTrash.contains(url))
    #expect(library.trashTracks.count == 1)
    let inProgress = Recording(directory: folder)
    inProgress.label(title, retake: true)
    var parser = MP3()
    let audio = Array(repeating: try #require(parser.append(silentFrame()).first), count: 500)
    inProgress.write(audio)
    try library.emptyTrash(library.trashTracks) { try fm.moveItem(at: $0, to: moved) }
    try inProgress.finish(complete: true, retake: true)
    #expect(try ID3.read(moved).marks.trashed)
    #expect(TrackTrash.contains(url))
    #expect(library.trashTracks.isEmpty && !history.hasRecording(title))
    #expect(try Data(contentsOf: kept) == silentFrame())
    let writer = TrackWriter(directory: folder)
    try writer.metadata("Joined")
    _ = try writer.append(audio)
    try writer.metadata(title)
    _ = try writer.append(audio)
    #expect(writer.status == .skipped && writer.recordingTitle == nil)
    try writer.metadata("Next")
    _ = try writer.append(audio)
    #expect(writer.saved == nil && writer.status == .recording)
    try writer.metadata("Last")
    _ = try writer.append(audio)
    #expect(writer.saved?.lastPathComponent == "Next.mp3")
    #expect(!fm.fileExists(atPath: url.path) && !fm.fileExists(atPath: inProgress.url.path))

    try fm.moveItem(at: moved, to: url)
    library.refresh()
    history.toggleTrash(title)
    #expect(history.request(for: title) != nil)
    let recovered = Recording(directory: folder)
    recovered.label(title, retake: true)
    recovered.write(audio)
    try recovered.finish(complete: true, retake: true)
    #expect(fm.fileExists(atPath: recovered.url.path))
    #expect(!fm.fileExists(atPath: url.path))
}
