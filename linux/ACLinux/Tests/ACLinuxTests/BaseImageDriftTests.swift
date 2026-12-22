import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux

@Suite("Base image stamps")
struct BaseImageStampTests {
    @Test("a same-major rebuild bumps a dot-revision; a new major, or none on disk, writes the version fresh")
    func nextStamp() {
        #expect(InterimBake.majorVersion(of: "201") == "201")
        #expect(InterimBake.majorVersion(of: "201.3") == "201")
        #expect(InterimBake.nextStamp(priorStamp: nil, bundled: "201") == "201")
        #expect(InterimBake.nextStamp(priorStamp: " ", bundled: "201") == "201")
        #expect(InterimBake.nextStamp(priorStamp: "201\n", bundled: "201") == "201.1")
        #expect(InterimBake.nextStamp(priorStamp: "201.1", bundled: "201") == "201.2")
        #expect(InterimBake.nextStamp(priorStamp: "200.7", bundled: "201") == "201")
        #expect(InterimBake.nextStamp(priorStamp: "201.x", bundled: "201") == "201.1")
        // A dotted --image-version: written, then bumped from.
        #expect(InterimBake.nextStamp(priorStamp: "201", bundled: "201.3") == "201.3")
        #expect(InterimBake.nextStamp(priorStamp: "201.3", bundled: "201.3") == "201.4")
        #expect(InterimBake.nextStamp(priorStamp: "201.5", bundled: "201.3") == "201.6")
    }

    @Test("only a strictly newer base is an upgrade: by major, then revision, numerically")
    func newer() {
        #expect(Daemon.baseVersion("201.1", isNewerThan: "201"))
        #expect(Daemon.baseVersion("201.10", isNewerThan: "201.9"))
        #expect(Daemon.baseVersion("202", isNewerThan: "201.7"))
        #expect(!Daemon.baseVersion("201", isNewerThan: "201.1"), "a downgrade")
        #expect(!Daemon.baseVersion("201.1", isNewerThan: "201.1"))
        #expect(Daemon.baseVersion("dev", isNewerThan: "201"), "not numbers: any other stamp")
    }

    @Test("a promotion cut short after its disk went live is finished; one for another disk, or before it, isn't")
    func rollForward() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func put(_ f: String, _ s: String) throws { try s.write(toFile: dir + "/" + f, atomically: true, encoding: .utf8) }
        func get(_ f: String) -> String? { try? String(contentsOfFile: dir + "/" + f, encoding: .utf8) }
        func stage() throws { for f in InterimBake.promotedFiles { try put(f + ".new", "new") } }
        let marker = InterimBake.promotionMarker
        try put("base.img", "old disk")
        for f in InterimBake.promotedFiles { try put(f, "old") }

        // A failed bake killed between its cleanup's deletes (or a stale
        // partial deleted by hand): its set names a disk that isn't base.img.
        try put("base.img.partial", "failed bake's disk")
        try stage()
        try put(marker, try #require(InterimBake.diskIdentity(dir + "/base.img.partial")))
        try FileManager.default.removeItem(atPath: dir + "/base.img.partial")
        #expect(InterimBake.finishPromotion(imageDir: dir) == nil)
        for f in InterimBake.promotedFiles {
            #expect(get(f) == "old", "the old disk keeps its \(f)")
            #expect(!FileManager.default.fileExists(atPath: dir + "/" + f + ".new"), "the failed bake's set is discarded")
        }
        #expect(!FileManager.default.fileExists(atPath: dir + "/" + marker))

        // A set with no marker (cut short while staging): discarded.
        try stage()
        #expect(InterimBake.finishPromotion(imageDir: dir) == nil)
        #expect(get("base.version") == "old" && get("vmlinuz.new") == nil)

        // Before the disk's rename: a partial beside the set; left alone.
        try put("base.img.partial", "new disk")
        try stage()
        try put(marker, try #require(InterimBake.diskIdentity(dir + "/base.img.partial")))
        #expect(InterimBake.finishPromotion(imageDir: dir) == nil)
        #expect(get("base.version") == "old" && get("vmlinuz.new") == "new")

        // After it (the rename carries the identity): rolled forward.
        #expect(rename(dir + "/base.img.partial", dir + "/base.img") == 0)
        try FileManager.default.removeItem(atPath: dir + "/vmlinuz.new")   // done before the crash
        try put("vmlinuz", "new")
        #expect(InterimBake.finishPromotion(imageDir: dir) == nil)
        for f in InterimBake.promotedFiles {
            #expect(get(f) == "new", "\(f)")
            #expect(!FileManager.default.fileExists(atPath: dir + "/" + f + ".new"))
        }
        #expect(!FileManager.default.fileExists(atPath: dir + "/" + marker), "the marker goes last")
        InterimBake.finishPromotionIfIdle(imageDir: dir)   // nothing left: a no-op
    }
}

extension DaemonGlobalSuites {
    /// The drift offer at a workspace's cold boot (macOS: launch's drift
    /// check, resolveRemoteLaunchPrompts): asked once a newer base is on
    /// disk; "Yes" resets the system disk, "No" holds for that base,
    /// "Remind me later" for a day; an unattended start boots as-is.
    @Suite("Base image drift", .serialized)
    struct BaseImageDriftTests {
        struct Setup {
            let d: Daemon, rec: VMRecord, profile: Profile, dir: String, disk: String
        }

