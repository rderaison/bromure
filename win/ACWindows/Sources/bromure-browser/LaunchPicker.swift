import Foundation
import SandboxEngine
import WinSDK

/// The profile chooser Bromure shows before a session boots (macOS's
/// LaunchPickerView: at launch, Ctrl+N, the tray's New window): pick a
/// profile, or make one, and see the network it uses; Open boots it.
/// ui/picker.html in a frameless WebWindow, the brand band its caption.
final class LaunchPicker: @unchecked Sendable {
    struct Host {
        /// The profile's settings, over the picker.
        var edit: (Foundation.UUID, HWND?) -> Void
        var suggestedColor: () -> SandboxEngine.ProfileColor?
    }

    private static let lock = NSLock()
    private static var current: LaunchPicker?

    private let store: ProfileStore
    private let host: Host
    private let window: WebWindow
    private var completion: ((BrowserProfile?) -> Void)?

    /// Shows the picker (or fronts it, the new `completion` replacing the
    /// old one, which gets nil). `completion`: the profile to open, or nil
    /// (Cancel, closed).
    static func show(store: ProfileStore, selected: Foundation.UUID?, host: Host,
                     completion: @escaping (BrowserProfile?) -> Void) {
        if let p = lock.withLock({ current }) {
            let old = lock.withLock { () -> ((BrowserProfile?) -> Void)? in
                defer { p.completion = completion }
                return p.completion
            }
            old?(nil)
            p.window.bringToFront()
            return
        }
        let p = LaunchPicker(store: store, selected: selected, host: host, completion: completion)
        lock.withLock { current = p }
        p.window.show()
    }

    /// The profiles changed (a settings window saved, one was made): the
    /// open picker shows the current list.
    static func refresh() {
        guard let p = lock.withLock({ current }) else { return }
        p.window.send(["type": "profiles", "profiles": p.store.all().map(Self.summary)])
    }

    private init(store: ProfileStore, selected: Foundation.UUID?, host: Host, completion: @escaping (BrowserProfile?) -> Void) {
        self.store = store
        self.host = host
        self.completion = completion
        window = WebWindow(.init(title: "Bromure", page: "picker.html", width: 400, height: 470, resizable: false, captionless: true))
        window.onMessage = { [weak self] w, m in self?.handle(w, m) }
        window.onClose = { [weak self] in self?.finish(nil) }
        let profiles = store.all()
        window.send([
            "type": "init",
            "profiles": profiles.map(Self.summary),
            "selected": (selected ?? profiles.first?.id)?.uuidString as Any,
            "suggestedColor": host.suggestedColor()?.rawValue as Any,
            // Windows: sessions share the PC's connection (no bridging).
            "network": ["title": "Shared (NAT)", "detail": "Shares your PC\u{2019}s connection"],
        ])
    }

    static func summary(_ p: BrowserProfile) -> [String: Any] {
        ["id": p.id.uuidString, "name": p.name, "color": p.color?.rawValue as Any,
         "persistent": p.isPersistent, "comments": p.comments]
    }

    /// Reports the choice once, then closes.
    private func finish(_ profile: BrowserProfile?) {
        let done = Self.lock.withLock { () -> ((BrowserProfile?) -> Void)? in
            defer { completion = nil; if Self.current === self { Self.current = nil } }
            return completion
        }
        done?(profile)
    }

    private func handle(_ w: WebWindow, _ m: [String: Any]) {
        switch m["type"] as? String {
        case "open":
            guard let s = m["id"] as? String, let id = Foundation.UUID(uuidString: s), let p = store.profile(id) else { return }
            finish(p)
            w.close()
        case "cancel":
            finish(nil)
            w.close()
        case "edit":
            if let s = m["id"] as? String, let id = Foundation.UUID(uuidString: s) { host.edit(id, w.hwnd) }
        case "create":
            let name = (m["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            let color = (m["color"] as? String).flatMap(SandboxEngine.ProfileColor.init(rawValue:))
            var p = BrowserProfile(name: name, color: color)
            p.settings.userAgent = ProfileSettings.windowsUserAgent
            store.save(p)
            w.send(["type": "reply", "id": m["id"] as Any, "profile": Self.summary(p)])
        case "resize":
            if let height = (m["height"] as? NSNumber)?.int32Value, height > 100 { w.setClientHeight(height) }
        default:
            break
        }
    }
}
