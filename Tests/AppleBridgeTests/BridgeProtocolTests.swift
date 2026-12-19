import AppleBridgeControl
import Foundation
import Testing

@testable import AppleBridge

// The vector in docs/protocol.md, "Test vector". The TypeScript client pins the same values.
enum Vector {
    static let key = BridgeKey(bytes: Array(0..<32))
    static let keyText = "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let plugin = "apple-reminders"
    static let method = "GET"
    static let target = "/v1/reminders/lists"
    static let timestamp: Int64 = 1_764_936_000
    static let nonce = "00112233445566778899aabbccddeeff"
    static let body = Data()
    static let canonical = """
        v1
        GET
        /v1/reminders/lists
        1764936000
        00112233445566778899aabbccddeeff
        e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
        """
    static let signature = "DUophVgUo3OQoxeZ-kQvtrQkZ9iby5vtHzjKcvLC_Uk"
    static let authorization =
        "MarfaBridge v1 plugin=apple-reminders, ts=1764936000, nonce=00112233445566778899aabbccddeeff, "
        + "sig=DUophVgUo3OQoxeZ-kQvtrQkZ9iby5vtHzjKcvLC_Uk"
    static let responseStatus = 200
    static let responseBody = Data(#"{"accounts":[],"lists":[]}"#.utf8)
    static let responseCanonical = """
        v1-response
        00112233445566778899aabbccddeeff
        200
        6700ddde9cf4f8f4d3ad238759c6bebcb48ce51e4e96ff770f7d32044730f980
        """
    static let responseSignature = "v1 eVrarx3XITQ6gzprzz1lY2zNiCd6c8-g3ip3HDJh1MA"
}

@Suite struct BridgeProtocolTests {
    @Test func protocolVersionIsOne() {
        #expect(BridgeProtocol.version == 1)
    }

    @Test func theVectorHolds() {
        #expect(Vector.key.text == Vector.keyText)
        #expect(BridgeKey(text: Vector.keyText) == Vector.key)

        let canonical = BridgeSignature.canonicalRequest(
            method: Vector.method, target: Vector.target, timestamp: Vector.timestamp, nonce: Vector.nonce,
            body: Vector.body)
        #expect(canonical == Vector.canonical)
        let signature = BridgeSignature.sign(canonical, key: Vector.key)
        #expect(signature == Vector.signature)
        #expect(
            BridgeSignature.authorization(
                plugin: Vector.plugin, timestamp: Vector.timestamp, nonce: Vector.nonce, signature: signature)
                == Vector.authorization)
        #expect(BridgeSignature.isValid(Vector.signature, for: Vector.canonical, key: Vector.key))

