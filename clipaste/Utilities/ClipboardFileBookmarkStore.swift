import Foundation

/// Keeps a security-scoped bookmark for every copied file, so the sandboxed app can still
/// grant other apps access to that file when it is pasted from history later.
///
/// The pasteboard only gives a sandboxed reader temporary access to a copied file. Once the
/// clipboard holds something else, a stored path alone is a path nobody can open. Bookmarks
/// are created while that access is still live and resolved again at paste time.
///
/// Bookmarks only work on the Mac that created them, so they live in a local folder keyed by
/// file path instead of the synced store.
enum ClipboardFileBookmarkStore {
    enum Resolution: Equatable {
        /// No bookmark was saved for this file (records from before this change, or other devices).
        case noBookmark
        /// The bookmark resolved; the URL follows the file if it was moved or renamed.
        case resolved(URL)
        /// A bookmark exists but the file can no longer be found.
        case fileUnavailable
    }

    nonisolated
    static func saveBookmark(
        forFileURLString rawValue: String?,
        directory: URL = defaultDirectory
    ) {
        guard let fileURL = ClipboardFileReference.resolvedURL(from: rawValue),
              let bookmarkData = makeBookmarkData(for: fileURL) else {
            return
        }

        write(bookmarkData, forKey: storageKey(for: fileURL), directory: directory)
    }

    nonisolated
    static func resolve(
        fileURLString rawValue: String?,
        directory: URL = defaultDirectory
    ) -> Resolution {
        guard let fileURL = ClipboardFileReference.resolvedURL(from: rawValue) else {
            return .noBookmark
        }

        let key = storageKey(for: fileURL)
        guard let bookmarkData = try? Data(contentsOf: bookmarkFileURL(forKey: key, directory: directory)) else {
            return .noBookmark
        }

        var isStale = false
        guard let resolvedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            // Runs on the main thread at paste time: never try to mount a network volume here.
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return .fileUnavailable
        }

        if isStale {
            // A moved or renamed file still resolves, but the bookmark should be rebuilt
            // from the new location while we hold access to it.
            let didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
            if let refreshedData = makeBookmarkData(for: resolvedURL) {
                write(refreshedData, forKey: key, directory: directory)
            }
            if didStartAccessing {
                resolvedURL.stopAccessingSecurityScopedResource()
            }
        }

        return .resolved(resolvedURL)
    }

    struct AccessibleFile: Sendable {
        let url: URL
        /// When true, wrap pasteboard writes in `startAccessingSecurityScopedResource()`
        /// so the receiving app gets its own sandbox extension for the file.
        let isSecurityScoped: Bool
    }

    /// The URL to hand to another app for a stored file reference, or nil when the file is gone.
    nonisolated
    static func accessibleFile(
        forFileURLString rawValue: String?,
        directory: URL = defaultDirectory
    ) -> AccessibleFile? {
        switch resolve(fileURLString: rawValue, directory: directory) {
        case let .resolved(url):
            return AccessibleFile(url: url, isSecurityScoped: true)
        case .fileUnavailable:
            return nil
        case .noBookmark:
            return ClipboardFileReference.resolvedURL(from: rawValue)
                .map { AccessibleFile(url: $0, isSecurityScoped: false) }
        }
    }

    nonisolated
    static var defaultDirectory: URL {
        let fileManager = FileManager.default
        let baseDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return baseDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "clipaste", isDirectory: true)
            .appendingPathComponent("FileBookmarks", isDirectory: true)
    }

    nonisolated
    private static func makeBookmarkData(for fileURL: URL) -> Data? {
        // Prefer read-write so targets that move or edit the file keep working; fall back to
        // read-only when the pasteboard only granted read access.
        for options: URL.BookmarkCreationOptions in [
            [.withSecurityScope],
            [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
        ] {
            if let data = try? fileURL.bookmarkData(
                options: options,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                return data
            }
        }
        return nil
    }

    nonisolated
    private static func storageKey(for fileURL: URL) -> String {
        CryptoHelper.generateHash(for: fileURL.standardizedFileURL.path)
    }

    nonisolated
    private static func bookmarkFileURL(forKey key: String, directory: URL) -> URL {
        directory.appendingPathComponent(key, isDirectory: false).appendingPathExtension("bookmark")
    }

    nonisolated
    private static func write(_ bookmarkData: Data, forKey key: String, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? bookmarkData.write(to: bookmarkFileURL(forKey: key, directory: directory), options: .atomic)
    }
}
