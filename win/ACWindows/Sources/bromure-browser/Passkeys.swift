import CWebView
import Foundation
import WinSDK

/// macOS's CredentialBridge (vsock 5201, the image's credential-agent.py and
/// credential-bridge extension), for passkeys: Windows' WebAuthn (Windows
/// Hello, a security key or a phone) creates and uses them, the user
/// approving each request in Windows' own dialog, which names the site.
/// The same model as macOS (assume the VM is compromised): one request at a
/// time, rate-limited, an origin that must belong to the relying party, and
/// after repeated refusals an offer to close the session. Passwords (macOS:
/// the Keychain) have no Windows counterpart: refused as "disabled".
final class Passkeys: @unchecked Sendable {
    private let enabled: () -> Bool
    private let owner: () -> HWND?
    private let log: (String) -> Void
    private let onKill: () -> Void
    private let lock = NSLock()
    private var busy = false
    private var recent: [Date] = []
    private var denials = 0

    init(enabled: @escaping () -> Bool, owner: @escaping () -> HWND?, log: @escaping (String) -> Void,
         onKill: @escaping () -> Void) {
        self.enabled = enabled
        self.owner = owner
        self.log = log
        self.onKill = onKill
    }

    func port() -> JSONLinePort {
        JSONLinePort(port: 5201, name: "credentials", log: log) { [weak self] msg, reply in
            self?.handle(msg, reply)
        }
    }

    private func handle(_ m: [String: Any], _ reply: @escaping JSONLinePort.Reply) {
        guard let type = m["type"] as? String, let rid = m["requestId"] as? String else { return }
        let fail = { (e: String) in reply(["type": type + "_response", "requestId": rid, "success": false, "error": e]) }
        guard type == "passkey_create" || type == "passkey_get" else { fail("disabled"); return }
        guard enabled() else { fail("disabled"); return }
        // Ten requests a minute at most; one at a time.
        let refused = lock.withLock { () -> String? in
            let now = Date()
            recent = recent.filter { now.timeIntervalSince($0) < 60 }
            if recent.count >= 10 { return "rate_limited" }
            if busy { return "busy" }
            recent.append(now)
            busy = true
            return nil
        }
        if let refused { fail(refused); return }
        Thread.detachNewThread { [self] in
            defer { lock.withLock { busy = false } }
            if type == "passkey_create" { create(m, rid, reply, fail) } else { get(m, rid, reply, fail) }
        }
    }

    // MARK: Requests

