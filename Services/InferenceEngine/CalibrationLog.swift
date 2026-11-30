import Foundation

/// Records estimated vs. measured peak memory for each run, so estimates can be
/// calibrated (spec §3.3). Stays on this Mac; nothing is uploaded.
nonisolated enum CalibrationLog {
    struct Entry: Codable, Equatable {
        var date: Date
        var architecture: String
        var modelName: String
        var width: Int
        var height: Int
        var batchSize: Int
        var steps: Int
        var estimatedBytes: UInt64
        var measuredPeakBytes: UInt64
        var chip: String
        /// Audio runs only.
        var durationSeconds: Double? = nil
        /// Video runs only.
        var frames: Int? = nil
        var ratio: Double { estimatedBytes > 0 ? Double(measuredPeakBytes) / Double(estimatedBytes) : 0 }
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ModelForge/Logs/memory-calibration.jsonl")
    }

    static func append(_ entry: Entry, to url: URL = defaultURL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }

    static func read(from url: URL = defaultURL) -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
    }
}
