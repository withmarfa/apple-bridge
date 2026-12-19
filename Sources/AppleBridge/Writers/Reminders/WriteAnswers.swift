import AppleBridgeControl
import Foundation

enum Refusal: String, Sendable, Equatable {
    case invalidRequest = "invalid_request"
    case sharedList = "shared_list"
    case readOnlyList = "read_only_list"
    case outsideLimit = "outside_limit"
    case listNotFound = "list_not_found"
    case notAList = "not_a_list"
    case accountNotFound = "account_not_found"
    case invalidDate = "invalid_date"
    case invalidPriority = "invalid_priority"
    case invalidURL = "invalid_url"
    case invalidTag = "invalid_tag"
    case nestedSubtask = "nested_subtask"
    case parentInAnotherList = "parent_in_another_list"
    case parentNotFound = "parent_not_found"
    case subtaskMovesWithParent = "subtask_moves_with_parent"
    case parentMovesWithSubtasks = "parent_moves_with_subtasks"
    case sectionAmbiguous = "section_ambiguous"
    case sectionOnSubtask = "section_on_subtask"
    case listNotEmpty = "list_not_empty"
    case capabilityOff = "capability_off"
    case repeatingNeedsOccurrence = "repeating_needs_occurrence"
    case notRepeatingOccurrence = "not_repeating_occurrence"
    case sharedNote = "shared_note"
    case sharedFolder = "shared_folder"
    case lockedNote = "locked_note"
    case unreadableNote = "unreadable_note"
    case titleNotUnique = "title_not_unique"
    case titleTooCommon = "title_too_common"
    case folderNotFound = "folder_not_found"
    case cannotLeaveFolder = "cannot_leave_folder"
    case folderNameNotUnique = "folder_name_not_unique"
    case otherAccount = "other_account"
    case invalidTitle = "invalid_title"
    case invalidText = "invalid_text"
    case invalidItem = "invalid_item"
    case tagNotAlone = "tag_not_alone"
    case readOnlyPlaylist = "read_only_playlist"
    case songNotFound = "song_not_found"
    case songNotInLibrary = "song_not_in_library"
    case duplicateSongs = "duplicate_songs"
    case orderMismatch = "order_mismatch"
    case tooManyChanges = "too_many_changes"
    case invalidName = "invalid_name"
    case invalidDescription = "invalid_description"
    case invalidRating = "invalid_rating"
}

enum WritePart: String, Sendable, Equatable, CaseIterable {
    case title
    case notes
    case due
    case priority
    case url
    case completed
    case occurrence
    case list
    case tags
    case flagged
    case parent
    case section

    var action: PrivateAction? {
        switch self {
        case .tags: .tags
        case .flagged: .flag
        case .parent: .subtasks
        case .section: .sections
        default: nil
        }
    }

    var noun: String {
        switch self {
        case .title: "title"
        case .notes: "notes"
        case .due: "due date"
        case .priority: "priority"
        case .url: "URL"
        case .completed, .occurrence: "completion"
        case .list: "list"
        case .tags: "tags"
        case .flagged: "flag"
        case .parent: "parent reminder"
        case .section: "section"
        }
    }
}

struct NotApplied: Sendable, Equatable {
    let part: WritePart
    let code: String
    let message: String

    static func notChanged(_ part: WritePart) -> NotApplied {
        NotApplied(
            part: part, code: "not_changed",
            message: "Reminders refused to save the change to the \(part.noun). Nothing else in the change was lost.")
    }

    static func outcomeUnknown(_ part: WritePart) -> NotApplied {
        NotApplied(
            part: part, code: "outcome_unknown",
            message: "Reminders saved the change to the \(part.noun) and didn't show it in time. It may still be "
                + "applied. Read the reminder again before sending it again.")
    }

    static let urlInAttachment = NotApplied(
        part: .url, code: "url_in_attachment",
        message: "The reminder's URL is a rich link, which the bridge reads and doesn't change. Change it in Reminders."
    )

    var json: JSONValue {
        .object(["code": .string(code), "message": .string(message), "part": .string(part.rawValue)])
    }
}

struct WriteAnswer: Sendable, Equatable {
    let status: Int
    let body: JSONValue

    static func ok(_ fields: [String: JSONValue]) -> WriteAnswer {
        WriteAnswer(status: 200, body: .object(fields))
    }

    static func refused(_ code: Refusal, _ message: String) -> WriteAnswer {
        WriteAnswer(
            status: 422,
            body: .object(["code": .string(code.rawValue), "error": "refused", "message": .string(message)]))
    }

    static func notFound(_ message: String) -> WriteAnswer {
        WriteAnswer(status: 404, body: .object(["error": "not_found", "message": .string(message)]))
    }

    static func conflict(_ message: String, reminder: LibraryReminder?, list: LibraryList?) -> WriteAnswer {
        WriteAnswer(
            status: 409,
            body: .object([
                "error": "conflict", "list": list.map { JSONValue(encoding: $0) } ?? .null,
                "message": .string(message), "reminder": reminder.map { JSONValue(encoding: $0) } ?? .null,
            ]))
    }

    static func conflict(_ message: String, note: NotesNote?) -> WriteAnswer {
        WriteAnswer(
            status: 409,
            body: .object([
                "error": "conflict", "message": .string(message), "note": note.map { JSONValue(encoding: $0) } ?? .null,
            ]))
    }

