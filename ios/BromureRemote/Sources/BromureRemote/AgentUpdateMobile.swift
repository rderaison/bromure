import SwiftUI

/// "Update Agents" for the server on screen: its workspaces' agents and those
/// of the machines attached to it. The server does the work; closing the
/// sheet leaves it running.
struct AgentUpdateMenu: View {
    let host: RemoteHost
    @State private var shown: (update: RemoteAgentUpdate, flow: AgentUpdateFlow)?

    var body: some View {
        Menu {
            Button {
                let update = RemoteAgentUpdate(host: host)
                let flow = update.flow(host)
                shown = (update, flow)
                flow.open()
            } label: {
                Label(NSLocalizedString("Update Agents…", comment: "menu"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.body)
        }
        .accessibilityLabel("More")
        .sheet(isPresented: Binding(get: { shown != nil }, set: { if !$0 { close() } })) {
            if let shown {
                AgentUpdateScreen(flow: shown.flow, machine: host.name.isEmpty ? host.address : host.name, close: close)
            }
        }
    }

    private func close() {
        shown?.update.stopWatching()
        shown = nil
    }
}
