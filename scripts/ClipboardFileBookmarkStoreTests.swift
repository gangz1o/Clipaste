import Foundation

@main
enum ClipboardFileBookmarkStoreTests {
    static func main() throws {
        let fileManager = FileManager.default
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("clipaste-bookmark-tests-\(UUID().uuidString)", isDirectory: true)
        let bookmarkDirectory = workDirectory.appendingPathComponent("FileBookmarks", isDirectory: true)
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workDirectory) }

        let original = workDirectory.appendingPathComponent("clip video.mov")
        try Data("video".utf8).write(to: original)
        let storedValue = (original as NSURL).absoluteString!

        precondition(
            ClipboardFileBookmarkStore.resolve(fileURLString: storedValue, directory: bookmarkDirectory) == .noBookmark,
            "A file that was never captured has no bookmark"
        )

        ClipboardFileBookmarkStore.saveBookmark(forFileURLString: storedValue, directory: bookmarkDirectory)
        guard case let .resolved(resolvedURL) = ClipboardFileBookmarkStore.resolve(
            fileURLString: storedValue,
            directory: bookmarkDirectory
        ) else {
            preconditionFailure("A captured file must resolve")
        }
        precondition(resolvedURL.standardizedFileURL.path == original.standardizedFileURL.path)

        // A plain path (the form older records may hold) maps to the same bookmark.
        guard case .resolved = ClipboardFileBookmarkStore.resolve(
            fileURLString: original.path,
            directory: bookmarkDirectory
        ) else {
            preconditionFailure("Path and file URL forms must share a bookmark")
        }

        let renamed = workDirectory.appendingPathComponent("renamed.mov")
        try fileManager.moveItem(at: original, to: renamed)
        guard case let .resolved(movedURL) = ClipboardFileBookmarkStore.resolve(
            fileURLString: storedValue,
            directory: bookmarkDirectory
        ) else {
            preconditionFailure("A renamed file must still resolve")
        }
        precondition(
            movedURL.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path,
            "Bookmark must follow the renamed file, got \(movedURL.path)"
        )

        try fileManager.removeItem(at: renamed)
        precondition(
            ClipboardFileBookmarkStore.resolve(fileURLString: storedValue, directory: bookmarkDirectory) == .fileUnavailable,
            "A deleted file must be reported as unavailable"
        )

        ClipboardFileBookmarkStore.saveBookmark(
            forFileURLString: workDirectory.appendingPathComponent("missing.mov").path,
            directory: bookmarkDirectory
        )
        precondition(
            ClipboardFileBookmarkStore.resolve(
                fileURLString: workDirectory.appendingPathComponent("missing.mov").path,
                directory: bookmarkDirectory
            ) == .noBookmark,
            "No bookmark is saved for a file that does not exist"
        )

        print("ClipboardFileBookmarkStoreTests passed")
    }
}
