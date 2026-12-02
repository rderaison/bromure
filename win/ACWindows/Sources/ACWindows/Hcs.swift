import CWinPlatform
import Foundation
import WinSDK

/// The Host Compute Service (computecore.dll): Hyper-V VMs without the
/// Hyper-V manager. A compute system is created from a JSON document (the
/// v2 schema, `HcsVMDocument`), started, and watched through an event
/// callback; every call is an "operation" waited for here.
///
/// A user in Hyper-V Administrators needs no elevation (win/spike/hcs).
// @port-skip linux-only: windows-only: the HCS API (Linux: Firecracker's API, FirecrackerAPI)
public enum Hcs {
    // @port-skip linux-only: windows-only: HCS errors
    public struct Failure: Error, CustomStringConvertible, Equatable {
        public let call: String
        public let hresult: HRESULT
        /// HCS's own JSON error document, when it gave one.
        public let detail: String

        // @port-skip linux-only: windows-only: HCS errors
        public var description: String {
            let hex = String(UInt32(bitPattern: hresult), radix: 16, uppercase: true)
            return detail.isEmpty ? "\(call): HRESULT 0x\(hex)" : "\(call): HRESULT 0x\(hex): \(Self.message(detail))"
        }

        /// The `ErrorMessage` of HCS's error document, if it has one.
        // @port-skip linux-only: windows-only: HCS errors
        static func message(_ json: String) -> String {
            guard let d = json.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return json }
            if let m = o["ErrorMessage"] as? String { return m }
            if let e = o["ErrorEvents"] as? [[String: Any]], let m = e.first?["Message"] as? String { return m }
            return json
        }
    }

    /// Whether HCS is here and usable by this user (the service runs and
    /// the user may talk to it): a cheap enumeration.
    // @port-skip linux-only: windows-only: HCS availability
    public static func available() -> Bool {
        (try? enumerate()) != nil
    }

    /// Every compute system this user can see (`[{"Id": …, "Owner": …, "State": …}]`).
    // @port-skip linux-only: windows-only: HCS enumeration
    public static func enumerate(query: String? = nil) throws -> [[String: Any]] {
        let json = try operation("HcsEnumerateComputeSystems") { op in
            withWide(query) { HcsEnumerateComputeSystems($0, op) }
        }
        guard let d = json.data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
            return []
        }
        return a
    }

    /// Runs one HCS call that takes an operation, and waits for its result
    /// document. Throws `Failure` with HCS's error document.
    // @port-skip linux-only: windows-only: HCS operations
    @discardableResult
    static func operation(_ name: String, timeoutMs: DWORD = INFINITE, _ call: (HCS_OPERATION) -> HRESULT) throws -> String {
        guard let op = HcsCreateOperation(nil, nil) else { throw Failure(call: name, hresult: HRESULT(bitPattern: 0x8000_4005), detail: "") }
        defer { HcsCloseOperation(op) }
        let hr = call(op)
        guard hr >= 0 else { throw Failure(call: name, hresult: hr, detail: "") }
        var result: PWSTR? = nil
        let hr2 = HcsWaitForOperationResult(op, timeoutMs, &result)
        let doc = result.map { String(decodingCString: $0, as: UTF16.self) } ?? ""
        if let result { LocalFree(result) }
        guard hr2 >= 0 else { throw Failure(call: name, hresult: hr2, detail: doc) }
        return doc
    }

    // @port-skip linux-only: windows-only: UTF-16 for HCS
    static func withWide<R>(_ s: String?, _ body: (UnsafePointer<WCHAR>?) -> R) -> R {
        guard let s else { return body(nil) }
        var w = Array(s.utf16)
        w.append(0)
        return w.withUnsafeBufferPointer { body($0.baseAddress) }
    }

    /// Grants the VM `vmID` (its compute system id) access to `path`: the
    /// VM's worker process runs as its own virtual account, which must be
    /// on a disk's or a kernel's ACL.
    // @port-skip linux-only: windows-only: HcsGrantVmAccess
    public static func grantAccess(vmID: String, path: String) throws {
        let hr = withWide(vmID) { id in withWide(path) { HcsGrantVmAccess(id, $0) } }
        guard hr >= 0 else { throw Failure(call: "HcsGrantVmAccess \(path)", hresult: hr, detail: "") }
    }

    /// Takes the VM's access to `path` back.
    // @port-skip linux-only: windows-only: HcsRevokeVmAccess
    public static func revokeAccess(vmID: String, path: String) {
        _ = withWide(vmID) { id in withWide(path) { HcsRevokeVmAccess(id, $0) } }
    }
}

