import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
protocol ClipboardMultiItemDragProviding: AnyObject {
    /// Whether a drag starting under the mouse should carry the whole selection.
    func canBeginMultiItemDrag() -> Bool
    /// Starts the drag session. Returns `false` to fall back to the normal single-item drag.
    func beginMultiItemDrag(from view: NSView, event: NSEvent) -> Bool
}

/// One AppKit drag session that carries several history items.
///
/// Files keep their security-scoped access open until the drop finishes, so the receiving
/// app gets a sandbox extension for each file. Text and image data are loaded on demand.
@MainActor
final class ClipboardMultiItemDragSession: NSObject, NSDraggingSource {
    private static var activeSessions: Set<ClipboardMultiItemDragSession> = []

    private var accessedURLs: [URL] = []
    private let dataProvider: ClipboardMultiItemDragDataProvider
    private let onEnd: () -> Void

    private init(dataProvider: ClipboardMultiItemDragDataProvider, onEnd: @escaping () -> Void) {
        self.dataProvider = dataProvider
        self.onEnd = onEnd
    }

    static func begin(
        items: [ClipboardItem],
        entries: [ClipboardMultiItemPlan.Entry],
        from view: NSView,
        event: NSEvent,
        onEnd: @escaping () -> Void
    ) -> Bool {
        guard items.count > 1, let plan = ClipboardMultiItemPlan.make(for: entries) else { return false }

        let dataProvider = ClipboardMultiItemDragDataProvider()
        let session = ClipboardMultiItemDragSession(dataProvider: dataProvider, onEnd: onEnd)
        let pasteboardItems = session.makePasteboardItems(for: plan, items: items, dataProvider: dataProvider)
        guard !pasteboardItems.isEmpty else {
            session.stopAccessingFiles()
            return false
        }

        let draggingItems = makeDraggingItems(
            pasteboardItems: pasteboardItems,
            previewItems: items,
            at: view.convert(event.locationInWindow, from: nil)
        )

        activeSessions.insert(session)
        let draggingSession = view.beginDraggingSession(with: draggingItems, event: event, source: session)
        draggingSession.animatesToStartingPositionsOnCancelOrFail = true
        draggingSession.draggingFormation = .pile
        return true
    }

    // MARK: NSDraggingSource

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? [.copy, .generic] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        stopAccessingFiles()
        onEnd()
        Self.activeSessions.remove(self)
    }

    // MARK: Pasteboard content

    private func makePasteboardItems(
        for plan: ClipboardMultiItemPlan,
        items: [ClipboardItem],
        dataProvider: ClipboardMultiItemDragDataProvider
    ) -> [NSPasteboardItem] {
        let itemIDType = NSPasteboard.PasteboardType(ClipboardDragType.item)

        switch plan {
        case let .files(references):
            // Pair before filtering, so a missing file does not shift the item IDs.
            return zip(references, items).compactMap { reference, item in
                guard let file = ClipboardFileBookmarkStore.accessibleFile(forFileURLString: reference) else {
                    return nil
                }
                if file.isSecurityScoped, file.url.startAccessingSecurityScopedResource() {
                    accessedURLs.append(file.url)
                }
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(file.url.absoluteString, forType: .fileURL)
                pasteboardItem.setString(item.id.uuidString, forType: itemIDType)
                return pasteboardItem
            }
        case let .images(ids):
            let imageTypes = Dictionary(items.map { ($0.id, $0.imageUTType) }, uniquingKeysWith: { first, _ in first })
            return ids.map { id in
                let pasteboardItem = NSPasteboardItem()
                // Same type the single-item drag offers: the stored data, without re-encoding.
                let type = NSPasteboard.PasteboardType((imageTypes[id] ?? nil) ?? UTType.png.identifier)
                dataProvider.register(.image(id: id, type: type), for: pasteboardItem)
                pasteboardItem.setString(id.uuidString, forType: itemIDType)
                return pasteboardItem
            }
        case let .mergedText(entries):
            // One text item, matching what a multi-item paste produces.
            let pasteboardItem = NSPasteboardItem()
            dataProvider.register(.mergedText(entries), for: pasteboardItem)
            if let firstID = items.first?.id {
                pasteboardItem.setString(firstID.uuidString, forType: itemIDType)
            }
            return [pasteboardItem]
        }
    }

    private func stopAccessingFiles() {
        accessedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        accessedURLs = []
    }

    // MARK: Drag images

    /// Rendered previews are capped: a Select All drag must not render hundreds of SwiftUI
    /// views on the main thread before the drag can start. The rest share the last preview
    /// and sit under the pile, where AppKit shows the item count.
    private static let maximumRenderedPreviews = 3

    private static func makeDraggingItems(
        pasteboardItems: [NSPasteboardItem],
        previewItems: [ClipboardItem],
        at location: NSPoint
    ) -> [NSDraggingItem] {
        let previewSize = CGSize(width: 64, height: 64)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        var lastPreview = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)

        return pasteboardItems.enumerated().map { index, pasteboardItem in
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            if index < maximumRenderedPreviews, index < previewItems.count {
                let renderer = ImageRenderer(content: ClipboardDragPreview(item: previewItems[index]))
                renderer.scale = scale
                if let image = renderer.nsImage {
                    lastPreview = image
                }
            }
            let offset = CGFloat(min(index, maximumRenderedPreviews - 1)) * 4
            let frame = CGRect(
                x: location.x - previewSize.width / 2 + offset,
                y: location.y - previewSize.height / 2 - offset,
                width: previewSize.width,
                height: previewSize.height
            )
            draggingItem.setDraggingFrame(frame, contents: lastPreview)
            return draggingItem
        }
    }
}

