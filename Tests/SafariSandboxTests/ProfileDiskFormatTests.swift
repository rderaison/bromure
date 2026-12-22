import Foundation
import Testing
@testable import SandboxEngine

@Suite("Profile disk encryption")
struct ProfileDiskFormatTests {
    private func withDisk<T>(_ start: Data, _ body: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("profile-\(UUID()).img")
        defer { try? FileManager.default.removeItem(at: url) }
        try start.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 1 << 30)
        try handle.close()
        return try body(url)
    }
    private let ext4 = Data(count: 1080) + Data([0x53, 0xEF])
    private let luks = Data("LUKS".utf8) + Data([0xBA, 0xBE, 0, 2])

    @Test("A disk tells what it holds")
    func format() throws {
        let blank = try withDisk(Data()) { try ProfileDisk.format(at: $0) }
        #expect(blank == .blank)
        let plain = try withDisk(ext4) { try ProfileDisk.format(at: $0) }
        #expect(plain == .plain)
        let luksDisk = try withDisk(luks) { try ProfileDisk.format(at: $0) }
        #expect(luksDisk == .luks)
    }

    @Test("A disk with plain data never gets a key: the guest would format it")
    func plainNeverFormatted() throws {
        let plainKey = try withDisk(ext4) { try ProfileDisk.unlockKey(profileID: UUID(), at: $0, encrypted: true) }
        #expect(plainKey == nil)
        let blankKey = try withDisk(Data()) { try ProfileDisk.unlockKey(profileID: UUID(), at: $0, encrypted: false) }
        #expect(blankKey == nil)
    }

    @Test("An encrypted disk without its key is an error whatever the setting says", arguments: [true, false])
    func lostKey(encrypted: Bool) throws {
        try withDisk(luks) { url in
            #expect(throws: SandboxError.self) { try ProfileDisk.unlockKey(profileID: UUID(), at: url, encrypted: encrypted) }
        }
    }
}