/// One compute system: a handle, its events, its lifecycle calls.
// @port-skip linux-only: windows-only: an HCS compute system (Linux: the firecracker process)
public final class HcsSystem: @unchecked Sendable {
    // @port-skip linux-only: windows-only: HCS events
    public enum Event: Sendable, Equatable {
        /// The system ended: `exitType` is HCS's (`GracefulExit`,
        /// `ForcedExit`, `UnexpectedExit`, `Unknown`), from the event data.
        case exited(exitType: String, detail: String)
        case crashInitiated(String)
        case crashReport(String)
        case other(type: Int32, data: String)
    }

    public let id: String
    private var handle: HCS_SYSTEM?
    private let lock = NSLock()
    private var listener: (@Sendable (Event) -> Void)?
    private var context: Unmanaged<HcsSystem>?

    // @port-skip linux-only: windows-only: HCS system handle
    private init(id: String, handle: HCS_SYSTEM) {
        self.id = id
        self.handle = handle
    }

    /// Creates (not starts) the system from its JSON document.
    // @port-skip linux-only: windows-only: HcsCreateComputeSystem
    public static func create(id: String, document: String) throws -> HcsSystem {
        var system: HCS_SYSTEM? = nil
        try Hcs.operation("HcsCreateComputeSystem \(id)") { op in
            Hcs.withWide(id) { i in Hcs.withWide(document) { HcsCreateComputeSystem(i, $0, op, nil, &system) } }
        }
        guard let system else { throw Hcs.Failure(call: "HcsCreateComputeSystem \(id)", hresult: -1, detail: "no handle") }
        return HcsSystem(id: id, handle: system)
    }

    /// Opens a system that already exists (one a previous daemon started).
    // @port-skip linux-only: windows-only: HcsOpenComputeSystem
    public static func open(id: String) throws -> HcsSystem {
        var system: HCS_SYSTEM? = nil
        let hr = Hcs.withWide(id) { HcsOpenComputeSystem($0, DWORD(GENERIC_ALL), &system) }
        guard hr >= 0, let system else { throw Hcs.Failure(call: "HcsOpenComputeSystem \(id)", hresult: hr, detail: "") }
        return HcsSystem(id: id, handle: system)
    }

    /// The handle, for APIs that take one directly (HDV's device host).
    // @port-skip linux-only: windows-only: HCS handle
    public func rawHandle() throws -> HCS_SYSTEM { try current() }

