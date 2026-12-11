import Foundation

@main
enum ClipboardMultiItemPlanTests {
    typealias Plan = ClipboardMultiItemPlan
    typealias Entry = ClipboardMultiItemPlan.Entry

    static func main() async {
        let fileA = Entry(id: UUID(), kind: .file, fileReference: "file:///tmp/a.mov")
        let fileB = Entry(id: UUID(), kind: .file, fileReference: "file:///tmp/b%20c.pdf")
        let imageA = Entry(id: UUID(), kind: .image)
        let imageB = Entry(id: UUID(), kind: .image)
        let shortText = Entry(id: UUID(), kind: .text, inlineText: "first")
        let longText = Entry(id: UUID(), kind: .text)
        let emptyText = Entry(id: UUID(), kind: .text, inlineText: "")

        precondition(Plan.make(for: []) == nil, "Nothing selected means nothing to paste")
        precondition(
            Plan.make(for: [fileA, fileB]) == .files(["file:///tmp/a.mov", "file:///tmp/b%20c.pdf"]),
            "All files paste as files, in order"
        )
        precondition(Plan.make(for: [imageA, imageB]) == .images([imageA.id, imageB.id]), "All images paste as images")
        precondition(
            Plan.make(for: [shortText, imageA, fileA]) == .mergedText([shortText, fileA]),
            "A mixed selection merges text and skips images"
        )

        let loadedID = longText.id
        let merged = await Plan.mergedText(for: [shortText, emptyText, longText, fileB, imageA]) { id in
            id == loadedID ? "loaded from storage" : nil
        }
        precondition(
            merged == "first\n\nloaded from storage\n\n/tmp/b c.pdf",
            "Merged text keeps order, loads long text, uses file paths, and skips empty parts: \(merged)"
        )

        print("ClipboardMultiItemPlanTests passed")
    }
}
