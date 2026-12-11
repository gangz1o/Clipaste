import AppKit
import ApplicationServices
import Foundation
import UniformTypeIdentifiers

@MainActor
final class PasteEngine {
    static let shared = PasteEngine()
    private let pasteboard = NSPasteboard.general
    private var pasteTask: Task<Void, Never>?

    private init() {}

    func checkAccessibilityPermissions() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func writeToPasteboard(record: ClipboardPasteRecord, preferPlainText: Bool = false) async -> Bool {
        guard let payload = await Self.makePastePayload(
            recordID: record.id,
            typeRawValue: record.typeRawValue,
            plainText: record.plainText,
            rtfData: record.rtfData,
            richTextArchiveData: record.richTextArchiveData,
            preferPlainText: preferPlainText
        ) else { return false }

        pasteTask?.cancel()
        ClipboardMonitor.shared.isIgnoredNextChange = true
        pasteboard.clearContents()
        return write(payload: payload)
    }

    /// 仅将纯文本写入系统剪贴板（抹除一切格式）
    func writePlainTextToPasteboard(text: String) {
        pasteTask?.cancel()
        ClipboardMonitor.shared.isIgnoredNextChange = true
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func hidePanelAndPaste() {
        let panelManager = ClipboardPanelManager.shared
        // Hiding the panel clears previousActiveApp; capture the destination first.
        let target = panelManager.previousActiveApp ?? NSWorkspace.shared.frontmostApplication
        panelManager.forceHidePanel()
        pasteTask?.cancel()
        guard let target, checkAccessibilityPermissions() else { return }

        let previousTask = pasteTask
        let changeCount = pasteboard.changeCount
        pasteTask = Task { @MainActor [weak self] in
            // Finish releasing a cancelled sequence before starting another one.
            await previousTask?.value
            guard let self, !Task.isCancelled else { return }
            await PasteKeystrokeSender.send(
                bundleIdentifier: target.bundleIdentifier,
                isTargetActive: {
                    !target.isTerminated
                        && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
                        && !panelManager.isVisible
                        && self.pasteboard.changeCount == changeCount
                }
            )
        }
    }

    func paste(record: ClipboardPasteRecord) async {
        guard checkAccessibilityPermissions() else { return }
        guard await writeToPasteboard(record: record) else { return }
        hidePanelAndPaste()
    }

    private func write(payload: PastePayload) -> Bool {
        switch payload {
        case let .text(text, richTextArchive):
            return writeTextPayload(text: text, richTextArchive: richTextArchive)
        case let .fileURL(file):
            return writeFileURLs([file])
        case let .image(data, format):
            return pasteboard.setData(data, forType: format.pasteboardType)
        }
    }

    nonisolated
    private static func makePastePayload(
        recordID: UUID,
        typeRawValue: String,
        plainText: String?,
        rtfData: Data?,
        richTextArchiveData: Data?,
        preferPlainText: Bool
    ) async -> PastePayload? {
        guard let contentType = ClipboardContentType(rawValue: typeRawValue) else { return nil }

        switch contentType {
        case .text, .color, .link, .code:
            guard let plainText, !plainText.isEmpty else { return nil }
            let richTextArchive: ClipboardRichTextArchive? = {
                guard preferPlainText == false else {
                    return nil
                }

                if let decodedArchive = ClipboardRichTextArchive.decode(from: richTextArchiveData) {
                    return decodedArchive
                }

                guard let rtfData else {
                    return nil
                }

                return ClipboardRichTextArchive.fromRTFData(rtfData)
            }()
            return .text(plainText, richTextArchive)
        case .fileURL:
            guard let plainText, !plainText.isEmpty else { return nil }
            // nil when the file was deleted or is on a volume that is no longer mounted.
            return ClipboardFileBookmarkStore.accessibleFile(forFileURLString: plainText).map(PastePayload.fileURL)
        case .image:
            let imageData = await StorageManager.shared.loadImageData(id: recordID)
            let previewData = await StorageManager.shared.loadPreviewImageData(id: recordID)

            guard let data = imageData ?? previewData else {
                return nil
            }

            return .image(data, detectImageFormat(for: data))
        }
    }

    nonisolated
    private static func detectImageFormat(for data: Data) -> ImageFormat {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            return .png
        }

        return .tiff
    }

