import Foundation
import Observation

@Observable @MainActor
final class History {
    private static let recentLimit = 10
    let defaults: UserDefaults
    private(set) var recent: [String] = []
    private var flags: [String: String] = [:]
    private var values: [String: TrackMarks] = [:]
    private var files: [String: URL] = [:]
    private(set) var tagError: String?

    init(defaults: UserDefaults = UserDefaults(suiteName: "com.rltvty.AirCrate") ?? .standard) {
        self.defaults = defaults
        defaults.removeObject(forKey: "recent")
        flags = defaults.dictionary(forKey: "retakes") as? [String: String] ?? [:]
        let ratings = defaults.dictionary(forKey: "ratings") as? [String: Int] ?? [:]
        values = ratings.mapValues { TrackMarks(stars: $0) }
        for title in flags.keys { values[title, default: TrackMarks()].flagged = true }
    }

    func heard(_ track: String) {
        guard !track.isEmpty, recent.first != track else { return }
        recent.removeAll { $0 == track }
        recent.insert(track, at: 0)
        recent = Array(recent.prefix(Self.recentLimit))
    }

    func hasRecording(_ track: String) -> Bool { files[track] != nil }
    func isTrashed(_ item: SavedTrack) -> Bool {
        files[item.title] == item.url && marks(for: item.title).trashed
    }

    func request(for track: String) -> String? { marks(for: track).trashed ? nil : flags[track] }

    func marks(for track: String) -> TrackMarks {
        values[track] ?? TrackMarks()
    }

    private func cache(_ marks: TrackMarks, for track: String) {
        values[track] = marks == TrackMarks() ? nil : marks
        // The token distinguishes cancellation and re-flagging during a take.
        if !marks.flagged || marks.trashed { flags[track] = nil }
        else if flags[track] == nil { flags[track] = UUID().uuidString }
    }

    /// Retire old preferences only once their corresponding tags are safe.
    private func retirePreferences(for track: String) {
        for key in ["ratings", "retakes"] {
            guard var old = defaults.dictionary(forKey: key), old.removeValue(forKey: track) != nil else { continue }
            if old.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(old, forKey: key) }
        }
    }

    func refresh(_ tracks: [SavedTrack]) {
        let previous = files
        files = Dictionary(tracks.map { ($0.title, $0.url) }, uniquingKeysWith: { first, _ in first })
        for title in previous.keys where files[title] == nil { cache(TrackMarks(), for: title) }
        let oldRatings = defaults.dictionary(forKey: "ratings") as? [String: Int] ?? [:]
        let oldFlags = defaults.dictionary(forKey: "retakes") as? [String: String] ?? [:]
        tagError = nil
        for (title, url) in files {
            do {
                var value = try ID3.read(url).marks
                if oldRatings[title] != nil || oldFlags[title] != nil {
                    if value.stars == 0 { value.stars = oldRatings[title] ?? 0 }
                    value.flagged = value.flagged || oldFlags[title] != nil
                    try ID3.update(url, marks: value)
                    retirePreferences(for: title)
                }
                cache(value, for: title)
            } catch { tagError = error.localizedDescription }
        }
    }

    func published(_ url: URL, title: String, marks: TrackMarks) {
        files[title] = url
        cache(marks, for: title)
        retirePreferences(for: title)
    }

    private func apply(_ value: TrackMarks, to track: String) {
        do {
            if let url = files[track] { try ID3.update(url, marks: value) }
            // Before the first completed recording these choices live in RAM.
            cache(value, for: track)
            retirePreferences(for: track)
            tagError = nil
        } catch { tagError = error.localizedDescription }
    }

    func toggleInterest(_ track: String, _ interest: Interest) {
        var value = marks(for: track)
        guard !track.isEmpty, !value.trashed else { return }
        value.toggle(interest)
        apply(value, to: track)
    }

    func toggleTrash(_ track: String) {
        guard !track.isEmpty else { return }
        var value = marks(for: track)
        value.trashed.toggle()
        apply(value, to: track)
    }

    func toggleFlag(_ track: String) {
        guard !track.isEmpty else { return }
        var value = marks(for: track)
        value.flagged.toggle()
        apply(value, to: track)
    }
}
