import Foundation
import Testing
@testable import ACLinux

@Suite("glibc's mmap threshold is fixed for the daemon")
struct LinuxMallocTests {
    @Test func setsTheThreshold() {
        #expect(LinuxMalloc.fixMmapThreshold(environment: [:]))
    }

    @Test func anAdminsTunableWins() {
        #expect(!LinuxMalloc.fixMmapThreshold(environment: ["GLIBC_TUNABLES": "glibc.malloc.mmap_threshold=4194304"]))
        // Another tunable doesn't stop it.
        #expect(LinuxMalloc.fixMmapThreshold(environment: ["GLIBC_TUNABLES": "glibc.malloc.arena_max=2"]))
    }
}
