import AppKit

extension ClipboardViewModel {
    /// Double-click and Return: pastes the whole selection when `item` is part of a
    /// multi-selection, otherwise just `item`.
    func pasteSelectionOrItem(_ item: ClipboardItem) {
        pendingSelectionCollapseTask?.cancel()
        pendingSelectionCollapseTask = nil

        let selectedItems = selectedItemsForBatchAction
        guard selectedItems.count > 1, selectedItems.contains(where: { $0.id == item.id }) else {
            pasteToActiveApp(item: item)
            return
        }

        if suppressedPasteItemIDs.remove(item.id) != nil {
            return
        }

        pasteItems(selectedItems)
    }

    func handlePrimaryClickSelection(for itemID: UUID) {
        let isCommand = currentModifierFlags.contains(.command)
        let isShift = currentModifierFlags.contains(.shift)
        pendingSelectionCollapseTask?.cancel()
        pendingSelectionCollapseTask = nil

        // A plain click on an item that is already part of a multi-selection would narrow the
        // selection to that item before the second click of a double-click arrives. Wait out the
        // double-click interval first so the double-click can paste everything selected.
        if !isCommand, !isShift, selectedItemIDs.count > 1, selectedItemIDs.contains(itemID) {
            // The second click of a double-click pastes the selection; keep it intact.
            guard (NSApp.currentEvent?.clickCount ?? 1) < 2 else { return }

            let selectionAtClick = selectedItemIDs
            pendingSelectionCollapseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                // Skip if the selection changed meanwhile (Cmd+A, arrow keys, another click).
                guard !Task.isCancelled, let self, self.selectedItemIDs == selectionAtClick else { return }
                self.pendingSelectionCollapseTask = nil
                self.handleSelection(id: itemID, isCommand: false, isShift: false)
            }
            return
        }

        handleSelection(id: itemID, isCommand: isCommand, isShift: isShift)
    }

    func pasteItems(_ items: [ClipboardItem]) {
        guard let plan = ClipboardMultiItemPlan.make(for: items.map(multiItemEntry(for:))) else { return }

        Task { @MainActor in
            let didWrite: Bool
            switch plan {
            case let .files(references):
                didWrite = PasteEngine.shared.writeFileReferencesToPasteboard(references)
            case let .images(ids):
                var images: [Data] = []
                for id in ids {
                    if let data = await StorageManager.shared.loadImageData(id: id) {
                        images.append(data)
                    }
                }
                didWrite = PasteEngine.shared.writeImagesToPasteboard(images)
            case let .mergedText(entries):
                // StorageManager reads off the main thread, so SwiftData never runs on it here.
                let text = await ClipboardMultiItemPlan.mergedText(for: entries) { id in
                    await StorageManager.shared.loadPlainText(id: id)
                }
                if text.isEmpty {
                    didWrite = false
                } else {
                    PasteEngine.shared.writePlainTextToPasteboard(text: text)
                    didWrite = true
                }
            }

            guard didWrite else { return }

            let autoPaste = UserDefaults.standard.object(forKey: "autoPasteToActiveApp") as? Bool ?? true
            if autoPaste {
                PasteEngine.shared.hidePanelAndPaste()
            } else {
                ClipboardPanelManager.shared.forceHidePanel()
            }
        }
    }

    func multiItemEntry(for item: ClipboardItem) -> ClipboardMultiItemPlan.Entry {
        switch item.contentType {
        case .fileURL:
            return .init(id: item.id, kind: .file, fileReference: item.fileURL)
        case .image:
            return .init(id: item.id, kind: .image)
        case .text, .link, .code, .color:
            return .init(id: item.id, kind: .text, inlineText: fullVisibleText(for: item))
        }
    }

    func updateHoveredItem(_ itemID: UUID, isHovering: Bool) {
        if isHovering {
            hoveredItemID = itemID
        } else if hoveredItemID == itemID {
            hoveredItemID = nil
        }
    }

    /// Reads plain text without touching the main actor. Only call these from a detached task:
    /// awaited from the main actor, the SwiftData fetch would run on the main thread.
    nonisolated
    static func loadStoredPlainText(id: UUID) async -> String? {
        let actor = ClipboardStoreActor(modelContainer: StorageManager.shared.container)
        return await actor.loadPlainText(id: id)
    }

    nonisolated
    static func loadStoredImageData(id: UUID) async -> Data? {
        let actor = ClipboardStoreActor(modelContainer: StorageManager.shared.container)
        return await actor.loadImageData(id: id)
    }
}
