import Foundation
import SandboxEngine
import WinSDK

/// macOS's profile editor, for what the menus don't switch, as three forms
/// (its sections): general (home page, identity, language, proxy), VPN, and
/// certificates and extensions. Secrets go where macOS keeps them
/// (VPNKeychain: on Windows the per-user DPAPI store); changes apply to the
/// profile's next windows.
struct ProfileEditor {
    let store: ProfileStore
    let id: Foundation.UUID
    let owner: HWND?

    /// The identities offered (macOS's presets, Chrome on Windows first; the
    /// guest's own Linux one is the empty string).
    static let identities: [(String, String)] = [
        ("Chrome on Windows", ProfileSettings.windowsUserAgent),
        ("Chrome on macOS", ProfileSettings.defaultUserAgent),
        ("Chromium on Linux (the guest's own)", ""),
    ]
    static let vpnModes: [(String, SandboxEngine.VPNMode)] = [
        ("None", .none), ("Cloudflare WARP", .cloudflareWarp), ("WireGuard", .wireGuard), ("IKEv2 / IPsec", .ikev2),
        ("OpenVPN", .openVPN),
    ]
    static let ikev2Methods: [(String, IKEv2AuthMethod)] = [
        ("Username and password (EAP)", .eap), ("Certificate", .certificate), ("Pre-shared key", .psk),
    ]

    private func secret(_ key: String) -> String { VPNKeychain.retrieve(profileID: id, key: key) ?? "" }
    private func setSecret(_ key: String, _ value: String) {
        if value != secret(key) { VPNKeychain.store(profileID: id, key: key, secret: value) }
    }

    /// Home page, identity, language, proxy. True when saved.
    func general() -> Bool {
        guard var p = store.profile(id) else { return false }
        let s = p.settings
        var idNames = Self.identities.map(\.0)
        let identity = Self.identities.firstIndex { $0.1 == s.userAgent } ?? idNames.count
        if identity == idNames.count { idNames.append("Custom (kept)") }
        guard let v = Form.run(owner: owner, title: "\(p.name): settings", fields: [
            .text("Home page", s.homePage),
            .choice("Identifies as", idNames, identity),
            .text("Language", s.locale ?? ""),
            .note("Language: like fr_FR; empty: Windows' own."),
            .note("Proxy (empty: none):"),
            .text("Proxy host", s.proxyHost),
            .text("Proxy port", s.proxyPort > 0 ? String(s.proxyPort) : ""),
            .text("Proxy user", s.proxyUsername),
            .secret("Proxy password", s.proxyPassword),
            .note("Changes apply to the profile's next windows."),
        ]) else { return false }
        let home = EdgeChrome.normalizedURL(v[0].text)
        if !home.isEmpty { p.settings.homePage = home }
        if v[1].index >= 0, v[1].index < Self.identities.count { p.settings.userAgent = Self.identities[v[1].index].1 }
        let lang = v[2].text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "_")
        p.settings.locale = lang.isEmpty || lang.range(of: #"^[A-Za-z]{2,3}(_[A-Za-z0-9]{2,4})?$"#, options: .regularExpression) == nil
            ? nil : lang
        p.settings.proxyHost = v[5].text.trimmingCharacters(in: .whitespaces)
        p.settings.proxyPort = Int(v[6].text.trimmingCharacters(in: .whitespaces)) ?? 0
        p.settings.proxyUsername = v[7].text
        p.settings.proxyPassword = v[8].text
        store.save(p)
        return true
    }

