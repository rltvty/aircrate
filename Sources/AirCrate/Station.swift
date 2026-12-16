import Foundation

struct Station: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let url: URL

    var usable: Bool {
        !id.isEmpty && !name.isEmpty && url.scheme?.lowercased() == "https" && url.host != nil
    }
}

struct StationConfig: Decodable {
    let catalogURL: URL?
    let stations: [Station]?

    static let file = URL.musicDirectory.appending(path: "AirCrate/config.json")

    static func read(from file: URL = file) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw RadioError("Add stations to ~/Music/AirCrate/config.json and relaunch.")
        }
        let data = try Data(contentsOf: file)
        guard let config = try? JSONDecoder().decode(Self.self, from: data),
              config.catalogURL != nil || config.stations?.isEmpty == false,
              config.stations?.allSatisfy(\.usable) != false,
              config.catalogURL.map({ $0.scheme == "https" && $0.host != nil }) != false else {
            throw RadioError("Check ~/Music/AirCrate/config.json and use HTTPS URLs.")
        }
        return config
    }

    var localStations: [Station] { unique(stations ?? []) }

    private func unique(_ list: [Station]) -> [Station] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.id).inserted }
    }

    func load() async throws -> [Station] {
        var list = stations ?? []
        if let catalogURL {
            let request = URLRequest(url: catalogURL, timeoutInterval: 10)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw RadioError("Station catalog unavailable.")
            }
            let remote = try Self.decodeCatalog(data)
            guard !remote.isEmpty else { throw RadioError("No HTTPS MP3 stations in catalog.") }
            list += remote
        }
        guard !list.isEmpty else { throw RadioError("No HTTPS MP3 stations found.") }
        // Explicit entries take priority over catalog entries with the same ID.
        return unique(list)
    }

    static func decodeCatalog(_ data: Data) throws -> [Station] {
        struct Catalog: Decodable {
            struct Channel: Decodable {
                struct Stream: Decodable {
                    let encoding: String
                    let bitrate: Int
                    let url: URL
                }
                let channelId: String
                let displayName: String
                let streams: [Stream]
            }
            let items: [Channel]
        }
        return try JSONDecoder().decode(Catalog.self, from: data).items.compactMap { channel in
            guard let stream = channel.streams.filter({ $0.encoding.lowercased() == "mp3" && $0.url.scheme == "https" })
                .max(by: { $0.bitrate < $1.bitrate }) else { return nil }
            let station = Station(id: channel.channelId, name: channel.displayName, url: stream.url)
            return station.usable ? station : nil
        }
    }
}
