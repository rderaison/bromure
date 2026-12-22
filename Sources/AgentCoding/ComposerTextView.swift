#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The chat composer's text area on macOS. SwiftUI's vertical TextField
// keeps the field editor's text container at the width it had when
// editing began: open the browser or Files pane beside a chat while
// typing and the text runs off the field's edge; start typing while the
// pane is open, close it, and the text keeps to half the field. A real
// NSTextView whose container tracks its width re-wraps on every resize.

/// Grows with its text from one line to `maxLines`, then scrolls. Return
/// submits; Option-Return and Shift-Return insert a newline. Reports the
/// height it wants through `height` (the host frames it to that), and its
/// focus through `focused` (the host's accent border).
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var font: NSFont = .systemFont(ofSize: 13.5)
    var lineSpacing: CGFloat = 3
    var maxLines: Int = 12
    var disabled = false
    /// Take the keyboard when the view lands in its window — if nothing
    /// more specific than an ancestor holds it (a search field elsewhere
    /// in the window keeps it).
    var autofocus = false
    /// Take the keyboard when the view lands in its window, whatever holds
    /// it: an editor the user just asked for (the dashboard's notes).
    var takesFocus = false
    @Binding var height: CGFloat
    @Binding var focused: Bool
    var onKey: ((ComposerKey) -> Bool)? = nil
    var onSubmit: () -> Void = {}
    /// ⌘V of an image (a screenshot, "Copy Image" in a browser): attached
    /// as a dropped file would be. nil: the field takes text only.
    var onPasteFiles: (([DroppedFile]) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Takes typing and pasted files: not `disabled`, and not under a
    /// SwiftUI `.disabled`.
    static func editable(disabled: Bool, enabled: Bool) -> Bool { !disabled && enabled }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let textView = ComposerNSTextView(font: font, lineSpacing: lineSpacing)
        textView.delegate = coordinator
        textView.placeholder = placeholder
        // `.disabled` on the view (a send waiting on a drop) locks it too:
        // the NSTextView doesn't read SwiftUI's environment by itself, so a
        // "locked" composer still took typing and pasted files (CWE-362).
        textView.isEditable = Self.editable(disabled: disabled, enabled: context.environment.isEnabled)
        textView.string = text
        textView.onKey = { [weak coordinator] key in coordinator?.parent.onKey?(key) ?? false }
        textView.onSubmit = { [weak coordinator] in coordinator?.parent.onSubmit() }
        textView.onPasteFiles = { [weak coordinator] files in
            guard let paste = coordinator?.parent.onPasteFiles else { return false }
            paste(files)
            return true
        }
        textView.acceptsPastedFiles = { [weak coordinator] in coordinator?.parent.onPasteFiles != nil }
        textView.onFocusChange = { [weak coordinator] focused in coordinator?.setFocused(focused) }
        coordinator.shown = text
        let scroll = ComposerScrollView()
        scroll.documentView = textView
        // Only once the text passes `maxLines` (see `remeasure`).
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.verticalScrollElasticity = .none
        // A new width (a pane opened or closed beside the chat): the
        // container has already tracked it; the height may now differ.
        scroll.onLayout = { [weak coordinator] in coordinator?.remeasure() }
        scroll.onAttach = { [weak coordinator] in coordinator?.focusIfFree() }
        coordinator.textView = textView
        coordinator.scrollView = scroll
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        textView.placeholder = placeholder
        textView.isEditable = Self.editable(disabled: disabled, enabled: context.environment.isEnabled)
        // A programmatic change (the palette completing a command, a send
        // clearing the field) — never an echo of what was just typed.
        if !coordinator.pushingText, !coordinator.isShowing(text) {
            textView.string = text
            coordinator.shown = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            coordinator.remeasure()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: ComposerNSTextView?
        weak var scrollView: NSScrollView?
        /// Set while the typed text is pushed to the binding, so the update
        /// pass that follows doesn't write it back into the view.
        var pushingText = false

        init(_ parent: ComposerTextView) { self.parent = parent }

        /// What the view holds, as the native string last pushed to (or
        /// taken from) the binding.
        var shown = ""

        /// Whether the view already shows `text`. Never `textView.string !=
        /// text`: that string is the text storage's own, bridged lazily, and
        /// Swift's `==` normalizes Unicode as it goes — on a 200 KB paste
        /// with accents, milliseconds per keystroke, reading the storage a
        /// character at a time. The same buffer is equal at once; otherwise
        /// the UTF-8 bytes decide.
        func isShowing(_ text: String) -> Bool {
            ComposerText.same(text, shown)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            // A native copy: a bridged `textView.string` handed to SwiftUI is
            // compared (on every update, by every view that holds the
            // binding) through the storage, slowly.
            let text = ComposerText.native(textView.string)
            shown = text
            pushingText = true
            parent.text = text
            pushingText = false
            remeasure()
        }

        func setFocused(_ focused: Bool) {
            guard parent.focused != focused else { return }
            parent.focused = focused
        }

        private var focusedOnAttach = false

        /// First time in a window, with `autofocus`: take the keyboard
        /// unless a view that isn't one of our ancestors has it. Deferred a
        /// turn so the host's own first-responder pass has run.
        func focusIfFree() {
            guard parent.autofocus || parent.takesFocus, !focusedOnAttach,
                  let textView, textView.window != nil else { return }
            focusedOnAttach = true
            let takes = parent.takesFocus
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                let free: Bool
                switch window.firstResponder {
                case nil: free = true
                case let w as NSWindow: free = w === window
                case let v as NSView: free = textView.isDescendant(of: v)
                default: free = false
                }
                if free || takes { window.makeFirstResponder(textView) }
            }
        }

        /// The height the text wants at the current width: one line at
        /// least, `maxLines` at most. Pushed to the binding when it moves —
        /// off the current pass, since layout can land mid-update.
        ///
        /// The scroller is there only past `maxLines`. A legacy scroller
        /// (scroll bars shown "Always", or a mouse attached) takes width
        /// from the text: kept on below the cap, any overflow brought it
        /// up, the narrower text wanted a line more, the taller frame sent
        /// it away, the wider text wanted a line less — the box flipped
        /// between two heights on every layout pass (issue #52). Shown
        /// only once the frame is capped, a narrower text only wants more
        /// lines, so it stays capped and the scroller stays.
        func remeasure() {
            guard let textView, let layout = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layout.ensureLayout(for: container)
            let line = layout.defaultLineHeight(for: parent.font) + parent.lineSpacing
            let used = layout.usedRect(for: container).height
            let cap = line * CGFloat(parent.maxLines)
            let wanted = ceil(min(max(used, line), cap) + textView.textContainerInset.height * 2)
            let scrolls = used > cap + 0.5
            if let scrollView, scrollView.hasVerticalScroller != scrolls {
                DispatchQueue.main.async { [weak scrollView] in scrollView?.hasVerticalScroller = scrolls }
            }
            guard abs(wanted - parent.height) > 0.5 else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, abs(wanted - self.parent.height) > 0.5 else { return }
                self.parent.height = wanted
            }
        }
    }
}

