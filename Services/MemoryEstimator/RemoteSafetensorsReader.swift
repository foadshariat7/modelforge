import Foundation

/// Reads a safetensors header: with HTTP range requests for remote files, or
/// directly from disk for `file://` URLs (local imports).
///
/// Usually one request: the first 128 KiB contains the length prefix and, for
/// most files, the entire header. Larger headers (big sharded transformers)
/// need one more request for exactly the remaining bytes. Either way the
/// transfer is a few hundred KB at most, never the weights.
nonisolated struct RemoteSafetensorsReader: Sendable {
    let http: HTTPClient
    /// Covers most headers in one request (SDXL's UNet is ~220 KB, so it needs two).
    var initialChunk = 128 * 1024

    func readHeader(at url: URL, headers: [String: String] = [:]) async throws -> SafetensorsHeader {
        if url.isFileURL { return try Self.readLocalHeader(at: url) }
        let (first, finalURL) = try await fetch(url, range: 0...UInt64(initialChunk - 1), headers: headers)
        let length = try SafetensorsHeader.headerLength(from: first)
        let total = 8 + length

        var data = first
        if UInt64(data.count) < total {
            // Hub file URLs redirect to a signed CDN URL; go there directly for the
            // remainder to skip a round trip. Signed URLs need no auth header.
            let cdn = finalURL.flatMap { $0.host != url.host ? $0 : nil }
            let (more, _) = try await fetch(cdn ?? url, range: UInt64(data.count)...(total - 1),
                                            headers: cdn == nil ? headers : [:])
            data.append(more)
        }
        guard UInt64(data.count) >= total else { throw SafetensorsHeader.ParseError.tooShort }
        return try SafetensorsHeader(fileData: data)
    }

    static func readLocalHeader(at url: URL) throws -> SafetensorsHeader {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 8) ?? Data()
        let length = try SafetensorsHeader.headerLength(from: prefix)
        let rest = try handle.read(upToCount: Int(length)) ?? Data()
        guard UInt64(rest.count) == length else { throw SafetensorsHeader.ParseError.tooShort }
        return try SafetensorsHeader(fileData: prefix + rest)
    }

    private func fetch(_ url: URL, range: ClosedRange<UInt64>, headers: [String: String]) async throws -> (Data, URL?) {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let expected = Int(range.upperBound - range.lowerBound + 1)

        let (data, response) = try await http.send(request, maxBytes: expected)
        if let error = ModelSourceError.from(status: response.statusCode) { throw error }
        // 200 means the server ignored Range and sent the file from byte 0.
        // That's only usable when we asked for the start of the file.
        if response.statusCode == 200, range.lowerBound != 0 {
            throw ModelSourceError.invalidResponse("server doesn\u{2019}t support range requests")
        }
        return (data, response.url)
    }
}
