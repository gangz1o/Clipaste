import AppKit
import Foundation
import os

@MainActor
extension ClipboardMonitor {
    static func sniffTextType(_ text: String) -> ClipboardContentType {
        ClipboardContentClassifier.classify(text)
    }

    func imageData(from pasteboardItem: NSPasteboardItem) -> Data? {
        ClipboardPasteboardImageReader.imageData(from: pasteboardItem)
    }

    func imageFileURL(from pasteboardItem: NSPasteboardItem) -> URL? {
        guard let fileURLString = pasteboardItem.string(forType: fileURLType) else { return nil }
        guard let fileURL = ClipboardFileReference.resolvedURL(from: fileURLString),
              ClipboardFileReference.isLikelyImageFileURL(fileURL) else {
            return nil
        }
        return fileURL
    }

    func shouldPreferTextPayload(
        _ payload: ClipboardRecordPayload,
        overImageFrom pasteboardItem: NSPasteboardItem
    ) -> Bool {
        guard let rawText = payload.text else { return false }

        // 运行在主线程：超长文本按 UTF-16 长度（桥接字符串上 O(1)）直接判定，
        // 不再对整段文本 trim / count。
        if rawText.utf16.count > ClipboardContentClassifier.maxAnalyzedCharacters {
            return true
        }

        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false else {
            return false
        }

        if payload.richTextArchive?.isEmpty == false {
            return true
        }

        if text.contains("\t") || text.contains("\n") {
            return true
        }

        if text.count >= 80 {
            return true
        }

        if ClipboardContentClassifier.isLikelyLink(text) {
            return false
        }

        let textualTypeIdentifiers = Set(
            pasteboardItem.types.map(\.rawValue).filter {
                $0.contains("text") || $0.contains("html") || $0.contains("rtf")
            }
        )

        return textualTypeIdentifiers.isEmpty == false
    }

    nonisolated static func persistCapturedPayloads(
        storage: StorageManager,
        recordPayloads: [ClipboardRecordPayload],
        imagePayloads: [ClipboardImagePayload],
        sourceAppIconData: Data?,
        shouldFetchLinkMetadata: Bool
    ) async {
        let appIconDominantColorHex = sourceAppIconData.flatMap(Self.extractDominantColorHex(from:))

        for imagePayload in imagePayloads {
            await persistImagePayload(
                imagePayload,
                storage: storage,
                appIconDominantColorHex: appIconDominantColorHex,
                appIconData: sourceAppIconData
            )
        }

        for recordPayload in recordPayloads {
            await persistRecordPayload(
                recordPayload,
                storage: storage,
                appIconDominantColorHex: appIconDominantColorHex,
                appIconData: sourceAppIconData,
                shouldFetchLinkMetadata: shouldFetchLinkMetadata
            )
        }
    }

    nonisolated static func persistImagePayload(
        _ payload: ClipboardImagePayload,
        storage: StorageManager,
        appIconDominantColorHex: String?,
        appIconData: Data?
    ) async {
        let imageData = payload.source.loadImageData()

        guard let imageData else {
            Self.resourceLogger.notice("Skipped an image payload that could not be read within the configured resource budget")
            if let fallbackRecordPayload = payload.fallbackRecordPayload {
                await persistRecordPayload(
                    fallbackRecordPayload,
                    storage: storage,
                    appIconDominantColorHex: appIconDominantColorHex,
                    appIconData: appIconData,
                    shouldFetchLinkMetadata: false
                )
            }
            return
        }

        let imageMetadata = ImageProcessor.metadata(for: imageData)
        guard ClipboardImageResourcePolicy.allowsStoredImage(imageMetadata) else {
            Self.resourceLogger.notice("Skipped an image payload that exceeded the configured resource budget")
            return
        }

        let contentHash = CryptoHelper.sha256(data: imageData)
        let previewData = ImageProcessor.generateThumbnail(
            from: imageData,
            maxPixelSize: ClipboardImagePreviewPolicy.storedPreviewMaxPixelSize
        )
        // 已存在的 hash 走"置顶"路径，不再重复写入相同的 PNG 图标数据 —— 这块
        // 走 externalStorage，每次写都要重新落盘，对长时间运行的菜单栏应用是
        // 显著的累计 IO。是否已存在由 upsert 在同一次查询里判断，不再单独查一遍库。
        let didInsert = await storage.upsertRecordAndWait(
            hash: contentHash,
            text: nil,
            appID: payload.appID,
            appName: payload.appName,
            appIconDominantColorHex: appIconDominantColorHex,
            appIconData: appIconData,
            preservesExistingAppIconData: true,
            type: ClipboardContentType.image.rawValue,
            previewImageData: previewData,
            imageData: imageData,
            imageMetadata: imageMetadata,
            sourcePlatformRawValue: payload.sourcePlatformRawValue,
            sourceDeviceName: payload.sourceDeviceName,
            captureMethodRawValue: payload.captureMethodRawValue,
            captureSessionID: payload.captureSessionID
        )

        guard didInsert else {
            return
        }

        storage.processOCRForImage(hash: contentHash, imageData: imageData)
    }

    nonisolated static func persistRecordPayload(
        _ payload: ClipboardRecordPayload,
        storage: StorageManager,
        appIconDominantColorHex: String?,
        appIconData: Data?,
        shouldFetchLinkMetadata: Bool
    ) async {
        // 读取 public.file-url 时系统只给了临时访问权；趁现在建好安全作用域书签，
        // 以后从历史粘贴才能把访问权交给目标 App。
        if payload.type == ClipboardContentType.fileURL.rawValue {
            ClipboardFileBookmarkStore.saveBookmark(forFileURLString: payload.text)
        }

        // 同样走"已存在则跳过 icon 写入"，避免每次复制都把同一份 App icon PNG 重新落盘一次。
        await storage.upsertRecordAndWait(
            hash: payload.hash,
            text: payload.text,
            appID: payload.appID,
            appName: payload.appName,
            appIconDominantColorHex: appIconDominantColorHex,
            appIconData: appIconData,
            preservesExistingAppIconData: true,
            type: payload.type,
            rtfData: payload.rtfData,
            richTextArchiveData: payload.richTextArchive?.encodedData(),
            sourcePlatformRawValue: payload.sourcePlatformRawValue,
            sourceDeviceName: payload.sourceDeviceName,
            captureMethodRawValue: payload.captureMethodRawValue,
            captureSessionID: payload.captureSessionID
        )

        // 链接类型 → 触发 LinkPresentation 抓取，让链接变成漂亮的书签卡片
        if payload.type == ClipboardContentType.link.rawValue,
           let text = payload.text {
            if shouldFetchLinkMetadata {
                storage.processLinkMetadata(
                    hash: payload.hash,
                    urlString: text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            if payload.richTextArchive == nil, payload.rtfData == nil {
                storage.processSyntaxHighlight(hash: payload.hash, text: text)
            }
        }

        // 代码/纯文本 → 静默触发后台语法高亮
        if (payload.type == ClipboardContentType.text.rawValue || payload.type == ClipboardContentType.code.rawValue),
           payload.richTextArchive == nil,
           payload.rtfData == nil,
           let text = payload.text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if shouldFetchLinkMetadata,
               trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                storage.processLinkMetadata(
                    hash: payload.hash,
                    urlString: text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            storage.processSyntaxHighlight(hash: payload.hash, text: text)
        }
    }

    nonisolated static func extractDominantColorHex(from iconData: Data) -> String? {
        autoreleasepool {
            guard let image = NSImage(data: iconData) else {
                return nil
            }

            return image.dominantColorHex()
        }
    }
}
