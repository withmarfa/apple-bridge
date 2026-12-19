import AppleBridgeControl
import Foundation

enum ReminderLookup: Equatable {
    case live(LibraryReminder)
    // In Recently Deleted. `list` is the list the row still names, which a reminder deleted by itself does not.
    case deleted(list: String?)
    // Not marked for deletion, and its list is gone or marked for deletion.
    case unlisted
    // No row, and a delete record in the store's history names it.
    case purged
    case absent
}

extension RemindersReader {
    static let libraryReadAttempts = 3

    /// Reads every account, list and live reminder, each store in one read transaction.
    ///
    /// Throws ``Unavailable`` rather than return a shorter library, and `store_busy` when a store keeps
    /// changing while the others are read.
    public func library() throws(Unavailable) -> RemindersLibrary {
        let library = try read(.everything).library
        changedAtFloor.forget(allBut: Set(library.reminders.map(\.id)))
        return library
    }

    // One reminder, read with its parent and nothing else of the library.
    func reminder(_ id: String) throws(Unavailable) -> ReminderLookup {
        guard let identifier = Self.bytes(id) else { return .absent }
        let read = try read(.reminder(identifier))
        if let live = read.library.reminders.first(where: { $0.id == id.uppercased() }) { return .live(live) }
        let found = read.found.sorted { Self.rank($0) < Self.rank($1) }
        return found.first ?? .absent
    }

    // One list with its sections, read with none of the library's reminders.
    func list(_ id: String) throws(Unavailable) -> LibraryList? {
        guard let identifier = Self.bytes(id) else { return nil }
        return try read(.list(identifier)).library.lists.first { $0.list.id == id.uppercased() }
    }

    func subtasks(of id: String) throws(Unavailable) -> [String] {
        guard let identifier = Self.bytes(id) else { return [] }
        return try liveReminders(
            "ZPARENTREMINDER IN (SELECT Z_PK FROM ZREMCDREMINDER WHERE ZIDENTIFIER = ?)", identifier
        ).sorted()
    }

    // Every live reminder in the list, completed ones and subtasks included.
    func reminders(inList id: String) throws(Unavailable) -> [String] {
        guard let identifier = Self.bytes(id) else { return [] }
        return try liveReminders("ZLIST IN (SELECT Z_PK FROM ZREMCDBASELIST WHERE ZIDENTIFIER = ?)", identifier)
            .sorted()
    }

    func reminderCount(inList id: String) throws(Unavailable) -> Int {
        guard let identifier = Self.bytes(id) else { return 0 }
        var count = 0
        for file in try storeFiles() {
            count += try withStore(file) { database -> Int in
                let rows = try database.rows(
                    "SELECT count(*) FROM ZREMCDREMINDER WHERE coalesce(ZMARKEDFORDELETION, 0) = 0 AND ZLIST IN "
                        + "(SELECT Z_PK FROM ZREMCDBASELIST WHERE ZIDENTIFIER = ? AND coalesce(ZMARKEDFORDELETION, 0) = 0)",
                    [.blob(identifier)])
                return Int(rows.first?[0].integer ?? 0)
            }
        }
        return count
    }

    func accountIsActive(_ id: String) throws(Unavailable) -> Bool {
        try lists().accounts.contains { $0.id == id.uppercased() && $0.active }
    }

    // The live reminders `condition` names, in lists that are live, in every store.
    private func liveReminders(_ condition: String, _ identifier: [UInt8]) throws(Unavailable) -> [String] {
        var ids: [String] = []
        for file in try storeFiles() {
            let found = try withStore(file) { database -> [String] in
                try Self.passingOverAnEmptyStore(database, file) {
                    let contents = try StoreContents.read(
                        database, shape: try RemindersShape.check(database), file: file.lastPathComponent)
                    let lists = Set(contents.entries.map(\.primaryKey))
                    return try database.rows(
                        "SELECT ZIDENTIFIER, ZMARKEDFORDELETION, ZLIST FROM ZREMCDREMINDER WHERE \(condition)",
                        [.blob(identifier)]
                    ).compactMap { row -> String? in
                        guard try !StoreContents.flag(row[1], "reminder deletion flag"),
                            let list = row[2].integer, lists.contains(list)
                        else { return nil }
                        return StoreContents.uuid(row[0])
                    }
                } ?? []
            }
            ids += found
        }
        return ids
    }

