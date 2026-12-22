import Foundation
import Testing
@testable import SandboxEngine

private func temporaryDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("bromure-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@Suite("Session scratch directory")
struct SessionScratchTests {
    @Test("A sweep deletes a dead run's files and keeps a live one's")
    func sweepsOnlyDeadRuns() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        var dead: SessionScratch? = SessionScratch(root: root)
        let deadURL = try #require(dead?.url)
        try Data("x".utf8).write(to: deadURL.appendingPathComponent("session-a.img"))
        dead = nil   // what the kernel does to its lock when a process ends

        let live = SessionScratch(root: root)
        let liveFile = live.url.appendingPathComponent("session-b.img")
        try Data("x".utf8).write(to: liveFile)

        SessionScratch.sweepDeadRuns(in: root)
        #expect(!exists(deadURL))
        #expect(exists(liveFile))
        withExtendedLifetime(live) {}
    }

    @Test("Another process's run is kept while that process lives")
    func keepsOtherProcess() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let run = root.appendingPathComponent("run-other", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)

        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        other.arguments = ["-e", """
            use Fcntl ':flock'; open(my $d, '<', $ARGV[0]) or sysopen($d, $ARGV[0], 0) or die;
            flock($d, LOCK_EX) or die; $| = 1; print "held\\n"; <STDIN>;
            """, run.path]
        let output = Pipe(), input = Pipe()
        other.standardOutput = output
        other.standardInput = input
        try other.run()
        #expect(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) == "held\n")

        SessionScratch.sweepDeadRuns(in: root)
        #expect(exists(run))

        try input.fileHandleForWriting.close()
        other.waitUntilExit()
        SessionScratch.sweepDeadRuns(in: root)
        #expect(!exists(run))
    }

    @Test("Leftovers of the old layout wait for a launch with no other copy running")
    func legacyLeftovers() throws {
        let tmp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let old = tmp.appendingPathComponent("bromure", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let trace = tmp.appendingPathComponent("bromure-trace-1.sqlite-wal")
        let unrelated = tmp.appendingPathComponent("bromure-sessions-note.txt")
        try Data().write(to: trace)
        try Data().write(to: unrelated)

        SessionScratch.sweepLegacyLeftovers(in: tmp, otherCopyRunning: true)
        #expect(exists(old) && exists(trace))
        SessionScratch.sweepLegacyLeftovers(in: tmp, otherCopyRunning: false)
        #expect(!exists(old) && !exists(trace) && exists(unrelated))
    }

    @Test("Disk clones live in this run's directory")
    func clonesInRunDirectory() {
        let disk = EphemeralDisk(baseImageURL: URL(fileURLWithPath: "/nonexistent"))
        #expect(disk.ephemeralURL.deletingLastPathComponent().path == SessionScratch.current.url.path)
    }
}

@Suite("Trace database lifetime")
@MainActor
struct TraceStoreLifetimeTests {
    private func files(of store: TraceStore) -> [String] {
        ["", "-wal", "-shm"].map { store.databaseURL.path + $0 }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    private let event = TraceEvent(id: "1", timestamp: 1, method: "GET", url: "https://example.com/")

    @Test("Closing deletes the database, its journal and its index")
    func closeDeletes() {
        let store = TraceStore(sessionID: UUID().uuidString)
        store.insert(event: event)
        #expect(files(of: store).count == 3)
        store.close()
        #expect(files(of: store).isEmpty)
        store.insert(event: event)
        #expect(store.queryEvents(filter: .all).isEmpty)
        #expect(files(of: store).isEmpty)
    }

    @Test("Clearing forgets the events and keeps recording")
    func clearKeepsRecording() {
        let store = TraceStore(sessionID: UUID().uuidString)
        defer { store.close() }
        store.insert(event: event)
        store.clear()
        #expect(store.queryEvents(filter: .all).isEmpty)
        store.insert(event: event)
        #expect(store.queryEvents(filter: .all).count == 1)
    }
}

@Suite("Profile launches")
struct ProfileLaunchesTests {
    private let profile = UUID()
    private let link = URL(string: "https://example.com/")!

    @Test("An exclusive profile starts once, and its links wait for the window")
    func exclusive() {
        var launches = ProfileLaunches()
        let step1 = launches.begin(profile, exclusive: true, link: nil)
        #expect(step1)
        let step2 = launches.begin(profile, exclusive: true, link: link)
        #expect(!step2)
        let step3 = launches.begin(profile, exclusive: true, link: nil)
        #expect(!step3)
        #expect(launches.contains(profile))
        #expect(!launches.contains(UUID()))
        let step4 = launches.end(profile)
        #expect(step4 == [link])
        #expect(!launches.contains(profile))
        let step5 = launches.begin(profile, exclusive: true, link: link)
        #expect(step5)
        let step6 = launches.end(profile)
        #expect(step6.isEmpty)
    }

