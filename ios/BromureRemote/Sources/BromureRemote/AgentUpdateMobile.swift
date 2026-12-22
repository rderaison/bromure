import SwiftUI

/// "Update Agents" for the server on screen: its workspaces' agents and those
/// of the machines attached to it. The server does the work; closing the
/// sheet leaves it running.
struct AgentUpdateMenu: View {
    let host: RemoteHost
    @State private var shown: RemoteAgentUpdate?

    var body: some View {
        Menu {
            Button {
                let update = RemoteAgentUpdate(host: host)
                shown = update
                update.start()
            } label: {
                Label(NSLocalizedString("Update Agents in All Workspaces", comment: "menu"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.body)
        }
        .accessibilityLabel("More")
        .sheet(isPresented: Binding(get: { shown != nil }, set: { if !$0 { close() } })) {
            if let shown {
                AgentUpdateView(model: shown.model, machine: host.name.isEmpty ? host.address : host.name,
                                retry: { shown.start($0) }, cancel: { shown.cancel() }, close: close)
            }
        }
    }

    private func close() {
        shown?.stopWatching()
        shown = nil
    }
}
