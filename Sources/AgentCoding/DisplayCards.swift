import Charts
import CryptoKit
import SwiftUI
import WebKit
import UniformTypeIdentifiers
#if os(macOS)
import SandboxEngine
#endif
#if canImport(AVKit)
import AVKit
#endif

// MARK: - The display MCP's cards (show_media / show_chart)
//
// An agent shows the user a picture, a video or a chart by calling the
// guest's `display` MCP (bromure-display-mcp.py). Nothing travels on a side
// channel: the call sits in the agent's transcript like any tool call, and
// its arguments are all the chat needs — so every surface that reads
// transcripts (this Mac, a fat client, iPhone/iPad) renders it the same way,
// inline, with a button to pop it out into its own window (a sheet on iOS).
// Media bytes come over the chat's own guest file reads.


// MARK: Reading the file off the machine

/// Reads a file from the machine the agent runs on (this Mac's VM, a remote
/// one through the fat client, …), in chunks. nil = too big or unreadable.
struct DisplayFileReader {
    let read: (_ path: String, _ maxBytes: Int) async -> Data?
    /// The guest file op underneath (downloads stream through it).
    var op: (([String: Any]) async -> [String: Any]?)? = nil
    /// The machine it reads from, so cached media never crosses machines.
    var scope = ""

    /// `sendID`: the tool call that showed it. The agent draws
    /// /tmp/plot.png again and shows it again: two pictures.
    func cacheKey(_ path: String, sendID: String? = nil) -> String {
        [scope, sendID, path].compactMap { $0 }.joined(separator: "\u{1}")
    }

    /// Read `path`, else the copy the machine kept when it was shown (the
    /// original sat in /tmp, emptied at every boot, or was deleted since).
    func readKept(_ path: String, _ maxBytes: Int) async -> Data? {
        if let d = await read(path, maxBytes) { return d }
        return await read(DisplayKeep.path(for: path), maxBytes)
    }

    /// The path to fetch `path` from: itself while it exists, else its kept copy.
    func resolve(_ path: String) async -> (path: String, size: Int64)? {
        if let n = await size(path) { return (path, n) }
        let kept = DisplayKeep.path(for: path)
        if let n = await size(kept) { return (kept, n) }
        return nil
    }

    /// The file's size on the machine, or nil when it can't be read.
    func size(_ path: String) async -> Int64? {
        // One byte: the guest reads a full chunk for a length of 0.
        guard let op, let r = await op(["op": "read", "path": path, "offset": 0, "length": 1]),
              r["error"] == nil else { return nil }
        // The guest's word: a size Int64 can't hold (1e100, NaN, a
        // fraction, a negative) is no size, never a trap (CWE-20).
        let n = (r["size"] as? Int64) ?? (r["size"] as? Int).map(Int64.init)
            ?? (r["size"] as? Double).flatMap { Int64(exactly: $0) }
        return n.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// Where a download lands: a free name in a folder, picked when it
    /// completes ("report.zip", else "report 2.zip", …), or exactly the URL
    /// the user chose in a save panel (which asked before overwriting).
    enum Destination {
        case unique(folder: URL, name: String)
        case exact(URL)
    }

    /// Stream a file off the machine into `dest`, a chunk at a time — any
    /// size, never whole in memory — reporting (done, total); returns where
    /// it landed. Written to a temporary file of its own, created exclusively
    /// next to the destination, and moved in place at the end, so a cancelled
    /// or failed download leaves nothing half-written under the real name.
    ///
    /// Two downloads of one file at once (the same name sent twice, both
    /// cards' Download clicked) used to share `.<name>.bromure-download` and
    /// the same "free" name, picked before either existed: their chunks
    /// interleaved, one removed the other's partial file, or replaced the file
    /// a card already said was downloaded (Finding CWE-362, "Concurrent
    /// downloads of repeated send_file calls collide on one temporary file").
    @discardableResult
    func download(_ path: String, to dest: Destination,
                  progress: @escaping @MainActor (Int64, Int64) -> Void) async throws -> URL {
        guard let op else { throw DownloadError.unavailable }
        let (folder, name): (URL, String) = {
            switch dest {
            case .unique(let folder, let name): return (folder, name)
            case .exact(let url): return (url.deletingLastPathComponent(), url.lastPathComponent)
            }
        }()
        let partial = folder.appendingPathComponent(
            DisplayDownloads.partialName(suffix: "bromure-download"))
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw DownloadError.cantWrite }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // Several chunks in flight (`ChunkedDownload`).
            try await ChunkedDownload.run(
                chunk: 6 * 1024 * 1024,
                read: { offset, length in
                    try Task.checkCancellation()
                    guard let r = await op(["op": "read", "path": path, "offset": offset, "length": length]) else {
                        throw DownloadError.unavailable
                    }
                    if let e = r["error"] as? String { throw DownloadError.guest(e) }
                    var c = try ChunkedDownload.chunk(fromReply: r)
                    // A reply without "eof" ends the download, as before.
                    if r["eof"] == nil { c.eof = true }
                    return c
                },
                write: { offset, data in try out.write(data, at: offset) },
                progress: { done, total in await progress(done, total ?? done) })
            try out.close()
            return try Self.place(partial, at: dest)
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// Move a finished download into place. `.unique` claims the first free
    /// name with an exclusive rename, so it never replaces a file — another
    /// download's included — that took the name meanwhile; `.exact` replaces
    /// what's there in one rename, never leaving the name empty.
    static func place(_ partial: URL, at dest: Destination) throws -> URL {
        #if os(macOS)
        FileTransferBridge.quarantine(partial)
        #endif
        switch dest {
        case .exact(let url):
            guard rename(partial.path, url.path) == 0 else { throw DownloadError.cantWrite }
            return url
        case .unique(let folder, let name):
            for n in 1...10_000 {
                let url = folder.appendingPathComponent(DisplayDownloads.candidate(name, n))
                if renamex_np(partial.path, url.path, UInt32(RENAME_EXCL)) == 0 { return url }
                guard errno == EEXIST else { throw DownloadError.cantWrite }
            }
            throw DownloadError.cantWrite
        }
    }

    enum DownloadError: LocalizedError {
        case unavailable, cantWrite, guest(String)
        var errorDescription: String? {
            switch self {
            case .unavailable: return NSLocalizedString("Couldn't read the file on the machine — is it still there, and is the machine running?", comment: "download")
            case .cantWrite: return NSLocalizedString("Couldn't write the file here.", comment: "download")
            case .guest(let e): return e
            }
        }
    }

    /// Over a guest file op (`read {path, offset, length}` → base64 `data`,
    /// `eof`), 6 MB a call — the size the Files pane downloads with.
    static func chunked(scope: String = "", _ op: @escaping ([String: Any]) async -> [String: Any]?) -> DisplayFileReader {
        DisplayFileReader(read: { path, maxBytes in
            var out = Data()
            let chunk = min(maxBytes, 6 * 1024 * 1024)
            while true {
                guard let r = await op(["op": "read", "path": path, "offset": out.count, "length": chunk]),
                      r["error"] == nil else { return nil }
                if let b64 = r["data"] as? String, let d = Data(base64Encoded: b64) { out.append(d) }
                if out.count > maxBytes { return nil }
                let eof = (r["eof"] as? Bool) ?? true
                if eof || (r["data"] as? String ?? "").isEmpty { return out }
            }
        }, op: op, scope: scope)
    }
}

private struct DisplayFileReaderKey: EnvironmentKey {
    static let defaultValue: DisplayFileReader? = nil
}

extension EnvironmentValues {
    /// Set by each chat host: where a media card reads its file.
    var displayFileReader: DisplayFileReader? {
        get { self[DisplayFileReaderKey.self] }
        set { self[DisplayFileReaderKey.self] = newValue }
    }
}

/// Bytes already fetched, so a re-render (every transcript poll) or a
/// pop-out doesn't fetch again. Videos land in a temp file for the player.
@MainActor
enum DisplayMediaCache {
    private static var images: [String: Data] = [:]
    private static var imageBytes = 0
    private static var videos: [String: URL] = [:]
    private static let imageBudget = 200 * 1024 * 1024