    /// Writes several stored files as one paste. Missing files are skipped.
    func writeFileReferencesToPasteboard(_ references: [String]) -> Bool {
        let files = references.compactMap { ClipboardFileBookmarkStore.accessibleFile(forFileURLString: $0) }
        guard !files.isEmpty else { return false }

        preparePasteboardForWrite()
        return writeFileURLs(files)
    }

    /// Writes each image as its own pasteboard item.
    func writeImagesToPasteboard(_ images: [Data]) -> Bool {
        guard !images.isEmpty else { return false }

        let items = images.map { data -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setData(data, forType: Self.detectImageFormat(for: data).pasteboardType)
            return item
        }
        preparePasteboardForWrite()
        return pasteboard.writeObjects(items)
    }

    private func preparePasteboardForWrite() {
        pasteTask?.cancel()
        ClipboardMonitor.shared.isIgnoredNextChange = true
        pasteboard.clearContents()
    }

    private func writeFileURLs(_ files: [ClipboardFileBookmarkStore.AccessibleFile]) -> Bool {
        var accessedURLs: [URL] = []
        for file in files where file.isSecurityScoped && file.url.startAccessingSecurityScopedResource() {
            accessedURLs.append(file.url)
        }
        defer {
            accessedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        }

        let didWrite = pasteboard.writeObjects(files.map { $0.url as NSURL })
        // NSURL writes its file-url lazily. Reading it back makes the pasteboard serialize it,
        // and attach the sandbox extension for the target app, while access is still open.
        // Without this the data is produced after access ends and the target can't open the file.
        if !accessedURLs.isEmpty {
            pasteboard.pasteboardItems?.forEach { _ = $0.data(forType: .fileURL) }
        }
        return didWrite
    }

    private func writeTextPayload(text: String, richTextArchive: ClipboardRichTextArchive?) -> Bool {
        let declaredTypes = (richTextArchive?.orderedPasteboardTypes ?? []) + [.string]
        pasteboard.declareTypes(declaredTypes, owner: nil)

        var didWrite = false

        if let richTextArchive {
            for representation in richTextArchive.representations {
                didWrite = pasteboard.setData(
                    representation.data,
                    forType: representation.pasteboardType
                ) || didWrite
            }
        }

        didWrite = pasteboard.setString(text, forType: .string) || didWrite
        return didWrite
    }

    /// 将图片格式转换后写入系统剪贴板（PNG / TIFF / JPG）
    func convertImageAndCopyToClipboard(item: ClipboardItem, targetFormat: String) {
        guard item.contentType == .image else { return }

        Task {
            let imageData = await StorageManager.shared.loadImageData(id: item.id)
            let previewData = await StorageManager.shared.loadPreviewImageData(id: item.id)

            guard let sourceData = imageData ?? previewData,
                  let originalImage = NSImage(data: sourceData),
                  let tiffRepresentation = originalImage.tiffRepresentation,
                  let bitmapImageRep = NSBitmapImageRep(data: tiffRepresentation) else {
                return
            }

            let convertedData: Data?
            let pbType: NSPasteboard.PasteboardType

            switch targetFormat {
            case "PNG":
                convertedData = bitmapImageRep.representation(using: .png, properties: [:])
                pbType = .png
            case "TIFF":
                convertedData = tiffRepresentation
                pbType = .tiff
            case "JPG":
                convertedData = bitmapImageRep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
                pbType = NSPasteboard.PasteboardType("public.jpeg")
            default:
                convertedData = bitmapImageRep.representation(using: .png, properties: [:])
                pbType = .png
            }

            guard let finalData = convertedData else { return }

            ClipboardMonitor.shared.isIgnoredNextChange = true
            pasteboard.clearContents()
            pasteboard.setData(finalData, forType: pbType)
        }
    }
}

private enum PastePayload: Sendable {
    case text(String, ClipboardRichTextArchive?)
    case fileURL(ClipboardFileBookmarkStore.AccessibleFile)
    case image(Data, ImageFormat)
}

private enum ImageFormat: Sendable {
    case png
    case tiff

    var pasteboardType: NSPasteboard.PasteboardType {
        switch self {
        case .png:
            return .png
        case .tiff:
            return .tiff
        }
    }
}
