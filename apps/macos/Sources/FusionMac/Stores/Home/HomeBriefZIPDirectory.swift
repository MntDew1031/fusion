import CryptoKit
import Foundation

enum HomeBriefZIPListState: Equatable {
    case idle, loading, ready, unavailable
}

struct HomeBriefZIPDirectory: Sendable {
    enum Lookup: Equatable {
        case invalid, unknown, match(latitudeE2: Int, longitudeE2: Int)
    }

    private struct Record: Decodable, Sendable {
        let zip: String
        let latitudeE2: Int
        let longitudeE2: Int
    }

    private struct File: Decodable {
        let version: Int
        let edition: String
        let records: [Record]
    }

    // U.S. Census Bureau 2025 ZCTA Gazetteer, using the reviewed Fusion Web
    // directory from 820fdf030a4f. A different edition requires a new byte pin.
    private static let byteCount = 1_865_172
    private static let fileDigest = "67d215dfd1afc7b65a6c38b5e54d05bbc20b1c582e6d86983d6332f7bb545b74"
    private let records: [Record]

    static func loadBundled() -> Self? {
        #if FUSION_RELEASE_BUILD
        let bundle = Bundle.main
        #else
        let bundle = Bundle.module
        #endif
        guard let url = bundle.url(forResource: "morning-brief-places", withExtension: "json"),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: byteCount + 1) else { return nil }
        return Self(data: data)
    }

    init?(data: Data) {
        guard data.count == Self.byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == Self.fileDigest,
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == 1, file.edition == "2025", file.records.count == 33_791 else { return nil }
        // The byte pin covers the generator's sorted, unique record layout.
        records = file.records
    }

    static func isZIP(_ value: String) -> Bool {
        value.utf8.count == 5 && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    func lookup(_ input: String) -> Lookup {
        let zip = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isZIP(zip) else { return .invalid }
        var lower = 0
        var upper = records.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let record = records[middle]
            if record.zip == zip {
                return .match(latitudeE2: record.latitudeE2, longitudeE2: record.longitudeE2)
            }
            if record.zip < zip {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return .unknown
    }
}
