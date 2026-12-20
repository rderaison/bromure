import Foundation
import Testing
@testable import bromure_ac

struct SmartDispatchTests {
    @Test func transferFitsGuestCommand() {
        // Budget for the encoded payload alone. A raw block of 60 KiB
        // used to expand to 80 KiB and fail on the first guest write.
        let encoded = Data(repeating: 0xff, count: TeleportRelay.teleportBlockSize).base64EncodedString()
        #expect(encoded.utf8.count <= 16 * 1024)
        #expect(!encoded.isEmpty)
    }

    @Test func eligibilityBeforeRanking() {
        func target(_ running: Bool, _ busy: Int, _ ram: Int, _ agent: Profile.Tool = .claude) -> DispatchTarget {
            .init(id: UUID(), name: "VM", tools: [agent], memory: ram, running: running,
                  busy: busy, open: busy, familiar: false)
        }
        let busy = target(true, 2, 8), cold = target(false, 0, 8), warm = target(true, 0, 8)
        let pool = [busy, cold, warm, target(true, 0, 1), target(true, 0, 16, .codex)]
        let all = pool + [target(true, 0, 32)]
        let result = DispatchTarget.rank(all, allowed: Set(pool.map(\.id)), tool: .claude, minimum: 4)
        #expect(result.map(\.id) == [warm.id, cold.id, busy.id])
        #expect(DispatchTarget.rank(all, allowed: [], tool: .claude, minimum: 1).isEmpty)
    }
}

/// Opt in with two freshly booted, disposable "vm run --rm" guests.
/// Set BROMURE_TEST_TELEPORT_PAIR to their comma-separated names and
/// BROMURE_TEST_TELEPORT_SOCKET to the running app’s local control socket.
/// The checkouts are intentionally left for inspection until shutdown.
@MainActor
struct TeleportVMTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BROMURE_TEST_TELEPORT_PAIR"] != nil))
    func transferBetweenGuests() async throws {
        let env = ProcessInfo.processInfo.environment
        let pair = try #require(env["BROMURE_TEST_TELEPORT_PAIR"])
        let names = pair.split(separator: ",").map(String.init)
        try #require(names.count == 2 && names[0] != names[1] && names.allSatisfy { $0.hasPrefix("teleport-") })
        let source = UUID(), target = UUID()
        let socket = try #require(env["BROMURE_TEST_TELEPORT_SOCKET"])
        let client = ControlClient(socketPath: socket)
        let relay = TeleportRelay { id, command, timeout in
            let name = id == source ? names[0] : names[1]
            let response = try client.request("POST", "/vms/\(ControlClient.encodeSegment(name))/exec",
                                              body: ["command": command, "timeout": timeout], recvTimeoutSeconds: timeout + 5)
            guard response.status == 200, response.json["exitCode"] as? Int == 0,
                  let out = response.json["stdout"] as? String else {
                throw NSError(domain: "TeleportVMTests", code: response.status,
                              userInfo: [NSLocalizedDescriptionKey: response.json["stderr"] as? String ?? "Guest exec failed"])
            }
            return out
        }
        let boot = "cat /proc/sys/kernel/random/boot_id"
        let first = try await relay.exec(source, boot, 10)
        let second = try await relay.exec(target, boot, 10)
        try #require(!first.isEmpty && !second.isEmpty && first != second)
        let cwd = "~/transfer-" + UUID().uuidString
        _ = try await relay.exec(source, """
            set -e
            mkdir \(cwd)
            cd \(cwd)
            git init -qb topic/transfer
            echo .env >.gitignore
            echo ignored >.env
            echo base >file
            git add .
            git -c user.name=Test -c user.email=test@example.org commit -qm initial
            git remote add origin https://example.invalid/test.git
            echo staged >file
            git add file
            echo unstaged >>file
            head -c 262144 /dev/urandom >binary
            ln -s file link
            """, 30)
        let inspect = """
            git rev-parse HEAD
            git branch --show-current
            git status --porcelain
            git show :file
            sha256sum file binary
            readlink link
            """
        let storage = "cd " + cwd + " && git count-objects -v && sha256sum .git/index"
        let before = try await relay.exec(source, "set -e; cd \(cwd); " + inspect, 10)
        let storageBefore = try await relay.exec(source, storage, 10)
        let listTemporary = "find /tmp -maxdepth 1 -type f -name 'teleport-*' | sort"
        let sourceFiles = try await relay.exec(source, listTemporary, 10)
        let targetFiles = try await relay.exec(target, listTemporary, 10)
        var updates = [Int]()
        let folder = try await relay.transfer(from: source, cwd: cwd, to: target,
                                              check: {}, progress: { updates.append($0) })
        #expect(updates.count > 1 && updates.last == 100)
        let sourceAfter = try await relay.exec(source, listTemporary, 10)
        let targetAfter = try await relay.exec(target, listTemporary, 10)
        #expect(sourceFiles == sourceAfter)
        #expect(targetFiles == targetAfter)
        let copy = try await relay.exec(target, "set -e; cd \(folder); test ! -e .env; test -z \"$(git remote)\"; " + inspect, 10)
        let storageAfter = try await relay.exec(source, storage, 10)
        #expect(storageAfter == storageBefore)
        let after = try await relay.exec(source, "set -e; cd \(cwd); test -f .env; " + inspect, 10)
        #expect(before == after)
        #expect(copy == before)
    }
}
