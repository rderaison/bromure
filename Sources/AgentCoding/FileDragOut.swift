#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Dragging a file out of the Files pane to the Finder (or any app that
/// takes files).
///
/// SwiftUI's `onDrag` with a lazy file representation put the file on the
/// pasteboard as plain data, which the Finder doesn't take as a file: the
/// row could be dragged, but dropping it did nothing. The Finder wants a
/// file *promise*, and so this starts an AppKit dragging session with an
/// `NSFilePromiseProvider`. On drop the receiver names the destination; the
/// file is downloaded from the machine (`FileExplorerModel.download`) and
/// copied there.
@MainActor
final class FilePromiseDrag: NSObject, NSFilePromiseProviderDelegate, NSDraggingSource {
    /// Sessions in flight. The provider holds its delegate weakly: each stays
    /// here until its file is written, or its drag ends with no drop.
    private static var active: Set<FilePromiseDrag> = []

    /// The promised file's name. Immutable and nonisolated: the receiver may
    /// ask for it from any queue (Apple's file-promise delegates can be
    /// called off the main thread).
    nonisolated let name: String
    /// The download, pinned to the machine and folder at the drag's start.
    private let fetch: @MainActor () async throws -> URL
    private var written = false

    init(name: String, fetch: @escaping @MainActor () async throws -> URL) {
        self.name = name
        self.fetch = fetch
    }

    /// How long a drop that never asks for its file keeps its session.
    static let unclaimedGrace: Duration = .seconds(600)

    /// Start dragging `relPath` from the event in progress (a mouse drag
    /// SwiftUI's gesture reported).
    static func begin(relPath: String, model: FileExplorerModel) {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDragged || event.type == .leftMouseDown,
              let view = event.window?.contentView else { return }
        // Pinned now: the file may be asked for long after the drop, when
        // the pane shows another workspace.
        guard let fetch = model.downloader(for: relPath) else { return }
        let drag = FilePromiseDrag(name: (relPath as NSString).lastPathComponent, fetch: fetch)
        let type = FileExplorerModel.dragType(forFileName: drag.name)
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: drag)
        let item = NSDraggingItem(pasteboardWriter: provider)
        let icon = NSWorkspace.shared.icon(for: type)
        icon.size = NSSize(width: 32, height: 32)
        let at = view.convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: at.x - 16, y: at.y - 16, width: 32, height: 32), contents: icon)
        active.insert(drag)
        view.beginDraggingSession(with: [item], event: event, source: drag)
    }

    private func finish() { Self.active.remove(self) }

    /// Fulfil a drop: download the file from the machine and put it where
    /// the receiver asked (a new path in the folder it was dropped on).
    static func deliver(_ fetch: @MainActor () async throws -> URL, to url: URL) async throws {
        let local = try await fetch()
        // Off the main actor: the destination may be large or slow.
        try await OffMainCopy.copy(local, to: url)
    }

    // MARK: NSDraggingSource

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        Task { @MainActor in
            // Dropped nowhere: no file will be asked for.
            if operation.isEmpty { self.finish(); return }
            // Dropped, but a receiver may never ask: don't keep it forever.
            try? await Task.sleep(for: Self.unclaimedGrace)
            if !self.written { self.finish() }
        }
    }

    // MARK: NSFilePromiseProviderDelegate

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                         fileNameForType fileType: String) -> String {
        // Read directly: asserting the main actor here trapped when the
        // receiver asked from a background queue (CWE-662).
        name
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                         writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor in
            self.written = true
            defer { self.finish() }
            do {
                try await Self.deliver(self.fetch, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

/// Starts a file-promise drag when the row is dragged (a few points), and
/// leaves clicks, double-clicks and the context menu to the row.
struct FileDragOutGesture: ViewModifier {
    let relPath: String?
    let model: FileExplorerModel?
    @GestureState private var started = false

    func body(content: Content) -> some View {
        if let relPath, let model {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .updating($started) { _, started, _ in
                        guard !started else { return }
                        started = true
                        FilePromiseDrag.begin(relPath: relPath, model: model)
                    })
        } else {
            content
        }
    }
}
#endif