    static func conflict(_ message: String, _ field: String, _ value: JSONValue) -> WriteAnswer {
        WriteAnswer(status: 409, body: .object(["error": "conflict", "message": .string(message), field: value]))
    }

    static func unavailable(_ unavailable: Unavailable) -> WriteAnswer {
        WriteAnswer(
            status: 503,
            body: .object([
                "error": "unavailable", "message": .string(unavailable.message),
                "reason": .string(unavailable.reason.rawValue), "retry": .bool(unavailable.retry),
            ]))
    }

    static let outcomeUnknown = WriteAnswer(status: 504, body: .object(outcomeUnknownBody))

    // After a create's save: `id` is the identifier Reminders holds for the new reminder or list.
    static func outcomeUnknown(id: String) -> WriteAnswer {
        var body = outcomeUnknownBody
        body["id"] = .string(id)
        return WriteAnswer(status: 504, body: .object(body))
    }

    static let notesOutcomeUnknown = WriteAnswer(status: 504, body: .object(notesOutcomeUnknownBody))

    // After a create: `id` is the identifier of the note the bridge found, when it found one.
    static func notesOutcomeUnknown(id: String) -> WriteAnswer {
        var body = notesOutcomeUnknownBody
        body["id"] = .string(id)
        return WriteAnswer(status: 504, body: .object(body))
    }

    static let musicOutcomeUnknown = WriteAnswer(status: 504, body: .object(musicOutcomeUnknownBody))

    // After a create: `id` is the persistent ID of the playlist Music made.
    static func musicOutcomeUnknown(id: String) -> WriteAnswer {
        var body = musicOutcomeUnknownBody
        body["id"] = .string(id)
        return WriteAnswer(status: 504, body: .object(body))
    }

    private static let musicOutcomeUnknownBody: [String: JSONValue] = [
        "error": "outcome_unknown",
        "message": .string(
            "The bridge can't tell whether the write was applied: it didn't finish in time, or Music didn't show it "
                + "in time. Read the library again before sending it again."),
    ]

    private static let notesOutcomeUnknownBody: [String: JSONValue] = [
        "error": "outcome_unknown",
        "message": .string(
            "The bridge can't tell whether the write was applied: it didn't finish in time, or Notes didn't show it "
                + "in time. Read the notes again before sending it again."),
    ]

    private static let outcomeUnknownBody: [String: JSONValue] = [
        "error": "outcome_unknown",
        "message": .string(
            "The bridge can't tell whether the write was applied: it didn't finish in time, or Reminders didn't show "
                + "it after the save. Read the reminders again before sending it again."),
    ]
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    init(stringLiteral value: String) {
        self = .string(value)
    }

    init(booleanLiteral value: Bool) {
        self = .bool(value)
    }

    init(integerLiteral value: Int64) {
        self = .integer(value)
    }

    init(nilLiteral: ()) {
        self = .null
    }

    init(arrayLiteral elements: JSONValue...) {
        self = .array(elements)
    }

    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension AvailabilityMessages {
    func remindersAccess() -> Unavailable {
        Unavailable(
            .remindersAccess,
            message: "The bridge needs full access to Reminders to change them. Allow it for \(programName) in "
                + "System Settings > Privacy & Security > Reminders.")
    }

    func sharingUnknown() -> Unavailable {
        Unavailable(
            .sharingUnknown,
            message: "The bridge can't check whether a list is shared on this version of macOS "
                + "(\(Self.systemVersion)), so it won't write to Reminders. Update the bridge.")
    }

    func writeFailed(_ detail: String) -> Unavailable {
        Unavailable(.writeFailed, message: "\(detail) Nothing was written.")
    }

    func shortcutMissing(_ name: String) -> Unavailable {
        Unavailable(
            .shortcutMissing,
            message: "The bridge writes to Notes through the shortcut \"\(name)\", which Shortcuts doesn't have. "
                + "Add it in the app that runs the bridge, or run apple-bridge allow notes-shortcut. Nothing was "
                + "written.")
    }

    func notesStarting() -> Unavailable {
        Unavailable(
            .notesStarting,
            message: "Notes wasn't open, so the bridge opened it in the background. Nothing was written. Try again "
                + "in a moment.")
    }

    func notesWarmingUp() -> Unavailable {
        Unavailable(
            .notesStarting,
            message: "Notes opened less than 30 seconds ago, and Shortcuts may not find notes yet. Nothing was "
                + "written. Try again in a moment.")
    }

    func noteSettling() -> Unavailable {
        Unavailable(
            .noteSettling,
            message: "Notes made this note a moment ago, and Shortcuts can't find a note that new yet. Nothing was "
                + "written. Try again in a few seconds.")
    }

    func notesAutomation(_ state: AutomationAccess) -> Unavailable {
        let how =
            state == .denied
            ? "Turn on Notes under \(programName) in System Settings > Privacy & Security > Automation."
            : "Allow it in the app that runs the bridge, or run apple-bridge allow notes."
        return Unavailable(
            .notesAutomation,
            message: "The bridge needs permission to control Notes to move, delete or restore a note. \(how) "
                + "Nothing was written.")
    }

    func writeBusy() -> Unavailable {
        Unavailable(
            .writeBusy,
            message: "The bridge was still busy with another write, so this one never started. Nothing was written.")
    }
}