    private func create(_ m: [String: Any], _ rid: String, _ reply: JSONLinePort.Reply, _ fail: (String) -> Void) {
        guard let rp = m["rp"] as? [String: Any], let rpId = rp["id"] as? String,
              let user = m["user"] as? [String: Any], let uid = (user["id"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let userName = user["name"] as? String,
              let challenge = (m["challenge"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let origin = Self.origin(m["origin"] as? String, rpId: rpId) else { fail("invalid_params"); return }
        let clientData = Self.clientData("webauthn.create", challenge, origin)
        var cred = bromure_bytes(), att = bromure_bytes()
        log("passkeys: creating one for \(rpId)")
        let hr = [UInt8](uid).withUnsafeBufferPointer { u in
            [UInt8](clientData).withUnsafeBufferPointer { c in
                bromure_passkey_create(owner().map { UnsafeMutableRawPointer($0) }, rpId, rp["name"] as? String ?? rpId,
                                       u.baseAddress, UInt32(u.count), userName, user["displayName"] as? String ?? userName,
                                       c.baseAddress, UInt32(c.count), &cred, &att)
            }
        }
        defer { bromure_free(cred.data); bromure_free(att.data) }
        guard hr >= 0 else { failed(hr, fail); return }
        approved()
        reply(["type": "passkey_create_response", "requestId": rid, "success": true,
               "credentialId": Self.b64(cred), "attestationObject": Self.b64(att),
               "clientDataJSON": clientData.base64EncodedString()])
    }

    private func get(_ m: [String: Any], _ rid: String, _ reply: JSONLinePort.Reply, _ fail: (String) -> Void) {
        guard let rpId = m["rpId"] as? String,
              let challenge = (m["challenge"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let origin = Self.origin(m["origin"] as? String, rpId: rpId) else { fail("invalid_params"); return }
        let ids = ((m["allowCredentials"] as? [[String: Any]]) ?? []).prefix(64)
            .compactMap { ($0["id"] as? String).flatMap { Data(base64Encoded: $0) } }
        let clientData = Self.clientData("webauthn.get", challenge, origin)
        var cred = bromure_bytes(), auth = bromure_bytes(), sig = bromure_bytes(), handle = bromure_bytes()
        log("passkeys: signing in to \(rpId)")
        // The allowed ids as C buffers for the call's duration.
        var storage = ids.map { [UInt8]($0) }
        let hr: Int32 = storage.withUnsafeMutableBufferPointer { all in
            var list = all.indices.map { i in
                all[i].withUnsafeMutableBufferPointer { bromure_bytes(data: $0.baseAddress, len: UInt32($0.count)) }
            }
            return [UInt8](clientData).withUnsafeBufferPointer { c in
                list.withUnsafeMutableBufferPointer { l in
                    bromure_passkey_get(owner().map { UnsafeMutableRawPointer($0) }, rpId, c.baseAddress, UInt32(c.count),
                                        l.baseAddress, UInt32(l.count), &cred, &auth, &sig, &handle)
                }
            }
        }
        defer { bromure_free(cred.data); bromure_free(auth.data); bromure_free(sig.data); bromure_free(handle.data) }
        guard hr >= 0 else { failed(hr, fail); return }
        approved()
        reply(["type": "passkey_get_response", "requestId": rid, "success": true,
               "credentialId": Self.b64(cred), "authenticatorData": Self.b64(auth), "signature": Self.b64(sig),
               "userHandle": Self.b64(handle), "clientDataJSON": clientData.base64EncodedString()])
    }

    private func approved() { lock.withLock { denials = 0 } }

    private func failed(_ hr: Int32, _ fail: (String) -> Void) {
        let cancelled = bromure_passkey_cancelled(hr) != 0
        log(String(format: "passkeys: %@ (%08X)", cancelled ? "the user said no" : "failed", UInt32(bitPattern: hr)))
        fail(cancelled ? "user_cancelled" : "failed")
        guard cancelled else { return }
        // Refused three times running: maybe a compromised guest asking again and again.
        let ask = lock.withLock { () -> Bool in denials += 1; if denials >= 3 { denials = 0; return true }; return false }
        if ask {
            let t = Array("Suspicious credential requests".utf16) + [0]
            let q = Array("The browser has made repeated passkey requests that you declined. This may indicate the VM is compromised.\n\nClose this browser session?".utf16) + [0]
            if MessageBoxW(owner(), q, t, UINT(MB_YESNO | MB_ICONWARNING)) == IDYES { onKill() }
        }
    }

    // MARK: Client data

    /// The page's origin, if it's https and belongs to the relying party
    /// (its host is the RP id or under it).
    static func origin(_ s: String?, rpId: String) -> String? {
        guard let s, let u = URL(string: s), u.scheme == "https", let host = u.host?.lowercased(), !rpId.isEmpty else { return nil }
        let rp = rpId.lowercased()
        guard host == rp || host.hasSuffix("." + rp) else { return nil }
        return "https://" + host + (u.port.map { ":\($0)" } ?? "")
    }

    /// WebAuthn's collected client data (what the authenticator signs a hash of).
    static func clientData(_ type: String, _ challenge: Data, _ origin: String) -> Data {
        let c = challenge.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let json = "{\"type\":\"\(type)\",\"challenge\":\"\(c)\",\"origin\":\"\(origin)\",\"crossOrigin\":false}"
        return Data(json.utf8)
    }

    static func b64(_ b: bromure_bytes) -> String {
        guard let d = b.data else { return "" }
        return Data(bytes: d, count: Int(b.len)).base64EncodedString()
    }
}
