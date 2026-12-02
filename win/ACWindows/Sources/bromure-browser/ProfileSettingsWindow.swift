import CVirtioGPU
import CWebView
import Foundation
import SandboxEngine
import WinSDK

/// A profile's settings window (macOS: ProfileSettingsView in
/// ProfileEditorController's window): ui/settings.html in a WebWindow. The
/// page edits the profile (macOS's Profile JSON) and the secrets kept apart
/// from it (VPNKeychain: the DPAPI store here); Save writes both.
final class ProfileSettingsWindow: @unchecked Sendable {
    /// What the window needs from the app.
    struct Host {
        var hasActiveSession: (Foundation.UUID) -> Bool
        var isDefault: (Foundation.UUID) -> Bool
        var setDefault: (Foundation.UUID, Bool) -> Void
        var accepted: (String) -> Bool
        var accept: (String) -> Void
        /// A saved profile: the app refreshes what depends on it.
        var saved: (BrowserProfile) -> Void
        /// The window closed (saved or not).
        var closed: (() -> Void)? = nil
    }

    private static let lock = NSLock()
    private static var open: [Foundation.UUID: ProfileSettingsWindow] = [:]

    let id: Foundation.UUID
    private let store: ProfileStore
    private let host: Host
    private let window: WebWindow

    /// The profile's settings window, at `category` (macOS's
    /// SettingsCategory raw names, camel-cased: general, media...); fronted
    /// if it's already open.
    static func show(_ id: Foundation.UUID, store: ProfileStore, host: Host, owner: HWND?, category: String = "general") {
        if let w = lock.withLock({ open[id] }) {
            w.window.bringToFront()
            return
        }
        guard let p = store.profile(id) else { return }
        let w = ProfileSettingsWindow(p, store: store, host: host, owner: owner, category: category)
        lock.withLock { open[id] = w }
        w.window.show()
    }

    private init(_ p: BrowserProfile, store: ProfileStore, host: Host, owner: HWND?, category: String) {
        id = p.id
        self.store = store
        self.host = host
        window = WebWindow(.init(title: "\(p.name) \u{2014} Settings", page: "settings.html", width: 1040, height: 720,
                                 minWidth: 760, minHeight: 520, owner: owner))
        window.onMessage = { [weak self] w, m in self?.handle(w, m) }
        window.onClose = { [id, host] in
            _ = Self.lock.withLock { Self.open.removeValue(forKey: id) }
            host.closed?()
        }
        window.send(initMessage(p, category: category))
    }

    // MARK: To the page

