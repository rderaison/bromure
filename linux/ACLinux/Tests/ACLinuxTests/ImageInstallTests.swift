import Crypto
import Foundation
import FoundationNetworking
import NIOCore
import NIOPosix
import Testing
import SandboxEngine
@testable import ACLinux

/// The prebuilt amd64 image (area H c): its own channel, the transfer, the
/// checksum, the sparse expansion, and which failures fall back to a bake.
@Suite("Image install: the amd64 download path")
struct ImageInstallTests {
    static func catalog() -> ImageCatalog {
        ImageCatalog(formatVersion: 1, image: RemoteBaseImage(
            uuid: "img-1", version: "201", description: "Ubuntu (amd64)",
            disk: .init(path: "images/201/amd64/img-1/base.img.gz", sha256: String(repeating: "a", count: 64),
                        compressedBytes: 10, uncompressedBytes: 20)),
            postinstall: [PostinstallStep(uuid: "s1", seq: 1, description: "A", command: "true")])
    }

    static func signed(_ c: ImageCatalog, magic: String, key: Curve25519.Signing.PrivateKey) throws -> ImageCatalog {
        var c = c
        let at = "2026-11-09T00:00:00Z"
        let payload = try #require(c.signingPayload(signedAt: at, magic: magic))
        c.signature = .init(signedAt: at, edSignature: try key.signature(for: payload).base64EncodedString())
        return c
    }

