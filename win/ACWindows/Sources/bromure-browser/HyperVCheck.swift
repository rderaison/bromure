import ACWindows
import Foundation
import WinSDK

/// Before anything else at launch: every session is a Hyper-V VM, so when
/// Hyper-V can't be used the app says so at once, politely, with what to do
/// (ui/hyperv.html) — instead of a download, then a failed boot.
enum HyperVCheck {
    /// Why Hyper-V can't be used here.
    enum Problem: String {
        /// Windows Home: no Hyper-V at all.
        case home
        /// Virtualization is off in the PC's firmware (VT-x / AMD-V).
        case firmware
        /// The Hyper-V feature isn't turned on.
        case disabled
        /// Its Host Compute Service (vmcompute) is there but won't run.
        case stopped
        /// This account may not start VMs (not in Hyper-V Administrators).
        case access
        /// Something else: the detail says what.
        case other
    }

    struct Diagnosis {
        var problem: Problem
        var detail = ""
    }

    /// nil when Hyper-V is usable. BROMURE_TEST_HYPERV=<problem> pretends
    /// (the page's screenshots and tests).
    static func diagnose() -> Diagnosis? {
        if let t = ProcessInfo.processInfo.environment["BROMURE_TEST_HYPERV"], let p = Problem(rawValue: t) {
            return Diagnosis(problem: p, detail: p == .other ? "HcsEnumerateComputeSystems failed (0x80370102)" : "")
        }
        // Usable: HCS answers this user (it starts its service on demand).
        var hcsError: Hcs.Failure?
        do { _ = try Hcs.enumerate(); return nil } catch let e as Hcs.Failure { hcsError = e } catch {}
        let service = serviceState("vmcompute")
        if service == nil {
            if edition().hasPrefix("Core") { return Diagnosis(problem: .home) }
            // Virtualization off in firmware: the feature can be turned on,
            // but Hyper-V won't start. (Once Hyper-V runs, Windows itself
            // is under it and this reads false: only asked here.)
            if !IsProcessorFeaturePresent(21 /* PF_VIRT_FIRMWARE_ENABLED */) { return Diagnosis(problem: .firmware) }
            return Diagnosis(problem: .disabled)
        }
        if let e = hcsError, UInt32(bitPattern: e.hresult) == 0x8007_0005 { return Diagnosis(problem: .access) }
        if service != DWORD(SERVICE_RUNNING) {
            if !IsProcessorFeaturePresent(21) { return Diagnosis(problem: .firmware) }
            return Diagnosis(problem: .stopped)
        }
        return Diagnosis(problem: .other, detail: hcsError.map { "\($0)" } ?? "Hyper-V didn't answer")
    }

    /// The service's state (SERVICE_RUNNING, …), or nil when it isn't installed.
    static func serviceState(_ name: String) -> DWORD? {
        guard let scm = OpenSCManagerW(nil, nil, DWORD(SC_MANAGER_CONNECT)) else { return nil }
        defer { CloseServiceHandle(scm) }
        let n = Array(name.utf16) + [0]
        guard let s = OpenServiceW(scm, n, DWORD(SERVICE_QUERY_STATUS)) else { return nil }
        defer { CloseServiceHandle(s) }
        var st = SERVICE_STATUS()
        guard QueryServiceStatus(s, &st) else { return nil }
        return st.dwCurrentState
    }

    /// Windows' edition: "Core…" for Home, "Professional", "Enterprise", …
    static func edition() -> String {
        var buf = [UInt16](repeating: 0, count: 128)
        var size = DWORD(buf.count * 2)
        let key = Array("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion".utf16) + [0]
        let value = Array("EditionID".utf16) + [0]
        guard RegGetValueW(HKEY_LOCAL_MACHINE, key, value, DWORD(RRF_RT_REG_SZ), nil, &buf, &size) == ERROR_SUCCESS else { return "" }
        return String(decoding: buf.prefix { $0 != 0 }, as: UTF16.self)
    }

