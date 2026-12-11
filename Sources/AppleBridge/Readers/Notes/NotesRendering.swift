import Foundation
import Synchronization
import TopoText

// A note's text as the library serves it, from TopoText's decoding.
struct NotesRendered: Sendable, Equatable {
    let body: String
    let tags: [String]
    let links: [String]
    // The identifiers of the attachments the text holds, in the order it holds them, each once.
    let attachments: [String]

    // The Markdown of every paragraph after the first, which is the title, unless the first holds an
    // attachment: then the title is not its text and the paragraph stays in the body.
    init(_ content: TopoText.Note.Content) {
        var paragraphs = content.paragraphs
        if let first = paragraphs.first, !first.runs.contains(where: { $0.attachment != nil }) {
            paragraphs.removeFirst()
        }
        body = TopoText.Note.Content(paragraphs: paragraphs).markdown()
        var found = Found()
        found.collect(content, depth: 0)
        tags = found.tags
        links = found.links
        attachments = found.attachments
    }

    // The rows that `rendered` names in the order it names them, or every row when the text is unreadable.
    static func listed(_ rows: [String], in rendered: NotesRendered?) -> [String] {
        guard let rendered else { return rows }
        let held = Dictionary(rows.map { ($0.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return rendered.attachments.compactMap { held[$0] }
    }

    private struct Found {
        var tags: [String] = []
        var links: [String] = []
        var attachments: [String] = []
        private var tagKeys: Set<String> = []

        mutating func collect(_ content: TopoText.Note.Content, depth: Int) {
            for paragraph in content.paragraphs {
                for run in paragraph.runs {
                    if let target = run.linkedNoteID?.description { addLink(target) }
                    guard let attachment = run.attachment else { continue }
                    if !attachment.kind.isInline {
                        let id = attachment.id.description.uppercased()
                        if !attachments.contains(id) { attachments.append(id) }
                    }
                    switch attachment.kind {
                    case .hashtag:
                        if let tag = attachment.displayText.flatMap(TopoText.Note.Tag.init) { add(tag.name) }
                    case .noteLink:
                        if let target = attachment.linkedNoteID?.description { addLink(target) }
                    case .table:
                        // Tables hold tables only a few levels deep in Notes; the decoder stops at four.
                        guard depth < 8, let table = attachment.table else { continue }
                        for cell in table.rows.joined() { collect(cell, depth: depth + 1) }
                    default:
                        break
                    }
                }
            }
        }

        private mutating func add(_ name: String) {
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if tagKeys.insert(key).inserted { tags.append(name) }
        }

        private mutating func addLink(_ target: String) {
            if !links.contains(target) { links.append(target) }
        }
    }
}

// The notes decoded so far, by etag: a note that has the etag it had is not decoded again.
final class NotesRenderCache: Sendable {
    private let rendered = Mutex<[String: NotesRendered]>([:])

    func value(for etag: String) -> NotesRendered? {
        rendered.withLock { $0[etag] }
    }

    func store(_ value: NotesRendered, for etag: String) {
        rendered.withLock { $0[etag] = value }
    }

    // Forgets the notes that are gone or have a new etag.
    func keep(_ etags: Set<String>) {
        rendered.withLock { rendered in rendered = rendered.filter { etags.contains($0.key) } }
    }
}
