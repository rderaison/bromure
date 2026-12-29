import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// What a remote client is told of the state here.

extension ACAppDelegate {
    // MARK: - Fat-client state serialization

    /// All workspaces (running or not) as sidebar rows — the exact shape
    /// `refreshSidebar()` builds `ProfileRow` from, so a fat client renders the
    /// source list 1:1.
    /// home.img's size, or NSNull when there is none (the row says so, rather
    /// than leaving the key out like a server too old to report it).
    /// From `FileFacts`: never waits on the disk. NSNull while not known yet,
    /// as for an image that doesn't exist.
    static func homeImageBytes(_ url: URL) -> Any {
        guard let f = FileFacts.shared.facts(url), f.exists else { return NSNull() }
        return Int(f.size)
    }

    /// A workspace's browser settings in its `/state` row
    /// (`RemoteHostController.applyBrowserFields` reads them back).
    nonisolated static func browserRowFields(_ p: Profile) -> [String: Any] {
        ["browserDisabled": p.browserDisabled,
         "browserPersistent": p.browserPersistent,
         "browserAllowUploads": p.browserAllowUploads,
         "browserAllowDownloads": p.browserAllowDownloads,
         "browserWebcam": p.browserWebcam,
         "browserMicrophone": p.browserMicrophone]
    }

    @MainActor func automationWorkspaceList() -> [[String: Any]] {
        profiles.map { p in
            let state: String
            switch runState(for: p, cached: true) {
            case .running:   state = "running"
            case .booting:   state = "booting"
            case .suspended: state = "suspended"
            case .off:       state = "off"
            }
            // Spec numbers the fat client's VM dashboard needs even for an
            // off/suspended workspace (no `vms` entry to read them from).
            let dash = vmDashboardData(for: p.id)
            var row: [String: Any] = [
                "id": p.id.uuidString,
                "name": p.name,
                "accentHex": p.color.hexInUI,
                "color": p.color.rawValue,
                "tool": p.tool.rawValue,
                "authMode": p.authMode.rawValue,
                "state": state,
                "compromised": FileFacts.shared.facts(SessionDisk.compromiseMarkURL(profile: p, store: store))?.exists ?? false,
                "memoryGB": p.memoryGB,
                "cpuCount": UbuntuSandboxVM.runtimeCPUs,
                "diskAllocatedBytes": dash.diskAllocated,
                "diskCapacityBytes": dash.diskCapacity,
                // A fat client's editor remeasures when this moves (a wipe,
                // reset or rollback leaves the run state as it was).
                "homeImageBytes": Self.homeImageBytes(store.homeImageURL(for: p)),
                // Which credentials it holds (never the values): a fat client's
                // automation and code-review editors gate on them, and its
                // mirrored profile carries no credentials at all.
                "hasGitHubToken": p.hasGitHubCredential,
                "hasLinearToken": !p.linearToken.isEmpty,
                "askBeforeUseLabels": p.askBeforeUseCredentialLabels,
                // Its other agents (which, and how they sign in — never a
                // key): a fat client's automation editor offered only the
                // primary one.
                "additionalTools": p.additionalTools.filter { $0.tool != p.tool }.map {
                    ["tool": $0.tool.rawValue, "authMode": $0.authMode.rawValue]
                },
                // The agents it can run (set up there, or through the Models
                // settings / a shared sign-in) — what a fat client's agent
                // pickers offer. Its mirror sees none of the host's models.
                "readyTools": readyToolSpecs(for: p).map {
                    ["tool": $0.tool.rawValue, "authMode": $0.authMode.rawValue]
                },
                "squelch": p.squelch.enabled,
                // Something restricts its traffic (OpenShell, the boundary,
                // or the Bromure Firewall): a fat client shows the Sandbox
                // drawer's shield only then.
                "sandboxed": p.restrictsEgress,
                // Its notes: the fat client's dashboard card and row tooltip.
                "comments": p.comments,
            ]
            // Its browser settings: a fat client runs the workspace's
            // browser itself, so it needs them -- the off switch above all.
            row.merge(Self.browserRowFields(p)) { _, new in new }
            row.merge(p.taskRowFields) { _, new in new }
            row["taskModelOptions"] = TaskRoute.groups(ModelSettingsStore.shared.effective(for: p)).map(\.row)
            if let sum = SquelchLedger.shared.summary(p.id) { row["squelchSummary"] = Self.codableToDict(sum) }
            // Wedged at boot on filesystem errors (the decision prompt rides
            // pendingPrompts; this lets clients badge the workspace row too).
            if let failure = activeBootFailures[p.id] { row["bootFailure"] = failure }
            // Terminal appearance OVERRIDES only (nil = unset): the fat client
            // mirrors them into its Profile so its ghostty surfaces render the
            // workspace's colors/fonts; unset fields keep falling back to the
            // CLIENT's own Terminal.app defaults, same per-field semantics as
            // resolveStyle locally.
            if let v = p.customFontFamily { row["fontFamily"] = v }
            if let v = p.customFontSize { row["fontSize"] = v }
            if let v = p.customBackgroundHex { row["backgroundHex"] = v }
            if let v = p.customForegroundHex { row["foregroundHex"] = v }
            return row
        }
    }

