import Foundation

// The AppleScript the bridge runs with osascript. Values arrive as arguments, never inside the source.
enum NotesScripts {
    // Error numbers the scripts raise before they change anything.
    enum Refusal: Int {
        case name = 9001
        case container = 9002
        case sharedNote = 9003
        case locked = 9004
        case sharedFolder = 9005
        case notEmpty = 9006
    }

    // macOS refused the Apple event: the bridge may not control Notes.
    static let notPermitted = -1743
    // Notes has no object with that identifier.
    static let noSuchObject = -1728

    static let timeout: Duration = .seconds(8)

    static func objectID(store: String, entity: String, key: Int64) -> String {
        "x-coredata://\(store)/\(entity)/p\(key)"
    }

    // Notes answers -1728 to `id of container of n` as one reference, so the container is read first (macOS 27.0.1).
    private static let guards = """
                set n to note id noteID
                considering case, diacriticals, hyphens, punctuation and white space
                    if name of n is not expectedName then error "name" number 9001
                end considering
                set c to container of n
                if id of c is not fromID then error "folder" number 9002
                if password protected of n then error "locked" number 9004
                if shared of n then error "shared" number 9003
        """

    // Arguments: the note, its title, its folder, the folder to move it to.
    static let move = """
        on run argv
            set {noteID, expectedName, fromID, toID} to argv
            tell application "Notes"
                with timeout of 5 seconds
        \(guards)
                    set f to folder id toID
                    if shared of f then error "shared folder" number 9005
                    move n to f
                end timeout
            end tell
            return "moved"
        end run
        """

    // Arguments: the note, its title, its folder, its account's Recently Deleted.
    // Notes saves a delete only with its next save, and saves a move at once (macOS 27.0.1), so the deleted note
    // is moved where the delete put it.
    static let delete = """
        on run argv
            set {noteID, expectedName, fromID, trashID} to argv
            tell application "Notes"
                with timeout of 5 seconds
        \(guards)
                    delete n
                    move (note id noteID) to folder id trashID
                end timeout
            end tell
            return "deleted"
        end run
        """

    // Arguments: the note, its title, its account's Recently Deleted, the folder to restore it to.
    static let restore = move

    // Arguments: the account, the new folder's name. Answers the new folder's identifier.
    static let makeFolder = """
        on run argv
            set {accountID, folderName} to argv
            tell application "Notes"
                with timeout of 5 seconds
                    tell account id accountID
                        set f to make new folder with properties {name:folderName}
                    end tell
                    return id of f
                end timeout
            end tell
        end run
        """

    // Arguments: the folder, its name, a note in Recently Deleted, that Recently Deleted. Deletes the folder only when
    // it holds no note and no folder. Notes saves a folder's delete only with its next save, and moving a note to the
    // folder it is in saves (macOS 27.0.1).
    static let deleteFolder = """
        on run argv
            set {folderID, expectedName, savedNoteID, trashID} to argv
            tell application "Notes"
                with timeout of 5 seconds
                    set f to folder id folderID
                    considering case, diacriticals, hyphens, punctuation and white space
                        if name of f is not expectedName then error "name" number 9001
                    end considering
                    if (count of notes of f) is not 0 then error "not empty" number 9006
                    if (count of folders of f) is not 0 then error "not empty" number 9006
                    delete f
                    move (note id savedNoteID) to folder id trashID
                end timeout
            end tell
            return "deleted"
        end run
        """
}
