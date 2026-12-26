import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

/// Minimal app menu so ⌘-Q, ⌘-W, etc. work, plus a standard Edit menu so
/// Cut/Copy/Paste/Select-All function in text fields.
@MainActor
func makeMainMenu(delegate: ACAppDelegate) -> NSMenu {
    let main = NSMenu()
    let appMenuItem = NSMenuItem()
    main.addItem(appMenuItem)

    let appMenu = NSMenu()
    appMenuItem.submenu = appMenu

    // Prefer the bundle's display name (Info.plist CFBundleDisplayName /
    // CFBundleName) over `processName`, which returns the executable
    // file name ("bromure-ac") rather than the user-facing app name.
    let appName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
        ?? ProcessInfo.processInfo.processName
    let L = { (k: String) in NSLocalizedString(k, comment: "") }
    let aboutItem = NSMenuItem(title: String(format: L("About %@"), appName),
                               action: #selector(ACAppDelegate.showAboutPanelAction(_:)),
                               keyEquivalent: "")
    aboutItem.target = delegate
    appMenu.addItem(aboutItem)
    appMenu.addItem(NSMenuItem.separator())

    let prefsItem = NSMenuItem(title: L("Preferences…"),
                                action: #selector(ACAppDelegate.openPreferencesAction(_:)),
                                keyEquivalent: ",")
    prefsItem.target = delegate
    appMenu.addItem(prefsItem)

    let remoteItem = NSMenuItem(title: L("Remote Access…"),
                                action: #selector(ACAppDelegate.openRemoteAccessAction(_:)),
                                keyEquivalent: "")
    remoteItem.target = delegate
    appMenu.addItem(remoteItem)

    let rebuildItem = NSMenuItem(title: L("Rebuild Base Image…"),
                                 action: #selector(ACAppDelegate.rebuildBaseImageAction(_:)),
                                 keyEquivalent: "")
    rebuildItem.target = delegate
    appMenu.addItem(rebuildItem)

    let cliItem = NSMenuItem(title: L("Install Command-Line Tool…"),
                             action: #selector(ACAppDelegate.installCLIAction(_:)),
                             keyEquivalent: "")
    cliItem.target = delegate
    appMenu.addItem(cliItem)

    appMenu.addItem(NSMenuItem.separator())
    appMenu.addItem(withTitle: String(format: L("Hide %@"), appName),
                    action: #selector(NSApplication.hide(_:)),
                    keyEquivalent: "h")
    let hideOthers = NSMenuItem(title: L("Hide Others"),
                                action: #selector(NSApplication.hideOtherApplications(_:)),
                                keyEquivalent: "h")
    hideOthers.keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(hideOthers)
    appMenu.addItem(withTitle: L("Show All"),
                    action: #selector(NSApplication.unhideAllApplications(_:)),
                    keyEquivalent: "")
    appMenu.addItem(NSMenuItem.separator())
    // Not `NSApplication.terminate(_:)`: AppKit refuses that silently while a
    // window has a sheet attached (QH-2). quitAction confirms, dismisses the
    // sheets, and only then terminates.
    let quitItem = appMenu.addItem(withTitle: String(format: L("Quit %@"), appName),
                                   action: #selector(ACAppDelegate.quitAction(_:)),
                                   keyEquivalent: "q")
    quitItem.target = delegate

    // Workspaces menu — before Edit. Acts on the unified window's selected
    // workspace + active tab. (No File menu: starting things and closing the
    // window live here.)
    let wsMenuItem = NSMenuItem()
    main.addItem(wsMenuItem)
    let wsMenu = NSMenu(title: L("Workspaces"))
    wsMenuItem.submenu = wsMenu

    // Sessions first: the thing a user does most — start an agent — leads.
    let newSessionItem = NSMenuItem(title: L("New Session…"),
                                    action: #selector(ACAppDelegate.newSessionAction(_:)),
                                    keyEquivalent: "n")
    newSessionItem.target = delegate
    wsMenu.addItem(newSessionItem)
    let galleryItem = NSMenuItem(title: L("Mod Gallery…"), action: #selector(ACAppDelegate.showModGallery), keyEquivalent: "")
    galleryItem.target = delegate
    wsMenu.addItem(galleryItem)
    let sysops = NSMenuItem(title: L("Connect to Sysops…"),
                             action: #selector(ACAppDelegate.connectSysops(_:)), keyEquivalent: "")
    sysops.target = delegate
    wsMenu.addItem(sysops)
    // Rooms: sessions grouped, side by side, with their own Switchboard.
    let newRoomItem = NSMenuItem(title: L("New Room…"),
                                 action: #selector(ACAppDelegate.newRoomAction(_:)),
                                 keyEquivalent: "")
    newRoomItem.target = delegate
    wsMenu.addItem(newRoomItem)
    wsMenu.addItem(NSMenuItem.separator())

    let paletteItem = NSMenuItem(title: L("Go to…"),
                                 action: #selector(ACAppDelegate.commandPaletteAction(_:)),
                                 keyEquivalent: "k")
    paletteItem.target = delegate
    wsMenu.addItem(paletteItem)
    let nextRoomItem = NSMenuItem(title: L("Next Room"),
                                  action: #selector(ACAppDelegate.nextRoomAction(_:)),
                                  keyEquivalent: "r")
    nextRoomItem.keyEquivalentModifierMask = [.control, .command]
    nextRoomItem.target = delegate
    wsMenu.addItem(nextRoomItem)
    wsMenu.addItem(NSMenuItem.separator())

    let newWsItem = NSMenuItem(title: L("New Workspace…"),
                               action: #selector(ACAppDelegate.newWorkspaceAction(_:)),
                               keyEquivalent: "n")
    newWsItem.keyEquivalentModifierMask = [.command, .shift]
    newWsItem.target = delegate
    wsMenu.addItem(newWsItem)

    // Option-variant of the item above: same slot in the menu, revealed while
    // Option is held. This is what makes the option-click on the sidebar's "+"
    // discoverable rather than folklore.
    let newWsFromConfigs = NSMenuItem(
        title: L("New Workspace from My Configs…"),
        action: #selector(ACAppDelegate.newWorkspaceFromConfigsAction(_:)),
        keyEquivalent: "n")
    newWsFromConfigs.keyEquivalentModifierMask = [.command, .shift, .option]
    newWsFromConfigs.isAlternate = true
    newWsFromConfigs.target = delegate
    wsMenu.addItem(newWsFromConfigs)
    wsMenu.addItem(NSMenuItem.separator())
    let baseImageItem = NSMenuItem(title: L("Base Image…"),
                                   action: #selector(ACAppDelegate.baseImageDetailsAction(_:)),
                                   keyEquivalent: "")
    baseImageItem.target = delegate
    wsMenu.addItem(baseImageItem)
    let updateAgentsItem = NSMenuItem(title: L("Update Agents…"),
                                      action: #selector(ACAppDelegate.updateAgentsAction(_:)),
                                      keyEquivalent: "")
    updateAgentsItem.target = delegate
    wsMenu.addItem(updateAgentsItem)

    // Infrastructure: the shared machines next to the workspaces — a
    // Kubernetes cluster of node VMs, a container registry.
    let infraMenu = NSMenu(title: L("Infrastructure"))
    let newClusterItem = NSMenuItem(title: L("Create Kubernetes Cluster…"),
                                    action: #selector(ACAppDelegate.newKubeClusterAction(_:)),
                                    keyEquivalent: "")
    newClusterItem.target = delegate
    infraMenu.addItem(newClusterItem)
    let newRegistryItem = NSMenuItem(title: L("Create Registry…"),
                                     action: #selector(ACAppDelegate.newRegistryAction(_:)),
                                     keyEquivalent: "")
    newRegistryItem.target = delegate
    infraMenu.addItem(newRegistryItem)
    let connectorItem = NSMenuItem(title: L("Messaging Connector…"),
                                   action: #selector(ACAppDelegate.showConnectorAction(_:)),
                                   keyEquivalent: "")
    connectorItem.target = delegate
    infraMenu.addItem(connectorItem)
    let infraItem = NSMenuItem(title: L("Infrastructure"), action: nil, keyEquivalent: "")
    infraItem.submenu = infraMenu
    wsMenu.addItem(infraItem)

    // Fat client: mirror a remote bromure-ac (its grid, workspaces, tabs,
    // automations) 1:1 over SSH. A peer of "New Workspace…" — both bring a
    // source of workspaces into the app.
    let connectRemoteItem = NSMenuItem(title: L("Connect to Remote Bromure…"),
                                       action: #selector(ACAppDelegate.connectRemoteHostMenuAction(_:)),
                                       keyEquivalent: "k")
    connectRemoteItem.keyEquivalentModifierMask = [.command, .shift]
    connectRemoteItem.target = delegate
    wsMenu.addItem(connectRemoteItem)
    // Client only (ClientOnlyMode): back to the wizard to run agents here.
    // Hidden otherwise (refreshClientOnlyMenu).
    let setUpLocalItem = NSMenuItem(title: L("Set Up Agents on This Mac…"),
                                    action: #selector(ACAppDelegate.setUpLocalAgentsAction(_:)),
                                    keyEquivalent: "")
    setUpLocalItem.target = delegate
    setUpLocalItem.isHidden = !ClientOnlyMode.isOn
    wsMenu.addItem(setUpLocalItem)
    wsMenu.addItem(NSMenuItem.separator())

    let newTabItem = NSMenuItem(title: L("New tab"),
                                action: #selector(ACAppDelegate.newTabAction(_:)),
                                keyEquivalent: "t")   // ⌘T (matches the existing chord)
    newTabItem.target = delegate
    wsMenu.addItem(newTabItem)

    let addToGridItem = NSMenuItem(title: L("Add Terminal to Grid"),
                                   action: #selector(ACAppDelegate.addTerminalToGridAction(_:)),
                                   keyEquivalent: "d")   // ⌘D (matches the existing chord)
    addToGridItem.target = delegate
    wsMenu.addItem(addToGridItem)

    wsMenu.addItem(NSMenuItem.separator())

    // The two kanban boards — menu + shortcut peers of their (subtle)
    // sidebar buttons.
    let autoBoardItem = NSMenuItem(title: L("Automations"),
                                   action: #selector(ACAppDelegate.showAutomationBoardAction(_:)),
                                   keyEquivalent: "a")
    autoBoardItem.keyEquivalentModifierMask = [.command, .shift]
    autoBoardItem.target = delegate
    wsMenu.addItem(autoBoardItem)

    let taskBoardItem = NSMenuItem(title: L("Tasks"),
                                   action: #selector(ACAppDelegate.showTaskBoardAction(_:)),
                                   keyEquivalent: "t")
    taskBoardItem.keyEquivalentModifierMask = [.command, .shift]
    taskBoardItem.target = delegate
    wsMenu.addItem(taskBoardItem)
    // Jot a task into the backlog without leaving what you're doing —
    // ⇧⌥Space works from any app (a system-wide hot key; shown here).
    let quickTaskItem = NSMenuItem(title: L("Quick Task…"),
                                   action: #selector(ACAppDelegate.quickTaskAction(_:)),
                                   keyEquivalent: QuickTaskHotKey.keyEquivalent)
    quickTaskItem.keyEquivalentModifierMask = QuickTaskHotKey.modifiers
    quickTaskItem.target = delegate
    wsMenu.addItem(quickTaskItem)

    // The Linux machine behind the selected session: its terminal tab — and
    // from that terminal, the session again.
    let hoodItem = NSMenuItem(title: L("Terminal"),
                              action: #selector(ACAppDelegate.toggleLinuxAction(_:)),
                              keyEquivalent: "u")
    hoodItem.keyEquivalentModifierMask = [.command, .option]
    hoodItem.target = delegate
    wsMenu.addItem(hoodItem)

    let deleteWsItem = NSMenuItem(title: L("Delete"),
                                  action: #selector(ACAppDelegate.deleteWorkspaceAction(_:)),
                                  keyEquivalent: "")
    deleteWsItem.target = delegate
    wsMenu.addItem(deleteWsItem)

    wsMenu.addItem(NSMenuItem.separator())

    let newWtItem = NSMenuItem(title: L("New worktree"),
                               action: #selector(ACAppDelegate.newWorktreeAction(_:)),
                               keyEquivalent: "g")
    newWtItem.keyEquivalentModifierMask = [.command, .shift]
    newWtItem.target = delegate
    wsMenu.addItem(newWtItem)

    let mergeWtItem = NSMenuItem(title: L("Merge worktree"),
                                 action: #selector(ACAppDelegate.mergeWorktreeAction(_:)),
                                 keyEquivalent: "m")
    mergeWtItem.keyEquivalentModifierMask = [.command, .shift]
    mergeWtItem.target = delegate
    wsMenu.addItem(mergeWtItem)

    let historyItem = NSMenuItem(title: L("Turn Checkpoints…"),
                                 action: #selector(ACAppDelegate.showTurnHistory), keyEquivalent: "")
    historyItem.target = delegate
    wsMenu.addItem(historyItem)

    let attachTermItem = NSMenuItem(title: L("Attach terminal"),
                                    action: #selector(ACAppDelegate.attachTerminalAction(_:)),
                                    keyEquivalent: "")
    attachTermItem.target = delegate
    wsMenu.addItem(attachTermItem)

    let discardWtItem = NSMenuItem(title: L("Discard worktree"),
                                   action: #selector(ACAppDelegate.discardWorktreeAction(_:)),
                                   keyEquivalent: "")
    discardWtItem.target = delegate
    wsMenu.addItem(discardWtItem)

    wsMenu.addItem(NSMenuItem.separator())

    // Inspect a workspace's disk image (or any ext4 .img) without booting a VM,
    // via the userland ext4 reader/writer.
    let openExt4Item = NSMenuItem(title: L("Open ext4 file…"),
                                  action: #selector(ACAppDelegate.openExt4FileAction(_:)),
                                  keyEquivalent: "")
    openExt4Item.target = delegate
    wsMenu.addItem(openExt4Item)
    wsMenu.addItem(NSMenuItem.separator())
    wsMenu.addItem(withTitle: L("Close Window"),
                   action: #selector(NSWindow.performClose(_:)),
                   keyEquivalent: "w")

    // Edit menu — without these items, the responder chain has no
    // Cut/Copy/Paste/Select-All hooks and ⌘V silently fails inside
    // text fields (SecureField especially). Standard idioms; targets
    // are nil so they go to first responder.
    let editMenuItem = NSMenuItem()
    main.addItem(editMenuItem)
    let editMenu = NSMenu(title: L("Edit"))
    editMenuItem.submenu = editMenu
    editMenu.addItem(withTitle: L("Undo"),
                     action: Selector(("undo:")),
                     keyEquivalent: "z")
    let redoItem = NSMenuItem(title: L("Redo"),
                              action: Selector(("redo:")),
                              keyEquivalent: "z")
    redoItem.keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(redoItem)
    editMenu.addItem(NSMenuItem.separator())
    editMenu.addItem(withTitle: L("Cut"),
                     action: #selector(NSText.cut(_:)),
                     keyEquivalent: "x")
    editMenu.addItem(withTitle: L("Copy"),
                     action: #selector(NSText.copy(_:)),
                     keyEquivalent: "c")
    editMenu.addItem(withTitle: L("Paste"),
                     action: #selector(NSText.paste(_:)),
                     keyEquivalent: "v")
    editMenu.addItem(withTitle: L("Select All"),
                     action: #selector(NSText.selectAll(_:)),
                     keyEquivalent: "a")
    editMenu.addItem(NSMenuItem.separator())
    // The focused terminal's whole tmux history (a selection only reaches
    // the visible screen). Enabled only while a terminal has focus.
    let paneHistoryItem = NSMenuItem(title: L("Copy Pane History"),
                                     action: #selector(TerminalSurfaceView.copyPaneHistory(_:)),
                                     keyEquivalent: "")
    editMenu.addItem(paneHistoryItem)

    // View menu — the panes of the session window. Its sendEvent already
    // handles these chords; the menu makes them discoverable (and clickable).
    // nil targets: the first responder chain reaches the key window.
    let viewMenuItem = NSMenuItem()
    main.addItem(viewMenuItem)
    let viewMenu = NSMenu(title: L("View"))
    viewMenuItem.submenu = viewMenu
    let sidebarItem = NSMenuItem(title: L("Toggle Sidebar"),
                                 action: #selector(UnifiedSessionWindow.toggleSidebar(_:)),
                                 keyEquivalent: "s")
    sidebarItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(sidebarItem)
    let filesItem = NSMenuItem(title: L("Toggle Files Pane"),
                               action: #selector(UnifiedSessionWindow.toggleFilePane(_:)),
                               keyEquivalent: "e")
    filesItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(filesItem)
    let browserItem = NSMenuItem(title: L("Toggle Browser Pane"),
                                 action: #selector(UnifiedSessionWindow.toggleBrowserPane(_:)),
                                 keyEquivalent: "b")
    browserItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(browserItem)
    let networkItem = NSMenuItem(title: L("Toggle Sandbox Drawer"),
                                 action: #selector(UnifiedSessionWindow.togglePolicyDrawer(_:)),
                                 keyEquivalent: "n")
    networkItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(networkItem)
    let keysItem = NSMenuItem(title: L("Show Keys"),
                              action: #selector(UnifiedSessionWindow.toggleKeysPanel(_:)),
                              keyEquivalent: "k")
    keysItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(keysItem)
    viewMenu.addItem(NSMenuItem.separator())
    let fullScreenItem = NSMenuItem(title: L("Enter Full Screen"),
                                    action: #selector(NSWindow.toggleFullScreen(_:)),
                                    keyEquivalent: "f")
    fullScreenItem.keyEquivalentModifierMask = [.command, .control]
    viewMenu.addItem(fullScreenItem)

    let windowMenuItem = NSMenuItem()
    main.addItem(windowMenuItem)
    let windowMenu = NSMenu(title: L("Window"))
    windowMenuItem.submenu = windowMenu
    windowMenu.addItem(withTitle: L("Minimize"),
                       action: #selector(NSWindow.performMiniaturize(_:)),
                       keyEquivalent: "m")
    windowMenu.addItem(withTitle: L("Zoom"),
                       action: #selector(NSWindow.performZoom(_:)),
                       keyEquivalent: "")
    windowMenu.addItem(NSMenuItem.separator())
    let pickerItem = NSMenuItem(title: L("Workspace Manager"),
                                action: #selector(ACAppDelegate.openProfileManagerAction(_:)),
                                keyEquivalent: "0")
    pickerItem.target = delegate
    windowMenu.addItem(pickerItem)
    let inspectorItem = NSMenuItem(title: L("Trace Inspector…"),
                                   action: #selector(ACAppDelegate.openTraceInspectorAction(_:)),
                                   keyEquivalent: "i")
    inspectorItem.keyEquivalentModifierMask = [.command, .shift]
    inspectorItem.target = delegate
    windowMenu.addItem(inspectorItem)

    let metricsItem = NSMenuItem(title: L("Inference Metrics…"),
                                 action: #selector(ACAppDelegate.openInferenceMetricsAction(_:)),
                                 keyEquivalent: "")
    metricsItem.target = delegate
    windowMenu.addItem(metricsItem)

    let approvalsItem = NSMenuItem(title: L("Credential Approvals…"),
                                   action: #selector(ACAppDelegate.openCredentialApprovalsAction(_:)),
                                   keyEquivalent: "")
    approvalsItem.target = delegate
    windowMenu.addItem(approvalsItem)

    let securityTimelineItem = NSMenuItem(title: L("Security…"),
                                          action: #selector(ACAppDelegate.openSecurityTimelineAction(_:)),
                                          keyEquivalent: "")
    securityTimelineItem.target = delegate
    windowMenu.addItem(securityTimelineItem)

    let inferenceLogItem = NSMenuItem(title: L("Inference Engine Log…"),
                                      action: #selector(ACAppDelegate.openInferenceLogAction(_:)),
                                      keyEquivalent: "")
    inferenceLogItem.target = delegate
    windowMenu.addItem(inferenceLogItem)
    // The bromure.io Enrollment item is added to the *app* menu (next
    // to Check for Updates…) rather than here — see
    // `ACAppDelegate.installEnrollmentMenuItem(into:)`, called from
    // applicationDidFinishLaunching once the updater item exists.

    // Hand the menu to NSApp so AppKit auto-appends entries for every
    // titled, non-excluded window. Session windows already get
    // meaningful titles (claude / codex / vim / bash / etc.) so they
    // appear here as the user opens them — Picker / Trace Inspector /
    // session windows all routable from one place.
    NSApp.windowsMenu = windowMenu

    // Help menu — macOS adds the menu-search field to it automatically.
    let helpMenuItem = NSMenuItem()
    main.addItem(helpMenuItem)
    let helpMenu = NSMenu(title: L("Help"))
    helpMenuItem.submenu = helpMenu
    let manualItem = NSMenuItem(title: String(format: L("%@ Manual"), appName),
                                action: #selector(ACAppDelegate.openManualAction(_:)),
                                keyEquivalent: "?")
    manualItem.target = delegate
    helpMenu.addItem(manualItem)
    NSApp.helpMenu = helpMenu
    return main
}