        /// A stopped workspace cloned from base 201, with 201.1 on disk.
        static func setup(recorded: String? = "201", current: String = "201.1") async throws -> Setup {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            var p = Profile(name: "drifted", tool: .claude, authMode: .token)
            p.baseImageVersionAtClone = recorded
            p = try ProfileStore().save(p)
            let key = p.id.uuidString.lowercased()
            var rec = RepairMarksTests.stopped(key)
            rec.name = "drifted"
            try await d.registerForTesting(rec)
            try FileManager.default.createDirectory(atPath: dir + "/image", withIntermediateDirectories: true)
            try (current + "\n").write(toFile: dir + "/image/base.version", atomically: true, encoding: .utf8)
            let vm = await d.vmDir(key)
            try FileManager.default.createDirectory(atPath: vm, withIntermediateDirectories: true)
            try Data("disk".utf8).write(to: URL(fileURLWithPath: vm + "/disk.raw"))
            // The launch itself stops here: no Firecracker in unit tests.
            Daemon.launchHookForTesting.withLockedValue { $0 = { _ in throw CancellationError() } }
            return Setup(d: d, rec: rec, profile: p, dir: dir, disk: vm + "/disk.raw")
        }

        static func teardown(_ s: Setup, prior: URL?) async {
            Daemon.launchHookForTesting.withLockedValue { $0 = nil }
            Daemon.driftAnswerForTesting.withLockedValue { $0 = nil }
            ProfileStore.defaultRootDir = prior
            await s.d.shutdown()
            try? FileManager.default.removeItem(atPath: s.dir)
        }

        static func answering(_ index: Int, count: NIOLockedValueBox<Int>) {
            Daemon.driftAnswerForTesting.withLockedValue { $0 = { _ in count.withLockedValue { $0 += 1 }; return index } }
        }

        static func stored(_ id: UUID) -> Profile? { ProfileStore().loadAll().first { $0.id == id } }

        @Test func yesResetsTheSystemDiskAndTheStartGoesOn() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let asked = NIOLockedValueBox(0)
            Self.answering(0, count: asked)
            let r = await s.d.start(s.rec)
            #expect(asked.withLockedValue { $0 } == 1)
            #expect(!FileManager.default.fileExists(atPath: s.disk), "the next boot clones base v201.1")
            #expect(!"\(r.body)".contains("base image"), "on to the launch: \(r.body)")
            await Self.teardown(s, prior: prior)
        }

