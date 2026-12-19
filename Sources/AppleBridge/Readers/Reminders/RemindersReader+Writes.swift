import AppleBridgeControl
import Foundation

struct HistoryMark: Sendable, Equatable {
    var transactions: [String: Int64]
}

enum HistoryTarget: Sendable, Equatable {
    case reminder(String)
    case list(String)
}

// What a write reads: one reminder, one list, a reminder's subtasks, a list's reminders, the history. Never the
// whole library, so a write costs the same whatever the library's size.
protocol RemindersWriteStore: Sendable {
    func reminder(_ id: String) throws(Unavailable) -> ReminderLookup
    func list(_ id: String) throws(Unavailable) -> LibraryList?
    func subtasks(of id: String) throws(Unavailable) -> [String]
    func reminders(inList id: String) throws(Unavailable) -> [String]
    func reminderCount(inList id: String) throws(Unavailable) -> Int
    func accountIsActive(_ id: String) throws(Unavailable) -> Bool
    func listIsDeleted(_ id: String) throws(Unavailable) -> Bool
    func historyMark() throws(Unavailable) -> HistoryMark
    // Whether a program other than this one changed the row since `mark`; `nil` when the history can't say.
    func othersChanged(_ target: HistoryTarget, since mark: HistoryMark) throws(Unavailable) -> Bool?
}

extension RemindersReader: RemindersWriteStore {
    static let ownAuthor = "\(ProcessInfo.processInfo.processName):\(ProcessInfo.processInfo.processIdentifier)"

    func listIsDeleted(_ id: String) throws(Unavailable) -> Bool {
        guard let identifier = Self.bytes(id) else { return false }
        for file in try storeFiles() {
            let deleted = try withStore(file) { database -> Bool in
                let rows = try database.rows(
                    "SELECT ZMARKEDFORDELETION FROM ZREMCDBASELIST WHERE ZIDENTIFIER = ?", [.blob(identifier)])
                if let row = rows.first { return row[0].integer == 1 }
                guard try Self.hasHistory(database) else { return false }
                return try !database.rows(
                    "SELECT 1 FROM ACHANGE WHERE ZCHANGETYPE = 2 AND ZTOMBSTONE1 = ? LIMIT 1", [.blob(identifier)]
                ).isEmpty
            }
            if deleted { return true }
        }
        return false
    }

    func historyMark() throws(Unavailable) -> HistoryMark {
        var transactions: [String: Int64] = [:]
        for file in try storeFiles() {
            let newest = try withStore(file) { database -> Int64? in
                guard try Self.hasHistory(database) else { return nil }
                return try database.rows("SELECT coalesce(max(Z_PK), 0) FROM ATRANSACTION").first?[0].integer
            }
            if let newest { transactions[file.lastPathComponent] = newest }
        }
        return HistoryMark(transactions: transactions)
    }

    func othersChanged(_ target: HistoryTarget, since mark: HistoryMark) throws(Unavailable) -> Bool? {
        let id: String
        switch target {
        case .reminder(let reminder): id = reminder
        case .list(let list): id = list
        }
        guard let identifier = Self.bytes(id) else { return nil }
        for file in try storeFiles() {
            let answer = try withStore(file) { database -> Bool?? in
                let table = target.isReminder ? "ZREMCDREMINDER" : "ZREMCDBASELIST"
                guard
                    let row = try database.rows(
                        "SELECT Z_PK, Z_ENT FROM \(table) WHERE ZIDENTIFIER = ?", [.blob(identifier)]
                    ).first, let key = row[0].integer, let entity = row[1].integer
                else { return .none }
                guard let since = mark.transactions[file.lastPathComponent], try Self.hasHistory(database) else {
                    return .some(nil)
                }
                var rows = "(c.ZENTITY = \(entity) AND c.ZENTITYPK = \(key))"
                if target.isReminder {
                    let shape = try LibraryShape.resolve(database, models: models)
                    rows +=
                        " OR (c.ZENTITY = \(shape.hashtag.entity) AND c.ZENTITYPK IN (SELECT Z_PK FROM ZREMCDOBJECT "
                        + "WHERE Z_ENT = \(shape.hashtag.entity) AND \(shape.hashtag.reminder) = \(key)))"
                }
                let authors = try database.rows(
                    "SELECT DISTINCT s.ZNAME FROM ACHANGE c JOIN ATRANSACTION t ON t.Z_PK = c.ZTRANSACTIONID "
                        + "LEFT JOIN ATRANSACTIONSTRING s ON s.Z_PK = t.ZAUTHORTS WHERE t.Z_PK > ? AND (\(rows))",
                    [.integer(since)])
                for author in authors {
                    guard let name = author[0].text else { return .some(true) }
                    if name == Self.ownAuthor { continue }
                    if StoreLibrary.bookkeepingAuthors.contains(where: name.contains) { continue }
                    return .some(true)
                }
                return .some(false)
            }
            if let answer { return answer }
        }
        return nil
    }

    private static func hasHistory(_ database: ReadOnlyDatabase) throws -> Bool {
        let tables = Set(
            try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap(\.first?.text))
        return tables.isSuperset(of: ["ACHANGE", "ATRANSACTION", "ATRANSACTIONSTRING"])
    }

}

extension HistoryTarget {
    fileprivate var isReminder: Bool {
        if case .reminder = self { return true }
        return false
    }
}