/// The composer's text, fast to compare and to hand around.
enum ComposerText {
    /// `s` as a native, contiguous UTF-8 string (a bridged NSString's
    /// characters copied once).
    static func native(_ s: String) -> String {
        var s = s
        s.makeContiguousUTF8()
        return s
    }

    /// Whether this edit could be a file dropped on the field, which arrives as
    /// its path: more went in at one spot than one key inserts. By what was
    /// inserted, not how the length moved, since a drop can replace a selection
    /// longer than itself. Wrong the safe way: an emoji only costs one check.
    static func mayBeDrop(from old: String, to new: String) -> Bool {
        insertedBytes(from: old, to: new) > 4
    }

    /// How many bytes of `new` aren't in the prefix and suffix it shares with `old`.
    static func insertedBytes(from old: String, to new: String) -> Int {
        var old = old, new = new
        return old.withUTF8 { a in
            new.withUTF8 { b in
                var prefix = 0
                let limit = min(a.count, b.count)
                while prefix < limit, a[prefix] == b[prefix] { prefix += 1 }
                var suffix = 0
                while suffix < limit - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
                return b.count - prefix - suffix
            }
        }
    }

    /// Same characters, byte for byte — no Unicode normalization (a
    /// composed and a decomposed "é" differ, which is right for "did the
    /// field change?").
    static func same(_ a: String, _ b: String) -> Bool {
        var a = a, b = b
        guard a.utf8.count == b.utf8.count else { return false }
        return a.withUTF8 { x in
            b.withUTF8 { y in
                x.isEmpty || (x.baseAddress == y.baseAddress) || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0
            }
        }
    }
}

/// The scroll view around the composer's text: tells the coordinator when
/// it was laid out, which is when its width may have changed.
extension View {
    /// Shift-Return inserts a newline in a vertical `TextField`. SwiftUI's
    /// field binds Return to submit and Option-Return to a newline, and
    /// drops Shift-Return; the key reaches `onKeyPress` before the field
    /// editor, which inserts the newline the way Option-Return does.
    func shiftReturnInsertsNewline() -> some View {
        onKeyPress(keys: [.return]) { press in
            guard press.modifiers.contains(.shift),
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return .ignored }
            editor.insertNewlineIgnoringFieldEditor(nil)
            return .handled
        }
    }
}

final class ComposerScrollView: NSScrollView {
    var onLayout: () -> Void = {}
    var onAttach: () -> Void = {}
    override func layout() {
        super.layout()
        onLayout()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onAttach() }
    }
}