        /// The finding: `start --use-saved-state` on a stopped workspace due
        /// for an upgrade asked, reset the system disk on "Yes", then
        /// refused (nothing saved to use). Refused first, nothing asked,
        /// the disk kept; so are both flags at once.
        @Test func aSavedStateRequestThatCantBootIsRefusedBeforeTheOffer() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let asked = NIOLockedValueBox(0)
            Self.answering(0, count: asked)
            let r = await s.d.start(s.rec, .object(["useSavedState": .bool(true)]))
            #expect(r.status == 409 && (r.body["error"]?.stringValue ?? "").contains("isn't suspended"), "\(r.body)")
            let both = await s.d.start(s.rec, .object(["useSavedState": .bool(true), "discardSavedState": .bool(true)]))
            #expect(both.status == 400, "\(both.body)")
            #expect(asked.withLockedValue { $0 } == 0, "not asked")
            #expect(FileManager.default.fileExists(atPath: s.disk), "the system disk is kept")
            // A resume of a VM that isn't suspended: refused as early.
            #expect(Daemon.savedStateRequestRefusal(s.rec, .object([:]), resumeOnly: true)?.status == 409)
            #expect(Daemon.savedStateRequestRefusal(s.rec, .object([:]), resumeOnly: false) == nil, "a plain start goes on")
            // A plain start still gets the offer.
            _ = await s.d.start(s.rec)
            #expect(asked.withLockedValue { $0 } == 1)
            await Self.teardown(s, prior: prior)
        }

