import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Moving a workspace to a newer base image.

extension ACAppDelegate {
    /// Send one `vm.disk_reset` event to the workspace backend so admins
    /// can correlate "this install was reset" with the supply-chain
    /// timeline that precedes / follows it. `BACEventEmitter` already
    /// no-ops when the Mac isn't enrolled or the profile is in private
    /// mode, so this is safe to call unconditionally.
    func emitDiskResetEvent(profile: Profile, reason: String) {
        var data: [String: AnyJSON] = [
            "reason": .string(reason),
        ]
        if let v = profile.baseImageVersionAtClone {
            data["base_image_version_at_clone"] = .string(v)
        }
        if let v = readCurrentBaseVersion() {
            data["base_image_version_current"] = .string(v)
        }
        BACEventEmitter.shared.emitDetached(
            profileID: profile.id,
            eventType: "vm.disk_reset",
            eventData: data)
    }

    /// Record which base image a freshly cloned system disk came from, on the
    /// STORED record — never on the launch-time copy. By the time the disk is
    /// cloned, `launch()`/`relaunchVM()` hold a profile that
    /// `overlaidWithGlobalModels` has rewritten (every agent appended, auth
    /// modes and routing recomputed from the global Models settings); saving
    /// that copy persisted the projection into the workspace, so a first boot
    /// silently turned "Claude Code only" into "every agent, Ready".
    /// The base on disk is newer than the one this workspace's disk was
    /// cloned from, and the user hasn't said "No" to this very base or
    /// "Remind me later" within the day: the upgrade offer is due.
    func baseImageUpgradeOfferDue(_ profile: Profile, current: String?) -> Bool {
        guard FileManager.default.fileExists(atPath: store.diskURL(for: profile).path),
              let recorded = profile.baseImageVersionAtClone,
              let current, recorded != current else { return false }
        if profile.baseImageUpgradeDeclinedFor == current { return false }
        if profile.baseImageUpgradeAcceptedFor == current { return false }
        if let until = profile.baseImageUpgradeRemindAfter, until > Date() { return false }
        return true
    }

    /// The user already chose to move this workspace to the base on disk (the
    /// chooser after a base-image install), and its disk is still from an
    /// older one: this boot resets it, without asking.
    func acceptedBaseImageUpgradeDue(_ profile: Profile, current: String?) -> Bool {
        // A disk with no record of its base counts as older: the chooser
        // offers it, so its Update must reset it too.
        guard let current, profile.baseImageUpgradeAcceptedFor == current,
              profile.baseImageVersionAtClone != current,
              FileManager.default.fileExists(atPath: store.diskURL(for: profile).path) else { return false }
        return true
    }

    /// The chooser's answers, on the STORED record: "Update" (`accepted`)
    /// resets the disk at the next boot; "Keep" is the drift prompt's "No"
    /// for this base. Either one clears the other and any "Remind me later".
    func recordBaseImageUpdateChoice(profileID: UUID, current: String, update: Bool) {
        guard var p = store.loadAll().first(where: { $0.id == profileID }) else { return }
        p.baseImageUpgradeAcceptedFor = update ? current : nil
        p.baseImageUpgradeDeclinedFor = update ? nil : current
        p.baseImageUpgradeRemindAfter = nil
        try? store.save(p)
        profiles = store.loadAll()
    }

    /// The upgrade offer's buttons, in order — shared by the local alert
    /// and the fat-client (broker) rendering. Index 0 upgrades; the other
    /// two launch as-is and remember the answer (`recordBaseImageUpgradeAnswer`).
    static let baseImageUpgradeButtons = ["Yes, upgrade", "No", "Remind me later"]

    /// Apply the offer's answer: "Yes" resets the disk now; "No" keeps quiet
    /// until a different base ships; "Remind me later" keeps quiet until the
    /// next boot after a day. Answers are stored on the STORED record (see
    /// `stampBaseImageVersionAtClone` for why not the launch-time copy).
    /// The launch-time copy is updated too (`inout`): `launch` saves that
    /// copy right after (`store.touch`), which would otherwise put the old
    /// answer back over the stored record.
    ///
    /// The offer is a modal (or, remote, a suspended wait): a boot that began
    /// meanwhile — an automation's timer fires inside the modal run loop —
    /// has the disk open, and "Yes" must not delete it from under that VM.
    /// Then: "No" and "Remind me later" are still recorded (they touch no
    /// disk); "Yes" is not carried out, and says so (`upgradeSkipped`).
    /// Either way that other boot owns the workspace: this launch stops.
    /// One launch question (upgrade, wipe) up per workspace at a time.
    struct LaunchQuestionGate {
        private var up = Set<Profile.ID>()
        /// False: this workspace already has one up — don't ask, don't boot.
        mutating func begin(_ id: Profile.ID) -> Bool { up.insert(id).inserted }
        mutating func end(_ id: Profile.ID) { up.remove(id) }
        func isUp(_ id: Profile.ID) -> Bool { up.contains(id) }
    }

    enum UpgradeAnswerOutcome: Equatable {
        case applied
        case diskInUse(upgradeSkipped: Bool)
    }

    @discardableResult
    func applyBaseImageUpgradeAnswer(_ index: Int, profile: inout Profile,
                                     current: String) -> UpgradeAnswerOutcome {
        let busy = diskInUse(profile.id)
        switch index {
        case 0:
            if busy { return .diskInUse(upgradeSkipped: true) }
            try? store.resetDisk(for: profile)
            emitDiskResetEvent(profile: profile, reason: "base_image_drift")
        case 1:
            profile.baseImageUpgradeDeclinedFor = current
            profile.baseImageUpgradeRemindAfter = nil
            recordBaseImageUpgradeAnswer(profileID: profile.id, declinedFor: current, remindAfter: nil)
        default:
            let until = Date().addingTimeInterval(24 * 3600)
            profile.baseImageUpgradeDeclinedFor = nil
            profile.baseImageUpgradeRemindAfter = until
            recordBaseImageUpgradeAnswer(profileID: profile.id, declinedFor: nil, remindAfter: until)
        }
        return busy ? .diskInUse(upgradeSkipped: false) : .applied
    }

    /// "Yes, upgrade" answered after the workspace started anyway (an
    /// automation, during the prompt): what happened, and what to do.
    static func upgradeSkippedParts(_ name: String) -> (title: String, message: String) {
        (String(format: NSLocalizedString("“%@” wasn't upgraded", comment: "base image upgrade skipped"), name),
         NSLocalizedString(
            "It started on its current disk while the question was up (an automation launched it). Shut it down and start it again to be asked again.",
            comment: "base image upgrade skipped"))
    }

    func showUpgradeSkipped(_ profile: Profile) {
        let (title, message) = Self.upgradeSkippedParts(profile.name)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    private func recordBaseImageUpgradeAnswer(profileID: UUID, declinedFor: String?, remindAfter: Date?) {
        guard var p = store.loadAll().first(where: { $0.id == profileID }) else { return }
        p.baseImageUpgradeDeclinedFor = declinedFor
        p.baseImageUpgradeRemindAfter = remindAfter
        try? store.save(p)
        profiles = store.loadAll()
    }

    func stampBaseImageVersionAtClone(_ version: String, profileID: UUID) {
        guard var p = store.loadAll().first(where: { $0.id == profileID }) else { return }
        p.baseImageVersionAtClone = version
        try? store.save(p)
        profiles = store.loadAll()
        refreshSidebar()
    }
}
