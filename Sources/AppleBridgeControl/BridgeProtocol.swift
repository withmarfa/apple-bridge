/// The wire the bridge speaks, as `docs/protocol.md` describes it.
public enum BridgeProtocol {
    public static let version = 1
    public static let defaultPort = 47219
    public static let authorizationScheme = "MarfaBridge"
    public static let responseSignatureHeader = "MarfaBridge-Signature"
    /// How far a request's `ts` may be from the bridge's clock, in seconds, either way.
    public static let timestampWindow: Int64 = 120
    public static let maximumRequestBody = 64 * 1024
    /// How long a write may take before the bridge answers that its outcome is unknown.
    public static let writeDeadline: Duration = .seconds(10)
    /// The write deadline for Music, where reordering a long playlist takes many seconds.
    public static let musicWriteDeadline: Duration = .seconds(60)
}