    static func bytes(_ id: String) -> [UInt8]? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    // What each store adds to the revision. A store in `known` whose identity and newest transaction
    // have not moved is not read again.
    func storeDigests(known: [String: StoreDigest]) throws(Unavailable) -> [StoreDigest] {
        let files = try storeFiles()
        guard !files.isEmpty else { throw messages.storeMissing(.reminders) }
        var digests: [StoreDigest] = []
        for file in files {
            let name = file.lastPathComponent
            let digest = try withStore(file) { database -> StoreDigest? in
                let mark = try Self.mark(database)
                if let known = known[name], known.mark == mark, mark.provesUnchanged { return known }
                return try readStore(database, file, scope: .everything).map { Self.digest($0, mark) }
            }
            if let digest { digests.append(digest) }
        }
        guard digests.contains(where: \.hasLiveAccount) else { throw messages.noAccount(.reminders) }
        return digests
    }

    private func read(_ scope: LibraryScope) throws(Unavailable) -> (library: RemindersLibrary, found: [ReminderLookup])
    {
        for _ in 0..<Self.libraryReadAttempts {
            let files = try storeFiles()
            guard !files.isEmpty else { throw messages.storeMissing(.reminders) }
            var stores: [(library: StoreLibrary?, mark: StoreMark)] = []
            for file in files {
                stores.append(
                    try withStore(file) { database -> (library: StoreLibrary?, mark: StoreMark) in
                        let mark = try Self.mark(database)
                        return (try readStore(database, file, scope: scope), mark)
                    })
                afterStoreRead(file)
            }
            var settled = true
            for (file, store) in zip(files, stores) where settled {
                settled = try hasNotMoved(file, since: store.mark)
            }
            if settled {
                return try assemble(stores.compactMap { store in store.library.map { ($0, store.mark) } })
            }
            Log.reminders.info("A store changed while the library was read, so it is read again")
        }
        throw messages.storeBusy(.reminders)
    }

    private func readStore(_ database: ReadOnlyDatabase, _ file: URL, scope: LibraryScope) throws -> StoreLibrary? {
        try Self.passingOverAnEmptyStore(database, file) {
            let contents = try StoreContents.read(
                database, shape: try RemindersShape.check(database), file: file.lastPathComponent)
            return try StoreLibrary.read(
                database, shape: try LibraryShape.resolve(database, models: models), contents: contents,
                floor: changedAtFloor, scope: scope)
        }
    }

    // A store file that is gone counts as moved: the next attempt lists the folder again.
    private func hasNotMoved(_ file: URL, since mark: StoreMark) throws(Unavailable) -> Bool {
        do {
            let database = try ReadOnlyDatabase(path: file.path, busyTimeout: busyTimeout)
            return try database.read(Self.mark) == mark
        } catch SQLiteError.missing {
            return false
        } catch {
            return try withStore(file) { try Self.mark($0) == mark }
        }
    }

    private func assemble(
        _ stores: [(library: StoreLibrary, mark: StoreMark)]
    ) throws(Unavailable) -> (library: RemindersLibrary, found: [ReminderLookup]) {
        let combined = try combine(stores.map { ($0.library.file, $0.library.accounts, $0.library.lists) })
        var reminders: [LibraryReminder] = []
        var seen: Set<String> = []
        for store in stores {
            for reminder in store.library.reminders {
                guard seen.insert(reminder.id).inserted else {
                    Log.reminders.error("Store \(store.library.file, privacy: .public) repeats a reminder identifier")
                    throw messages.storeShape(.reminders)
                }
                reminders.append(reminder)
            }
        }
        let library = RemindersLibrary(
            accounts: combined.accounts, lists: combined.lists, reminders: reminders.sorted { $0.id < $1.id },
            stores: stores.map { Self.digest($0.library, $0.mark) })
        return (library, stores.compactMap(\.library.found))
    }

    private static func digest(_ library: StoreLibrary, _ mark: StoreMark) -> StoreDigest {
        StoreDigest(
            file: library.file, mark: mark, digest: library.digest,
            hasLiveAccount: library.accounts.contains { !$0.deleted })
    }

    private static func mark(_ database: ReadOnlyDatabase) throws -> StoreMark {
        do {
            let row = try database.rows(
                "SELECT (SELECT Z_UUID FROM Z_METADATA LIMIT 1), (SELECT max(Z_PK) FROM ATRANSACTION)"
            ).first
            return StoreMark(uuid: row?[0].text, transaction: row?[1].integer)
        } catch SQLiteError.failed {
            // The store lacks one of the two tables, so nothing proves it unchanged.
            let uuid = try? database.rows("SELECT Z_UUID FROM Z_METADATA LIMIT 1").first?[0].text
            return StoreMark(uuid: uuid, transaction: nil)
        }
    }

    private static func rank(_ state: ReminderLookup) -> Int {
        switch state {
        case .live: 0
        case .unlisted: 1
        case .deleted: 2
        case .purged: 3
        case .absent: 4
        }
    }
}
