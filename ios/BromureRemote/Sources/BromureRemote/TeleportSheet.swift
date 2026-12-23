import SwiftUI

/// Teleport from the phone (TeleportView): a sheet, a destination's settings
/// over it.
struct TeleportSheet: View {
    let controller: RemoteHostController
    @StateObject private var model: TeleportModel
    @State private var editing: Editing?
    let onClose: () -> Void

    private struct Editing: Identifiable { let id: UUID }

    init(controller: RemoteHostController, session s: AgentSession, onOpen: @escaping (UUID) -> Void,
         onClose: @escaping () -> Void) {
        self.controller = controller
        self.onClose = onClose
        _model = StateObject(wrappedValue: TeleportModel(
            title: s.title, agent: s.tool.displayName,
            request: { await controller.sessionRequest(s.id, "teleport", body: $0)?.json },
            open: { new in controller.pollOnce(); onClose(); onOpen(new) },
            settings: { _, _ in }))
    }

    var body: some View {
        TeleportView(model: model, close: onClose)
            .onAppear { model.settings = { id, _ in editing = Editing(id: id) } }
            .sheet(item: $editing) { e in
                WorkspaceEditorSheet(controller: controller, editing: e.id) { editing = nil }
            }
            .presentationDetents([.large])
    }
}

/// The item in a session's menus; nothing where it can't be teleported.
struct TeleportMenuItem: View {
    let controller: RemoteHostController
    let session: AgentSession
    let action: () -> Void

    var body: some View {
        if controller.teleports(session) {
            Button(action: action) {
                Label(NSLocalizedString("Teleport…", comment: "teleport: asks first"), systemImage: "arrow.right.to.line")
            }
        }
    }
}

extension View {
    /// Teleport's sheet over a list or a session, for the one its menu named.
    func teleportSheet(_ controller: RemoteHostController, _ item: Binding<AgentSession?>,
                       onOpen: @escaping (UUID) -> Void) -> some View {
        sheet(item: item) { s in
            TeleportSheet(controller: controller, session: s, onOpen: onOpen, onClose: { item.wrappedValue = nil })
        }
    }
}