        #expect(
            BridgeSignature.canonicalResponse(
                nonce: Vector.nonce, status: Vector.responseStatus, body: Vector.responseBody)
                == Vector.responseCanonical)
        let response = BridgeSignature.responseHeader(
            nonce: Vector.nonce, status: Vector.responseStatus, body: Vector.responseBody, key: Vector.key)
        #expect(response == Vector.responseSignature)
        #expect(
            BridgeSignature.isValidResponse(
                header: Vector.responseSignature, nonce: Vector.nonce, status: Vector.responseStatus,
                body: Vector.responseBody, key: Vector.key))
    }

    @Test(arguments: [
        ("POST", Vector.target, Vector.body),
        ("GET", "/v1/reminders/list", Vector.body),
        ("GET", "/v1/reminders/lists?", Vector.body),
        ("GET", "/v1/reminders/lists?limit=1", Vector.body),
        ("GET", Vector.target, Data("x".utf8)),
    ])
    func methodPathQueryAndBodyEachChangeTheSignature(method: String, target: String, body: Data) {
        let canonical = BridgeSignature.canonicalRequest(
            method: method, target: target, timestamp: Vector.timestamp, nonce: Vector.nonce, body: body)
        #expect(!BridgeSignature.isValid(Vector.signature, for: canonical, key: Vector.key))
    }

    @Test func timestampNonceAndKeyEachChangeTheSignature() {
        let otherTime = BridgeSignature.canonicalRequest(
            method: Vector.method, target: Vector.target, timestamp: Vector.timestamp + 1, nonce: Vector.nonce,
            body: Vector.body)
        let otherNonce = BridgeSignature.canonicalRequest(
            method: Vector.method, target: Vector.target, timestamp: Vector.timestamp,
            nonce: "00112233445566778899aabbccddeef0", body: Vector.body)
        #expect(!BridgeSignature.isValid(Vector.signature, for: otherTime, key: Vector.key))
        #expect(!BridgeSignature.isValid(Vector.signature, for: otherNonce, key: Vector.key))
        #expect(!BridgeSignature.isValid(Vector.signature, for: Vector.canonical, key: BridgeKey.generate()))
    }

    @Test func aResponseSignatureCoversNonceStatusAndBody() {
        let valid: (String, Int, Data) -> Bool = { nonce, status, body in
            BridgeSignature.isValidResponse(
                header: Vector.responseSignature, nonce: nonce, status: status, body: body, key: Vector.key)
        }
        #expect(valid(Vector.nonce, 200, Vector.responseBody))
        #expect(!valid("00112233445566778899aabbccddeef0", 200, Vector.responseBody))
        #expect(!valid(Vector.nonce, 503, Vector.responseBody))
        #expect(!valid(Vector.nonce, 200, Data(#"{"accounts":[],"lists":[{}]}"#.utf8)))
        #expect(
            !BridgeSignature.isValidResponse(
                header: nil, nonce: Vector.nonce, status: 200, body: Vector.responseBody, key: Vector.key))
        #expect(
            !BridgeSignature.isValidResponse(
                header: String(Vector.responseSignature.dropFirst(3)), nonce: Vector.nonce, status: 200,
                body: Vector.responseBody, key: Vector.key))
    }

    @Test func aGeneratedKeyAndNonceHaveTheirForms() {
        let key = BridgeKey.generate()
        #expect(key.text.count == 48)
        #expect(BridgeKey(text: key.text) == key)
        #expect(key != BridgeKey.generate())
        #expect(!"\(key)".contains(key.text))
        let nonce = BridgeSignature.makeNonce()
        #expect(nonce.count == 32)
        #expect(nonce.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test(arguments: [
        "", "mab1_", "mab2_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
        "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=",
        "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh",
        "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+",
        "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh9",
        " mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
    ])
    func aMalformedKeyIsRefused(text: String) {
        #expect(BridgeKey(text: text) == nil)
    }

    @Test func theAuthorizationHeaderParsesItsOneForm() throws {
        let header = try #require(AuthorizationHeader(Vector.authorization))
        #expect(header.plugin == Vector.plugin)
        #expect(header.timestamp == Vector.timestamp)
        #expect(header.nonce == Vector.nonce)
        #expect(header.signature == Vector.signature)
    }

    @Test(arguments: [
        ("MarfaBridge v1 ", "MarfaBridge v2 "),
        ("MarfaBridge", "marfabridge"),
        ("MarfaBridge v1 ", "Bearer "),
        ("plugin=apple-reminders, ts=1764936000", "ts=1764936000, plugin=apple-reminders"),
        ("apple-reminders, ts", "apple-reminders,ts"),
        ("apple-reminders, ts", "apple-reminders,  ts"),
        ("plugin=apple-reminders", "plugin=Apple-Reminders"),
        ("plugin=apple-reminders", "plugin="),
        ("ts=1764936000", "ts=-1764936000"),
        ("ts=1764936000", "ts=1764936000123"),
        ("ts=1764936000", "ts=+764936000"),
        ("aabbccddeeff", "AABBCCDDEEFF"),
        ("nonce=00112233445566778899aabbccddeeff", "nonce=0011223344556677"),
        ("Q", "+"),
        ("_Uk", "/Uk"),
        ("_Uk", "_Uk="),
        ("_Uk", "_Uk, extra=1"),
        ("_Uk", "_Uk "),
        ("sig=", "sig ="),
    ])
    func anyOtherAuthorizationFormIsRefused(change: (String, String)) {
        let value = Vector.authorization.replacingOccurrences(of: change.0, with: change.1)
        #expect(value != Vector.authorization)
        #expect(AuthorizationHeader(value) == nil)
    }
}