    static func image(_ key: String) -> Data? { images[key] }
    /// A copy of `path` fetched by some chat in this run, whatever machine
    /// scope it was cached under — for a card with no live reader (a paused
    /// session, B70). Only an unambiguous match: two machines' /tmp/shot.png
    /// are two pictures.
    static func image(anyScopeFor path: String) -> Data? {
        if let d = images[path] { return d }
        let suffix = "\u{1}" + path
        let hits = images.filter { $0.key.hasSuffix(suffix) }
        return hits.count == 1 ? hits.first?.value : nil
    }
    static func video(anyScopeFor path: String) -> URL? {
        if let u = video(path) { return u }
        let suffix = "\u{1}" + path
        let hits = videos.keys.filter { $0.hasSuffix(suffix) }
        return hits.count == 1 ? video(hits[0]) : nil
    }
    static func store(image: Data, for key: String) {
        if imageBytes + image.count > imageBudget { images.removeAll(); imageBytes = 0 }
        images[key] = image
        imageBytes += image.count
    }
    static func video(_ key: String) -> URL? {
        videos[key].flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
    static func store(video: Data, for key: String, ext: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-display-\(UUID().uuidString).\(ext)")
        guard (try? video.write(to: url)) != nil else { return nil }
        videos[key] = url
        return url
    }
}

// MARK: The card in the chat

private struct InsideModKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// A card that's part of a Mod: it looks like the Mod's others.
    var insideMod: Bool {
        get { self[InsideModKey.self] }
        set { self[InsideModKey.self] = newValue }
    }
}

private struct DisplaySurface: ViewModifier {
    @Environment(\.insideMod) private var insideMod
    func body(content: Content) -> some View {
        if insideMod { content.modCard(0) } else { content.transcriptCard() }
    }
}

struct DisplayCard: View {
    @Environment(\.insideMod) private var insideMod
    let request: DisplayRequest
    /// The tool call behind it: `FileDownloadCard`'s identity.
    var sendID: String? = nil
    @Environment(\.displayFileReader) private var reader
    #if os(iOS) || os(visionOS)
    @State private var poppedOut = false
    #endif

    var body: some View {
        if case .file(let path, let note) = request {
            FileDownloadCard(path: path, note: note, sendID: sendID)
        } else {
            visualCard
        }
    }

