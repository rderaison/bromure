import Foundation
import SandboxEngine

/// The prebuilt amd64 image (macOS: UbuntuImageManager+Remote.swift's
/// download path): the amd64 channel's signed catalog names a disk, which
/// is downloaded, checked against its SHA-256, expanded sparse, and
/// finished by the Firecracker installer's postinstall boot with every
/// catalog step (and the customize script); promoted as a bake's image. The
/// image without the script is kept for the next download (ImageStock).
public enum ImageInstall {
    /// Whether a download failure is the download's (the catalog, the
    /// transfer, the checksum, the expansion): the ones a local bake
    /// remedies. The postinstall boot's failures, disk space and a cancel
    /// aren't: the bake runs the same installer.
    // @port UbuntuImageManager.static isDownloadSideFailure(_: Error) h=94869d1f08725683 @84e171b8
    public static func isDownloadSideFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is ImageFetchError { return true }
        return error is URLError
    }

    /// The catalog, then the saved stock image (ImageStock) when it's of the
    /// image the catalog still names, else a download, retried up to 3 times
    /// with the catalog fetched again in between (a publish deletes the
    /// previous build's objects once the new catalog is live); then the
    /// postinstall boot (`finish`). Everything lands in partial files beside
    /// the image; the live one is replaced only by the bake's promotion.
    /// `fresh` discards the stock image (e.g. to pick up newer agent releases
    /// the unchanged steps would install).
    // partial: no provisioner (the installer is the Alpine netboot)
    // @port UbuntuImageManager.downloadBaseImage(catalogStore: ImageCatalogStore, fresh: Bool, progress: @escaping(String)->Void, output: @escaping(String)->Void) h=ff0f06e0adaf762d @a16c5931e
    public static func download(_ o: InterimBake.Options, store: ImageCatalogStore, steps: Bool = true, fresh: Bool = false,
                                progress: @escaping @Sendable (String) -> Void = { _ in },
                                output: @escaping @Sendable (Data) -> Void = { _ in }) async throws -> InterimBake.Result {
        let fm = FileManager.default
        try fm.createDirectory(atPath: o.outputDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // One download per output dir: two would share the partial files.
        let lock = open(o.outputDir + "/.download.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw MachineError.io("open \(o.outputDir)/.download.lock", errno) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw BakeError.staging("another image install is running into \(o.outputDir)")
        }
        let gz = URL(fileURLWithPath: o.outputDir + "/base.img.gz.partial")
        let disk = URL(fileURLWithPath: o.outputDir + "/base.img.download")
        defer { try? fm.removeItem(at: gz); try? fm.removeItem(at: disk) }
        var lastError: Error = ImageFetchError.catalogUnavailable
        for attempt in 1...3 {
            if attempt > 1 { progress("Retrying download (attempt \(attempt)/3)…") }
            progress("Fetching image catalog…")
            let outcome = await store.refreshOutcome()
            guard case .fetched(let catalog) = outcome, let image = catalog.image else {
                if case .refused = outcome {
                    // Loud: a tampered or replayed catalog, not a network hiccup.
                    progress("REFUSED: the image catalog's signature didn't verify (\(store.refreshURL.absoluteString))")
                    FileHandle.standardError.write(Data("bromure-ac: REFUSED the image catalog at \(store.refreshURL.absoluteString): its signature didn't verify (missing, invalid, or older than one already adopted)\n".utf8))
                    lastError = ImageFetchError.signatureInvalid
                } else {
                    lastError = ImageFetchError.catalogUnavailable
                }
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            let all = steps ? catalog.linuxBaseImageSteps() : []
            let missing = reusableStock(o.outputDir, fresh: fresh, imageUUID: image.uuid, steps: all)
            if missing == nil {
                do {
                    try await fetchAndExpand(image, gz: gz, disk: disk, progress: progress)
                } catch {
                    lastError = error
                    try? fm.removeItem(at: gz)
                    try? fm.removeItem(at: disk)
                    continue
                }
            }
            var r = try await finish(o, image: image, steps: all, missing: missing, disk: disk.path, progress: progress,
                                     bake: { try await InterimBake.bake($0, progress: progress, output: output) })
            r.prebuilt = .init(uuid: image.uuid, version: image.version, description: image.description,
                               steps: (missing ?? all).count)
            progress("Base image ready at \(o.outputDir)/base.img (\(image.description))")
            return r
        }
        throw lastError
    }

    /// The steps the saved stock image lacks, when a download can start
    /// from it; nil when it needs the published image, a stale or discarded
    /// stock image then being gone already (its space is the download's).
    // @port-skip linux-only: downloadBaseImage's reuse check
    static func reusableStock(_ dir: String, fresh: Bool, imageUUID: String, steps: [PostinstallStep]) -> [PostinstallStep]? {
        #if os(Windows)
        return nil  // no stock image there (see finish)
        #else
        if !fresh, let missing = ImageStock.missingSteps(stock: ImageStock.load(dir), imageUUID: imageUUID, steps: steps) {
            return missing
        }
        ImageStock.discard(dir)
        return nil
        #endif
    }

    /// The postinstall boot on the published image (`disk`), or on a copy of
    /// the stock one (`missing`: the steps it lacks), keeping the stock image
    /// for the next download. With a customize script it's two boots, the
    /// stock image's and then the script's on a copy of it, so a failing
    /// script leaves the stock image for the retry; where there's no room
    /// for both images, one boot and no stock image.
    // @port-skip linux-only: downloadBaseImage's steps 2 and 3
    static func finish(_ o: InterimBake.Options, image: RemoteBaseImage, steps: [PostinstallStep], missing: [PostinstallStep]?,
                       disk: String, progress: @escaping @Sendable (String) -> Void,
                       bake: (InterimBake.Options) async throws -> InterimBake.Result) async throws -> InterimBake.Result {
        let dir = o.outputDir
        // The steps a bake starting from the stock image doesn't run.
        let had = missing.map { m in steps.map(\.uuid).filter { u in !m.contains { $0.uuid == u } } } ?? []
        var b = o
        b.postinstallSteps = missing ?? steps
        b.downloaded = .init(disk: disk, imageUUID: image.uuid, version: image.version, appliedSteps: had)
        #if os(Windows)
        // The Windows server's files have no hard links or reflinks to keep
        // a stock image with: each install downloads.
        return try await bake(b)
        #else
        if missing != nil { progress("Reusing the saved \(image.description) image — no download needed.") }
        let build = dir + "/.stock", fm = FileManager.default
        try? fm.removeItem(atPath: build)  // an interrupted install's
        guard o.customizeScript != nil else {
            if missing != nil { try await ImageStock.copy(from: dir, to: disk) }
            b.keepsAsStock = true
            return try await bake(b)
        }
        if missing?.isEmpty != true {
            if missing != nil { try await ImageStock.copy(from: dir, to: disk) }
            guard await ImageStock.hasRoom(for: disk, in: dir) else {
                progress("Not enough free space to keep a copy of the published image: the next install downloads it again.")
                ImageStock.discard(dir)
                return try await bake(b)
            }
            // The stock image: a bake into a dir of its own, so nothing
            // live changes.
            defer { try? fm.removeItem(atPath: build) }
            var s = b
            s.outputDir = build
            s.customizeScript = nil
            s.customizeLogPath = nil
            do { _ = try await bake(s) } catch {
                // The failed boot's console, where a failed bake's is kept.
                try? fm.removeItem(atPath: dir + "/bake.log.failed")
                try? fm.copyItem(atPath: build + "/bake.log.failed", toPath: dir + "/bake.log.failed")
                throw error
            }
            try ImageStock.adopt(build + "/base.img",
                                 state: BaseImageState(imageUUID: image.uuid, version: image.version,
                                                       appliedStepUUIDs: steps.map(\.uuid)), in: dir)
        }
        progress("Running your customize script on the saved image…")
        try await ImageStock.copy(from: dir, to: disk)
        b.postinstallSteps = []
        b.downloaded = .init(disk: disk, imageUUID: image.uuid, version: image.version, appliedSteps: steps.map(\.uuid))
        return try await bake(b)
        #endif
    }

    /// The catalog's disk: downloaded, its SHA-256 checked, expanded sparse.
    // @port UbuntuImageManager.fetchAndExpand(image: RemoteBaseImage, gz: URL, disk: URL, progress: @escaping(String)->Void) h=5dd320a9570d1cee @84e171b8
    static func fetchAndExpand(_ image: RemoteBaseImage, gz: URL, disk: URL,
                               progress: @escaping (String) -> Void) async throws {
        try await ImageFetch.fetchVerifiedArtifact(
            path: image.disk.path,
            sha256: image.disk.sha256,
            compression: image.disk.compression,
            compressedBytes: image.disk.compressedBytes,
            uncompressedBytes: image.disk.uncompressedBytes,
            label: "\(image.description) image",
            scratchGz: gz,
            destination: disk,
            progress: progress
        )
    }
}