/// Supplies text and image data for the drag.
///
/// The pasteboard asks for data synchronously, often on the main thread. Loading starts when
/// the drag begins, off the main thread, so by the time of the drop the data is usually ready.
/// The wait is bounded, so a slow store degrades to a drop without data instead of a hang.
nonisolated final class ClipboardMultiItemDragDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    enum Content: Sendable {
        case image(id: UUID, type: NSPasteboard.PasteboardType)
        case mergedText([ClipboardMultiItemPlan.Entry])
    }

    /// `data` is written once before `group.leave()` and read only after a successful wait.
    private final class PendingData: @unchecked Sendable {
        let group = DispatchGroup()
        var data: Data?
    }

    private static let maximumWait: DispatchTimeInterval = .seconds(2)

    private let lock = NSLock()
    private var pending: [ObjectIdentifier: PendingData] = [:]

    func register(_ content: Content, for pasteboardItem: NSPasteboardItem) {
        let pendingData = PendingData()
        pendingData.group.enter()
        lock.withLock { pending[ObjectIdentifier(pasteboardItem)] = pendingData }

        switch content {
        case let .image(_, type):
            pasteboardItem.setDataProvider(self, forTypes: [type])
        case .mergedText:
            pasteboardItem.setDataProvider(self, forTypes: [.string])
        }

        Task.detached(priority: .userInitiated) {
            pendingData.data = await Self.load(content)
            pendingData.group.leave()
        }
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard let pendingData = lock.withLock({ pending[ObjectIdentifier(item)] }),
              pendingData.group.wait(timeout: .now() + Self.maximumWait) == .success,
              let data = pendingData.data else {
            return
        }
        item.setData(data, forType: type)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        lock.withLock { pending.removeAll() }
    }

    /// Uses the nonisolated loaders, which never hop to the main actor. The main thread may be
    /// the one waiting for this result, so a main-actor hop here would stall until the timeout.
    private static func load(_ content: Content) async -> Data? {
        switch content {
        case let .image(id, _):
            return await ClipboardViewModel.loadStoredImageData(id: id)
        case let .mergedText(entries):
            let text = await ClipboardMultiItemPlan.mergedText(
                for: entries,
                loadPlainText: ClipboardViewModel.loadStoredPlainText
            )
            return text.isEmpty ? nil : Data(text.utf8)
        }
    }
}

extension ClipboardViewModel: ClipboardMultiItemDragProviding {
    func canBeginMultiItemDrag() -> Bool {
        guard let hoveredItemID else { return false }
        return selectedItemIDs.count > 1 && selectedItemIDs.contains(hoveredItemID)
    }

    func beginMultiItemDrag(from view: NSView, event: NSEvent) -> Bool {
        let items = selectedItemsForBatchAction
        guard items.count > 1 else { return false }

        // Keep the selection; the mouse-down would otherwise narrow it to one item.
        pendingSelectionCollapseTask?.cancel()
        pendingSelectionCollapseTask = nil
        draggedItemIDs = items.map(\.id)

        return ClipboardMultiItemDragSession.begin(
            items: items,
            entries: items.map(multiItemEntry(for:)),
            from: view,
            event: event,
            onEnd: { [weak self] in
                self?.draggedItemIDs = []
            }
        )
    }
}