    private func initMessage(_ p: BrowserProfile, category: String) -> [String: Any] {
        var draft = p
        // The VPN configurations are kept as secrets; the page edits them in place.
        draft.settings.wireGuardConfig = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.wgConfig) ?? p.settings.wireGuardConfig
        draft.settings.openVPNConfig = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.openVPNConfig) ?? p.settings.openVPNConfig
        let json = (try? ProfileStore.encoder.encode(draft)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
        let secret = { (k: String) in VPNKeychain.retrieve(profileID: self.id, key: k) ?? "" }
        var summaries: [String: String] = [:]
        for ca in p.settings.rootCAs { summaries[ca.id.uuidString] = Self.summary(pem: ca.pem) }
        let serverURL = ProcessInfo.processInfo.environment["BROMURE_PHISHING_SERVER"] ?? "https://bromure.io/api"
        return [
            "type": "init",
            "category": category,
            "profile": json,
            "secrets": [
                "ikev2Password": secret(VPNKeychain.ikev2Password),
                "ikev2PSK": secret(VPNKeychain.ikev2PSK),
                "ikev2CertPass": secret(VPNKeychain.ikev2CertPass),
                "ikev2CertName": VPNKeychain.retrieve(profileID: id, key: VPNKeychain.ikev2Cert) != nil ? "Imported" : "",
                "openVPNPassword": secret(VPNKeychain.openVPNPassword),
                "isDefault": host.isDefault(id),
            ] as [String: Any],
            "env": [
                "profileDiskExists": diskExists,
                "hasActiveSession": host.hasActiveSession(id),
                "readOnly": false,
                "faceModelsReady": FaceSwapModels.ready,
                "phishingConsentAccepted": host.accepted("phishing"),
                "warpEULAAccepted": host.accepted("warp"),
                "phishingHost": URL(string: serverURL)?.host ?? serverURL,
                "warpEULA": Self.warpEULA,
                "macUserAgent": ProfileSettings.defaultUserAgent,
                "windowsUserAgent": ProfileSettings.windowsUserAgent,
                "caSummaries": summaries,
                "devices": Self.devices,
                "automationEnabled": BrowserSettings.load().automation == true,
                // What this build of the Windows app does (the page shows
                // only those settings).
                "features": Self.features,
            ] as [String: Any],
        ]
    }

    /// Windows' cameras, microphones and speakers ([{name, id}]).
    static var devices: [String: Any] {
        func parse(_ fill: (UnsafeMutablePointer<WCHAR>, Int32) -> Int32) -> [[String: String]] {
            var buf = [WCHAR](repeating: 0, count: 32768)
            let n = buf.withUnsafeMutableBufferPointer { fill($0.baseAddress!, Int32($0.count)) }
            let text = String(decoding: buf[0..<Int(max(0, n))], as: UTF16.self)
            return text.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                return parts.count == 2 ? ["name": parts[0], "id": parts[1]] : nil
            }
        }
        return ["cameras": parse { bromure_cam_list($0, $1) },
                "microphones": parse { bvsnd_list(1, $0, $1) },
                "speakers": parse { bvsnd_list(0, $0, $1) }]
    }

    static var features: [String: Bool] {
        ["virusTotal": true, "networkIsolation": true, "keyboardLayout": true, "passkeys": true,
         "automation": true, "recording": true]
    }

    private var diskExists: Bool {
        FileManager.default.fileExists(atPath: store.dataDirectory(id) + "/profile.vhdx")
    }

    // MARK: From the page

    private func reply(_ w: WebWindow, _ m: [String: Any], _ fields: [String: Any]) {
        var r = fields
        r["type"] = "reply"
        r["id"] = m["id"]
        w.send(r)
    }

    private func handle(_ w: WebWindow, _ m: [String: Any]) {
        switch m["type"] as? String {
        case "save":
            do {
                try save(m)
                reply(w, m, ["ok": true])
                w.close()
            } catch {
                reply(w, m, ["error": "\(error)"])
            }
        case "setDefault":
            host.setDefault(id, m["on"] as? Bool ?? false)
        case "accept":
            if let what = m["what"] as? String { host.accept(what) }
        case "deleteData":
            if host.hasActiveSession(id) {
                FirstRun.message("Close this profile's windows before deleting its browsing data.", icon: MB_ICONINFORMATION)
                reply(w, m, ["ok": false])
            } else {
                store.deleteData(id)
                reply(w, m, ["ok": true])
            }
        case "pick":
            reply(w, m, pick(m["kind"] as? String ?? "", owner: w.hwnd))
        case "resolve":
            let name = m["host"] as? String ?? ""
            Task.detached { [weak self] in
                let ok = Self.resolves(name)
                self?.reply(w, m, ["ok": ok])
            }
        case "verifyVirusTotal":
            let key = m["key"] as? String ?? ""
            Task {
                do {
                    try await VirusTotal.validate(key)
                    self.reply(w, m, ["ok": true])
                } catch {
                    self.reply(w, m, ["ok": false, "error": "\(error)"])
                }
            }
        case "downloadModels":
            Task {
                do {
                    try await FaceSwapModels.download { line in
                        // "Downloading <model>... 42%": the percentage over the models.
                        let pct = line.split(separator: " ").last.flatMap { Double($0.dropLast()) }
                        w.send(["type": "modelsProgress", "progress": pct.map { $0 / 100 } as Any])
                    }
                    w.send(["type": "modelsProgress", "done": true])
                } catch {
                    w.send(["type": "modelsProgress", "done": true, "error": "The models couldn't be downloaded: \(error)"])
                }
            }
        default:
            break
        }
    }

    private func save(_ m: [String: Any]) throws {
        guard let obj = m["profile"], let data = try? JSONSerialization.data(withJSONObject: obj) else {
            throw ValidationErrorText("the page sent no profile")
        }
        var p = try ProfileStore.decoder.decode(BrowserProfile.self, from: data)
        guard p.id == id else { throw ValidationErrorText("the page sent another profile") }
        p.name = p.name.trimmingCharacters(in: .whitespaces)
        if p.name.isEmpty { throw ValidationErrorText("A profile needs a name.") }
        let home = EdgeChrome.normalizedURL(p.settings.homePage)
        if !home.isEmpty { p.settings.homePage = home }
        let sec = m["secrets"] as? [String: Any] ?? [:]
        func keep(_ key: String, _ value: String?) {
            guard let value else { return }
            if value != (VPNKeychain.retrieve(profileID: id, key: key) ?? "") {
                VPNKeychain.store(profileID: id, key: key, secret: value)
            }
        }
        // The VPN configurations and passwords go to the secret store
        // (macOS: the Keychain), not the profile's file.
        keep(VPNKeychain.wgConfig, p.settings.wireGuardConfig)
        p.settings.wireGuardConfig = ""
        keep(VPNKeychain.openVPNConfig, p.settings.openVPNConfig)
        p.settings.openVPNConfig = ""
        keep(VPNKeychain.ikev2Password, sec["ikev2Password"] as? String)
        keep(VPNKeychain.ikev2PSK, sec["ikev2PSK"] as? String)
        keep(VPNKeychain.ikev2CertPass, sec["ikev2CertPass"] as? String)
        keep(VPNKeychain.openVPNPassword, sec["openVPNPassword"] as? String)
        if let cert = sec["ikev2Cert"] as? String, !cert.isEmpty { keep(VPNKeychain.ikev2Cert, cert) }
        if p.settings.locale?.isEmpty == true { p.settings.locale = nil }
        store.save(p)
        host.saved(p)
    }

    // MARK: Files (macOS: NSOpenPanel / fileImporter)

    private func pick(_ kind: String, owner: HWND?) -> [String: Any] {
        switch kind {
        case "wireguard", "ovpn":
            let (label, pattern) = kind == "wireguard" ? ("WireGuard configuration", "*.conf") : ("OpenVPN configuration", "*.ovpn")
            guard let path = Self.open(owner: owner, title: "Import a \(label)", filters: [(label, pattern)]).first else { return ["cancelled": true] }
            guard let data = FileManager.default.contents(atPath: path), data.count < 1 << 20,
                  let text = String(data: data, encoding: .utf8) else {
                return ["error": "\((path as NSString).lastPathComponent) couldn't be read as text."]
            }
            return ["text": text]
        case "p12":
            guard let path = Self.open(owner: owner, title: "Select a client certificate", filters: [("Certificates (PKCS #12)", "*.p12;*.pfx")]).first else { return ["cancelled": true] }
            guard let data = FileManager.default.contents(atPath: path), data.count < 1 << 20 else {
                return ["error": "\((path as NSString).lastPathComponent) couldn't be read."]
            }
            return ["base64": data.base64EncodedString(), "name": (path as NSString).lastPathComponent]
        case "ca":
            let paths = Self.open(owner: owner, title: "Add root certificates", filters: [("Certificates", "*.pem;*.crt;*.cer;*.der")], multiple: true)
            if paths.isEmpty { return ["cancelled": true] }
            var certs: [[String: Any]] = [], errors: [String] = []
            for path in paths {
                let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                guard let data = FileManager.default.contents(atPath: path), data.count < 1 << 20,
                      let ca = Certificates.certificate(data, name: name), Self.summaryIfValid(pem: ca.pem) != nil else {
                    errors.append("\((path as NSString).lastPathComponent): Not a valid X.509 certificate")
                    continue
                }
                certs.append(["id": ca.id.uuidString, "name": ca.name, "pem": ca.pem, "summary": Self.summary(pem: ca.pem)])
            }
            return ["certificates": certs, "errors": errors]
        case "logo", "face":
            let logo = kind == "logo"
            guard let path = Self.open(owner: owner, title: logo ? "Choose a logo" : "Choose a face",
                                       filters: [("Images", "*.png;*.jpg;*.jpeg;*.heic;*.bmp;*.gif;*.tif;*.tiff;*.webp")]).first else { return ["cancelled": true] }
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            let maxBytes = logo ? 10 << 20 : 50 << 20
            if size > maxBytes {
                return ["errorTitle": "Image Error",
                        "error": "\(logo ? "Logo file" : "Image file") is too large (\(size >> 20) MB). Maximum is \(maxBytes >> 20) MB."]
            }
            var out: UnsafeMutablePointer<UInt8>?
            var n: UInt32 = 0, w: UInt32 = 0, h: UInt32 = 0
            // The logo at most 256 px high (macOS's maxLogoHeight); a face at most 4096 x 4096.
            let rc = path.withCString(encodedAs: UTF16.self) {
                bromure_image_png($0, logo ? 256 : 0, logo ? 0 : 4096, &out, &n, &w, &h)
            }
            defer { bromure_free(out) }
            if rc == 2 { return ["errorTitle": "Image Error", "error": "Image is too large (\(w)\u{00d7}\(h) pixels). Maximum is 4096\u{00d7}4096."] }
            guard rc == 0, let out else {
                return ["errorTitle": "Image Error", "error": logo ? "Could not open this file."
                    : "Could not open this file. It may be corrupted or in an unsupported format."]
            }
            return ["base64": Data(bytes: out, count: Int(n)).base64EncodedString()]
        default:
            return ["cancelled": true]
        }
    }

    /// Windows' Open dialog; the files chosen (none if cancelled).
    static func open(owner: HWND?, title: String, filters: [(String, String)], multiple: Bool = false) -> [String] {
        var filter: [WCHAR] = []
        func add(_ s: String) { filter += Array(s.utf16) + [0] }
        for (label, pattern) in filters { add("\(label) (\(pattern.replacingOccurrences(of: ";", with: ", ")))"); add(pattern) }
        add("All files (*.*)"); add("*.*")
        filter.append(0)
        var file = [WCHAR](repeating: 0, count: 65536)
        let t = Array(title.utf16) + [0]
        return filter.withUnsafeBufferPointer { f in
            t.withUnsafeBufferPointer { tp in
                file.withUnsafeMutableBufferPointer { b -> [String] in
                    var ofn = OPENFILENAMEW()
                    ofn.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                    ofn.hwndOwner = owner
                    ofn.lpstrFilter = f.baseAddress
                    ofn.lpstrFile = b.baseAddress
                    ofn.nMaxFile = DWORD(b.count)
                    ofn.lpstrTitle = tp.baseAddress
                    ofn.Flags = DWORD(OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR)
                    if multiple { ofn.Flags |= DWORD(OFN_ALLOWMULTISELECT) }
                    guard GetOpenFileNameW(&ofn) else { return [] }
                    // One file: its path. Several: the folder, then each name.
                    var parts: [String] = []
                    var i = 0
                    while i < b.count, b[i] != 0 {
                        var j = i
                        while j < b.count, b[j] != 0 { j += 1 }
                        parts.append(String(decoding: b[i..<j], as: UTF16.self))
                        i = j + 1
                    }
                    if parts.count <= 1 { return parts }
                    return parts.dropFirst().map { parts[0] + "\\" + $0 }
                }
            }
        }
    }

    // MARK: Certificates

    private static func der(_ pem: String) -> [UInt8] {
        let b64 = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        return [UInt8](Data(base64Encoded: b64) ?? Data())
    }

    static func summaryIfValid(pem: String) -> String? {
        let d = der(pem)
        guard !d.isEmpty else { return nil }
        var out = [WCHAR](repeating: 0, count: 512)
        let ok = d.withUnsafeBufferPointer { bromure_cert_subject($0.baseAddress, UInt32($0.count), &out, UInt32(out.count)) }
        return ok != 0 ? String(decodingCString: out, as: UTF16.self) : nil
    }

    static func summary(pem: String) -> String { summaryIfValid(pem: pem) ?? "Invalid certificate" }

    // MARK: The proxy's name

    static func resolves(_ name: String) -> Bool {
        var hints = WinSDK.addrinfo()
        hints.ai_family = 0  // AF_UNSPEC
        hints.ai_socktype = 1  // SOCK_STREAM
        var res: UnsafeMutablePointer<WinSDK.addrinfo>?
        let rc = WinSDK.getaddrinfo(name, nil, &hints, &res)
        if let res { WinSDK.freeaddrinfo(res) }
        return rc == 0
    }

    static let warpEULA = """
    CLOUDFLARE APPLICATION TERMS OF SERVICE
    https://www.cloudflare.com/application/terms/

    SCOPE OF LICENSE
    You are granted a non-exclusive, personal, revocable, non-transferable license to use the Application on the device for which it is provided and that you own or control. You agree not to modify, decompile, reverse engineer, or create derivative works of the Application.

    VPN PROFILE
    The Application is not designed to hide your identity from the Internet properties you access. Cloudflare will assign you a virtual IP address to connect to the Cloudflare network but this virtual IP address does not mask your identity.

    USER RESPONSIBILITIES
    You must not use the Application for any illegal activities or to interfere with, disrupt, alter, or modify the Application or any part of it.

    PRIVACY
    Please review Cloudflare's privacy policy at:
    https://www.cloudflare.com/application/privacypolicy/

    Cloudflare may collect anonymized performance and diagnostic data to improve the service. DNS queries processed through the Application are subject to Cloudflare's resolver commitments.

    WARRANTY DISCLAIMER
    The Application is provided "AS IS" and "AS AVAILABLE" without warranty of any kind, express or implied.

    DISPUTE RESOLUTION
    Any disputes shall be resolved through binding arbitration in San Francisco County, California. You agree to waive class action participation rights.

    Full terms: https://www.cloudflare.com/application/terms/
    Privacy policy: https://www.cloudflare.com/application/privacypolicy/
    """
}
