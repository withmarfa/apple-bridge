import Foundation
import TSRP

// What TSRP finds in an audio file's header, never more than the file's own transcript.
enum VoiceMemosTranscripts {
    enum Decoded: Sendable, Equatable {
        case noTranscript
        case present(text: String, locale: String?)
        case unreadable
        // The file could not be read at all, which says nothing of its content, so the answer is not kept.
        case failed
    }

    static func decode(_ url: URL) -> Decoded {
        do {
            guard let transcript = try Transcript(contentsOf: url) else { return .noTranscript }
            return .present(text: transcript.text, locale: transcript.locale?.identifier(.bcp47))
        } catch let error as VoiceMemosError {
            switch error {
            case .malformedAudioFile, .malformedTranscript: return .unreadable
            default: return .failed
            }
        } catch {
            return .failed
        }
    }
}
