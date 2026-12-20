import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Read-only folders compared as the disk compares names: on a
/// case-sensitive one, `Data` and `data` are two folders.
@Suite("Read-only folders and letter case")
struct FolderCaseTests {
    @Test("marking Data read-only leaves a separate data writable, at launch and in describe")
    func distinctByCase() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ro-case-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let upper = dir.appendingPathComponent("Data"), lower = dir.appendingPathComponent("data")
        try fm.createDirectory(at: upper, withIntermediateDirectories: true)
        try? fm.createDirectory(at: lower, withIntermediateDirectories: false)
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.readOnlyFolderPaths = [upper.path]
        let ro = Set(p.readOnlyFolderPaths.map(Profile.folderKey))
        if Self.sameFile(upper.path, lower.path) {
            // One folder under two spellings (the Mac's usual disks): both read-only.
            p.folderPaths = [upper.path]
            #expect(p.isFolderReadOnly(lower.path))
            #expect(Profile.folderKey(lower.path) == Profile.folderKey(upper.path))
        } else {
            // Regression: both were read-only (keys lowercased everywhere).
            p.folderPaths = [upper.path, lower.path]
            #expect(SessionDisk.sharedFolders(p.folderPaths, readOnly: ro).map(\.readOnly) == [true, false])
            #expect(p.folderPaths.filter(p.isFolderReadOnly) == [upper.path])   // describe's list
            #expect(p.folderShareSignature == ["ro:" + upper.path, lower.path])
            #expect(Profile.folderKey(lower.path) != Profile.folderKey(upper.path))
        }
        // Other spellings of the same folder still match, whatever the disk.
        #expect(p.isFolderReadOnly(upper.path + "/"))
        #expect(p.isFolderReadOnly(dir.appendingPathComponent("./Data").path))
    }

    @Test("a folder that isn't there: two spellings count as one (errs toward read-only)")
    func missingFolder() {
        var p = Profile(name: "w", tool: .claude, authMode: .token)
        p.folderPaths = ["/nonexistent-\(UUID().uuidString)/Docs"]
        p.readOnlyFolderPaths = [p.folderPaths[0].lowercased()]
        // Nothing of it exists: no folder to ask the disk about.
        #expect(p.isFolderReadOnly(p.folderPaths[0]))
    }

    /// `a` and `b` are one file: the disk ignores the case that tells them apart.
    static func sameFile(_ a: String, _ b: String) -> Bool {
        let fm = FileManager.default
        guard let x = try? fm.attributesOfItem(atPath: a), let y = try? fm.attributesOfItem(atPath: b) else { return false }
        return (x[.systemFileNumber] as? NSNumber) == (y[.systemFileNumber] as? NSNumber)
            && (x[.systemNumber] as? NSNumber) == (y[.systemNumber] as? NSNumber)
    }
}