    /// The same key signs both channels; only the magic differs, so an
    /// arm64 catalog (its image the macOS disk) isn't valid at the amd64
    /// URL, nor the reverse.
    @Test func anArm64CatalogIsntAnAmd64One() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let arm = ImageDistribution.agentCoding(imageVersion: "201"), amd = ImageDistribution.agentCodingAmd64(imageVersion: "201")
        #expect(amd.catalogPrefix == "images/201/amd64" && amd.signingMagic == "bromure-img-catalog-amd64-v1")
        #expect(amd.signingMagic != arm.signingMagic && amd.cacheFileName != arm.cacheFileName)
        let armSigned = try Self.signed(Self.catalog(), magic: arm.signingMagic, key: key)
        #expect(ImageCatalogStore.isSignatureValid(armSigned, magic: arm.signingMagic, publicKeyBase64: pub))
        #expect(!ImageCatalogStore.isSignatureValid(armSigned, magic: amd.signingMagic, publicKeyBase64: pub))
        let amdSigned = try Self.signed(Self.catalog(), magic: amd.signingMagic, key: key)
        #expect(ImageCatalogStore.isSignatureValid(amdSigned, magic: amd.signingMagic, publicKeyBase64: pub))
        #expect(!ImageCatalogStore.isSignatureValid(amdSigned, magic: arm.signingMagic, publicKeyBase64: pub))
    }

    /// A catalog fetched but unsigned is refused, and said to be (not a
    /// download failure); unreachable is just unavailable.
    @Test func anUnsignedCatalogIsRefusedAsSuch() async throws {
        guard ProcessInfo.processInfo.environment["BROMURE_IMAGE_CATALOG_BASE"] == nil else { return }
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let body = try JSONEncoder().encode(Self.catalog())
        let up = try BinaryUpstream(body: body)
        defer { up.stop() }
        let store = ImageCatalogStore(distribution: .agentCodingAmd64(imageVersion: "201"), supportDir: URL(fileURLWithPath: dir))
        guard case .refused = await store.refreshOutcome(from: URL(string: "http://127.0.0.1:\(up.port)/c.json")!) else {
            Issue.record("an unsigned catalog wasn't refused"); return
        }
        guard case .unavailable = await store.refreshOutcome(from: URL(string: "http://127.0.0.1:9/c.json")!) else {
            Issue.record("unreachable isn't a refusal"); return
        }
        #expect(await store.refresh(from: URL(string: "http://127.0.0.1:9/c.json")!) == nil)
        #expect(ImageFetchError.signatureInvalid.localizedDescription == "The image catalog's signature didn't verify.")
        #expect(ImageInstall.isDownloadSideFailure(ImageFetchError.signatureInvalid), "a local bake still remedies it")
    }

    @Test func onlyTheDownloadsOwnFailuresFallBack() {
        #expect(ImageInstall.isDownloadSideFailure(ImageFetchError.catalogUnavailable))
        #expect(ImageInstall.isDownloadSideFailure(ImageFetchError.checksumInvalid("x")))
        #expect(ImageInstall.isDownloadSideFailure(URLError(.notConnectedToInternet)))
        #expect(!ImageInstall.isDownloadSideFailure(CancellationError()))
        #expect(!ImageInstall.isDownloadSideFailure(BakeError.installerReportedFailure("SANDBOX_POSTINSTALL_FAILED: x")))
        #expect(!ImageInstall.isDownloadSideFailure(BakeError.staging("another image install is running")))
    }

    /// The shared transfer on Linux: a download from a loopback server,
    /// its SHA-256 (swift-crypto here, CommonCrypto on macOS), and the
    /// gunzip to a sparse file of the catalog's size.
    @Test func aDownloadIsCheckedAndExpandedSparse() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // 8 MiB: 4 MiB of zeros (a hole), then data, then zeros.
        var raw = Data(count: 8 << 20)
        raw.replaceSubrange((4 << 20)..<((4 << 20) + 4), with: Data("disk".utf8))
        try raw.write(to: URL(fileURLWithPath: dir + "/disk.raw"))
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-k", dir + "/disk.raw"]
        try gzip.run()
        gzip.waitUntilExit()
        let gz = try Data(contentsOf: URL(fileURLWithPath: dir + "/disk.raw.gz"))
        let up = try BinaryUpstream(body: gz)
        defer { up.stop() }
        try await ImageFetch.download(from: URL(string: "http://127.0.0.1:\(up.port)/base.img.gz")!,
                                      to: URL(fileURLWithPath: dir + "/got.gz")) { _, _ in }
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/got.gz")) == gz)
        let want = SHA256.hash(data: gz).map { String(format: "%02x", $0) }.joined()
        #expect(try ImageFetch.sha256Streaming(of: URL(fileURLWithPath: dir + "/got.gz")) == want)
        try ImageFetch.expandGzipSparse(from: URL(fileURLWithPath: dir + "/got.gz"), to: URL(fileURLWithPath: dir + "/disk.img"),
                                        expectedBytes: Int64(raw.count)) { _ in }
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/disk.img")) == raw)
        var st = stat()
        #expect(stat(dir + "/disk.img", &st) == 0)
        #expect(Int(st.st_blocks) * 512 < raw.count, "the zeros are holes")
        // A size the catalog doesn't say is refused.
        #expect(throws: ImageFetchError.self) {
            try ImageFetch.expandGzipSparse(from: URL(fileURLWithPath: dir + "/got.gz"), to: URL(fileURLWithPath: dir + "/bad.img"),
                                            expectedBytes: 123) { _ in }
        }
    }
}

/// A loopback HTTP server answering every request with `body`.
final class BinaryUpstream: @unchecked Sendable {
    let channel: Channel
    var port: Int { channel.localAddress!.port! }

    init(body: Data) throws {
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { $0.pipeline.addHandler(Handler(body)) }
            .bind(host: "127.0.0.1", port: 0).wait()
    }
    func stop() { channel.close(promise: nil) }

    final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let body: Data
        var head = ""
        var answered = false
        init(_ body: Data) { self.body = body }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var b = unwrapInboundIn(data)
            head += b.readString(length: b.readableBytes) ?? ""
            guard !answered, head.contains("\r\n\r\n") else { return }
            answered = true
            var out = context.channel.allocator.buffer(string: "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n")
            out.writeBytes(body)
            context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in context.close(promise: nil) }
        }
    }
}

/// The saved stock image: a download starts from it while the catalog
/// names the same image (macOS: BaseImageStockTests, and the flow around it).
@Suite("Image install: the saved stock image")
struct ImageStockTests {
    static func step(_ uuid: String, _ seq: Int) -> PostinstallStep {
        PostinstallStep(uuid: uuid, seq: seq, description: uuid, command: "true")
    }
    static func state(_ image: String, _ applied: [String]) -> BaseImageState {
        BaseImageState(imageUUID: image, version: "201", appliedStepUUIDs: applied)
    }
    static let steps = [step("a", 1), step("b", 2), step("c", 3)]
    static let image = ImageInstallTests.catalog().image!