/// Plain-text editing tuned for prompts: no smart quotes or dashes (code
/// goes through here), a placeholder while empty, and the key routing the
/// composer's contract asks for.
final class ComposerNSTextView: NSTextView {
    var placeholder = "" { didSet { needsDisplay = true } }
    var onKey: ((ComposerKey) -> Bool)?
    var onSubmit: () -> Void = {}
    var onFocusChange: (Bool) -> Void = { _ in }
    /// Takes an image pasted with ⌘V; false: not wanted here.
    var onPasteFiles: ([DroppedFile]) -> Bool = { _ in false }
    var acceptsPastedFiles: () -> Bool = { false }
    /// Where ⌘V reads from (tests use a private one).
    var pasteboard: NSPasteboard = .general

    init(font: NSFont, lineSpacing: CGFloat) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        self.font = font
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        defaultParagraphStyle = style
        typingAttributes = [.font: font, .paragraphStyle: style, .foregroundColor: NSColor.labelColor]
        textColor = .labelColor
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFontPanel = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isContinuousSpellCheckingEnabled = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 0, height: 2)
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0),
                             y: textContainerOrigin.y)
        (placeholder as NSString).draw(
            at: origin,
            withAttributes: [.font: font, .foregroundColor: NSColor.placeholderTextColor])
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange(false) }
        return ok
    }

    /// A plain-text view pastes no image, so AppKit leaves Paste disabled
    /// (and ⌘V does nothing) while the clipboard holds only one. Here an
    /// image goes to the host as an attachment instead.
    override func paste(_ sender: Any?) {
        if isEditable, acceptsPastedFiles(), let image = DroppedFile.pastedImage(from: pasteboard) {
            if onPasteFiles([image]) { return }
        }
        super.paste(sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable, acceptsPastedFiles(),
           DroppedFile.pastedImageType(on: pasteboard) != nil {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(insertNewline(_:)):
            // Shift-Return reaches here as a plain insertNewline: — AppKit
            // binds only Option-Return to a distinct selector.
            if let e = NSApp.currentEvent, e.type == .keyDown,
               e.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift {
                insertText("\n", replacementRange: selectedRange())
                return
            }
            if onKey?(.enter) == true { return }
            onSubmit()
        case #selector(insertNewlineIgnoringFieldEditor(_:)), #selector(insertLineBreak(_:)):
            insertText("\n", replacementRange: selectedRange())
        case #selector(moveUp(_:)):
            if onKey?(.up) == true { return }
            super.doCommand(by: selector)
        case #selector(moveDown(_:)):
            if onKey?(.down) == true { return }
            super.doCommand(by: selector)
        case #selector(insertTab(_:)):
            if onKey?(.tab) == true { return }
            window?.selectNextKeyView(nil)
        case #selector(insertBacktab(_:)):
            window?.selectPreviousKeyView(nil)
        case #selector(cancelOperation(_:)):
            if onKey?(.escape) == true { return }
            super.doCommand(by: selector)
        default:
            super.doCommand(by: selector)
        }
    }
}

extension DroppedFile {
    /// Image formats a paste is taken in, best first. TIFF last: it's what
    /// AppKit puts beside everything, and it's converted to PNG.
    static let pastedImageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        .tiff,
    ]

    /// The image type a ⌘V would attach from `pb`, or nil when the paste is
    /// text: copied files (a Finder copy pastes their paths, which the send
    /// turns into attachments), or real text beside the image (cells from
    /// a spreadsheet carry a picture of themselves). A lone URL beside the
    /// image is a browser's "Copy Image" and doesn't count as text.
    static func pastedImageType(on pb: NSPasteboard) -> NSPasteboard.PasteboardType? {
        let types = pb.types ?? []
        guard let type = pastedImageTypes.first(where: types.contains) else { return nil }
        if types.contains(.fileURL) { return nil }
        if types.contains(.string), let s = pb.string(forType: .string), !isLoneURL(s) { return nil }
        return type
    }

    /// The image on `pb` as an attachment (see `pastedImageType`), or nil.
    static func pastedImage(from pb: NSPasteboard) -> DroppedFile? {
        guard let type = pastedImageType(on: pb), var data = pb.data(forType: type) else { return nil }
        var typeID = type.rawValue
        if type == .tiff {
            guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { return nil }
            data = png
            typeID = UTType.png.identifier
        }
        guard data.count <= maxBytes else {
            NSSound.beep()
            return nil
        }
        return DroppedFile(name: imageName(suggested: nil, data: data, typeID: typeID), data: data, isImage: true)
    }

    /// Blank, or one URL with a scheme and nothing else.
    static func isLoneURL(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        guard !t.contains(where: \.isWhitespace), let u = URL(string: t), let scheme = u.scheme?.lowercased() else { return false }
        return ["http", "https", "file", "data", "blob"].contains(scheme)
    }
}
#endif
