import Cocoa
import Foundation
import PDFKit
import SandboxEngine
import BrowserBridges
import SwiftUI
@preconcurrency import Virtualization

extension BrowserSession {
    /// Run a native-chrome browser shortcut (⌘T/⌘W/⌘L/⌘R/⌘P/⌘[/⌘]). Called
    /// from two paths that are mutually exclusive by focus:
    ///   • the host key monitor, when the macOS side (e.g. the URL bar) has
    ///     focus and the chord reaches AppKit;
    ///   • TabBridge.onShortcut, when the VM has keyboard focus — Openbox in
    ///     the guest grabs the chord (so Chromium never acts on it) and bounces
    ///     it back over vsock. This is the only reliable way to own the chord
    ///     while the guest holds the keyboard: the VZ view forwards captured
    ///     keys to the guest before our monitor / performKeyEquivalent can
    ///     swallow them.
    /// Keeping both paths on this one method means the finicky ⌘T focus-grab
    /// logic can't drift between them.
    /// Re-render the tab-bar profile chip (roster or open-window set
    /// changed). Also refreshes the name / colour in case the profile
    /// itself was edited.
    @MainActor func refreshProfileChip() {
        guard let model = nativeTabBar?.model, let profile else { return }
        if let delegate = NSApp.delegate as? GUIAppDelegate,
           let fresh = delegate.state.profileManager.profile(withID: profile.id) {
            model.profileName = fresh.name
            model.profileColor = fresh.color
        }
        model.profileVersion &+= 1
    }

