#!/usr/bin/env python3
"""Sync the iOS fat-client source farm.

The iOS target (ios/BromureRemote) compiles a SUBSET of Sources/AgentCoding
plus its own iOS-only files. Rather than fork those shared files, we symlink
them into ios/BromureRemote/Sources/BromureRemote/_shared/ so the SwiftPM
target (and the generated Xcode project) build the exact same sources the
macOS app does. Run this after adding/removing a shared file.

    python3 scripts/gen-ios-sources.py
"""
import os
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(REPO, "Sources", "AgentCoding")
DST = os.path.join(REPO, "ios", "BromureRemote", "Sources", "BromureRemote", "_shared")

# The fat-client subset: transport, models, stores, and the platform-guarded
# shared SwiftUI views. Terminal/ is Ghostty (macOS) EXCEPT GridLayoutStore.
# BromureAC.swift, AutomationServer.swift, SessionPane, the *Window NSWindow
# hosts, SessionDisk, UbuntuSandboxVM, browser/VM/MITM engine files, and the
# Ghostty terminal surfaces are macOS-only and deliberately excluded.
SHARED = [
    # Transport + protocol
    "FatClient.swift",
    "FatClientTypes.swift",
    "BulkLanePriority.swift",  # the chat on screen reads before background ones (bulk lane)
    "FatClientLinkHealth.swift",  # adaptive timeouts + reconnect hysteresis + link simulation
    "FatClientSSHDial.swift",
    "FatClientNIOSSH.swift",
    "FatClientFleet.swift",
    "FatClientPAC.swift",
    "ControlClient.swift",
    "StatePatch.swift",
    "RequestLedger.swift",
    # Models + stores (the mirror reconciles /state into these)
    "SessionModels.swift",
    "KubeCluster.swift",        # Kubernetes cluster records/status + mirror store
    "Profile.swift",
    "HermesHook.swift",          # Hermes's status hook script + transcript mirror the .bashrc installs
    "MuseCode.swift",            # Muse Code's hosts, key variable and models
    "MuseHook.swift",            # Muse Code's status hook + transcript mirror, as HermesHook
    "AgentConfigScan.swift",     # the config-import scan Profile.swift's Hermes import calls
    "Mitm/SubscriptionFakeMint.swift",   # the stand-in tokens Profile.swift stages
    "CodingTasks.swift",
    "TaskCheck.swift",          # a task's check (CodingTasks)
    "TaskBudget.swift",         # a task's budget (CodingTasks)
    "TaskSize.swift",           # and its size
    "TaskRoute.swift",          # or a model of another source
    "TaskLead.swift",           # and who plans it
    "ModelUsage.swift",         # its tokens
    "ModelPrices.swift",        # and dollars
    "CodingTaskCommands.swift", # the guest commands both engines build (relaunch, transcript chunk, clone, branch names)
    "AgentScreen.swift",        # agent-screen shapes + per-agent wording (CodingTasks uses its menu regex)
    "ScheduledAutomations.swift",
    # Policy / token / routing types Profile.swift and the mirror reference.
    "Mitm/TraceRecord.swift",
    "Mitm/PromptInjectionPolicy.swift",
    "Mitm/PIIPolicy.swift",
    "Mitm/SquelchPolicy.swift",
    "Mitm/SupplyChainPolicy.swift",
    "Mitm/GuardrailsPolicy.swift",
    "Mitm/AWSHosts.swift",          # the AWS host test GuardrailsPolicy shares with the resigner
    "Mitm/MintedCredential.swift",  # the record Profile.swift stores (the mint engine stays mac-only)
    "Mitm/SecretsVault.swift",
    "Mitm/SessionTokenPlan.swift",
    "Mitm/DBWire/WireDatabaseRoute.swift",  # the route SessionTokenPlan builds (the proxy stays mac-only)
    "SubscriptionTokenSwapState.swift",
    "Mitm/ConsentCredentialID.swift",
    "FatForward.swift",
    "FDGuard.swift",  # env-gated fd auditor; kernel guard is macOS-only, no-op on iOS
    "Terminal/GridLayoutStore.swift",
    "Terminal/TerminalImagePaste.swift",  # pure upload core (AppKit parts #if'd out)
    # Controller + connect flow (models; iOS provides the views)
    "FatClientController.swift",
    "GuestURLGate.swift",  # the guest-URL host gate (FatClientController opens a published sign-in URL)
    "FatClientConnect.swift",
    "AgentSessions.swift",      # session model/store (sessions home)
    "AgentLabels.swift",        # which agent a tab label names (BromureIcons forwards)
    "UntrustedNumbers.swift",   # numbers from a guest or a log, kept from trapping
    "HostFolders.swift",        # a server's folders, to share one with a workspace
    "HostFolderPicker.swift",
    "AgentUpdateModel.swift",   # a server's agent update, followed from here
    "AgentUpdateView.swift",    # its rows (the Mac's window is #if'd)
    "EncodedRowMemo.swift",     # unchanged list rows, encoded once (KubeCluster keeps one)
    "StoreFile.swift",          # reading/setting aside the JSON stores (sessions, automations)
    "PlatformCompat.swift",     # threadAutoreleasepool, tcpSocket, cloneFile (Profile uses cloneFile)
    "AgentSessionViews.swift",  # shared row/section views (sessions home)
    # The decisions inbox: model, view, the mirror as its source, and the
    # screen reading + guarded tmux answers it shares with the Switchboard
    "DecisionInbox.swift",
    "DecisionInboxView.swift",
    "DecisionGroups.swift",
    "DecisionGroupViews.swift",
    "DecisionInboxPreview.swift",  # the demo fixture (BROMURE_DEBUG_INBOX_DEMO)
    "DecisionInbox+Remote.swift",
    "SessionScreenOps.swift",
    "SessionChatModels.swift",  # ComposerDrafts: the shared composer drafts SessionStageViews keeps
    "TerminalScreens.swift",    # TerminalScan: what's on an agent's screen (a dialog, an error)
    "SubscriptionNotifications.swift",  # bromureSubscriptionStoresChanged (the profile editor observes it)
    "InstructionPresets.swift",  # session-instructions presets + editor (fat-client mirror)
    "InstructionPresetStore.swift",  # the presets and their store (the editor is InstructionPresets.swift)
    "AgentDelegation.swift",    # delegation records + store + notice text (the engine/MCP stay macOS-only)
    "SquelchViews.swift",       # Squelch header popover (numbers from the host)
    "SessionStageViews.swift",  # header / launch / rest / new-session screens (AppKit bits #if'd)
    "ConsolePresence.swift",  # console-seat arbitration; AppKit monitor #if'd out, iOS reports always-active
    # Workspace editor (ProfileEditorView) + its data-only helpers. The panes
    # that manage host-machine state (Local Models, Automation, browser image,
    # subnet) are #if os(macOS) inside the view; everything else is the same
    # editor macOS shows for a remote profile.
    "ProfileViews.swift",
    "EnvFileImport.swift",
    "ClaudeAutoMode.swift",           # autoMode.environment entries Profile.swift writes (pure Foundation)
    "Inference/ModelCatalog.swift",   # CatalogModel type (pure data)
    "Inference/ModelSettings.swift",  # provider/credential/Bedrock types the token plan routes on (pure data)
    "Mitm/OnePasswordCLI.swift",      # reference(in:) parsing; read() is mac-only
    # Shared, platform-guarded SwiftUI views + support
    "PlatformShims.swift",
    "SharedStatusViews.swift",
    "Icons.swift",
    "BACDebug.swift",
    "TerminalAppDefaults.swift",
    "FileExplorer.swift",
    "ChunkedDownload.swift",  # the pipelined file reads FileExplorer and DisplayCards share
    "FolderUpload.swift",
    "UploadQueue.swift",         # two uploads at a time, with their progress
    "ClaudeShip.swift",  # /ship & /steward model, used by shared Profile/AgentSessions (IOKit guarded)  # write(): atomic temp + rename upload (tar half is macOS-only)
    "FileExplorerViews.swift",
    "AutomationKanbanView.swift",
    "AutomationBoard.swift",
    "CodingKanbanView.swift",
    "LegendFlow.swift",
    "ScheduledAutomationViews.swift",
    "AutomationRunWindow.swift",
    "AutomationRunArchive.swift",
    "AgentTranscripts.swift",   # transcript models + parsers (the views are in ClaudeTranscriptView)
    "ClaudeTranscriptView.swift",
    "TranscriptFeed.swift",      # the iOS readers' bounded incremental transcript feed
    "Subagents.swift",           # the agents an agent started: the reader and its model
    "SubagentsPanel.swift",      # …and the panel that shows them
    "Teleport.swift",            # a session's branch to another workspace: what the host says of it
    "TeleportCrossing.swift",    # …and one on its way to another server
    "TeleportView.swift",        # …and its window
    "SessionKeys.swift",         # the keys panel: its model and what a paste holds (the work is the host's)
    "SessionKeysView.swift",
    "TailFollowRule.swift",      # when an iOS chat lets go of its end, and takes it up again
    "TranscriptActivity.swift",
    "ActivitySummary.swift",    # what a run of activity amounts to (TranscriptActivity's model)
    "DisplayRequest.swift",     # a display-MCP call, parsed (DisplayCards' model)
    "TranscriptSync.swift",     # conversation reads: only what the client hasn't got
    "GuestExecError.swift",     # guestExec's errors (ACAppDelegate keeps a typealias)
    "MermaidFence.swift",
    "ClaudeDashboardImport.swift",
    "DisplayCards.swift",  # display-MCP cards (show_media / show_chart); vega bundled via gen-ios-project.py  # ```mermaid fences; web view is #if AppKit/UIKit, iOS has no bundle → code-fence fallback
    "ModCharts.swift",        # a Mod's charts, figures and colours
    "DashboardLayout.swift",  # how a Mod's parts are laid out
    "PushCrypto.swift",  # HPKE seal/open — shared by the Mac sender + iOS NSE
    "ConversationView.swift",
    "Conversation.swift",
    "VMDashboard.swift",
    "DockerDashboard.swift",
    "KubeDashboard.swift",      # cluster dashboard + creation sheet (AppKit-only styles #if'd)
    "TaskReviewData.swift",     # review data, summary and build litter (the window is TaskReviewWindow)
    "TaskReviewWindow.swift",
    "RepoGitPrograms.swift",    # the git TaskLitter runs switches the repository's programs off
    "BranchMergeCommands.swift",  # isSafeBranchName: a task's landing target (CodingTasks)
    "TaskTranscriptWindow.swift",
    "TaskTranscriptArchive.swift",
    # P2P client transport (reach a NAT'd server) — all Darwin/URLSession/Crypto
    "P2P/ControlPlaneClient.swift",
    "P2P/DeviceChannel.swift",
    "P2P/DeviceIdentity.swift",
    "P2P/P2PBroker.swift",
    "P2P/WSRelay.swift",
    "P2P/WSRelayLink+URLSession.swift",
    "P2P/P2PCandidate.swift",
    "P2P/P2PEnroll.swift",
    "P2P/P2PEnrollmentCoordinator.swift",
    "P2P/P2PIdentity.swift",
    "P2P/P2PSignaling.swift",
    "P2P/P2PTransport.swift",
    "P2P/PortMap.swift",
    "P2P/STUN.swift",
    "P2P/TurnRelayTransport.swift",
    "P2P/TurnTCP.swift",
    "P2P/TurnTLS.swift",
    "P2P/RelayARQ.swift",   # reliable-stream ARQ over datagrams (UDP relay)
    "P2P/TurnUDP.swift",    # UDP TURN client/listener/dialer + P2PDial + flag
]


def main():
    if os.path.isdir(DST):
        for name in os.listdir(DST):
            p = os.path.join(DST, name)
            if os.path.islink(p) or os.path.isfile(p):
                os.remove(p)
    else:
        os.makedirs(DST)

    missing = []
    for rel in SHARED:
        src = os.path.join(SRC, rel)
        if not os.path.exists(src):
            missing.append(rel)
            continue
        # Flatten subdir names so every symlink is a sibling (SwiftPM globs the
        # target dir recursively, but a flat farm keeps the listing legible).
        link = os.path.join(DST, rel.replace("/", "__"))
        rel_target = os.path.relpath(src, DST)
        os.symlink(rel_target, link)

    if missing:
        print("MISSING shared files:", ", ".join(missing), file=sys.stderr)
        return 1
    print(f"linked {len(SHARED)} shared files into {os.path.relpath(DST, REPO)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