    /// The persisted grid (StageLayout) — cells + focus/zoom — so the fat
    /// client mirrors the grid 1:1.
    @MainActor func automationGridLayout() -> [String: Any] {
        let gridStore = unifiedWindow?.gridStore ?? GridLayoutStore()
        let cells: [[String: Any]] = gridStore.cells.map {
            ["profileID": $0.profileID.uuidString, "windowIndex": $0.windowIndex, "label": $0.label]
        }
        var out: [String: Any] = ["cells": cells, "autoFill": gridStore.autoFill]
        if let f = gridStore.focusedCellID { out["focusedCellID"] = f }
        if let z = gridStore.zoomedCellID { out["zoomedCellID"] = z }
        return out
    }

    /// Scheduled automations + run history, JSON-encoded from the Codable
    /// models so the fat client mirrors (and can round-trip) them verbatim.
    @MainActor func automationScheduledList() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        return [
            "automations": encodedRows(scheduledAutomationStore.automations, "automations"),
            "runs": encodedRows(scheduledAutomationStore.runs, "automationRuns"),
            "nextFires": scheduledAutomationStore.allNextFires()
                .mapValues { iso.string(from: $0) },
            // The clock the schedules run on: a client in another zone
            // names it, and shows its own equivalent.
            "timeZone": TimeZone.current.identifier,
            // Repository watches + findings ride along for the fat client.
            "watches": encodedRows(findingStore.watches, "watches"),
            "findings": encodedRows(findingStore.findings, "findings"),
        ]
    }

    /// `codableToDict` of each item, reusing what an unchanged one encoded to
    /// last time (see `EncodedRowMemo`).
    func encodedRows<T: Encodable & Equatable & Identifiable>(_ items: [T], _ key: String) -> [[String: Any]] {
        encodedRowMemo.rows(items, key, encode: Self.codableToDict)
    }

    static func codableToDict<T: Encodable>(_ value: T) -> [String: Any]? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(value),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// Apply a whole grid layout received from a fat client (last-writer-wins).
    @MainActor func automationApplyGridLayout(_ doc: [String: Any]) -> Bool {
        guard let gridStore = unifiedWindow?.gridStore else { return false }
        let cells = (doc["cells"] as? [[String: Any]]) ?? []
        gridStore.replaceAll(cells.compactMap { c -> GridCell? in
            guard let pidStr = c["profileID"] as? String, let pid = UUID(uuidString: pidStr),
                  let idx = c["windowIndex"] as? Int else { return nil }
            return GridCell(profileID: pid, windowIndex: idx, label: c["label"] as? String ?? "")
        })
        gridStore.focusedCellID = doc["focusedCellID"] as? String
        gridStore.zoomedCellID = doc["zoomedCellID"] as? String
        if let auto = doc["autoFill"] as? Bool { gridStore.setAutoFill(auto) }
        return true
    }

    /// Upsert a scheduled automation received from a fat client.
    @MainActor func automationUpsertScheduled(_ doc: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: doc) else { return false }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let automation = try? dec.decode(ScheduledAutomation.self, from: data) else { return false }
        // An event trigger on a Bromure Sidecar Mac can't poll (no token for
        // it here): refused while enabled; disabling one is always allowed.
        if automation.enabled, profile(for: automation.profileID) == nil,
           attachedMachines[automation.profileID] != nil, automation.trigger.sidecarRefusal != nil {
            return false
        }
        saveAutomation(automation)
        return true
    }
}
