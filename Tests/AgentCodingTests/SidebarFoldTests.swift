import Foundation
import Testing
@testable import bromure_ac

@MainActor
@Suite("Sidebar folds")
struct SidebarFoldTests {
    @Test("the machine sections open as the user left them, not as a command unfolded them")
    func kept() throws {
        let name = "sidebar-folds-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        func opened() -> SessionListModel { let m = SessionListModel(); m.restoreMachineFolds(d); return m }
        #expect(opened().nativeExpanded && !opened().machinesExpanded)
        opened().toggleNativeMachines(d)
        #expect(!opened().nativeExpanded && !opened().machinesExpanded)
        opened().machinesExpanded = true
        #expect(!opened().machinesExpanded)
        opened().toggleMachines(d)
        #expect(opened().machinesExpanded && !opened().nativeExpanded)
    }
}
