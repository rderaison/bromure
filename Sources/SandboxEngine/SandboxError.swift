import Foundation

/// Errors specific to the Bromure tool.
public enum SandboxError: LocalizedError {
    /// A boot that failed for want of a usable network (no host network,
    /// or the bridged interface is gone) — worth retrying when the host
    /// network changes.
    public static func isNetworkFailure(_ error: Error?) -> Bool {
        if case .networkFilterFailed? = error as? SandboxError { return true }
        return false
    }

    case unsupportedHardware
    case baseImageNotFound
    case corruptMetadata(String)
    case downloadFailed(String)
    case diskCreationFailed(String)
    case cloneFailed(String)
    case vmStartFailed(String)
    case networkFilterFailed
    case diskFull(availableMB: UInt64, path: String)
    case macPoolExhausted
    case profileKeyMissing

    public var errorDescription: String? {
        switch self {
        case .unsupportedHardware:
            return "This Mac does not support macOS virtualization. Apple Silicon is required."
        case .baseImageNotFound:
            return "No base image found. Run 'bromure init' first to create one."
        case .corruptMetadata(let detail):
            return "Base image metadata is corrupt: \(detail)"
        case .downloadFailed(let detail):
            return "Failed to download macOS restore image: \(detail)"
        case .diskCreationFailed(let detail):
            return "Failed to create disk image: \(detail)"
        case .cloneFailed(let detail):
            return "Failed to create ephemeral disk clone: \(detail)"
        case .vmStartFailed(let detail):
            return "Failed to start virtual machine: \(detail)"
        case .networkFilterFailed:
            return "Couldn't set up networking. Check your network connection and try again."
        case .diskFull(let availableMB, let path):
            return String(format: NSLocalizedString(
                "Not enough free disk space at %@ (%llu MB available). Free up space and try again.",
                comment: "Host disk is nearly full"), path, availableMB)
        case .macPoolExhausted:
            return "Too many browser sessions. Close some windows and try again."
        case .profileKeyMissing:
            return "This profile's browsing data is encrypted, and its key isn't in this Mac's Keychain. Restore the key, or delete the profile's browsing data to start over."
        }
    }
}
