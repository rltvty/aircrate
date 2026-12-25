import Foundation

/// A marker only exists after a confirmed removal. Keep the same filename
/// stem as the MP3 so legacy filenames and shortened titles still match.
enum TrackTrash {
    static func marker(for audio: URL) -> URL {
        audio.deletingLastPathComponent().appendingPathComponent("Skipped", isDirectory: true)
            .appendingPathComponent(audio.deletingPathExtension().lastPathComponent + ".skip")
    }

    static func contains(_ audio: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(for: audio).path)
    }

    static func move(_ audio: URL, using trash: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let info = try audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              audio.pathExtension.lowercased() == "mp3", try ID3.read(audio).marks.trashed else {
            throw RadioError("Track changed. Review Trash again.")
        }
        let marker = marker(for: audio)
        let folder = marker.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw RadioError("Skipped must be a folder inside AirCrate.")
        }
        // Never lose the audio if the marker cannot be created.
        let created = !contains(audio)
        if created { try Data().write(to: marker, options: .withoutOverwriting) }
        do { try trash(audio) }
        catch {
            if created { try manager.removeItem(at: marker) }
            throw error
        }
    }
}

extension Library {
    var trashTracks: [SavedTrack] {
        tracks.filter { radio.history.isTrashed($0) }
    }

    func emptyTrash(_ confirmed: [SavedTrack], using trash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws {
        defer { refresh() }
        let eligible = Set(trashTracks.map(\.url))
        for item in confirmed where eligible.contains(item.url) {
            try TrackTrash.move(item.url, using: trash)
            if current?.url == item.url { resumeStream() }
        }
    }
}
