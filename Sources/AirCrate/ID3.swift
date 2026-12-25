import Foundation

enum Interest: String, CaseIterable {
    case voice, bassline, drums, melody, other
}

struct TrackMarks: Equatable {
    var stars = 0
    var flagged = false
    var interests: Set<Interest> = []
    var trashed = false

    mutating func toggle(_ interest: Interest) {
        if !interests.insert(interest).inserted { interests.remove(interest) }
        // Keep legacy ratings intact until the first interest edit.
        stars = interests.isEmpty ? 0 : min(5, interests.count + 1)
    }
}

/// AirCrate owns one popularimeter and its own user text fields. Retain other
/// frames verbatim, including other players' ratings and embedded artwork.
struct ID3 {
    private static let owner = Data("ratings@aircrate.local\0".utf8)
    private static let flagKey = Data("AIRCRATE_RETAKE\0".utf8)
    private static let trashKey = Data("AIRCRATE_TRASH\0".utf8)
    private static let interestKeys = Interest.allCases.map { ($0, Data("AIRCRATE_\($0.rawValue.uppercased())\0".utf8)) }
    private static let scale: [UInt8] = [0, 1, 64, 128, 196, 255]
    private static let invalid = RadioError("Invalid or unsupported ID3 tag. Recording unchanged.")
    private var version: UInt8 = 4
    private var other = Data()
    private var counter = Data()
    private(set) var marks = TrackMarks()
    private(set) var audioStart = 0

    init() {}

    private static func number(_ bytes: Data, bits: Int) throws -> Int {
        try bytes.reduce(0) { result, byte in
            guard Int(byte) < (1 << bits) else { throw invalid }
            return (result << bits) | Int(byte)
        }
    }

    private static func size(_ value: Int, bits: Int) -> Data {
        Data([3, 2, 1, 0].map { UInt8((value >> ($0 * bits)) & ((1 << bits) - 1)) })
    }

    static func audioOffset(_ file: Data) throws -> Int {
        guard file.starts(with: "ID3".utf8) else { return 0 }
        guard file.count >= 10 else { throw invalid }
        let size = try number(file[6..<10], bits: 7)
        let end = 10 + size + (file[3] == 4 && file[5] & 0x10 != 0 ? 10 : 0)
        guard end <= file.count else { throw invalid }
        return end
    }

    init(file: Data) throws {
        audioStart = try Self.audioOffset(file)
        guard audioStart > 0 else { return }
        // Do not rewrite extended, unsynchronised or encrypted tags.
        version = file[3]
        guard (version == 3 || version == 4), file[4] == 0, file[5] == 0 else { throw Self.invalid }
        var i = 10
        while i < audioStart {
            if file[i] == 0 {
                guard file[i..<audioStart].allSatisfy({ $0 == 0 }) else { throw Self.invalid }
                break
            }
            guard i + 10 <= audioStart else { throw Self.invalid }
            let name = String(decoding: file[i..<i+4], as: UTF8.self)
            let size = try Self.number(file[i+4..<i+8], bits: version == 4 ? 7 : 8)
            let end = i + 10 + size
            guard size > 0, end <= audioStart else { throw Self.invalid }
            let payload = file[i+10..<end]
            if name == "POPM", payload.starts(with: Self.owner) {
                guard file[i+8] == 0, file[i+9] == 0,
                      let value = payload.dropFirst(Self.owner.count).first else { throw Self.invalid }
                marks.stars = Self.scale.firstIndex(of: value) ?? min(5, 1 + Int(value) / 51)
                counter = Data(payload.dropFirst(Self.owner.count + 1))
            } else if name == "TXXX", [0, 3].contains(payload.first!),
                      let separator = payload.dropFirst().firstIndex(of: 0) {
                let key = Data(payload[(payload.startIndex + 1)...separator])
                let value = payload.suffix(from: separator + 1).first == 49
                if key == Self.flagKey {
                    marks.flagged = value
                } else if key == Self.trashKey {
                    marks.trashed = value
                } else if let (interest, _) = Self.interestKeys.first(where: { $0.1 == key }) {
                    if value { marks.interests.insert(interest) }
                } else {
                    other.append(file[i..<end])
                    i = end
                    continue
                }
                guard file[i+8] == 0, file[i+9] == 0 else { throw Self.invalid }
            } else {
                other.append(file[i..<end])
            }
            i = end
        }
    }

    func header(for marks: TrackMarks) throws -> Data {
        var frames = other
        func add(_ id: String, _ payload: Data) {
            frames.append(contentsOf: id.utf8)
            frames.append(Self.size(payload.count, bits: version == 4 ? 7 : 8))
            frames.append(contentsOf: [0, 0])
            frames.append(payload)
        }
        guard Self.scale.indices.contains(marks.stars) else { throw Self.invalid }
        if marks.stars != 0 || !counter.isEmpty {
            add("POPM", Self.owner + Data([Self.scale[marks.stars]]) + counter)
        }
        func mark(_ key: Data) { add("TXXX", Data([0]) + key + Data("1".utf8)) }
        if marks.flagged { mark(Self.flagKey) }
        if marks.trashed { mark(Self.trashKey) }
        for (interest, key) in Self.interestKeys where marks.interests.contains(interest) { mark(key) }
        guard !frames.isEmpty else { return Data() }
        guard frames.count < 1 << 28 else { throw Self.invalid }
        return Data([73, 68, 51, version, 0, 0]) + Self.size(frames.count, bits: 7) + frames
    }

    static func read(_ url: URL) throws -> ID3 {
        try ID3(file: Data(contentsOf: url, options: .alwaysMapped))
    }

    static func update(_ url: URL, marks: TrackMarks) throws {
        let file = try Data(contentsOf: url, options: .alwaysMapped)
        let tag = try ID3(file: file)
        guard tag.marks != marks else { return }
        guard file.count >= tag.audioStart + 4, file[tag.audioStart] == 0xff,
              file[tag.audioStart + 1] & 0xfe == 0xfa else {
            throw RadioError("Missing MP3 audio. Recording unchanged.")
        }
        var result = try tag.header(for: marks)
        result.append(file.dropFirst(tag.audioStart))
        try result.write(to: url, options: .atomic)
    }
}
