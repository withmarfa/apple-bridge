import AppleBridgeControl
import Foundation

enum JournalKind: String, Sendable, Codable {
    case reminder
    case list
    case note
    case playlist
}

struct JournalEntry: Sendable, Equatable {
    static let showsWithin: TimeInterval = 10 * 60

    let id: String
    // When the save returned; `nil` while it hasn't, or when it returned an error.
    let saved: Date?

    func mayStillShow(at now: Date) -> Bool {
        guard let saved else { return false }
        return now.timeIntervalSince(saved) < Self.showsWithin
    }
}

protocol CreateJournal: Sendable {
    func entry(for request: String, kind: JournalKind) throws -> JournalEntry?
    func record(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws
    func recordSaved(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws
}

struct WriteJournal: CreateJournal {
    static let defaultCapacity = 1000

    let home: BridgeHome
    var capacity = WriteJournal.defaultCapacity

    func entry(for request: String, kind: JournalKind) throws -> JournalEntry? {
        try load().last { $0.request == request && $0.kind == kind }.map { JournalEntry(id: $0.id, saved: $0.saved) }
    }

    func record(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        try replace(request, kind) { _ in Entry(request: request, kind: kind, id: identifier, at: date, saved: nil) }
    }

    func recordSaved(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        try replace(request, kind) {
            Entry(request: request, kind: kind, id: identifier, at: $0?.at ?? date, saved: date)
        }
    }

    private func replace(_ request: String, _ kind: JournalKind, with entry: (Entry?) -> Entry) throws {
        try home.withLock {
            var entries = try load()
            let previous = entries.last { $0.request == request && $0.kind == kind }
            entries.removeAll { $0.request == request && $0.kind == kind }
            entries.append(entry(previous))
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
        let saved: Date?

        private enum CodingKeys: String, CodingKey {
            case request, kind, id, at, saved
        }

        init(request: String, kind: JournalKind, id: String, at: Date, saved: Date?) {
            self.request = request
            self.kind = kind
            self.id = id
            self.at = at
            self.saved = saved
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            request = try container.decode(String.self, forKey: .request)
            kind = try container.decode(JournalKind.self, forKey: .kind)
            id = try container.decode(String.self, forKey: .id)
            at = try container.decode(Date.self, forKey: .at)
            saved = try container.decode(Date?.self, forKey: .saved)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(request, forKey: .request)
            try container.encode(kind, forKey: .kind)
            try container.encode(id, forKey: .id)
            try container.encode(at, forKey: .at)
            try container.encode(saved, forKey: .saved)
        }
    }

    private struct FileContents: Codable {
        let creates: [Entry]
    }
}
