import Darwin
import Foundation
import TSRP

// What TSRP finds in an audio file's header, never more than the file's own transcript.
enum VoiceMemosTranscripts {
    enum Decoded: Sendable, Equatable {
        case noTranscript
        case present(text: String, locale: String?)
        case unreadable
        // The file could not be read, which says nothing of its content, so the answer is not kept.
        case failed
    }

    // The top-level box types of an ISO BMFF or QuickTime file. Any other file cannot hold Apple's transcript.
    private static let boxTypes: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot", "uuid"]

    static func decode(_ url: URL) -> Decoded {
        switch firstBox(of: url) {
        case .failed: return .failed
        case .other: return .noTranscript
        case .movie: break
        }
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

    private enum FirstBox { case movie, other, failed }

    private static func firstBox(of url: URL) -> FirstBox {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return .failed }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 8)
        let count = read(descriptor, &header, 8)
        if count < 0 { return .failed }
        guard count == 8 else { return .other }
        return boxTypes.contains(String(decoding: header[4..<8], as: UTF8.self)) ? .movie : .other
    }
}
