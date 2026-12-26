import CACLinuxShims
import Foundation
import SandboxEngine

#if !os(Windows)  // no hard links or reflinks there: each install downloads (ImageInstall.finish)
/// The saved stock image (macOS: UbuntuImageManager.stockDiskURL): the
/// published image with the catalog's steps and *without* the user's
/// customize script, `stock.img` beside base.img, with `stock-state.json`
/// saying which image and steps it holds. While the catalog still names
/// that image, a download starts from it instead of fetching the image and
/// installing the agents again, so revising a customize script costs one
/// short boot.
///
/// macOS's base.img is an APFS clone of it. Here an image without a
/// customize script *is* the stock one, so `stock.img` is a second name
/// (a hard link) of base.img, which nothing writes in place (a bake and an
/// amend each promote a new file); it takes no space. With a script the two
/// differ, and the second is a copy (a reflink where the file system has
/// them, holes kept).
enum ImageStock {
    // @port UbuntuImageManager.var stockDiskURL h=8bfe475b91f6cef5 @7bae22e1e
    static func disk(_ dir: String) -> String { dir + "/stock.img" }
    // @port UbuntuImageManager.var stockStateURL h=7d8d8d1232af30ce @7bae22e1e
    static func stateFile(_ dir: String) -> String { dir + "/stock-state.json" }

    /// What the stock image holds; nil when there's none to start from. Not
    /// a link, and written by no one but this user or root: what it holds is
    /// booted (ImageTrust's rule for base.img).
    // @port UbuntuImageManager.loadStockState() h=582a3167d81c975e @7bae22e1e
    static func load(_ dir: String) -> BaseImageState? {
        for path in [disk(dir), stateFile(dir)] {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  ImageTrust.judge(path, uid: getuid()) == nil else { return nil }
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: stateFile(dir))) else { return nil }
        return try? JSONDecoder().decode(BaseImageState.self, from: data)
    }

    /// The catalog steps a download still has to apply on top of the saved
    /// stock image, or nil when the stock image can't be reused: none saved,
    /// a different published image, or a step the catalog has since
    /// withdrawn (the image must not keep it).
    // @port UbuntuImageManager.static stockMissingSteps(stock: BaseImageState?, imageUUID: String, steps: [PostinstallStep]) h=f2107bb138a88ec8 @7bae22e1e
    static func missingSteps(stock: BaseImageState?, imageUUID: String,
                             steps: [PostinstallStep]) -> [PostinstallStep]? {
        guard let stock, stock.imageUUID == imageUUID else { return nil }
        let applied = Set(stock.appliedStepUUIDs)
        guard applied.isSubset(of: steps.map(\.uuid)) else { return nil }
        return steps.filter { !applied.contains($0.uuid) }
    }

    /// The state goes first, here and below: a crash can't pair it with
    /// another disk.
    // @port-skip linux-only: downloadBaseImage's removal of a stale checkpoint
    static func discard(_ dir: String) {
        unlink(stateFile(dir))
        unlink(disk(dir))
    }

    /// `path` (on the same file system) becomes the stock image.
    // @port-skip linux-only: downloadBaseImage's stock promotion
    static func adopt(_ path: String, state: BaseImageState, in dir: String) throws {
        discard(dir)
        guard rename(path, disk(dir)) == 0 else { throw MachineError.io("rename \(path)", errno) }
        try ImageState.encoded(state).write(to: URL(fileURLWithPath: stateFile(dir)), options: .atomic)
        InterimBake.clearSharedWrite(stateFile(dir))
    }

    /// The live base.img, which no customize script touched, is the stock
    /// image too. Best effort: without it the next download is a whole one.
    /// The bake calls it under its lock.
    // @port-skip linux-only: see ImageStock (macOS clones the other way, stock.img into base.img)
    static func linkLiveImage(state: BaseImageState, in dir: String) {
        discard(dir)
        guard link(dir + "/base.img", disk(dir)) == 0,
              let data = try? ImageState.encoded(state) else { return }
        try? data.write(to: URL(fileURLWithPath: stateFile(dir)), options: .atomic)
        InterimBake.clearSharedWrite(stateFile(dir))
    }

    /// Whether the stock image is the live one (no customize script).
    // @port-skip linux-only: see ImageStock
    static func isLiveImage(_ dir: String) -> Bool {
        var a = stat(), b = stat()
        guard lstat(disk(dir), &a) == 0, stat(dir + "/base.img", &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// An amend of a live image that was the stock one moved it on: the
    /// stock image follows, or the image it replaced would stay on disk,
    /// whole. Not while a download holds the dir: the stock image is its.
    // @port-skip linux-only: see ImageStock (macOS's clone shares its blocks)
    static func followAmend(state: BaseImageState, in dir: String) {
        let lock = open(dir + "/.download.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
        linkLiveImage(state: state, in: dir)
    }

    /// The stock image, copied to `path` for a bake to finish.
    // @port UbuntuImageManager.static cloneFile(_: URL, to: URL) h=2809c8c989e7a73f @a16c5931e
    static func copy(from dir: String, to path: String) async throws {
        unlink(path)
        do {
            try await ChildProcess.run("/usr/bin/cp", ["--reflink=auto", "--sparse=always", disk(dir), path])
        } catch {
            unlink(path)
            throw error
        }
    }

    /// Whether `dir` has room for a stock image beside a base.img of its
    /// own (a customize script's): copies share their blocks there, or the
    /// free space holds `disk`'s blocks twice (the copy, and what the steps
    /// add to both).
    // @port-skip linux-only: APFS always clones
    static func hasRoom(for disk: String, in dir: String) async -> Bool {
        if await sharesBlocks(dir) { return true }
        var st = stat()
        guard stat(disk, &st) == 0, let free = Daemon.freeBytes(near: dir) else { return false }
        return fits(allocated: UInt64(st.st_blocks) * 512, free: free)
    }

    // @port-skip linux-only: see hasRoom
    static func fits(allocated: UInt64, free: UInt64) -> Bool { free / 2 >= allocated }

    /// Whether `dir`'s file system copies by reference (btrfs, XFS).
    // @port-skip linux-only: see hasRoom
    static func sharesBlocks(_ dir: String) async -> Bool {
        let probe = dir + "/.reflink-probe", copy = probe + ".copy"
        defer { unlink(probe); unlink(copy) }
        guard FileManager.default.createFile(atPath: probe, contents: Data(count: 64 << 10)) else { return false }
        return (try? await ChildProcess.run("/usr/bin/cp", ["--reflink=always", probe, copy])) != nil
    }
}
#endif
