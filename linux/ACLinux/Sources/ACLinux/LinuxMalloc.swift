import Foundation
import CACLinuxShims

/// glibc's allocator, set for a daemon that handles large request bodies.
///
/// glibc maps a block of more than M_MMAP_THRESHOLD (128 KiB at first) and
/// unmaps it when it's freed -- but each free of a mapped block also raises
/// the threshold to that block's size (up to 32 MiB). After the first upload
/// piece (a 6 MiB file's 8 MiB base64 body, its decoded copy, the guest
/// request), every later one came from the arenas, and the arenas kept it:
/// one 1.5 GiB upload left the daemon at about 1.4 GB, idle, for good
/// (75 MB before). A fixed threshold stops the raise: big blocks stay
/// mapped and go back to the system when freed (peak 123 MB, 89 MB idle
/// after, the same 20 MB/s).
// @port-skip linux-only: glibc's allocator (macOS's malloc returns large blocks itself)
public enum LinuxMalloc {
    /// Blocks of this size and over are mapped on their own.
    public static let mmapThreshold: Int32 = 1 << 20

    /// Fixes the threshold, unless GLIBC_TUNABLES sets one (an admin's
    /// choice). True when it was set.
    // @port-skip linux-only: glibc's allocator
    @discardableResult
    public static func fixMmapThreshold(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if environment["GLIBC_TUNABLES"]?.contains("glibc.malloc.mmap_threshold") == true { return false }
        return acl_set_mmap_threshold(mmapThreshold) == 1
    }
}
