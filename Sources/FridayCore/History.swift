import Foundation

public struct HistoryEntry: Sendable, Codable {
    public var date: Date
    public var rawText: String
    public var text: String
    public var releaseToInsertMs: Int

    public init(date: Date, rawText: String, text: String, releaseToInsertMs: Int) {
        self.date = date
        self.rawText = rawText
        self.text = text
        self.releaseToInsertMs = releaseToInsertMs
    }
}

/// Dictation history as JSON lines. The file is owner-only (0600) because it holds what the user said.
public actor HistoryStore {
    private let url: URL

    public init(url: URL) { self.url = url }

    /// The newest entries, newest first. Lines that cannot be read are skipped.
    public func recent(_ limit: Int) -> [HistoryEntry] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return Array(data.split(separator: UInt8(ascii: "\n")).reversed().lazy
            .compactMap { try? decoder.decode(HistoryEntry.self, from: Data($0)) }.prefix(limit))
    }

    public func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func append(_ entry: HistoryEntry) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        // Re-assert in case the file was created some other way.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: encoder.encode(entry) + Data("\n".utf8))
    }
}