    static func put(_ text: String, _ path: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }
    static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    /// A stand-in bake: the downloaded disk with its steps and script
    /// appended becomes base.img, as the real one's promotion leaves it.
    final class FakeBake {
        var runs: [InterimBake.Options] = []
        var scriptFails = false
        func callAsFunction(_ o: InterimBake.Options) throws -> InterimBake.Result {
            runs.append(o)
            let d = o.downloaded!
            var text = try #require(ImageStockTests.read(d.disk), "the bake was handed no disk")
            try FileManager.default.createDirectory(atPath: o.outputDir, withIntermediateDirectories: true)
            for s in o.postinstallSteps { text += "+" + s.uuid }
            if let c = o.customizeScript {
                if scriptFails { throw BakeError.customizeScriptFailed(log: "x") }
                text += "+" + c
            }
            unlink(d.disk)
            unlink(o.outputDir + "/base.img")
            try ImageStockTests.put(text, o.outputDir + "/base.img")
            if o.keepsAsStock {
                ImageStock.linkLiveImage(state: BaseImageState(imageUUID: d.imageUUID, version: d.version,
                                                               appliedStepUUIDs: d.appliedSteps + o.postinstallSteps.map(\.uuid)),
                                         in: o.outputDir)
            }
            return .init(total: .zero, setup: .zero, imageBytes: 0, imageAllocatedBytes: 0, kernelRelease: "k")
        }
    }

    /// One install into `dir`: what download() does past the catalog.
    static func install(_ dir: String, _ bake: FakeBake, script: String? = nil, steps: [PostinstallStep] = steps,
                        fresh: Bool = false, image: RemoteBaseImage = image) async throws -> Bool {
        var o = InterimBake.Options(outputDir: dir, cacheDir: dir, vmSetupDir: dir, imageVersion: "201")
        o.customizeScript = script
        let missing = ImageInstall.reusableStock(dir, fresh: fresh, imageUUID: image.uuid, steps: steps)
        let disk = dir + "/base.img.download"
        if missing == nil { try put(image.uuid, disk) }
        _ = try await ImageInstall.finish(o, image: image, steps: steps, missing: missing, disk: disk, progress: { _ in },
                                          bake: { try bake($0) })
        #expect(!FileManager.default.fileExists(atPath: dir + "/.stock"))
        return missing == nil
    }

    @Test("reused only for the same image, applying just the new steps")
    func missingSteps() {
        let missing = { (s: BaseImageState?) in
            ImageStock.missingSteps(stock: s, imageUUID: "img1", steps: Self.steps)?.map(\.uuid)
        }
        #expect(missing(nil) == nil)                                            // none saved
        #expect(missing(Self.state("img0", ["a", "b", "c"])) == nil)            // upstream changed
        #expect(missing(Self.state("img1", ["a", "b", "c"])) == [])             // customize only
        #expect(missing(Self.state("img1", ["a", "c"])) == ["b"])               // a step published since
        #expect(missing(Self.state("img1", ["a", "b", "c", "gone"])) == nil)    // a step withdrawn
    }

    @Test("without a script the live image is the stock one, a second name of it")
    func plainInstall() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bake = FakeBake()
        #expect(try await Self.install(dir, bake), "nothing saved: downloaded")
        #expect(bake.runs.count == 1 && ImageStock.isLiveImage(dir))
        #expect(ImageStock.load(dir)?.appliedStepUUIDs == ["a", "b", "c"])

        // A step published since: only it runs, on a copy, and the stock image moves on.
        let more = Self.steps + [Self.step("d", 4)]
        #expect(try await !Self.install(dir, bake, steps: more), "no download")
        #expect(bake.runs[1].postinstallSteps.map(\.uuid) == ["d"])
        #expect(bake.runs[1].downloaded?.appliedSteps == ["a", "b", "c"])
        #expect(Self.read(dir + "/base.img") == "img-1+a+b+c+d" && ImageStock.isLiveImage(dir))