    // @port-skip linux-only: windows-only: HCS handle
    private func current() throws -> HCS_SYSTEM {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw Hcs.Failure(call: "compute system \(id)", hresult: HRESULT(bitPattern: 0x8037_0110), detail: "closed") }
        return handle
    }

    // @port-skip linux-only: windows-only: HcsStartComputeSystem
    public func start() throws {
        let h = try current()
        try Hcs.operation("HcsStartComputeSystem \(id)") { HcsStartComputeSystem(h, $0, nil) }
    }

    /// A clean shutdown through the guest's integration (hv_utils): the
    /// guest's init powers off. Returns once HCS accepted it.
    // @port-skip linux-only: windows-only: HcsShutDownComputeSystem
    public func shutDown(timeoutMs: DWORD = 30_000) throws {
        let h = try current()
        try Hcs.operation("HcsShutDownComputeSystem \(id)", timeoutMs: timeoutMs) { HcsShutDownComputeSystem(h, $0, nil) }
    }

    // @port-skip linux-only: windows-only: HcsTerminateComputeSystem
    public func terminate() throws {
        let h = try current()
        try Hcs.operation("HcsTerminateComputeSystem \(id)") { HcsTerminateComputeSystem(h, $0, nil) }
    }

    // @port-skip linux-only: windows-only: HcsPauseComputeSystem
    public func pause() throws {
        let h = try current()
        try Hcs.operation("HcsPauseComputeSystem \(id)") { HcsPauseComputeSystem(h, $0, nil) }
    }

    // @port-skip linux-only: windows-only: HcsResumeComputeSystem
    public func resume() throws {
        let h = try current()
        try Hcs.operation("HcsResumeComputeSystem \(id)") { HcsResumeComputeSystem(h, $0, nil) }
    }

    /// Saves the (paused) system's state to `file` (its memory and devices).
    // @port-skip linux-only: windows-only: HcsSaveComputeSystem
    public func save(to file: String) throws {
        let h = try current()
        let options = try JSONSerialization.data(withJSONObject: ["SaveType": "ToFile", "SaveStateFilePath": file])
        try Hcs.operation("HcsSaveComputeSystem \(id)") { op in
            Hcs.withWide(String(decoding: options, as: UTF8.self)) { HcsSaveComputeSystem(h, op, $0) }
        }
    }

    /// The system's properties document (`Id`, `RuntimeId`, `State`, …).
    // @port-skip linux-only: windows-only: HcsGetComputeSystemProperties
    public func properties(query: String? = nil) throws -> [String: Any] {
        let h = try current()
        let json = try Hcs.operation("HcsGetComputeSystemProperties \(id)") { op in
            Hcs.withWide(query) { HcsGetComputeSystemProperties(h, op, $0) }
        }
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return [:]
        }
        return o
    }

    /// The VM's HvSocket address: its RuntimeId.
    // @port-skip linux-only: windows-only: the HvSocket VmId
    public func runtimeID() throws -> String {
        guard let r = try properties()["RuntimeId"] as? String else {
            throw Hcs.Failure(call: "RuntimeId of \(id)", hresult: -1, detail: "no RuntimeId")
        }
        return r
    }

    /// Delivers the system's events to `handler`, from HCS's thread.
    // @port-skip linux-only: windows-only: HcsSetComputeSystemCallback
    public func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) throws {
        let h = try current()
        lock.lock()
        listener = handler
        if context == nil { context = Unmanaged.passRetained(self) }
        let ctx = context!.toOpaque()
        lock.unlock()
        let hr = HcsSetComputeSystemCallback(h, HcsEventOptionNone, ctx) { event, ctx in
            guard let event, let ctx else { return }
            let me = Unmanaged<HcsSystem>.fromOpaque(ctx).takeUnretainedValue()
            let data = event.pointee.EventData.map { String(decodingCString: $0, as: UTF16.self) } ?? ""
            let e: Event
            switch event.pointee.Type {
            case HcsEventSystemExited:
                var exitType = "Unknown"
                if let d = data.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let t = o["ExitType"] as? String { exitType = t }
                e = .exited(exitType: exitType, detail: data)
            case HcsEventSystemCrashInitiated: e = .crashInitiated(data)
            case HcsEventSystemCrashReport: e = .crashReport(data)
            default: e = .other(type: Int32(event.pointee.Type.rawValue), data: data)
            }
            me.lock.lock()
            let l = me.listener
            me.lock.unlock()
            l?(e)
        }
        guard hr >= 0 else { throw Hcs.Failure(call: "HcsSetComputeSystemCallback \(id)", hresult: hr, detail: "") }
    }

    /// Closes the handle (the system goes on if it shouldn't end with it).
    // @port-skip linux-only: windows-only: HcsCloseComputeSystem
    public func close() {
        lock.lock()
        let h = handle
        handle = nil
        let ctx = context
        context = nil
        listener = nil
        lock.unlock()
        if let h { HcsCloseComputeSystem(h) }
        ctx?.release()
    }

    deinit {
        if let handle { HcsCloseComputeSystem(handle) }
    }
}
