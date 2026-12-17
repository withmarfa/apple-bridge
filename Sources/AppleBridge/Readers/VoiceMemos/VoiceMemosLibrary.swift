import Foundation

/// A folder of recordings the owner made in Voice Memos.
public struct VoiceMemosFolder: Sendable, Equatable, Codable {
    /// The folder's `ZUUID`, uppercase.
    public let id: String
    public let name: String
}

/// What the bridge knows of a recording's transcript.
public enum VoiceMemosTranscriptState: String, Sendable, Codable {
    /// The audio file is on this Mac, settled, and holds a transcript.
    case present
    /// The audio file is on this Mac, settled, and holds no transcript, or is not a movie file.
    case none
    /// The audio file is missing, empty, not settled or not readable now, so whether a transcript exists is not known.
    case unknown
    /// The audio file is settled and starts as a movie, but its header or transcript can't be decoded.
    case unreadable
}

/// A recording as the library serves it.
public struct VoiceMemosRecording: Sendable, Equatable, Codable {
    /// The recording's `ZUNIQUEID`, uppercase, the same on every device.
    public let id: String
    public let title: String
    public let recorded: String?
    public let duration: Double?
    /// Whether the recording is in Voice Memos' Favorites.
    public let favorite: Bool
    /// The ``VoiceMemosFolder/id`` of the recording's folder, or `nil`.
    public let folder: String?
    /// The transcript's text, `nil` unless ``transcriptState`` is `present`.
    public let transcript: String?
    /// The transcript's locale as a BCP 47 tag, `nil` unless ``transcriptState`` is `present` and the transcript names one.
    public let locale: String?
    public let transcriptState: VoiceMemosTranscriptState
    /// The audio file's modification time when the file is on this Mac.
    public let changed: String?
    /// A hash of the recording's served fields, its row version, and its file's size, modification time and state.
    public let etag: String

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(changed, forKey: .changed)
        try container.encode(duration, forKey: .duration)
        try container.encode(etag, forKey: .etag)
        try container.encode(favorite, forKey: .favorite)
        try container.encode(folder, forKey: .folder)
        try container.encode(id, forKey: .id)
        try container.encode(locale, forKey: .locale)
        try container.encode(recorded, forKey: .recorded)
        try container.encode(title, forKey: .title)
        try container.encode(transcript, forKey: .transcript)
        try container.encode(transcriptState, forKey: .transcriptState)
    }
}

/// The whole Voice Memos library the bridge serves.
public struct VoiceMemosLibrary: Sendable, Equatable {
    public let folders: [VoiceMemosFolder]
    public let recordings: [VoiceMemosRecording]
    public let revision: String
}