    /// The VPN: none, WARP, WireGuard, IKEv2 or OpenVPN, and its settings.
    func vpn() -> Bool {
        guard var p = store.profile(id) else { return false }
        let s = p.settings
        let mode = Self.vpnModes.firstIndex { $0.1 == s.vpnMode } ?? 0
        let method = Self.ikev2Methods.firstIndex { $0.1 == s.ikev2AuthMethod } ?? 0
        let wg = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.wgConfig) ?? s.wireGuardConfig
        let ovpn = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.openVPNConfig) ?? s.openVPNConfig
        guard let v = Form.run(owner: owner, title: "\(p.name): VPN", fields: [
            .choice("VPN", Self.vpnModes.map(\.0), mode),
            .multiline("WireGuard configuration", wg),
            .note("IKEv2:"),
            .text("Server", s.ikev2Server),
            .text("Remote ID", s.ikev2RemoteID),
            .choice("Sign in with", Self.ikev2Methods.map(\.0), method),
            .text("Username", s.ikev2Username),
            .secret("Password", secret(VPNKeychain.ikev2Password)),
            .secret("Pre-shared key", secret(VPNKeychain.ikev2PSK)),
            .text("Client certificate (.p12 file)", ""),
            .secret("Certificate passphrase", secret(VPNKeychain.ikev2CertPass)),
            .multiline("OpenVPN configuration (.ovpn)", ovpn),
            .text("OpenVPN username", s.openVPNUsername),
            .secret("OpenVPN password", secret(VPNKeychain.openVPNPassword)),
            .note("Connects when a window opens. Applies to the profile's next windows."),
        ]) else { return false }
        if v[0].index >= 0, v[0].index < Self.vpnModes.count { p.settings.vpnMode = Self.vpnModes[v[0].index].1 }
        // Configurations and secrets in the secret store (macOS: the Keychain).
        setSecret(VPNKeychain.wgConfig, v[1].text)
        p.settings.wireGuardConfig = ""
        p.settings.ikev2Server = v[3].text.trimmingCharacters(in: .whitespaces)
        p.settings.ikev2RemoteID = v[4].text.trimmingCharacters(in: .whitespaces)
        if v[5].index >= 0, v[5].index < Self.ikev2Methods.count { p.settings.ikev2AuthMethod = Self.ikev2Methods[v[5].index].1 }
        p.settings.ikev2Username = v[6].text
        setSecret(VPNKeychain.ikev2Password, v[7].text)
        setSecret(VPNKeychain.ikev2PSK, v[8].text)
        let certPath = v[9].text.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        if !certPath.isEmpty {
            guard let der = FileManager.default.contents(atPath: certPath), der.count < 1 << 20 else {
                FirstRun.message("The client certificate \(certPath) couldn't be read.")
                return false
            }
            setSecret(VPNKeychain.ikev2Cert, der.base64EncodedString())
        }
        setSecret(VPNKeychain.ikev2CertPass, v[10].text)
        setSecret(VPNKeychain.openVPNConfig, v[11].text)
        p.settings.openVPNConfig = ""
        p.settings.openVPNUsername = v[12].text
        setSecret(VPNKeychain.openVPNPassword, v[13].text)
        store.save(p)
        return true
    }

    /// Root CAs the guest trusts (PEM; one or more) and Chrome Web Store
    /// extensions (their IDs), installed in each session.
    func certificatesAndExtensions() -> Bool {
        guard var p = store.profile(id) else { return false }
        let s = p.settings
        let pems = s.rootCAs.map { "# \($0.name)\n" + $0.pem.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
        let exts = s.userExtensions.map { "\($0.extensionID)  \($0.name)" }.joined(separator: "\n")
        guard let v = Form.run(owner: owner, title: "\(p.name): certificates and extensions", fields: [
            .multiline("Root certificates (PEM)", pems),
            .text("Add a certificate file (.crt, .pem, .cer)", ""),
            .multiline("Extensions (Chrome Web Store IDs, one a line)", exts),
            .note("Applies to the profile's next windows."),
        ]) else { return false }
        var cas = Self.parsePEMs(v[0].text)
        let file = v[1].text.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        if !file.isEmpty {
            guard let data = FileManager.default.contents(atPath: file), data.count < 1 << 20,
                  let ca = Self.certificate(data, name: (file as NSString).lastPathComponent) else {
                FirstRun.message("\(file) isn't a certificate (PEM or DER) that could be read.")
                return false
            }
            cas.append(ca)
        }
        p.settings.rootCAs = cas
        var list: [UserExtension] = []
        for line in v[2].text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let eid = parts.first?.lowercased(), eid.count == 32, eid.allSatisfy({ ("a"..."p").contains($0) }) else { continue }
            let name = parts.count > 1 && !parts[1].isEmpty ? parts[1] : (s.userExtensions.first { $0.extensionID == eid }?.name ?? eid)
            list.append(UserExtension(name: name, extensionID: eid))
        }
        p.settings.userExtensions = list
        p.settings.extensionsEnabled = !list.isEmpty
        store.save(p)
        return true
    }

    static let qualities: [(String, WebcamQuality)] = [
        ("Low (640 x 480)", .low), ("Medium (1280 x 720)", .medium), ("High (1920 x 1080)", .high),
    ]

    /// The camera: its quality and macOS's effects drawn over it.
    func camera() -> Bool {
        guard var p = store.profile(id) else { return false }
        let s = p.settings
        let e = s.webcamEffects
        let q = Self.qualities.firstIndex { $0.1 == s.webcamQuality } ?? 1
        guard let v = Form.run(owner: owner, title: "\(p.name): camera", fields: [
            .choice("Quality", Self.qualities.map(\.0), q),
            .note("Drawn over the picture:"),
            .text("Name", e.displayName),
            .text("Title", e.displayTitle),
            .text("City", e.cityName),
            .text("Time zone", e.timeZoneIdentifier),
            .note("Time zone: like Europe/Paris; empty: no clock."),
            .text("Logo (a PNG file; - removes it)", ""),
            .text("Text size (% of the height)", String(format: "%.1f", e.fontSizePercent)),
            .choice("Face swap", ["Off", "On"], e.faceSwapEnabled ? 1 : 0),
            .text("Face to show (a photo file)", ""),
            .note(e.faceSwapImageData == nil ? "No face photo yet." : "A face photo is set (a new file replaces it)."),
            .note("Turn the camera on in the \"...\" menu. Applies to the next windows."),
        ]) else { return false }
        if v[0].index >= 0, v[0].index < Self.qualities.count { p.settings.webcamQuality = Self.qualities[v[0].index].1 }
        p.settings.webcamEffects.displayName = v[2].text
        p.settings.webcamEffects.displayTitle = v[3].text
        p.settings.webcamEffects.cityName = v[4].text
        let tz = v[5].text.trimmingCharacters(in: .whitespaces)
        if !tz.isEmpty, TimeZone(identifier: tz) == nil {
            FirstRun.message("\(tz) isn't a time zone (like Europe/Paris or America/New_York).")
            return false
        }
        p.settings.webcamEffects.timeZoneIdentifier = tz
        let logo = v[7].text.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        if logo == "-" {
            p.settings.webcamEffects.logoPNGData = nil
        } else if !logo.isEmpty {
            guard let data = FileManager.default.contents(atPath: logo), data.count < 8 << 20 else {
                FirstRun.message("The logo \(logo) couldn't be read.")
                return false
            }
            p.settings.webcamEffects.logoPNGData = data
        }
        if let pct = Double(v[8].text.replacingOccurrences(of: ",", with: ".")), pct >= 1, pct <= 12 {
            p.settings.webcamEffects.fontSizePercent = pct
        }
        let face = v[10].text.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        if !face.isEmpty {
            guard let data = FileManager.default.contents(atPath: face), data.count < 16 << 20 else {
                FirstRun.message("The face photo \(face) couldn't be read.")
                return false
            }
            p.settings.webcamEffects.faceSwapImageData = data
        }
        p.settings.webcamEffects.faceSwapEnabled = v[9].index == 1 && p.settings.webcamEffects.faceSwapImageData != nil
        if v[9].index == 1 && p.settings.webcamEffects.faceSwapImageData == nil {
            FirstRun.message("Face swap needs a face photo.", icon: MB_ICONINFORMATION)
        }
        store.save(p)
        // Its models (about 745 MB), downloaded once (as macOS does).
        if p.settings.webcamEffects.faceSwapEnabled && !FaceSwapModels.ready {
            let t = Array("Bromure".utf16) + [0]
            let q = Array("Face swap needs its models (about 745 MB, from Hugging Face). Download them now?".utf16) + [0]
            if MessageBoxW(owner, q, t, UINT(MB_OKCANCEL | MB_ICONQUESTION)) == IDOK {
                let progress = ProgressWindow(title: "Bromure: downloading the face swap's models")
                Task {
                    do { try await FaceSwapModels.download { progress.set($0) } } catch { FirstRun.message("The models couldn't be downloaded:\n\n\(error)") }
                    progress.close()
                }
            }
        }
        return true
    }

    /// PEM blocks, each named by the "# name" line before it.
    static func parsePEMs(_ text: String) -> [CustomRootCA] {
        var out: [CustomRootCA] = []
        var name: String?
        var block: [String]?
        for raw in text.split(whereSeparator: \.isNewline).map(String.init) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if block == nil, line.hasPrefix("#") { name = line.dropFirst().trimmingCharacters(in: .whitespaces) }
            if line == "-----BEGIN CERTIFICATE-----" { block = [line]; continue }
            if var b = block {
                b.append(line)
                if line == "-----END CERTIFICATE-----" {
                    out.append(CustomRootCA(name: name ?? "Certificate \(out.count + 1)", pem: b.joined(separator: "\n") + "\n"))
                    block = nil
                    name = nil
                } else {
                    block = b
                }
            }
        }
        return out
    }

    /// A certificate file, PEM or DER, as PEM.
    static func certificate(_ data: Data, name: String) -> CustomRootCA? {
        if let s = String(data: data, encoding: .utf8), s.contains("-----BEGIN CERTIFICATE-----") {
            return parsePEMs("# " + name + "\n" + s).first
        }
        guard data.first == 0x30 else { return nil }  // DER: an ASN.1 SEQUENCE
        let b64 = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return CustomRootCA(name: name, pem: "-----BEGIN CERTIFICATE-----\n" + b64 + "\n-----END CERTIFICATE-----\n")
    }
}
