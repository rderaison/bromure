import ACWindows
import Foundation
import SandboxEngine
import WinSDK

extension ImageDistribution {
    /// The Windows browser image (amd64): macOS's browser channel's format,
    /// prefix and signing (the Sparkle Ed25519 key, PinnedSigningKey), with
    /// its own catalog (browser-images/img-catalog-amd64.json, the images
    /// under browser-images/<uuid>/amd64/) and domain separator (an arm64
    /// catalog can't be replayed here). The disk is the VHDX the app boots (no conversion), with
    /// vmlinuz and initrd as boot files; postinstall steps are baked in by
    /// the publisher (scripts/publish-browser-image-windows.sh), none run here.
    static let browserAmd64 = ImageDistribution(
        catalogPrefix: "browser-images",
        catalogFileName: "img-catalog-amd64.json",
        signingMagic: "bromure-browser-amd64-img-catalog-v1",
        cacheFileName: "browser-amd64-img-catalog.json",
        defaultSupportDirName: "bromure",
        loadBaseline: { ImageCatalog(formatVersion: 1, image: nil, postinstall: []) }
    )
}

/// The published browser image: found in the signed catalog, downloaded,
/// checked (SHA-256 of each compressed artifact) and expanded into the
/// image directory, replacing it whole only once everything is there.
enum ImageDownload {
    static let store = ImageCatalogStore(distribution: .browserAmd64,
                                         supportDir: URL(fileURLWithPath: BrowserPaths.localAppData + "/bromure"))

    /// The catalog's image, if one is published (and its catalog verifies).
    static func available() async -> RemoteBaseImage? {
        if case .fetched(let c) = await store.refreshOutcome() { return c.image }
        return nil
    }

    /// The image's size to download, in bytes.
    static func bytes(_ img: RemoteBaseImage) -> Int64 {
        img.disk.compressedBytes + (img.boot ?? []).reduce(0) { $0 + $1.compressedBytes }
    }

    static func download(_ img: RemoteBaseImage, to dir: String, progress: @escaping (String) -> Void) async throws {
        let fm = FileManager.default
        guard let kernel = img.bootFile(named: "vmlinuz"), let initrd = img.bootFile(named: "initrd") else {
            throw ValidationErrorText("the published image has no vmlinuz or initrd")
        }
        let staging = dir + ".download"
        try? fm.removeItem(atPath: staging)
        try fm.createDirectory(atPath: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: staging) }
        let s = URL(fileURLWithPath: staging)
        try await ImageFetch.fetchVerifiedArtifact(
            path: img.disk.path, sha256: img.disk.sha256, compression: img.disk.compression,
            compressedBytes: img.disk.compressedBytes, uncompressedBytes: img.disk.uncompressedBytes,
            label: "the browser image", scratchGz: s.appendingPathComponent("base.gz"),
            destination: s.appendingPathComponent("base.vhdx"), progress: progress)
        // ImageFetch expands sparsely (macOS's raw disks); a VHDX mustn't be
        // a sparse file (virtdisk: "must not be sparse"): the flag goes.
        try unsparse(staging + "/base.vhdx")
        for (f, name) in [(kernel, "vmlinuz"), (initrd, "initrd.img")] {
            try await ImageFetch.fetchVerifiedArtifact(
                path: f.path, sha256: f.sha256, compression: f.compression,
                compressedBytes: f.compressedBytes, uncompressedBytes: f.uncompressedBytes,
                label: name, scratchGz: s.appendingPathComponent(name + ".gz"),
                destination: s.appendingPathComponent(name), progress: progress)
        }
        try img.version.write(toFile: staging + "/image-version", atomically: true, encoding: .utf8)
        try img.uuid.write(toFile: staging + "/image-uuid", atomically: true, encoding: .utf8)
        // In place of the old image, whole (the warm VM's converted copy of
        // the old base goes with VhdxCache's pruning).
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for f in ["base.vhdx", "vmlinuz", "initrd.img", "image-version", "image-uuid"] {
            try? fm.removeItem(atPath: dir + "/" + f)
            try fm.moveItem(atPath: staging + "/" + f, toPath: dir + "/" + f)
        }
        progress("Done.")
    }

    /// A file no longer sparse (its holes allocated as zeros).
    static func unsparse(_ path: String) throws {
        let w = Array(path.replacingOccurrences(of: "/", with: "\\").utf16) + [0]
        guard GetFileAttributesW(w) & DWORD(FILE_ATTRIBUTE_SPARSE_FILE) != 0 else { return }
        let h = CreateFileW(w, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE), 0, nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        guard let h, h != INVALID_HANDLE_VALUE else { throw ValidationErrorText("\(path): can't open (\(GetLastError()))") }
        defer { CloseHandle(h) }
        var b = FILE_SET_SPARSE_BUFFER(SetSparse: 0)
        var got: DWORD = 0
        guard DeviceIoControl(h, 0x0009_00C4 /* FSCTL_SET_SPARSE */, &b, DWORD(MemoryLayout<FILE_SET_SPARSE_BUFFER>.size), nil, 0, &got, nil) else {
            throw ValidationErrorText("\(path): can't clear its sparse flag (\(GetLastError()))")
        }
        guard GetFileAttributesW(w) & DWORD(FILE_ATTRIBUTE_SPARSE_FILE) == 0 else {
            throw ValidationErrorText("\(path) is still sparse")
        }
    }
}