    /// This account, as `Add-LocalGroupMember` takes it.
    static var account: String {
        let env = ProcessInfo.processInfo.environment
        let user = env["USERNAME"] ?? ""
        if let d = env["USERDOMAIN"], !d.isEmpty { return d + "\\" + user }
        return user
    }

    /// The fixes, each in an elevated PowerShell that stays open (its output,
    /// and Enable-WindowsOptionalFeature's restart question, stay visible).
    static func command(for problem: Problem) -> String? {
        switch problem {
        case .disabled: return "Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All"
        case .stopped: return "Set-Service vmcompute -StartupType Manual; Start-Service vmcompute"
        // Hyper-V Administrators by its SID (the group's name is localized).
        case .access: return "Add-LocalGroupMember -SID S-1-5-32-578 -Member '\(account.replacingOccurrences(of: "'", with: "''"))'"
        default: return nil
        }
    }

    /// Shows the page when Hyper-V isn't usable, until it is ("Check again")
    /// or the person closes it. True: go on.
    static func ensure() async -> Bool {
        guard var d = diagnose() else { return true }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let lock = NSLock()
            var finished = false
            func finish(_ ok: Bool) {
                let first = lock.withLock { () -> Bool in defer { finished = true }; return !finished }
                if first { done.resume(returning: ok) }
            }
            let window = WebWindow(.init(title: "Bromure Web", page: "hyperv.html", width: 460, height: 560,
                                         resizable: false, captionless: true))
            func send(_ w: WebWindow, _ d: Diagnosis) {
                w.send(["type": "init", "problem": d.problem.rawValue, "detail": d.detail, "account": account,
                        "command": command(for: d.problem) as Any])
            }
            window.onClose = { finish(false) }
            window.onMessage = { w, m in
                switch m["type"] as? String {
                case "fix":
                    guard let c = command(for: d.problem) else { return }
                    elevatedPowerShell(c)
                case "open":
                    // Only these, never a page's string.
                    switch m["what"] as? String {
                    case "features": shell("optionalfeatures.exe")
                    case "recovery": shell("ms-settings:recovery")
                    case "activation": shell("ms-settings:activation")
                    case "learn": shell("https://learn.microsoft.com/virtualization/hyper-v-on-windows/quick-start/enable-hyper-v")
                    default: break
                    }
                case "check":
                    if let again = diagnose() {
                        d = again
                        send(w, again)
                        w.send(["type": "stillBlocked"])
                    } else {
                        finish(true)
                        w.close()
                    }
                case "quit":
                    finish(false)
                    w.close()
                case "resize":
                    if let height = (m["height"] as? NSNumber)?.int32Value, height > 100 { w.setClientHeight(height) }
                default:
                    break
                }
            }
            send(window, d)
            window.show()
        }
    }

    static func shell(_ target: String, verb: String? = nil, parameters: String? = nil) {
        let t = Array(target.utf16) + [0]
        let v = verb.map { Array($0.utf16) + [0] }
        let p = parameters.map { Array($0.utf16) + [0] }
        _ = v.withOptional { vp in p.withOptional { pp in ShellExecuteW(nil, vp, t, pp, nil, SW_SHOWNORMAL) } }
    }

    /// PowerShell as administrator (Windows asks first), left open.
    static func elevatedPowerShell(_ command: String) {
        let c = command.replacingOccurrences(of: "\"", with: "\\\"")
        shell("powershell.exe", verb: "runas", parameters: "-NoProfile -NoExit -Command \"\(c)\"")
    }
}

private extension Optional where Wrapped == [UInt16] {
    func withOptional<R>(_ body: (UnsafePointer<UInt16>?) -> R) -> R {
        switch self {
        case .some(let a): return a.withUnsafeBufferPointer { body($0.baseAddress) }
        case .none: return body(nil)
        }
    }
}
