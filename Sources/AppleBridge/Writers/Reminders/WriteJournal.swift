import Foundation

enum JournalKind: String, Sendable, Codable {
    case reminder
    case list
}

protocol CreateJournal: Sendable {
    func identifier(for request: String, kind: JournalKind) throws -> String?
    func record(_ request: String, kind: JournalKind, identifier: String) throws
}

struct WriteJournal: CreateJournal {
    static let defaultCapacity = 1000

    let home: BridgeHome
    var capacity = WriteJournal.defaultCapacity
    var now: @Sendable () -> Date = { Date() }

    func identifier(for request: String, kind: JournalKind) throws -> String? {
        try load().last { $0.request == request && $0.kind == kind }?.id
    }

    func record(_ request: String, kind: JournalKind, identifier: String) throws {
        try home.withLock {
            var entries = try load().filter { !($0.request == request && $0.kind == kind) }
            entries.append(Entry(request: request, kind: kind, id: identifier, at: now()))
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try home.writeAtomically(encoder.encode(FileContents(creates: entries)), to: home.journalFile)
        }
    }

    private func load() throws -> [Entry] {
        guard let data = try readPrivateFile(home.journalFile, maximumSize: 4 << 20) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let contents = try? decoder.decode(FileContents.self, from: data) else {
            throw BridgeFileError.invalid(home.journalFile.path, "not the JSON the bridge writes")
        }
        return contents.creates
    }

    private struct Entry: Codable {
        let request: String
        let kind: JournalKind
        let id: String
        let at: Date
    }

    private struct FileContents: Codable {
        let creates: [Entry]
    }
}