    private var visualCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !insideMod { Divider().opacity(0.4) }
            content(expanded: false)
                .padding(.horizontal, isChart || insideMod ? 14 : 8)
                .padding(.vertical, isChart ? 14 : insideMod ? 4 : 8)
                .background(isChart ? Color.platformControlBackground : .clear)
            if let c = request.caption {
                Text(c)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, insideMod ? 14 : 12)
                    .padding(.top, insideMod ? 4 : 0)
                    .padding(.bottom, insideMod ? 12 : 8)
                    .textSelection(.enabled)
            }
        }
        .modifier(DisplaySurface())
        #if os(iOS) || os(visionOS)
        .sheet(isPresented: $poppedOut) {
            NavigationStack {
                content(expanded: true)
                    .padding()
                    .navigationTitle(request.title ?? kindName)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(NSLocalizedString("Done", comment: "display card")) { poppedOut = false }
                        }
                    }
            }
            .environment(\.displayFileReader, reader)
        }
        #endif
    }

    private var kindName: String {
        switch request {
        case .chart: return NSLocalizedString("Chart", comment: "display card")
        case .file: return NSLocalizedString("File", comment: "display card")
        case .media(let path, _, _):
            return DisplayMediaKind(path: path) == .video
                ? NSLocalizedString("Video", comment: "display card")
                : NSLocalizedString("Image", comment: "display card")
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if !insideMod {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(request.title ?? kindName)
                .font(.system(size: insideMod ? 13 : 12, weight: .semibold))
                .lineLimit(1)
            if !insideMod, case .media(let path, _, _) = request {
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Button(action: popOut) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(isChart
                  ? NSLocalizedString("Open in its own window (inline, ⌥-scroll zooms the chart)", comment: "display card")
                  : NSLocalizedString("Open in its own window", comment: "display card"))
        }
        .padding(.horizontal, insideMod ? 14 : 12)
        .padding(.top, insideMod ? 12 : 6).padding(.bottom, 6)
    }

    private var isChart: Bool { if case .chart = request { return true }; return false }

    private var icon: String {
        switch request {
        case .chart: return "chart.xyaxis.line"
        case .file: return "arrow.down.doc"
        case .media(let path, _, _): return DisplayMediaKind(path: path) == .video ? "film" : "photo"
        }
    }

    @ViewBuilder
    private func content(expanded: Bool) -> some View {
        switch request {
        case .chart(let spec, _, _):
            ChartView(spec: spec, fill: expanded)
        case .media(let path, _, _):
            MediaView(path: path, expanded: expanded, sendID: sendID)
        case .file(let path, let note):
            FileDownloadCard(path: path, note: note, sendID: sendID)
        }
    }

    private func popOut() {
        #if os(macOS)
        DisplayWindows.open(request: request, reader: reader, sendID: sendID)
        #else
        poppedOut = true
        #endif
    }
}

/// Where the machine keeps a copy of what an agent showed or sent
/// (bromure-display-mcp.py `kept_path`, same naming).
enum DisplayKeep {
    static let dir = "/home/ubuntu/.bromure/display"
    static func path(for original: String) -> String {
        let digest = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let ext = (original as NSString).pathExtension.lowercased()
        return dir + "/" + String(digest.prefix(32)) + (ext.isEmpty ? "" : "." + ext)
    }
}

// MARK: Sent files (send_file)

/// One download's progress, held outside the view so it survives the chat's
/// lazy list recycling the row. By send (`key`): the same file sent again is
/// another download.
@MainActor
final class DisplayDownloads: ObservableObject {
    static let shared = DisplayDownloads()

    enum State: Equatable {
        case idle
        case running(done: Int64, total: Int64)
        case done(URL)
        case failed(String)
    }
    @Published private(set) var states: [String: State] = [:]
    @Published private(set) var sizes: [String: Int64] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    func state(_ key: String) -> State { states[key] ?? .idle }

    /// One download's identity: the chat, the path, and the call that sent it.
    nonisolated static func key(scope: String, path: String, sendID: String?) -> String {
        [scope, path, sendID ?? ""].joined(separator: "\u{1}")
    }

    /// By download (`key`): a file sent again is likely another size.
    func loadSize(_ key: String, path: String, reader: DisplayFileReader) async {
        guard sizes[key] == nil, let found = await reader.resolve(path) else { return }
        sizes[key] = found.size
    }

    func start(_ key: String, path: String, to dest: DisplayFileReader.Destination, reader: DisplayFileReader) {
        guard tasks[key] == nil else { return }
        states[key] = .running(done: 0, total: sizes[key] ?? 0)
        tasks[key] = Task { [weak self] in
            do {
                // The original, else the copy the machine kept when it was sent.
                let source = await reader.resolve(path)?.path ?? path
                let landed = try await reader.download(source, to: dest) { done, total in
                    self?.states[key] = .running(done: done, total: total)
                }
                self?.states[key] = .done(landed)
            } catch is CancellationError {
                self?.states[key] = .idle
            } catch {
                self?.states[key] = .failed(error.localizedDescription)
            }
            self?.tasks[key] = nil
        }
    }

    func cancel(_ key: String) { tasks[key]?.cancel() }

    /// The `n`th name to try for `name`: "report.zip", then "report 2.zip", …
    nonisolated static func candidate(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        return numbered(name, tag: " \(n)")
    }

    /// `name` with `tag` put before its extension ("report.zip" → "report
    /// 2.zip"), cut to fit the 255-byte limit of a path component: the stem
    /// goes first (whole characters), then — when the extension alone
    /// leaves no room for the tag — the extension's end.
    nonisolated static func numbered(_ name: String, tag: String) -> String {
        var ext = (name as NSString).pathExtension
        var stem = (name as NSString).deletingPathExtension
        func make() -> String { ext.isEmpty ? stem + tag : stem + tag + "." + ext }
        while make().utf8.count > maxComponentBytes, !stem.isEmpty { stem.removeLast() }
        while make().utf8.count > maxComponentBytes, !ext.isEmpty { ext.removeLast() }
        return make()
    }

    /// A path component's limit on APFS / HFS+ and most file systems.
    nonisolated static let maxComponentBytes = 255

    /// A transfer's private file beside its destination: short and of a
    /// fixed form, so it fits wherever the file's own name does (a name
    /// built from the file's would not, for a long one).
    nonisolated static func partialName(suffix: String) -> String {
        ".bromure-" + UUID().uuidString.prefix(8).lowercased() + "." + suffix
    }
}

/// A file the agent sent: its name and size, and the way to get it onto this
/// device — streamed off the machine in chunks, so any size works.
struct FileDownloadCard: View {
    let path: String
    let note: String?
    /// The `send_file` call this card is (its transcript item).
    var sendID: String? = nil
    @Environment(\.displayFileReader) private var reader
    @ObservedObject private var downloads = DisplayDownloads.shared

    private var name: String { (path as NSString).lastPathComponent }
    /// Each send its own download: keyed by the path alone, an agent sending
    /// TEST.json again after an edit got a card already "Downloaded" -- the
    /// first one's state -- with no way to fetch the new file. And per chat
    /// (`scope`): two machines' TEST.json are two files.
    private var key: String { DisplayDownloads.key(scope: reader?.scope ?? "", path: path, sendID: sendID) }
    private var state: DisplayDownloads.State { downloads.state(key) }
    private var isArchive: Bool {
        let low = name.lowercased()
        return [".zip", ".tar", ".tgz", ".gz", ".xz", ".bz2", ".7z", ".zst"].contains { low.hasSuffix($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: isArchive ? "doc.zipper" : "doc.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                actions
            }
            if case .running(let done, let total) = state {
                if total > 0 {
                    ProgressView(value: Double(min(done, total)), total: Double(total))
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            if let note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .modifier(DisplaySurface())
        .task(id: key) {
            if let reader { await downloads.loadSize(key, path: path, reader: reader) }
        }
    }

    private var subtitle: String {
        let size = downloads.sizes[key].map(Self.bytes)
        switch state {
        case .idle:
            if reader?.op == nil {
                // No live machine behind this chat (a paused session, B70).
                return NSLocalizedString("Available when the workspace is running", comment: "download")
            }
            return size.map { String(format: NSLocalizedString("%@ · sent by the agent", comment: "download"), $0) }
                ?? NSLocalizedString("Sent by the agent", comment: "download")
        case .running(let done, let total):
            return total > 0
                ? String(format: NSLocalizedString("%@ of %@", comment: "download"), Self.bytes(done), Self.bytes(total))
                : Self.bytes(done)
        case .done(let url):
            #if os(macOS)
            return String(format: NSLocalizedString("Saved to %@", comment: "download"),
                          (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
            #else
            _ = url
            return size.map { String(format: NSLocalizedString("%@ · downloaded", comment: "download"), $0) }
                ?? NSLocalizedString("Downloaded", comment: "download")
            #endif
        case .failed(let why):
            return why
        }
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 6) {
            switch state {
            case .idle:
                if let reader, reader.op != nil {
                    #if os(macOS)
                    Button(NSLocalizedString("Save As…", comment: "download")) { saveAs(reader) }
                        .controlSize(.small)
                    #endif
                    Button(NSLocalizedString("Download", comment: "download")) { download(reader) }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
            case .running:
                Button(NSLocalizedString("Cancel", comment: "download")) { downloads.cancel(key) }
                    .controlSize(.small)
            case .done(let url):
                #if os(macOS)
                Button(NSLocalizedString("Show in Finder", comment: "download")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .controlSize(.small)
                Button(NSLocalizedString("Open", comment: "download")) { NSWorkspace.shared.open(url) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                #else
                ShareLink(item: url) {
                    Label(NSLocalizedString("Save or Share", comment: "download"), systemImage: "square.and.arrow.up")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                #endif
            case .failed:
                if let reader {
                    Button(NSLocalizedString("Try Again", comment: "download")) { download(reader) }
                        .controlSize(.small)
                }
            }
        }
    }

    private func download(_ reader: DisplayFileReader) {
        #if os(macOS)
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        #else
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bromure Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #endif
        // The name is claimed when the download completes, not now: another
        // download of the same name may be running.
        downloads.start(key, path: path, to: .unique(folder: folder, name: name), reader: reader)
    }

    #if os(macOS)
    private func saveAs(_ reader: DisplayFileReader) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        downloads.start(key, path: path, to: .exact(url), reader: reader)
    }
    #endif

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

// MARK: Media

struct MediaView: View {
    let path: String
    let expanded: Bool
    /// The tool call that showed it (`DisplayFileReader.cacheKey`).
    var sendID: String? = nil
    @Environment(\.displayFileReader) private var reader
    @State private var image: PlatformImage?
    @State private var videoURL: URL?
    #if canImport(AVKit)
    /// The one player for `videoURL`. Built in `body`, every re-render (the
    /// chat redraws on each transcript poll, 0.4-1.2 s) made a new one: a
    /// playing video went back to the start, paused.
    @State private var player: AVPlayer?
    #endif
    @State private var loading = false
    @State private var failure: String?
    /// No machine to read from (a paused session) and nothing cached.
    @State private var offline = false

    private var kind: DisplayMediaKind? { DisplayMediaKind(path: path) }

    var body: some View {
        Group {
            if offline {
                // B70: no machine to read from (a paused session) — a calm
                // placeholder, not a warning.
                VStack(spacing: 6) {
                    Image(systemName: kind == .video ? "film" : "photo")
                        .font(.system(size: 22, weight: .light))
                    Text(kind == .video
                         ? NSLocalizedString("Video available when the workspace is running", comment: "display card")
                         : NSLocalizedString("Image available when the workspace is running", comment: "display card"))
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 90)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else if let image {
                imageView(image)
            } else if videoURL != nil {
                #if canImport(AVKit)
                VideoPlayer(player: player)
                    .frame(minHeight: expanded ? 300 : 240, maxHeight: expanded ? .infinity : 360)
                #endif
            } else if kind == .video && !loading {
                Button(action: load) {
                    Label(NSLocalizedString("Play video", comment: "display card"), systemImage: "play.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        // Re-run when the machine comes or goes (a paused session resumed).
        .task(id: reader == nil) {
            guard let reader else {
                // A paused session: the copy this run already fetched, if any.
                let shown = [sendID, path].compactMap { $0 }.joined(separator: "\u{1}")
                if let d = DisplayMediaCache.image(anyScopeFor: shown), let img = PlatformImage(data: d) {
                    image = img
                } else if let u = DisplayMediaCache.video(anyScopeFor: shown) {
                    showVideo(u)
                } else if kind != nil {
                    offline = true
                } else {
                    load()   // says it isn't an image or a video
                }
                return
            }
            offline = false
            let key = reader.cacheKey(path, sendID: sendID)
            if let d = DisplayMediaCache.image(key), let img = PlatformImage(data: d) { image = img; return }
            if let u = DisplayMediaCache.video(key) { showVideo(u); return }
            if kind == .image || expanded { load() }   // a video waits for a tap inline
        }
    }

    /// Show the video at `url`: its player is made once, and again only for
    /// another file.
    private func showVideo(_ url: URL) {
        #if canImport(AVKit)
        if url != videoURL || player == nil {
            player?.pause()   // another file: the one it played stops now
            player = AVPlayer(url: url)
        }
        #endif
        videoURL = url
    }

    @ViewBuilder
    private func imageView(_ img: PlatformImage) -> some View {
        #if os(macOS)
        let v = Image(nsImage: img)
        #else
        let v = Image(uiImage: img)
        #endif
        v.resizable()
            .interpolation(.high)
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 6, style: .continuous))
            // As tall as the picture is at that width, never taller than 420:
            // a height left to the parent was padded with empty space.
            .frame(maxWidth: expanded ? .infinity : 420 * max(0.05, img.size.width / max(1, img.size.height)),
                   maxHeight: expanded ? .infinity : nil)
            .fixedSize(horizontal: false, vertical: !expanded)
            .frame(maxWidth: .infinity, maxHeight: expanded ? .infinity : nil)
    }

    private func load() {
        guard !loading else { return }
        guard let kind else { failure = NSLocalizedString("Not an image or a video this app can show.", comment: "display card"); return }
        guard let reader else { offline = true; return }   // B70: paused — a calm placeholder
        loading = true
        let path = self.path
        Task { @MainActor in
            let cap = kind == .image ? 25 * 1024 * 1024 : 500 * 1024 * 1024
            let key = reader.cacheKey(path, sendID: sendID)
            guard let data = await reader.readKept(path, cap) else {
                loading = false
                failure = String(format: NSLocalizedString("Couldn't read %@.", comment: "display card"),
                                 (path as NSString).lastPathComponent)
                return
            }
            switch kind {
            case .image:
                if let img = PlatformImage(data: data) {
                    DisplayMediaCache.store(image: data, for: key)
                    image = img
                } else {
                    failure = NSLocalizedString("That image couldn't be decoded.", comment: "display card")
                }
            case .video:
                if let url = DisplayMediaCache.store(video: data, for: key,
                                                     ext: (path as NSString).pathExtension.lowercased()) {
                    showVideo(url)
                } else {
                    failure = NSLocalizedString("Couldn't prepare the video.", comment: "display card")
                }
            }
            loading = false
        }
    }
}

// MARK: Charts (Vega-Lite, offline)

/// The bundled Vega libraries, read once. nil when this bundle doesn't ship
/// them → the card shows the spec instead.
enum VegaBundle {
    static let script: String? = {
        let names = ["vega.min", "vega-lite.min", "vega-embed.min"]
        var parts: [String] = []
        for n in names {
            guard let url = acResourceBundle.url(forResource: n, withExtension: "js", subdirectory: "vega"),
                  let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            parts.append(s)
        }
        return parts.joined(separator: "\n;\n")
    }()
}

enum VegaRenderer {
    /// The charts' own look, as a Mod's (ModStyle). A spec's `config` wins.
    static let theme = """
    const theme = dark => {
      const ink = a => (dark ? 'rgba(255,255,255,' : 'rgba(0,0,0,') + a + ')';
      const set = dark ? \(json(ModStyle.dark)) : \(json(ModStyle.light));
      const font = '-apple-system, "SF Pro Text", "Helvetica Neue", sans-serif';
      return {
        background: null, font, view: { stroke: null },
        mark: { color: set[0] },
        bar: { cornerRadiusEnd: 4 }, scale: { bandPaddingInner: 0.3, offsetBandPaddingInner: 0.08 }, axisQuantitative: { tickCount: 5 },
        line: { strokeWidth: 2, strokeCap: 'round', strokeJoin: 'round' },
        area: { fillOpacity: 0.22, line: true }, point: { filled: true, size: 60 }, circle: { size: 60 },
        axis: { domain: false, ticks: false, gridColor: ink(0.07), labelColor: ink(0.55), titleColor: ink(0.55),
                labelFontSize: 11, titleFontSize: 11, titleFontWeight: 500, labelPadding: 7, titlePadding: 10 },
        axisX: { grid: false },
        legend: { labelColor: ink(0.6), titleColor: ink(0.6), labelFontSize: 11, titleFontSize: 11, titleFontWeight: 500,
                  symbolType: 'circle', symbolSize: 60 },
        header: { labelColor: ink(0.6), titleColor: ink(0.6), labelFontSize: 11, titleFontSize: 11 },
        title: { anchor: 'start', fontSize: 13, fontWeight: 600, color: ink(0.85), subtitleColor: ink(0.55), offset: 12 },
        range: { category: set, ordinal: { scheme: [dark ? '#242935' : '#e4e7fd', set[0]] },
                 heatmap: [dark ? '#242935' : '#f3f4f9', set[0]], ramp: [dark ? '#242935' : '#e4e7fd', set[0]] }
      };
    };
    """
    private static func json(_ set: [Int]) -> String {
        "[" + set.map { String(format: "'#%06x'", $0) }.joined(separator: ",") + "]"
    }

    /// Renders with vega-embed (tooltips, the spec's own zoom/pan/selection
    /// params), sized to the container, and reports the height back (and
    /// again whenever it changes). `fill`: the chart takes the whole page (a
    /// popped-out window) — its height too, unless the spec sets one.
    static let initScript = """
    (async () => {
      const post = (name, v) => { try { window.webkit.messageHandlers[name].postMessage(v); } catch (e) {} };
      try {
        if (typeof vegaEmbed !== 'function') throw new Error('vega-embed not loaded');
        const spec = JSON.parse(document.getElementById('spec').textContent);
        if (spec.width === undefined) spec.width = 'container';
        if (window.__fill && spec.height === undefined) spec.height = 'container';
        if (spec.autosize === undefined) spec.autosize = { type: 'fit', contains: 'padding' };
        // A pie is drawn as the rings Mods have, unless the spec says how.
        const ring = v => {
          if (!v || typeof v !== 'object') return;
          const m = typeof v.mark === 'string' ? { type: v.mark } : v.mark;
          if (m && m.type === 'arc' && m.innerRadius === undefined && m.outerRadius === undefined
              && !(v.encoding && (v.encoding.radius || v.encoding.radius2)))
            v.mark = { cornerRadius: 6, padAngle: 0.025, ...m, innerRadius: { expr: 'min(width, height) * 0.36' }, outerRadius: { expr: 'min(width, height) * 0.48' } };
          for (const k of ['layer', 'concat', 'hconcat', 'vconcat']) if (Array.isArray(v[k])) v[k].forEach(ring);
          ring(v.spec);
        };
        ring(spec);
        // The spec's own embed options would win over these.
        if (spec.usermeta) delete spec.usermeta.embedOptions;
        // A chart carries its data: it's drawn on this Mac, outside the
        // workspace and its network rules, so it loads nothing.
        const refuse = () => Promise.reject(new Error('Charts load nothing.'));
        const opts = { actions: false, renderer: 'svg', config: theme(window.__dark), ast: true,
                       loader: { load: refuse, sanitize: refuse, http: refuse, file: refuse } };
        const res = await vegaEmbed('#c', spec, opts);
        const report = () => post('vegaSize', Math.ceil(document.getElementById('c').getBoundingClientRect().height) + 4);
        report();
        new ResizeObserver(report).observe(document.getElementById('c'));
        window.addEventListener('resize', () => { res.view.resize().runAsync(); });
      } catch (e) {
        post('vegaError', String((e && e.message) || e));
      }
    })();
    """

    static func html(spec: String, dark: Bool, fill: Bool) -> String {
        // Inside <script type="application/json">: only "</" can end it early.
        let safe = spec.replacingOccurrences(of: "</", with: "<\\/")
        let size = fill ? "html, body, #c { height: 100%; }" : ""
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
          html, body { margin: 0; padding: 0; background: transparent; overflow: hidden;
                       font-family: -apple-system, "Helvetica Neue", Helvetica, Arial, sans-serif; }
          #c { width: 100%; } \(size)
          #vg-tooltip-element { font-family: -apple-system, sans-serif; }
        </style></head>
        <body><div id="c"></div>
        <script type="application/json" id="spec">\(safe)</script>
        <script>window.__dark = \(dark ? "true" : "false"); window.__fill = \(fill ? "true" : "false");</script>
        <script>\(theme)\(initScript)</script>
        </body></html>
        """
    }
}

final class VegaWebCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    var onHeight: (CGFloat) -> Void
    var onError: (String) -> Void
    private var loaded: (spec: String, dark: Bool)?

    init(onHeight: @escaping (CGFloat) -> Void, onError: @escaping (String) -> Void) {
        self.onHeight = onHeight
        self.onError = onError
    }

    /// Load, or reload on a spec / color-scheme change — not on every
    /// transcript re-render (that would reset the user's zoom and pan).
    func load(_ wv: WKWebView, spec: String, dark: Bool, fill: Bool) {
        if let l = loaded, l.spec == spec, l.dark == dark { return }
        loaded = (spec, dark)
        wv.loadHTMLString(VegaRenderer.html(spec: spec, dark: dark, fill: fill), baseURL: nil)
    }

    static func configure(_ cfg: WKWebViewConfiguration, coordinator: VegaWebCoordinator) {
        let ucc = WKUserContentController()
        if let lib = VegaBundle.script {
            ucc.addUserScript(WKUserScript(source: lib, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.add(coordinator, name: "vegaSize")
        ucc.add(coordinator, name: "vegaError")
        cfg.userContentController = ucc
    }

    static func teardown(_ wv: WKWebView) {
        let ucc = wv.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "vegaSize")
        ucc.removeScriptMessageHandler(forName: "vegaError")
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "vegaSize": if let n = message.body as? NSNumber { onHeight(CGFloat(truncating: n)) }
        case "vegaError": onError(String(describing: message.body))
        default: break
        }
    }

    /// No navigation away (a link in a tooltip or a mark's href).
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
    }
}

#if canImport(AppKit)
/// Inline in the chat, a chart must not swallow the trackpad: the scroll
/// goes on to the transcript (the web view — and a spec whose zoom is bound
/// to the wheel — took it, and the chat stopped scrolling under the pointer).
/// ⌥-scroll still zooms/pans the chart; popped out, the chart has the wheel.
final class ChartWebView: WKWebView {
    var passScroll = true
    override func scrollWheel(with event: NSEvent) {
        if passScroll, !event.modifierFlags.contains(.option), let outer = enclosingScrollView {
            outer.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

struct VegaWebView: NSViewRepresentable {
    let spec: String
    let dark: Bool
    let fill: Bool
    let onHeight: (CGFloat) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> VegaWebCoordinator { VegaWebCoordinator(onHeight: onHeight, onError: onError) }
    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        VegaWebCoordinator.configure(cfg, coordinator: context.coordinator)
        let wv = ChartWebView(frame: .zero, configuration: cfg)
        wv.passScroll = !fill
        wv.showWhatIsUnder()
        wv.navigationDelegate = context.coordinator
        context.coordinator.load(wv, spec: spec, dark: dark, fill: fill)
        return wv
    }
    func updateNSView(_ wv: WKWebView, context: Context) {
        context.coordinator.onHeight = onHeight
        context.coordinator.onError = onError
        context.coordinator.load(wv, spec: spec, dark: dark, fill: fill)
    }
    static func dismantleNSView(_ wv: WKWebView, coordinator: VegaWebCoordinator) {
        VegaWebCoordinator.teardown(wv)
    }
}
#elseif canImport(UIKit)
struct VegaWebView: UIViewRepresentable {
    let spec: String
    let dark: Bool
    let fill: Bool
    let onHeight: (CGFloat) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> VegaWebCoordinator { VegaWebCoordinator(onHeight: onHeight, onError: onError) }
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        VegaWebCoordinator.configure(cfg, coordinator: context.coordinator)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        wv.navigationDelegate = context.coordinator
        context.coordinator.load(wv, spec: spec, dark: dark, fill: fill)
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {
        context.coordinator.onHeight = onHeight
        context.coordinator.onError = onError
        context.coordinator.load(wv, spec: spec, dark: dark, fill: fill)
    }
    static func dismantleUIView(_ wv: WKWebView, coordinator: VegaWebCoordinator) {
        VegaWebCoordinator.teardown(wv)
    }
}
#endif

struct ChartView: View {
    let spec: String
    /// Popped out: the chart fills the window.
    let fill: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var height: CGFloat = 280
    @State private var error: String?

    var body: some View {
        if VegaBundle.script == nil || error != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let error {
                    Label(String(format: NSLocalizedString("The chart couldn't be drawn: %@", comment: "display card"), error),
                          systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                RawJSONBlock(spec)
            }
        } else if fill {
            VegaWebView(spec: spec, dark: colorScheme == .dark, fill: true,
                        onHeight: { _ in }, onError: { error = $0 })
                .frame(minWidth: 320, minHeight: 240)
        } else {
            VegaWebView(spec: spec, dark: colorScheme == .dark, fill: false,
                        onHeight: { h in if h > 20 { height = min(h, 900) } },
                        onError: { error = $0 })
                .frame(height: height)
        }
    }
}

// MARK: Pop-out windows (macOS)

#if os(macOS)
@MainActor
enum DisplayWindows {
    private static var windows: [NSWindow] = []

    static func open(request: DisplayRequest, reader: DisplayFileReader?, sendID: String? = nil) {
        let title: String
        let content: AnyView
        switch request {
        case .chart(let spec, let t, _):
            title = t ?? NSLocalizedString("Chart", comment: "display card")
            content = AnyView(ChartView(spec: spec, fill: true).padding(12))
        case .media(let path, let t, _):
            title = t ?? (path as NSString).lastPathComponent
            content = AnyView(MediaView(path: path, expanded: true, sendID: sendID).padding(8))
        case .file:
            return
        }
        let root = VStack(spacing: 0) {
            content
            if let c = request.caption {
                Text(c)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding([.horizontal, .bottom], 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .environment(\.displayFileReader, reader)
        .frame(minWidth: 360, minHeight: 280)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = title
        win.isReleasedWhenClosed = false
        win.collectionBehavior.insert(.fullScreenPrimary)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        win.contentView = host
        // Cascade off the last one so several don't stack exactly.
        if let last = windows.last(where: \.isVisible) {
            win.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        } else {
            win.center()
        }
        windows.removeAll { !$0.isVisible }
        windows.append(win)
        win.makeKeyAndOrderFront(nil)
    }
}
#endif

#if os(macOS)
extension DisplayCard {
    /// Hidden verification hook (`bromure-ac __shot-chart [png] [spec.json] [--dark]`):
    /// host a real chart card (the display MCP's `show_chart`) in a window,
    /// let vega-embed render and report its size, snapshot the embedded web
    /// view to a PNG, print its size (or the error), exit. Standalone: no app
    /// delegate, servers or VMs.
    static func renderChartSnapshot(spec: String, dark: Bool, to path: String) -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            guard VegaBundle.script != nil else { print("error=vega bundle missing"); exit(2) }
            let root = ScrollView {
                DisplayCard(request: .chart(spec: spec, title: "Snapshot", caption: "Rendered by __shot-chart"))
                    .padding(16)
            }
            .frame(width: 760, height: 700)
            .preferredColorScheme(dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 700)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            func pump(_ seconds: TimeInterval) {
                let until = Date().addingTimeInterval(seconds)
                while Date() < until {
                    if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02),
                                              inMode: .default, dequeue: true) { app.sendEvent(ev) }
                    app.updateWindows()
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                }
            }
            func findWebView(_ v: NSView) -> WKWebView? {
                if let w = v as? WKWebView { return w }
                for s in v.subviews { if let w = findWebView(s) { return w } }
                return nil
            }
            pump(4)
            guard let web = findWebView(host) else { print("error=no chart web view (fell back to the spec)"); exit(1) }
            print("chartWebView=\(Int(web.frame.width))x\(Int(web.frame.height))")
            var done = false
            let snap = WKSnapshotConfiguration()
            snap.rect = web.bounds
            web.takeSnapshot(with: snap) { img, err in
                if let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("png=\(path)")
                } else {
                    print("error=snapshot: \(err?.localizedDescription ?? "unknown")")
                }
                done = true
            }
            let d = Date().addingTimeInterval(10)
            while !done && Date() < d { pump(0.05) }
            exit(done ? 0 : 1)
        }
    }
}
#endif

// MARK: - Agent-authored panels, shared by the Mac, fat client and iOS

private struct ModDraftKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    var modDraft: ((String) -> Void)? {
        get { self[ModDraftKey.self] }
        set { self[ModDraftKey.self] = newValue }
    }
}

struct ModActions: View {
    let mod: AgentMod
    @Environment(\.modDraft) private var draft
    @State private var action: AgentMod.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let actions = mod.actions, !actions.isEmpty {
                let row = HStack(spacing: 6) {
                    ForEach(actions.indices, id: \.self) { i in
                        Button { action = actions[i] } label: { Text(verbatim: actions[i].label) }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    row
                    ScrollView(.horizontal, showsIndicators: false) { row }
                }
            }
            if let action {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: action.prompt).font(.system(size: 13)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        Button("Cancel") { self.action = nil }
                        if let draft {
                            Button("Add to draft") { draft(action.prompt); self.action = nil }
                                .buttonStyle(ModButtonStyle(prominent: true))
                        } else {
                            Button("Copy prompt") {
                                #if os(macOS)
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(action.prompt, forType: .string)
                                #else
                                UIPasteboard.general.string = action.prompt
                                #endif
                            }
                            .buttonStyle(ModButtonStyle(prominent: true))
                        }
                    }
                }
                .modCard(12)
            }
        }
        .buttonStyle(ModButtonStyle())
        .onChange(of: mod.actions) { _, _ in action = nil }
    }
}

struct ModMediaCard: View {
    let item: AgentMod.Media
    let preferHeatmap: Bool
    var body: some View {
        let image = DisplayCard(request: .media(path: item.path, title: item.title, caption: item.caption))
        if preferHeatmap && AgentMod.heatmapTitle(item.title ?? "") {
            DisclosureGroup("Original image") { image }
        } else { image }
    }
}

struct ModPanel: View {
    let mod: AgentMod
    var plotHeight: CGFloat = 150
    @State private var width: CGFloat = 0

    var body: some View {
        DashboardContent(mod: mod, compact: false, height: plotHeight, width: width, embedded: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { proxy in
                Color.clear.onAppear { width = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, new in width = new }
            })
            .padding(.vertical, 6)
    }
}

/// The chats that can take an imported dashboard, by their shelf's name, and
/// the way for a menu elsewhere to ask one for it: a chat with no Mod has no
/// bar of its own to hold the command.
@MainActor @Observable
final class ModImports {
    static let shared = ModImports()
    /// How many shelves show each: a chat can be in two windows.
    private var shelves: [String: Int] = [:]
    var open: Set<String> { Set(shelves.keys) }
    private(set) var asked: String?
    func ask(_ shelf: String) { if shelves[shelf] != nil { asked = shelf } }
    fileprivate func enter(_ shelf: String) { shelves[shelf, default: 0] += 1 }
    fileprivate func leave(_ shelf: String) {
        guard let n = shelves[shelf] else { return }
        shelves[shelf] = n > 1 ? n - 1 : nil
    }
    fileprivate func taken() { asked = nil }
}

/// Imports live only on this device, separate from the agent transcript.
struct ModShelf: View {
    @Environment(\.modDraft) private var draft
    @State private var dismissedPlugin: String?
    @Environment(\.displayFileReader) private var reader
    @State private var imports: [AgentMod] = []
    @State private var picking = false
    @State private var busy = false
    @State private var problem: String?
    @State private var removing: AgentMod?
    @State private var entered: String?
    private let scope: String
    let items: [TranscriptItem]
    @AppStorage private var pin: String
    init(items: [TranscriptItem], scope: String) {
        self.items = items
        self.scope = scope
        _pin = AppStorage(wrappedValue: "", "agent-mod.pin." + scope)
    }

    #if os(macOS)
    var availableHeight: CGFloat = 0
    var model: BeautifiedSessionModel?
    @State private var expanded = false

    init(items: [TranscriptItem], scope: String, availableHeight: CGFloat, model: BeautifiedSessionModel) {
        self.init(items: items, scope: scope)
        self.availableHeight = availableHeight
        self.model = model
    }
    #endif

    private var importScope: String {
        #if os(macOS)
        scope
        #else
        (reader?.scope ?? "") + ":" + scope
        #endif
    }

    /// What a menu calls this chat: its session where that's known.
    private var name: String {
        #if os(macOS)
        model?.currentSession?()?.id.uuidString ?? scope
        #else
        scope
        #endif
    }

    private func install(_ work: @escaping @Sendable () throws -> ClaudeDashboardImport) async {
        busy = true
        defer { busy = false }
        do {
            let mod = try await Task.detached(priority: .userInitiated) { [importScope] in
                try work().save(in: importScope)
            }.value
            imports.insert(mod, at: 0)
            pin = mod.id
        } catch { problem = error.localizedDescription }
    }

    var body: some View {
        VStack(spacing: 0) { shelf }
            // The session can be known only after the chat shows.
            .onChange(of: name, initial: true) { old, new in
                if old != new { ModImports.shared.leave(old) }
                ModImports.shared.enter(new)
                entered = new
            }
            .onDisappear { entered.map(ModImports.shared.leave); entered = nil }
            .onChange(of: ModImports.shared.asked) { _, asked in
                guard asked == name else { return }
                ModImports.shared.taken()
                if !busy { picking = true }
            }
            .task(id: importScope) {
                let loaded = await Task.detached { [importScope] in ClaudeDashboardImport.load(importScope) }.value
                if !Task.isCancelled { imports = loaded }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.data, .folder]) { result in
                do {
                    let url = try result.get()
                    Task { await install { try ClaudeDashboardImport.read(url) } }
                } catch { problem = error.localizedDescription }
            }
            .alert("Couldn’t import dashboard", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") {}
            } message: { Text(verbatim: problem ?? "") }
            .confirmationDialog("Remove this imported dashboard from this device?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { mod in
                    Button("Remove import", role: .destructive) {
                        do {
                            try ClaudeDashboardImport.remove(mod, from: importScope)
                            imports.removeAll { $0.id == mod.id }
                            if pin == mod.id { pin = "" }
                        } catch { problem = error.localizedDescription }
                    }
                }
    }

    @ViewBuilder private var shelf: some View {
        let mods = imports + AgentMod.latest(items).filter { item in !imports.contains { $0.id == item.id } }
        if let entry = AgentMod.pluginSource(items), dismissedPlugin != entry.name {
            let plugin = entry.name
            HStack(spacing: 10) {
                Image(systemName: "terminal").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: plugin).font(.callout.weight(.medium)).lineLimit(1)
                    Text("Import a snapshot of this Claude Code mod without running its hooks.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let reader {
                    Button("Import") {
                        Task {
                            busy = true
                            guard let data = await reader.read(entry.path, 512 * 1024) else {
                                busy = false
                                problem = NSLocalizedString("Couldn’t read hooks/register.tsx. Check that the workspace is running, or import a local copy.", comment: "dashboard import")
                                return
                            }
                            await install { try ClaudeDashboardImport.convert(data, name: plugin + ".tsx") }
                            if problem == nil { dismissedPlugin = plugin }
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.small).disabled(busy)
                }
                if let draft {
                    Button("Draft mod request") {
                        draft("Recreate the last Claude terminal plugin’s dashboard as a native Bromure mod here. Find mcp__display__show_mod with ToolSearch and call it. Use widgets for heatmaps, interactive controls and custom graphics. Keep the original plugin unchanged and report any missing data.")
                        dismissedPlugin = plugin
                    }.buttonStyle(.bordered).controlSize(.small)
                }
                Button { dismissedPlugin = plugin } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }.padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
        }
        if !mods.isEmpty || busy { bar(mods) }
    }

    @ViewBuilder private func bar(_ mods: [AgentMod]) -> some View {
        VStack(spacing: 6) {
            HStack {
                Menu {
                    ForEach(mods) { mod in
                        Button { pin = mod.id } label: { Text(verbatim: mod.title) }
                    }
                    if !mods.isEmpty { Divider() }
                    Button("Import Claude dashboard…", systemImage: "square.and.arrow.down") { picking = true }
                    if let mod = imports.first(where: { $0.id == pin }) {
                        Button("Remove imported dashboard…", role: .destructive) { removing = mod }
                    }
                } label: { Label("Mods", systemImage: "rectangle.3.group") }
                .disabled(busy).fixedSize()
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                #if os(macOS)
                if let active = mods.first(where: { $0.id == pin }) {
                    Button(expanded ? "Shrink" : "Expand",
                           systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                        expanded.toggle()
                    }
                    if let model, let session = model.currentSession?()?.id {
                        Button("Pop out", systemImage: "macwindow.on.rectangle") {
                            ModWindow.open(active, model: model, session: session)
                        }
                    }
                }
                #endif
                if !pin.isEmpty { Button("Unpin") { pin = "" } }
            }
            if let active = mods.first(where: { $0.id == pin }) {
                #if os(macOS)
                let height = max(180, availableHeight * (expanded ? 0.72 : 0.44))
                ScrollView { ModPanel(mod: active, plotHeight: expanded ? max(150, height * 0.42) : 150) }
                    .id(active.id)
                    .frame(height: expanded ? height : min(height, active.charts.isEmpty && active.media.isEmpty && active.localHTML == nil ? 230 : 340))
                #else
                ScrollView { ModPanel(mod: active) }
                    .id(active.id)
                    .frame(maxHeight: active.charts.isEmpty && active.media.isEmpty && active.localHTML == nil ? 230 : 340)
                #endif
            }
        }.padding(.horizontal, 12).padding(.vertical, 4)
        .buttonStyle(ModButtonStyle())
        Divider()
    }
}

// Dashboard widgets are data. Only the packaged renderer runs in this
// ephemeral web view. It has no guest, network or agent bridge.
struct ModWidgets: View {
    let widgets: [AgentMod.Widget]
    @Environment(\.colorScheme) var scheme
    @State private var height: CGFloat = 120
    @State private var target: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        WidgetSurface(widgets: widgets, dark: scheme == .dark, height: $height, target: $target)
            .frame(height: height)
            .alert("Open external link?", isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
                   presenting: target) { url in
                Button("Open") { openURL(url) }
                Button("Cancel", role: .cancel) {}
            } message: { url in Text(verbatim: url.absoluteString) }
    }
}

#if os(macOS)
private typealias WidgetRepresentable = NSViewRepresentable
#else
private typealias WidgetRepresentable = UIViewRepresentable
#endif

private struct WidgetSurface: WidgetRepresentable {
    let widgets: [AgentMod.Widget]
    let dark: Bool
    @Binding var height: CGFloat
    @Binding var target: URL?

    final class Bridge: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var owner: WidgetSurface
        var loaded = false
        init(_ owner: WidgetSurface) { self.owner = owner }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
        func userContentController(_ controller: WKUserContentController, didReceive msg: WKScriptMessage) {
            guard msg.frameInfo.isMainFrame else { return }
            if let n = msg.body as? NSNumber {
                owner.height = min(12000, max(40, CGFloat(truncating: n) + 2))
            } else if let href = msg.body as? String, let url = URL(string: href),
                      url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
                      owner.widgets.contains(where: { $0.kind == "link" && $0.href == href }) {
                owner.target = url
            }
        }
    }
    func makeCoordinator() -> Bridge { Bridge(self) }

    private static let script: String? = {
        guard let path = acResourceBundle.url(forResource: "widget-kit", withExtension: "js", subdirectory: "vega"),
              let js = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        return js.replacingOccurrences(of: "export function mountWidgets", with: "function mountWidgets")
    }()

    private func make(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let controller = config.userContentController
        controller.add(context.coordinator, name: "panel")
        if let script = Self.script {
            controller.addUserScript(WKUserScript(source: script + """

            const root = document.getElementById('widgets');
            const notify = x => window.webkit.messageHandlers.panel.postMessage(x);
            const read = s => JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(s), c => c.charCodeAt(0))));
            window.updatePanel = (s, dark) => mountWidgets(root, read(s), dark, notify);
            updatePanel(root.dataset.spec, root.dataset.dark === 'true');
            new ResizeObserver(() => notify(Math.ceil(root.getBoundingClientRect().height))).observe(root);
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        #if os(macOS)
        let web = ChartWebView(frame: .zero, configuration: config)
        web.showWhatIsUnder()
        #else
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        #endif
        web.navigationDelegate = context.coordinator
        return web
    }

    private func update(_ web: WKWebView, _ context: Context) {
        let bridge = context.coordinator
        if bridge.loaded && bridge.owner.widgets == widgets && bridge.owner.dark == dark { return }
        bridge.owner = self
        guard let encoded = try? JSONEncoder().encode(widgets).base64EncodedString() else { return }
        if bridge.loaded && !web.isLoading {
            web.evaluateJavaScript("window.updatePanel('\(encoded)', \(dark))")
            return
        }
        bridge.loaded = true
        web.loadHTMLString("""
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <body style="margin:0"><div id="widgets" data-spec="\(encoded)" data-dark="\(dark)">Widget renderer unavailable</div></body>
        """, baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { make(context) }
    func updateNSView(_ web: WKWebView, context: Context) { update(web, context) }
    static func dismantleNSView(_ web: WKWebView, coordinator: Bridge) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "panel")
    }
    #else
    func makeUIView(context: Context) -> WKWebView { make(context) }
    func updateUIView(_ web: WKWebView, context: Context) { update(web, context) }
    static func dismantleUIView(_ web: WKWebView, coordinator: Bridge) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "panel")
    }
    #endif
}
