import CryptoKit
import Foundation

/// A plugin's bridge key: `mab1_` and 32 random bytes in unpadded base64url.
public struct BridgeKey: Sendable, Equatable, CustomStringConvertible {
    public static let prefix = "mab1_"

    public let text: String
    let key: SymmetricKey

    public init?(text: String) {
        guard text.hasPrefix(Self.prefix) else { return nil }
        let encoded = String(text.dropFirst(Self.prefix.count))
        guard encoded.count == 43, let bytes = Base64URL.decode(encoded), bytes.count == 32 else { return nil }
        self.text = text
        self.key = SymmetricKey(data: bytes)
    }

    public init(bytes: [UInt8]) {
        precondition(bytes.count == 32, "a bridge key is 32 bytes")
        self.text = Self.prefix + Base64URL.encode(bytes)
        self.key = SymmetricKey(data: bytes)
    }

    public static func generate() -> BridgeKey {
        let random = SymmetricKey(size: .bits256)
        return random.withUnsafeBytes { BridgeKey(bytes: Array($0)) }
    }

    public var description: String { "BridgeKey(redacted)" }

    public static func == (lhs: BridgeKey, rhs: BridgeKey) -> Bool { lhs.text == rhs.text }
}

/// The request and response signatures `docs/protocol.md` defines.
public enum BridgeSignature {
    public static func canonicalRequest(method: String, target: String, timestamp: Int64, nonce: String, body: Data)
        -> String
    {
        "v1\n\(method)\n\(target)\n\(timestamp)\n\(nonce)\n\(sha256Hex(body))"
    }

    public static func canonicalResponse(nonce: String, status: Int, body: Data) -> String {
        "v1-response\n\(nonce)\n\(status)\n\(sha256Hex(body))"
    }

    /// The unpadded base64url HMAC-SHA256 of `canonical` under `key`.
    public static func sign(_ canonical: String, key: BridgeKey) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key.key)
        return Base64URL.encode(Array(code))
    }

    /// Whether `signature` signs `canonical` under `key`, compared in constant time.
    public static func isValid(_ signature: String, for canonical: String, key: BridgeKey) -> Bool {
        guard signature.count == 43, let code = Base64URL.decode(signature), code.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(canonical.utf8), using: key.key)
    }

    public static func authorization(plugin: String, timestamp: Int64, nonce: String, signature: String) -> String {
        "\(BridgeProtocol.authorizationScheme) v1 plugin=\(plugin), ts=\(timestamp), nonce=\(nonce), sig=\(signature)"
    }

    public static func responseHeader(nonce: String, status: Int, body: Data, key: BridgeKey) -> String {
        "v1 " + sign(canonicalResponse(nonce: nonce, status: status, body: body), key: key)
    }

    /// Whether a `MarfaBridge-Signature` value proves the answer came from a bridge holding `key`.
    public static func isValidResponse(header: String?, nonce: String, status: Int, body: Data, key: BridgeKey) -> Bool
    {
        guard let header, header.hasPrefix("v1 ") else { return false }
        return isValid(
            String(header.dropFirst(3)), for: canonicalResponse(nonce: nonce, status: status, body: body), key: key)
    }

    public static func makeNonce() -> String {
        let random = SymmetricKey(size: .bits128)
        return random.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    package static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

package struct AuthorizationHeader: Equatable {
    package let plugin: String
    package let timestamp: Int64
    package let nonce: String
    package let signature: String

    // One exact form, in one order: anything else is refused rather than interpreted.
    package init?(_ value: String) {
        let lead = "\(BridgeProtocol.authorizationScheme) v1 "
        guard value.hasPrefix(lead) else { return nil }
        let parts = value.dropFirst(lead.count).split(separator: ", ", omittingEmptySubsequences: false)
        guard parts.count == 4,
            let plugin = Self.value(parts[0], "plugin"),
            let ts = Self.value(parts[1], "ts"),
            let nonce = Self.value(parts[2], "nonce"),
            let signature = Self.value(parts[3], "sig")
        else { return nil }
        guard (1...64).contains(plugin.count),
            plugin.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        else { return nil }
        guard (1...12).contains(ts.count), ts.allSatisfy({ $0.isASCII && $0.isNumber }), let timestamp = Int64(ts)
        else { return nil }
        guard nonce.count == 32, nonce.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }) else {
            return nil
        }
        guard signature.count == 43, signature.allSatisfy(Base64URL.isAlphabet) else { return nil }
        self.plugin = plugin
        self.timestamp = timestamp
        self.nonce = nonce
        self.signature = signature
    }

    private static func value(_ part: Substring, _ name: String) -> String? {
        let lead = name + "="
        guard part.hasPrefix(lead) else { return nil }
        return String(part.dropFirst(lead.count))
    }
}

package enum Base64URL {
    package static func encode(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    package static func decode(_ text: String) -> [UInt8]? {
        guard text.allSatisfy(isAlphabet) else { return nil }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        guard let data = Data(base64Encoded: standard) else { return nil }
        let bytes = Array(data)
        // Refuses a second spelling of the same bytes, such as nonzero unused trailing bits.
        guard encode(bytes) == text else { return nil }
        return bytes
    }

    package static func isAlphabet(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }
}