        @Test func noHoldsForThatBaseAndKeepsTheDisk() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let asked = NIOLockedValueBox(0)
            Self.answering(1, count: asked)
            _ = await s.d.start(s.rec)
            #expect(FileManager.default.fileExists(atPath: s.disk))
            #expect(Self.stored(s.profile.id)?.baseImageUpgradeDeclinedFor == "201.1")
            _ = await s.d.start(s.rec)
            #expect(asked.withLockedValue { $0 } == 1, "not asked again for 201.1")
            // A newer base: asked again.
            try "201.2\n".write(toFile: s.dir + "/image/base.version", atomically: true, encoding: .utf8)
            _ = await s.d.start(s.rec)
            #expect(asked.withLockedValue { $0 } == 2)
            await Self.teardown(s, prior: prior)
        }

        @Test func remindMeLaterHoldsForADay() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let asked = NIOLockedValueBox(0)
            Self.answering(2, count: asked)
            _ = await s.d.start(s.rec)
            let p = try #require(Self.stored(s.profile.id))
            let until = try #require(p.baseImageUpgradeRemindAfter)
            #expect(abs(until.timeIntervalSinceNow - 86_400) < 60)
            #expect(p.baseImageUpgradeDeclinedFor == nil)
            #expect(FileManager.default.fileExists(atPath: s.disk))
            _ = await s.d.start(s.rec)
            #expect(asked.withLockedValue { $0 } == 1)
            await Self.teardown(s, prior: prior)
        }

        @Test func anUnattendedStartIsNotAskedAndBootsAsIs() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let asked = NIOLockedValueBox(0)
            Self.answering(0, count: asked)
            _ = await s.d.start(s.rec, unattended: true)
            #expect(asked.withLockedValue { $0 } == 0)
            #expect(FileManager.default.fileExists(atPath: s.disk))
            await Self.teardown(s, prior: prior)
        }

        @Test func noOfferOnTheSameBaseOrWithoutADiskOrARecord() async throws {
            let prior = ProfileStore.defaultRootDir
            for (recorded, current, disk) in [("201.1", "201.1", true), ("201", "201.1", false), (nil, "201.1", true),
                                              ("201.2", "201.1", true), ("201", "", true)] as [(String?, String, Bool)] {
                let s = try await Self.setup(recorded: recorded, current: current)
                if !disk { try FileManager.default.removeItem(atPath: s.disk) }
                let asked = NIOLockedValueBox(0)
                Self.answering(0, count: asked)
                _ = await s.d.start(s.rec)
                #expect(asked.withLockedValue { $0 } == 0, "\(String(describing: recorded)) \(current) disk \(disk)")
                await Self.teardown(s, prior: prior)
            }
        }

        @Test func oneQuestionPerWorkspaceAndYesWaitsForADiskInUse() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let release = NIOLockedValueBox(false), entered = NIOLockedValueBox(false)
            Daemon.driftAnswerForTesting.withLockedValue { $0 = { _ in
                entered.withLockedValue { $0 = true }
                while !release.withLockedValue({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
                return 0
            } }
            let first = Task { await s.d.start(s.rec) }
            while !entered.withLockedValue({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            let second = await s.d.start(s.rec)
            #expect(second.status == 409 && "\(second.body)".contains("question up"), "\(second.body)")
            // A start under way meanwhile has the disk: "Yes" isn't carried out.
            await s.d.markStartingForTesting(s.rec.id, true)
            release.withLockedValue { $0 = true }
            let r = await first.value
            #expect(r.status == 409 && (r.body["error"]?.stringValue ?? "").contains("wasn't upgraded"), "\(r.body)")
            #expect(FileManager.default.fileExists(atPath: s.disk))
            await s.d.markStartingForTesting(s.rec.id, false)
            await Self.teardown(s, prior: prior)
        }

        @Test func aRmWorkspaceWithItsQuestionUpIsntDropped() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let store = ProfileStore()
            store.markEphemeral(s.profile, owner: getpid())
            let release = NIOLockedValueBox(false), entered = NIOLockedValueBox(false)
            Daemon.driftAnswerForTesting.withLockedValue { $0 = { _ in
                entered.withLockedValue { $0 = true }
                while !release.withLockedValue({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
                return 1
            } }
            let first = Task { await s.d.start(s.rec) }
            while !entered.withLockedValue({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            // A second `vm run --rm` refused (the question is up) drops what it abandoned:
            // not this one, whose start waits on the question.
            await s.d.dropAbandonedEphemeral(s.profile.id)
            #expect(store.loadAll().contains { $0.id == s.profile.id }, "kept while its question is up")
            release.withLockedValue { $0 = true }
            _ = await first.value
            await Self.teardown(s, prior: prior)
        }

        @Test func vmRunsStartHeldByTheQuestionSaysSoAtOnce() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup()
            let release = NIOLockedValueBox(false), done = NIOLockedValueBox(false), launched = NIOLockedValueBox(false)
            Daemon.driftAnswerForTesting.withLockedValue { $0 = { _ in
                while !release.withLockedValue({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
                done.withLockedValue { $0 = true }
                return 1
            } }
            Daemon.launchHookForTesting.withLockedValue { $0 = { _ in
                launched.withLockedValue { $0 = true }; throw CancellationError()
            } }
            // vm run answers while the question is up, not once it's answered.
            let r = await s.d.startUnlessHeld(s.rec, s.profile)
            #expect(r.status == 409 && r.body["heldByQuestion"] == .bool(true), "\(r.body)")
            #expect((r.body["error"]?.stringValue ?? "").contains("waiting for an answer"), "\(r.body)")
            #expect(!done.withLockedValue { $0 })
            // The start goes on: it asked, and finishes once answered.
            release.withLockedValue { $0 = true }
            while !launched.withLockedValue({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(done.withLockedValue { $0 })
            while await s.d.starting.contains(s.rec.id) { try await Task.sleep(for: .milliseconds(10)) }
            await Self.teardown(s, prior: prior)
        }

        @Test func vmRunsStartWithNoQuestionIsTheStart() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup(recorded: "201.1", current: "201.1")
            let asked = NIOLockedValueBox(0)
            Self.answering(0, count: asked)
            let direct = await s.d.start(s.rec)
            let raced = await s.d.startUnlessHeld(s.rec, s.profile)
            #expect(raced.body["heldByQuestion"] == nil, "\(raced.body)")
            #expect(raced.status == direct.status, "\(raced.body) vs \(direct.body)")
            #expect(asked.withLockedValue { $0 } == 0)
            await Self.teardown(s, prior: prior)
        }

        @Test func theCloneStampAndTheResetEventRecordTheBase() async throws {
            let prior = ProfileStore.defaultRootDir
            let s = try await Self.setup(recorded: nil, current: "201.3")
            await s.d.stampBaseImageVersionAtClone(try #require(await s.d.readCurrentBaseVersion()), profileID: s.profile.id)
            #expect(Self.stored(s.profile.id)?.baseImageVersionAtClone == "201.3")
            await Self.teardown(s, prior: prior)
        }

        @Test func thePromptsWordsAreMacOSs() {
            let (title, message) = Daemon.driftPromptParts(recorded: "201", current: "201.1")
            #expect(title == "A newer base image is available.")
            #expect(message.hasPrefix("This workspace runs base v201; v201.1 is on disk. Upgrade it now?"))
            #expect(Daemon.baseImageUpgradeButtons == ["Yes, upgrade", "No", "Remind me later"])
        }
    }
}