    @Test("Other profiles can start several windows at once")
    func concurrent() {
        var launches = ProfileLaunches()
        let step7 = launches.begin(profile, exclusive: false, link: nil)
        #expect(step7)
        let step8 = launches.begin(profile, exclusive: false, link: link)
        #expect(step8)
        let step9 = launches.end(profile)
        #expect(step9.isEmpty)
        #expect(launches.contains(profile))
        _ = launches.end(profile)
        #expect(!launches.contains(profile))
    }
}

@Suite("Profile disk unmount")
struct ProfileDiskUnmountTests {
    @Test("The echoed command can't be taken for its own completion")
    func markerNotInCommand() throws {
        for encrypted in [false, true] {
            let command = ProfileDisk.unmountCommand(profileID: UUID(), encrypted: encrypted)
            #expect(!command.contains(ProfileDisk.unmountedMarker))
            #expect(command.contains("cryptsetup") == encrypted)
            // The shell prints the marker even though nothing is mounted here.
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "sync() { :; }; umount() { false; }; " + command]
            let output = Pipe()
            shell.standardOutput = output
            try shell.run()
            shell.waitUntilExit()
            #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                == ProfileDisk.unmountedMarker + "\n")
        }
    }
}

/// A VM whose transitions end when the test says so.
@MainActor
private final class FakeVM {
    var running = true
    var log: [String] = []
    var gate: CheckedContinuation<Void, Never>?
    var failNextResume = false

    func pause() async throws {
        log.append("pause")
        await withCheckedContinuation { gate = $0 }
        running = false
    }

    func resume() async throws {
        log.append("resume")
        if running { throw CancellationError() }   // VZ refuses this too
        if failNextResume { failNextResume = false; throw CancellationError() }
        running = true
    }

    func finishPause() async {
        while gate == nil { await Task.yield() }
        gate?.resume()
        gate = nil
    }
}

@Suite("Idle suspend transitions")
@MainActor
struct VMPauseControlTests {
    @Test("A resume asked for during the pause isn't lost")
    func resumeDuringPause() async {
        let vm = FakeVM()
        let power = VMPauseControl(pause: vm.pause, resume: vm.resume)
        var changes: [Bool] = []
        power.onChange = { changes.append($0) }
        power.set(paused: true)
        while vm.gate == nil { await Task.yield() }
        power.set(paused: false)
        await vm.finishPause()
        await power.settle()
        #expect(vm.running)
        #expect(!power.isPausedOrPausing)
        #expect(vm.log == ["pause", "resume"])
        #expect(changes == [true, false])
    }

    @Test("After a failed resume the next request tries again")
    func retriesResume() async {
        let vm = FakeVM()
        let power = VMPauseControl(pause: vm.pause, resume: vm.resume)
        power.set(paused: true)
        await vm.finishPause()
        await power.settle()
        vm.failNextResume = true
        power.set(paused: false)
        await power.settle()
        #expect(!vm.running && power.isPausedOrPausing)
        power.set(paused: false)
        await power.settle()
        #expect(vm.running && !power.isPausedOrPausing)
    }
}

/// Answers when told to, and remembers what it was sent.
private final class FakeAnalytics: CloudTraceMTLSClient, @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@Sendable (Data?, URLResponse?, Error?) -> Void] = []
    private var _bodies: [String] = []
    private var _shutDown = false
    var bodies: [String] { lock.withLock { _bodies } }
    var isShutDown: Bool { lock.withLock { _shutDown } }

    func send(_ req: URLRequest, completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) {
        lock.withLock {
            _bodies.append(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
            completions.append(completion)
        }
    }

    func shutdown() { lock.withLock { _shutDown = true } }

    /// Accept the oldest unanswered batch, once there is one.
    func accept() async {
        while true {
            if let next = lock.withLock({ completions.isEmpty ? nil : completions.removeFirst() }) {
                next(nil, HTTPURLResponse(url: URL(string: "https://a.test/")!, statusCode: 200,
                                          httpVersion: nil, headerFields: nil), nil)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@Suite("Managed trace upload at close")
struct CloudTraceUploaderCloseTests {
    private func uploader(_ client: FakeAnalytics) throws -> CloudTraceUploader {
        try #require(CloudTraceUploader(
            ctx: .init(sessionId: "s", profileId: UUID(), installId: "i", orgSlug: "o", userEmail: "e"),
            policy: CloudTracePolicy(enabled: true, endpoint: URL(string: "https://a.test/")!, level: .full),
            client: client))
    }

    private func event(_ id: String) -> TraceEvent {
        TraceEvent(id: id, timestamp: 1, method: "GET", url: "https://example.com/\(id)")
    }

    @Test("Closing waits for the batch in flight and sends what came after it")
    func drains() async throws {
        let client = FakeAnalytics()
        let uploader = try uploader(client)
        for i in 0..<200 { uploader.ingest(event("first\(i)")) }   // a full batch goes at once
        uploader.ingest(event("late"))
        async let closed: Void = uploader.close(timeout: 30)
        await client.accept()
        #expect(!client.isShutDown)
        await client.accept()
        await closed
        #expect(client.bodies.count == 2)
        #expect(client.bodies.last?.contains("late") == true)
        #expect(client.isShutDown)
    }

    @Test("Closing gives up when the server doesn't answer")
    func givesUp() async throws {
        let client = FakeAnalytics()
        let uploader = try uploader(client)
        uploader.ingest(event("a"))
        await uploader.close(timeout: 0.2)
        #expect(client.isShutDown)
    }
}
