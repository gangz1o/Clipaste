import Foundation

/// Decides what several history items become when they are pasted or dragged together.
///
/// - All files: every file is handed over, so Finder or a chat app receives all of them.
/// - All images: every image is handed over as its own pasteboard item.
/// - Anything else: the text of each item (a file contributes its path) is joined with a
///   blank line, in display order. Images in a mixed selection have no text and are skipped.
nonisolated enum ClipboardMultiItemPlan: Equatable, Sendable {
    case files([String])
    case images([UUID])
    case mergedText([Entry])

    enum Kind: Equatable, Sendable {
        case file
        case image
        case text
    }

    struct Entry: Equatable, Sendable {
        let id: UUID
        let kind: Kind
        /// Stored file URL string, for `.file` entries.
        let fileReference: String?
        /// Full text already held in memory, so short items skip a storage read.
        let inlineText: String?

        init(id: UUID, kind: Kind, fileReference: String? = nil, inlineText: String? = nil) {
            self.id = id
            self.kind = kind
            self.fileReference = fileReference
            self.inlineText = inlineText
        }
    }

    static func make(for entries: [Entry]) -> ClipboardMultiItemPlan? {
        guard !entries.isEmpty else { return nil }

        let fileReferences = entries.compactMap { $0.kind == .file ? $0.fileReference : nil }
        if fileReferences.count == entries.count {
            return .files(fileReferences)
        }

        if entries.allSatisfy({ $0.kind == .image }) {
            return .images(entries.map(\.id))
        }

        return .mergedText(entries.filter { $0.kind != .image })
    }

    static let mergedTextSeparator = "\n\n"

    /// Joins the text of `entries`, loading text that is not held in memory.
    static func mergedText(
        for entries: [Entry],
        loadPlainText: @Sendable (UUID) async -> String?
    ) async -> String {
        var parts: [String] = []
        parts.reserveCapacity(entries.count)

        for entry in entries {
            let text: String?
            switch entry.kind {
            case .image:
                text = nil
            case .file:
                text = ClipboardFileReference.resolvedPath(from: entry.fileReference)
            case .text:
                if let inlineText = entry.inlineText {
                    text = inlineText
                } else {
                    text = await loadPlainText(entry.id)
                }
            }

            guard let text, !text.isEmpty else { continue }
            parts.append(text)
        }

        return parts.joined(separator: mergedTextSeparator)
    }
}
