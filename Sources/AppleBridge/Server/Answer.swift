import AppleBridgeControl
import Foundation

enum Answer {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func errorBody(code: String, message: String) -> Data {
        encode(ErrorBody(error: code, message: message))
    }

    static func unavailableBody(_ unavailable: Unavailable) -> Data {
        encode(
            UnavailableBody(
                error: "unavailable", reason: unavailable.reason.rawValue, message: unavailable.message,
                retry: unavailable.retry))
    }

    static func encode(_ value: some Encodable) -> Data {
        // Every value encoded here is built from strings, numbers and booleans, which always encode.
        (try? encoder().encode(value)) ?? Data(#"{"error":"internal"}"#.utf8)
    }

    private struct ErrorBody: Encodable {
        let error: String
        let message: String
    }

    private struct UnavailableBody: Encodable {
        let error: String
        let reason: String
        let message: String
        let retry: Bool
    }
}

struct NotesAccounts: Encodable {
    let accounts: [NotesAccount]
}