    @MainActor
    func performNativeChromeShortcut(_ key: String) {
        // ⌘H bounced from the guest (Openbox grabs Ctrl+H so Chromium never
        // opens its History page). Hide Bromure, matching macOS ⌘H — same
        // outcome as the host key monitor's plain-⌘H path for when a macOS
        // window, not the VM, holds focus. Needs no tab state, so handle it
        // before the guard. Deferred a runloop tick (a direct hide from key
        // processing races and loses).
        if key == "h" {
            DispatchQueue.main.async { NSApp.hide(nil) }
            return
        }
        if key == "history" {
            navigateActiveTab(to: "chrome://history/")
            return
        }
        // Guest Openbox grabs these before Chromium consumes them. Dispatch
        // the actual menu equivalent so validation and app action semantics
        // stay identical to shortcuts typed into the native address field.
        if let chord = Self.nativeMenuShortcutChords[key] {
            guard !closing else { return }
            window.makeKeyAndOrderFront(nil)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: chord.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: chord.character, charactersIgnoringModifiers: chord.character,
                isARepeat: false, keyCode: 0) {
                _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            }
            return
        }
        guard let bridge = tabBridge, let tabModel = nativeTabBar?.model else { return }
        switch key {
        case "t":
            // Resign vmView and have it decline first responder so the new
            // tab's address field wins the focus race; forceFocusURLField then
            // settles focus on it. (Same as the ⌘T monitor path.)
            (vmView as? PrecisionScrollVMView)?.declinesFirstResponder = true
            window.makeFirstResponder(nil)
            bridge.newTab(url: "about:blank")
            tabModel.pendingFocusOnActiveChange = true
            Self.forceFocusURLField(window: window, model: tabModel)
        case "l":
            if let field = tabModel.addressField,
               let editor = field.currentEditor() as? NSTextView,
               field.window?.firstResponder === editor {
                editor.selectAll(nil)
            } else {
                (vmView as? PrecisionScrollVMView)?.declinesFirstResponder = true
                window.makeFirstResponder(nil)
                Self.forceFocusURLField(window: window, model: tabModel)
            }
        case "r":
            if let id = tabModel.activeTab?.id { bridge.reload(id: id) }
        case "[":
            if let id = tabModel.activeTab?.id { bridge.back(id: id) }
        case "]":
            if let id = tabModel.activeTab?.id { bridge.forward(id: id) }
        case "{", "}":
            // ⇧⌘[ / ⇧⌘] → previous / next tab (Safari convention), wrapping
            // around the ends like ⌘1–9 jumps. "{" = previous, "}" = next.
            let tabs = tabModel.tabs
            guard tabs.count > 1,
                  let activeId = tabModel.activeTab?.id,
                  let cur = tabs.firstIndex(where: { $0.id == activeId }) else { break }
            let delta = (key == "{") ? -1 : 1
            let target = tabs[(cur + delta + tabs.count) % tabs.count]
            tabModel.markActiveLocally(target.id)
            bridge.activate(id: target.id)
        case "w":
            if tabModel.tabs.count > 1 { bridge.closeActive() } else { window.performClose(nil) }
        case "p":
            printActiveTab()
        default:
            break
        }
    }

    /// Open Chromium's bookmark manager (⌥⌘B / menu) by navigating the
    /// active tab to chrome://bookmarks — the host owns the chord in
    /// native-tabs mode, so there's no in-guest accelerator to lean on.
    @MainActor
    func openBookmarksManager() {
        navigateActiveTab(to: "chrome://bookmarks/")
    }

    /// Point the active tab (or the first tab, if the active flag is lagging)
    /// at `url`. Used by the Bookmarks menu items and the bookmark manager.
    @MainActor
    func navigateActiveTab(to url: String) {
        guard let bridge = tabBridge,
              let id = nativeTabBar?.model.activeTab?.id
                        ?? nativeTabBar?.model.tabs.first?.id else { return }
        bridge.navigate(id: id, url: url)
    }

    /// Pull the current bookmark tree from the guest's tab-agent.
    @MainActor
    func loadBookmarks() async -> TabBridge.BookmarkTree? {
        await tabBridge?.fetchBookmarks()
    }

    /// Pull the current session history from the guest's tab-agent.
    @MainActor
    func loadHistory() async -> TabBridge.HistoryLists? {
        await tabBridge?.fetchHistory()
    }

    /// Whether ⌘P / File ▸ Print should be available for this session: the
    /// profile must allow printing and the native-tabs bridge must be live
    /// (printing rides on the tab-agent's CDP connection).
    @MainActor
    var canPrint: Bool {
        (profile?.settings.allowPrinting ?? false) && tabBridge != nil
    }

    /// Render the active tab to PDF in the guest and hand it to macOS's
    /// print pipeline. No-ops when the profile disallows printing — which
    /// also keeps Chromium's own (invisible, hidden-chrome) print dialog
    /// suppressed. The PDF bytes never touch disk on host or guest.
    @MainActor
    func printActiveTab() {
        guard canPrint, let bridge = tabBridge else {
            NSLog("[Bromure print] aborting: canPrint=\(canPrint) hasBridge=\(tabBridge != nil)")
            return
        }
        // The host's per-tab `active` flag is fed by a 400 ms poll and can
        // lag a spontaneous focus change, so fall back to the first tab
        // rather than silently no-op when nothing reads as active.
        guard let id = nativeTabBar?.model.activeTab?.id
                ?? nativeTabBar?.model.tabs.first?.id else {
            NSLog("[Bromure print] aborting: no tab to print (count=\(nativeTabBar?.model.tabs.count ?? -1))")
            return
        }
        NSLog("[Bromure print] requesting PDF for tab \(id)")
        Task { @MainActor [weak bridge] in
            guard let bridge else { return }
            let pdf = await bridge.printTab(id: id)
            NSLog("[Bromure print] guest returned \(pdf?.count ?? -1) bytes")
            guard let pdf, !pdf.isEmpty else {
                Self.showPrintError(NSLocalizedString(
                    "Couldn't get the page from the browser to print.", comment: ""))
                return
            }
            Self.runPrintOperation(pdf: pdf)
        }
    }

    /// Surface a print failure to the user instead of failing silently.
    @MainActor
    static func showPrintError(_ message: String) {
        NSLog("[Bromure print] error: \(message)")
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Print failed", comment: "")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Hand the given PDF bytes to macOS's print system. Loads them into
    /// `PDFDocument` and runs the standard print operation (which presents
    /// the system print panel). PDF data stays in RAM — never written to
    /// disk on the host.
    @MainActor
    static func runPrintOperation(pdf: Data) {
        guard let doc = PDFDocument(data: pdf) else {
            showPrintError(NSLocalizedString(
                "The page data couldn't be opened for printing.", comment: ""))
            return
        }
        let info = NSPrintInfo.shared
        info.horizontalPagination = .automatic
        info.verticalPagination = .automatic
        guard let op = doc.printOperation(
            for: info,
            scalingMode: .pageScaleNone,
            autoRotate: true
        ) else {
            showPrintError(NSLocalizedString(
                "Couldn't start the print operation.", comment: ""))
            return
        }
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        // Anchor the print panel to the key window so it can't open as a
        // detached/background sheet (which can read as "nothing happened").
        NSLog("[Bromure print] presenting print panel")
        if let keyWindow = NSApp.keyWindow {
            op.runModal(for: keyWindow, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            op.run()
        }
    }

    /// Aggressively force the URL field to remain first responder for the
    /// next `deadline` seconds. The AddressField-side retry in
    /// `makeNSView` handles the common case, but VZVirtualMachineView is
    /// sometimes "sticky" — it refuses to resign immediately, or AppKit's
    /// default-responder logic re-installs it once we resign — and a
    /// single retry path isn't enough. This polls every 50 ms and, if any
    /// other view holds the responder, force-resigns it and re-claims the
    /// field. Stops once focus is on the field, or after `deadline`.
    @MainActor
    static func forceFocusURLField(
        window: NSWindow?,
        model: NativeTabBarModel? = nil,
        deadline: TimeInterval = 1.0
    ) {
        let endTime = CFAbsoluteTimeGetCurrent() + deadline
        func tick() {
            if CFAbsoluteTimeGetCurrent() > endTime { return }
            // Prefer the model's direct field reference; fall back to a
            // hierarchy search. The field's OWN window matters: in
            // fullscreen AppKit hosts the toolbar in a separate
            // NSToolbarFullScreenWindow, so the session window can't make
            // the field first responder at all.
            guard let field = model?.addressField
                    ?? window.flatMap({ Self.addressField(in: $0) }),
                  let fieldWindow = field.window
            else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
                return
            }
            // When an NSTextField is focused, the window's firstResponder
            // is its FIELD EDITOR (a shared NSTextView), never the field
            // itself. Comparing against `field` alone reads "unfocused"
            // every tick, so the loop would resign + reclaim focus every
            // 50 ms — each round ends the user's editing session (reverting
            // their typed text) and re-runs select-all, fighting their
            // typing and selection for the whole deadline window.
            let editor = field.currentEditor()
            let focused = fieldWindow.firstResponder === field
                || (editor != nil && fieldWindow.firstResponder === editor)
            if !focused {
                _ = fieldWindow.makeFirstResponder(nil)
                if fieldWindow.makeFirstResponder(field) {
                    // makeFirstResponder can report success without the
                    // field editor actually engaging for typing (toolbar-
                    // hosted fields in a zero-width hosting view). selectText
                    // forces the editor and selects the URL so the user can
                    // type immediately after ⌘T / ⌘L.
                    field.selectText(nil)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
                    return
                }
            }
            // Re-check on the next tick — vmView's NSTrackingArea or some
            // other AppKit auto-responder logic can yank focus back. Keep
            // polling until we time out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
        }
        tick()
    }

    /// Fallback hierarchy search for the native-tabs address field, used
    /// only when the model's direct reference isn't available. The field
    /// lives in an NSToolbarItem, which AppKit mounts in the titlebar
    /// container — a SIBLING of `contentView` — so the search starts at
    /// the window's root view. Known to miss in fullscreen, where the
    /// toolbar moves to its own window; the direct reference covers that.
    @MainActor
    static func addressField(in window: NSWindow) -> NSTextField? {
        guard let root = window.contentView?.superview ?? window.contentView else {
            return nil
        }
        return findFirstField(root)
    }

    /// Tokens shared with the native-tabs Openbox shortcut relay.
    static let nativeMenuShortcutChords: [String: (character: String, modifiers: NSEvent.ModifierFlags)] = [
        "n": ("n", [.command]),
        "private-window": ("n", [.command, .shift]),
        "o": ("o", [.command]),
        "app-settings": (",", [.command]),
        "minimize": ("m", [.command]),
        "hide-others": ("h", [.command, .option]),
        "quit": ("q", [.command]),
        "bookmarks-manager": ("b", [.command, .option]),
    ]

    /// Keys (with ⌘) that the native-chrome local monitor handles host-side.
    /// Must stay in sync with the switch statement in the monitor handler.
    /// ⌘W is here so we can close the active tab first and only close the
    /// window when there's a single tab left.
    /// "h" is here for all three flavours — ⌘H (Hide Bromure), ⌥⌘H (Hide
    /// Others), ⇧⌘H (guest History page) — because VZVirtualMachineView's
    /// performKeyEquivalent claims ⌘+letter chords before AppKit walks the
    /// main menu, so we dispatch hide / navigate ourselves. See the
    /// monitor's routing.
    /// ⌘P is deliberately NOT here: it falls through to the monitor's
    /// "offer to the main menu" path, which fires the File ▸ Print item
    /// (macOS print pipeline) and then swallows the event so Chromium's own
    /// hidden print dialog never opens.
    /// "{" / "}" are ⇧⌘[ / ⇧⌘] (previous / next tab): Shift folds into the
    /// character, so `charactersIgnoringModifiers` reports the brace, not
    /// the bracket — we match the brace directly.
    static let nativeChromeShortcutKeys: Set<String> = [
        "t", "w", "l", "r", "h", "[", "]", "{", "}",
        "1", "2", "3", "4", "5", "6", "7", "8", "9",
    ]

    /// ⌘ chords passed through to the guest (which sees them as Ctrl+…
    /// after the Cmd/Ctrl swap): in-page editing and page zoom. Every
    /// ⌘ chord that is neither here nor in ``nativeChromeShortcutKeys``
    /// (nor ⌘P) is swallowed by the monitor before it reaches the VM, so
    /// stray browser shortcuts (⌘S, ⌘J, …) can't trigger Chromium UI
    /// that renders invisibly in the clipped-off chrome region. ⌘F/⌘G
    /// (find-in-page / find-next) overlay the page content, not the
    /// clipped chrome, so they're forwarded.
    static let nativeChromeGuestEditingKeys: Set<String> = [
        "c", "v", "x", "a", "z",   // copy / paste / cut / select-all / undo (⇧⌘Z = redo)
        "=", "-", "+", "0",        // zoom in / out / reset
        "f", "g",                  // find-in-page / find-next (⇧⌘G = find-previous)
    ]

    /// Turn whatever the user typed in the native address bar into a URL
    /// Chromium can load. Non-URL input becomes a Google search, matching
    /// Chromium's default omnibox fallback.
    static func normalizeNavigation(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "about:blank" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("about:") || trimmed.hasPrefix("chrome:")
            || trimmed.hasPrefix("file:") || trimmed.hasPrefix("data:") {
            return trimmed
        }
        // `example.com/foo` — needs a scheme before Chromium will navigate.
        // Heuristic: contains a dot, no spaces → treat as URL.
        if !trimmed.contains(" ") && trimmed.contains(".") {
            return "https://" + trimmed
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        return "https://www.google.com/search?q=" + encoded
    }
}
