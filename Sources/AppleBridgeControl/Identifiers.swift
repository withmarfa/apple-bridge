import Foundation

package enum Identifier {
    // An uppercase UUID, the one spelling the bridge serves.
    package static func isValid(_ text: String) -> Bool {
        guard text.utf8.count == 36, let uuid = UUID(uuidString: text) else { return false }
        return uuid.uuidString == text
    }
}

package enum NotesIdentifier {
    // The spelling of Notes' own identifiers, such as an uppercase UUID or DefaultFolder-CloudKit.
    package static func isValid(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count)
            && text.utf8.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                    || byte == 0x2d
            }
    }
}

package enum MusicIdentifier {
    // A persistent ID as 16 uppercase hexadecimal digits.
    package static func isValid(_ text: String) -> Bool {
        text.utf8.count == 16 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) }
    }
}
