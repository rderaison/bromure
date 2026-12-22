import AppKit
import Foundation
import Testing
@testable import bromure_ac

/// Board: images drop into the composers but ⌘V of one does nothing. The
/// composer is a plain-text view, so AppKit kept Paste disabled while the
/// clipboard held only an image.
@Suite("Pasting an image into the composer")
@MainActor
struct ComposerImagePasteTests {
    private func board() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("bromure-test-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    private func pngBytes() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func tiffBytes() -> Data { NSBitmapImageRep(data: pngBytes())!.tiffRepresentation! }

    private func view(_ pb: NSPasteboard, accepts: Bool = true) -> (ComposerNSTextView, () -> [DroppedFile]) {
        let tv = ComposerNSTextView(font: .systemFont(ofSize: 13), lineSpacing: 3)
        tv.pasteboard = pb
        var got: [DroppedFile] = []
        tv.acceptsPastedFiles = { accepts }
        tv.onPasteFiles = { got += $0; return accepts }
        return (tv, { got })
    }

    private func pasteEnabled(_ tv: ComposerNSTextView) -> Bool {
        tv.validateUserInterfaceItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
    }

    @Test("a screenshot on the clipboard: Paste is enabled and attaches it as a PNG")
    func screenshot() {
        let pb = board()
        pb.setData(pngBytes(), forType: .png)
        pb.setData(tiffBytes(), forType: .tiff)
        let (tv, got) = view(pb)
        #expect(pasteEnabled(tv))
        tv.paste(nil)
        #expect(got().count == 1)
        #expect(got().first?.isImage == true)
        #expect(got().first?.name == "pasted-image.png")
        #expect(got().first?.data == pngBytes())
        #expect(tv.string.isEmpty)
    }

    @Test("TIFF only (a copy from Preview) is converted to PNG")
    func tiffOnly() {
        let pb = board()
        pb.setData(tiffBytes(), forType: .tiff)
        let (tv, got) = view(pb)
        tv.paste(nil)
        #expect(got().first?.name == "pasted-image.png")
        #expect(DroppedFile.imageExtension(of: got().first?.data ?? Data()) == "png")
    }

    @Test("a browser's Copy Image (the image with its URL) attaches the image")
    func browserCopy() {
        let pb = board()
        pb.declareTypes([.png, .string], owner: nil)
        pb.setData(pngBytes(), forType: .png)
        pb.setString("https://example.com/cat.png", forType: .string)
        let (tv, got) = view(pb)
        tv.paste(nil)
        #expect(got().count == 1)
        #expect(tv.string.isEmpty)
    }

    @Test("text beside a picture of it (spreadsheet cells) pastes as text")
    func textWins() {
        let pb = board()
        pb.declareTypes([.string, .tiff], owner: nil)
        pb.setString("42", forType: .string)
        pb.setData(tiffBytes(), forType: .tiff)
        let (tv, got) = view(pb)
        #expect(DroppedFile.pastedImageType(on: pb) == nil)
        tv.paste(nil)   // AppKit's own text paste (it reads the general pasteboard)
        #expect(got().isEmpty)
    }

    @Test("copied files paste as their paths, as before (the send attaches them)")
    func finderCopy() {
        let pb = board()
        pb.writeObjects([URL(fileURLWithPath: "/tmp/x.png") as NSURL])
        pb.setData(pngBytes(), forType: .png)
        let (tv, got) = view(pb)
        #expect(DroppedFile.pastedImageType(on: pb) == nil)
        tv.paste(nil)
        #expect(got().isEmpty)
    }

    @Test("a composer that takes no attachments keeps Paste disabled for an image")
    func notWanted() {
        let pb = board()
        pb.setData(pngBytes(), forType: .png)
        let (tv, got) = view(pb, accepts: false)
        // AppKit's own answer, which reads the general pasteboard: whatever
        // was last copied on this Mac.
        let plain = NSTextView(frame: .zero)
        plain.isRichText = false
        let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        #expect(pasteEnabled(tv) == plain.validateUserInterfaceItem(item))
        tv.paste(nil)
        #expect(got().isEmpty)
    }

    @Test("lone URL detection")
    func loneURL() {
        #expect(DroppedFile.isLoneURL(""))
        #expect(DroppedFile.isLoneURL(" https://a.b/c.png\n"))
        #expect(!DroppedFile.isLoneURL("42"))
        #expect(!DroppedFile.isLoneURL("see https://a.b"))
        #expect(!DroppedFile.isLoneURL("javascript:alert(1)"))
    }
}