        // --fresh, and a new published image: downloaded.
        #expect(try await Self.install(dir, bake, steps: more, fresh: true))
        var next = Self.image
        next.uuid = "img-2"
        #expect(try await Self.install(dir, bake, steps: more, image: next))
        #expect(Self.read(dir + "/stock.img") == "img-2+a+b+c+d")
    }

    @Test("a customize script runs on a copy of the stock image; a failed or revised one doesn't download again")
    func customized() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bake = FakeBake()
        bake.scriptFails = true
        await #expect(throws: BakeError.self) { _ = try await Self.install(dir, bake, script: "v1") }
        #expect(bake.runs.count == 2, "the stock image's boot, then the script's")
        #expect(Self.read(dir + "/stock.img") == "img-1+a+b+c")
        #expect(Self.read(dir + "/base.img") == nil, "nothing went live")

        bake.scriptFails = false
        #expect(try await !Self.install(dir, bake, script: "v2"))
        #expect(bake.runs.count == 3, "the script's boot alone")
        #expect(bake.runs[2].postinstallSteps.isEmpty)
        #expect(bake.runs[2].downloaded?.appliedSteps == ["a", "b", "c"], "the image still records its steps")
        #expect(Self.read(dir + "/base.img") == "img-1+a+b+c+v2")
        #expect(Self.read(dir + "/stock.img") == "img-1+a+b+c" && !ImageStock.isLiveImage(dir))

        // Dropping the script: the stock image alone, again without a download.
        #expect(try await !Self.install(dir, bake))
        #expect(Self.read(dir + "/base.img") == "img-1+a+b+c" && ImageStock.isLiveImage(dir))
    }

    @Test("an amend of the stock image takes it along; a customized image's leaves it")
    func amended() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Self.put("one", dir + "/base.img")
        #expect(!ImageStock.isLiveImage(dir), "no stock image")
        ImageStock.linkLiveImage(state: Self.state("img1", ["a"]), in: dir)
        #expect(ImageStock.isLiveImage(dir))
        unlink(dir + "/base.img")
        try Self.put("two", dir + "/base.img")
        #expect(!ImageStock.isLiveImage(dir))
        // A download holding the dir keeps its stock image.
        let fd = open(dir + "/.download.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        ImageStock.followAmend(state: Self.state("img1", ["a", "b"]), in: dir)
        #expect(Self.read(dir + "/stock.img") == "one")
        close(fd)
        ImageStock.followAmend(state: Self.state("img1", ["a", "b"]), in: dir)
        #expect(Self.read(dir + "/stock.img") == "two")
        #expect(ImageStock.load(dir)?.appliedStepUUIDs == ["a", "b"])
    }

    @Test("a stock image others could have written, a link, or one without its state isn't used")
    func untrusted() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Self.put("one", dir + "/base.img")
        let relink = { ImageStock.linkLiveImage(state: Self.state("img1", ["a"]), in: dir) }
        relink()
        #expect(ImageStock.load(dir) != nil)
        chmod(dir + "/stock.img", 0o666)
        #expect(ImageStock.load(dir) == nil)
        chmod(dir + "/stock.img", 0o644)
        #expect(ImageStock.load(dir) != nil)
        unlink(dir + "/stock.img")
        symlink(dir + "/base.img", dir + "/stock.img")
        #expect(ImageStock.load(dir) == nil)
        relink()
        unlink(dir + "/stock-state.json")
        #expect(ImageStock.load(dir) == nil)
        #expect(ImageInstall.reusableStock(dir, fresh: false, imageUUID: "img1", steps: Self.steps) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir + "/stock.img"), "a stale one is gone before the download")
    }

    @Test("room for both images: the free space holds the disk twice")
    func room() {
        #expect(ImageStock.fits(allocated: 7 << 30, free: 14 << 30))
        #expect(!ImageStock.fits(allocated: 7 << 30, free: 13 << 30))
    }
}
