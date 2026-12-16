import Foundation

/// ICY blocks can land inside an MP3 packet. Keep the MP3 parser alive
/// across blocks and deliver a title before the packet containing its marker.
struct ICY {
    // The station sends a backlog at connection time, sometimes spanning titles.
    static let startupWindow: Duration = .seconds(1)

    enum Event {
        case availability(Bool)
        case frames([MP3.Frame])
        case title(String)
    }

    private let interval: Int?
    private var remaining: Int
    private var metadata = Data()
    private var length: Int?
    private var parser = MP3()
    private var last: String?

    init(interval: Int?) {
        self.interval = interval
        remaining = interval ?? Int.max
    }

    mutating func append(_ bytes: Data) throws -> [Event] {
        var input = bytes[...]
        var result = [Event]()
        while !input.isEmpty {
            if remaining > 0 {
                let count = min(input.count, remaining)
                let frames = try parser.append(input.prefix(count))
                if !frames.isEmpty { result.append(.frames(frames)) }
                remaining -= count
                input = input.dropFirst(count)
                continue
            }
            if length == nil { length = Int(input.removeFirst()) * 16 }
            guard let length, let interval, interval > 0 else { throw RadioError("Invalid ICY interval.") }
            let count = min(input.count, length - metadata.count)
            metadata.append(input.prefix(count))
            input = input.dropFirst(count)
            guard metadata.count == length else { continue }
            if let title = Self.title(metadata), title != last {
                result.append(.title(title))
                last = title
            }
            metadata.removeAll(keepingCapacity: true)
            self.length = nil
            remaining = interval
        }
        return result
    }

    private static func title(_ data: Data) -> String? {
        let bytes = data.prefix { $0 != 0 }
        guard let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1),
              let start = text.range(of: "StreamTitle='", options: .caseInsensitive)?.upperBound,
              let end = text[start...].range(of: "';")?.lowerBound else { return nil }
        var name = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        if let dash = name.range(of: " - ") { name.replaceSubrange(dash, with: " — ") }
        return name.isEmpty ? nil : name
    }
}

extension Station {
    func stream(receive: @MainActor @Sendable (ICY.Event) throws -> Void) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw RadioError("The station rejected the stream request.")
        }
        let header = http.value(forHTTPHeaderField: "icy-metaint")
        let interval = header.flatMap(Int.init)
        if header != nil && (interval ?? 0) <= 0 { throw RadioError("Invalid ICY interval.") }
        try await receive(.availability(interval != nil))
        var parser = ICY(interval: interval)
        var data = Data()
        var skipped = 0
        for try await byte in bytes {
            data.append(byte)
            guard data.count == 4096 else { continue }
            try Task.checkCancellation()
            skipped += 1
            for event in try parser.append(data) {
                if case .frames = event { skipped = 0 }
                try await receive(event)
            }
            guard skipped < 8 else { throw RadioError("No MP3 frames received.") }
            data.removeAll(keepingCapacity: true)
        }
        throw RadioError("The station disconnected.")
    }
}
