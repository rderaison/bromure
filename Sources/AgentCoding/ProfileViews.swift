import Foundation
import SwiftUI
#if os(macOS)
import AppKit
import SandboxEngine
@preconcurrency import Virtualization
#else
import UIKit
#endif

// MARK: - SwiftUI helpers

extension ProfileColor {
    var swiftUIColor: Color {
        switch self {
        case .blue: .blue
        case .red: .red
        case .green: .green
        case .orange: .orange
        case .purple: .purple
        case .pink: .pink
        case .teal: .teal
        case .gray: .gray
        }
    }
}

extension Profile.Tool {
    var sfSymbol: String {
        switch self {
        case .claude: "sparkles"
        case .codex:  "terminal.fill"
        case .grok:   "bolt.fill"
        case .kimi:   "moon.stars.fill"
        case .omp:    "option"   // ⌥ — Oh My Pi's brand mark
        case .hermes: "paperplane"   // the messenger
        case .muse:   "sparkle"      // Muse Spark
        }
    }
}

/// A small colored gradient square with an SF symbol — the same idiom
/// the browser's settings sidebar uses to identify sections.
private struct GradientIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 5))
    }
}

// MARK: - Editor (create + edit, single form)

// MARK: - Editor categories

/// AppleScript bridge: posted by `BromureACSelectEditorCategoryCommand`
/// to switch the open editor's sidebar selection. The view subscribes
/// to this in `body` and updates its @State accordingly. Object is the
/// raw value of `EditorCategory` (so the command doesn't need to know
/// about the Swift type).
public extension Notification.Name {
    static let bromureACSelectEditorCategory =
        Notification.Name("io.bromure.ac.selectEditorCategory")
    /// Debug/screenshot hook: present a Credentials-pane sheet (object is a
    /// spec string: "picker", "editor:<type>", or "envimport").
    static let bromureACPresentCredentialSheet =
        Notification.Name("io.bromure.ac.presentCredentialSheet")
}

/// Another workspace, as the editor lists it (the reach policy picks
/// among these).
struct WorkspaceRef: Identifiable, Hashable {
    let id: UUID
    let name: String
}

enum EditorCategory: String, CaseIterable, Identifiable {
    case general     = "General"
    case localModels = "Models"
    case fusion      = "Fusion"
    case squelch     = "Squelch"
    case folders     = "Folders"
    case credentials = "Credentials"
    case environment = "Environment"
    case mcp         = "MCP"
    case tracing     = "Tracing"
    case guardrails       = "Guardrails"
    case firewall         = "Sandbox Policy"
    case supplyChain      = "Supply Chain"
    case promptInjection  = "Prompt Injection"
    case pii              = "PII Protection"
    case appearance  = "Appearance"
    case browser     = "Browser"
    case resources   = "Resources"
    /// Agents run directly on this Mac, no VM (LocalMachine.swift).
    /// Preferences on this Mac only, like Automation.
    case thisMac     = "This Mac"
    /// App-wide automation toggles. Only shown when the editor is opened
    /// from "Bromure → Preferences" (i.e., `storageContext == nil`); the
    /// settings here are not per-profile.
    case automation  = "Automation"
    /// The bromure.io account's cloud plan; Preferences on this Mac only, and
    /// only where there is something to pay for.
    case billing     = "Billing"

    var id: String { rawValue }

    /// The sidebar's sections.
    enum Group: String, CaseIterable {
        case workspace = "Workspace", models = "Models", machine = "Machine", security = "Security", app = "App"
    }

    var group: Group {
        switch self {
        case .general, .appearance: return .workspace
        case .localModels, .fusion, .squelch: return .models
        case .folders, .environment, .resources, .browser, .mcp: return .machine
        case .credentials, .guardrails, .firewall, .supplyChain, .promptInjection, .pii, .tracing: return .security
        case .thisMac, .automation, .billing: return .app
        }
    }

    /// What else the sidebar search finds it by.
    var keywords: String {
        switch self {
        case .general:         return "name color close login notes defaults task approved merge pull request kimi approvals never ask auto yolo sensitive reach delegation nickname"
        case .localModels:     return "llm provider api key anthropic openai bedrock openrouter ollama vllm local subscription"
        case .fusion:          return "mount mac folders fusion"
        case .squelch:         return "tokens noise output trim filter compress savings context cost test logs"
        case .folders:         return "shared folder mount directory"
        case .credentials:     return "keys tokens secrets ssh aws github password vault 1password"
        case .environment:     return "env variables dotenv shell description auto mode safety servers staging production trusted"
        case .mcp:             return "tools servers mcp"
        case .tracing:         return "trace http log requests"
        case .guardrails:      return "credentials approval write policy kubernetes aws docker github destructive exfiltration"
        case .firewall:        return "firewall sandbox openshell kernel sentry landlock egress outbound network connections block allow deny host port web methods interception proxy"
        case .supplyChain:     return "npm pypi packages age socket osv install scripts depi"
        case .promptInjection: return "injection detector scan classifier"
        case .pii:             return "privacy personal data names email phone gdpr redact anonymize pseudonymize"
        case .appearance:      return "theme terminal font opacity dark"
        case .browser:         return "chrome chromium web browser"
        case .resources:       return "cpu memory ram disk"
        case .thisMac:         return "native local mac sandbox no vm sidecar agents install claude codex kimi grok omp unsandboxed"
        case .automation:      return "automation api control remote"
        case .billing:         return "plan subscription payment invoice cloud hours price cancel trial"
        }
    }

    var symbol: String {
        switch self {
        case .general:     "person.text.rectangle.fill"
        case .localModels: "sparkles"
        case .fusion:      "bolt.fill"
        case .squelch:     "line.3.horizontal.decrease.circle.fill"
        case .folders:     "folder.fill"
        case .credentials: "key.fill"
        case .environment: "terminal.fill"
        case .mcp:         "network"
        case .tracing:     "doc.text.magnifyingglass"
        case .guardrails:       "exclamationmark.shield.fill"
        case .firewall:         "flame.fill"
        case .supplyChain:      "shippingbox.fill"
        case .promptInjection:  "exclamationmark.triangle.fill"
        case .pii:              "person.crop.circle.badge.checkmark"
        case .appearance:  "paintpalette.fill"
        case .browser:     "globe"
        case .resources:   "memorychip.fill"
        case .thisMac:     "desktopcomputer"
        case .automation:  "antenna.radiowaves.left.and.right"
        case .billing:     "creditcard.fill"
        }
    }

    var color: Color {
        switch self {
        case .general:     .indigo
        case .localModels: .purple
        case .fusion:      .yellow
        case .squelch:     .mint
        case .folders:     .orange
        case .credentials: .green
        case .environment: .teal
        case .mcp:         .blue
        case .tracing:     .red
        case .guardrails:       .orange
        case .firewall:         .red
        case .supplyChain:      .yellow
        case .promptInjection:  .red
        case .pii:              .purple
        case .appearance:  .pink
        case .browser:     .blue
        case .resources:   .gray
        case .thisMac:     .orange
        case .automation:  .cyan
        case .billing:     .green
        }
    }
}

/// Storage paths + state the editor needs to render the layered
/// "Storage" section in the Resources pane. Everything here is
/// optional because a brand-new profile has no on-disk artefacts yet —
/// the editor renders placeholder layers in that case.
struct ProfileStorageContext {
    /// `base.img` — shared across all profiles, immutable at runtime.
    var baseImageURL: URL
    /// Current base-image version stamp ("28"). nil if base hasn't been
    /// built yet (shouldn't happen here — editor only opens post-init —
    /// but defensive).
    var baseImageVersion: String?
    /// Build date of the base image (mtime of the version-stamp file).
    var baseImageBuildDate: Date?
    /// Per-profile system disk; nil for new profiles (created lazily on
    /// first launch).
    var profileDiskURL: URL?
    /// Per-profile home dir; nil for new profiles.
    var profileHomeURL: URL?
    /// Per-profile home *image* (ext4 model); nil for virtiofs-model and
    /// new profiles. When set, the home row sizes/labels against the
    /// image instead of walking the directory.
    var profileHomeImageURL: URL?
    /// Where an ext4 home's image lives, whether or not it exists yet: the
    /// size field stats it on every draw, so an image a boot created after
    /// the editor opened is its floor even before a remeasure arrives.
    var homeImageFile: URL? = nil
    /// True if the profile's VM is currently open in a session window —
    /// reset actions are unsafe in that state.
    var isRunning: Bool
    /// Wired to ACAppDelegate.resetProfile / resetHomeProfile. Both
    /// handle their own confirmation alerts.
    var onResetDisk: () -> Void
    var onResetHome: () -> Void
    /// Non-nil only for saved legacy (virtiofs-home) profiles: re-arms the
    /// home-storage upgrade offer for the next launch.
    var onUpgradeHome: (() -> Void)?
    /// Non-nil only for saved ext4-home profiles: roll the home back to one
    /// of its per-boot checkpoints (ACAppDelegate.restoreHomeStorage — owns
    /// its own picker + confirmation).
    var onRestoreHome: (() -> Void)?
    /// A fat client's view of a REMOTE workspace: sizes measured on the
    /// server (the URLs above are only placeholders there), and the erase /
    /// reset / restore actions left to the server Mac.
    var remoteSizes: StorageSizes? = nil
    /// A REMOTE workspace's server: the size a home it makes now gets (no
    /// image yet, or erased) — its free space and setting, not this Mac's.
    /// nil here (measured locally) or from a server too old to say.
    var defaultHomeGB: Int? = nil
    /// The same context measured again now. Everything above is a snapshot
    /// taken when the editor opened, and the editor stays open across a
    /// boot that creates the home image or an erase that deletes it: the
    /// home-size floor read "no image yet" from it and let a size below
    /// the image be saved (Finding CWE-670, "Home size stays shrinkable
    /// after the image exists"). nil: nothing to re-read.
    var remeasure: (@MainActor () async -> ProfileStorageContext?)? = nil

    static func empty(baseImageURL: URL) -> ProfileStorageContext {
        ProfileStorageContext(
            baseImageURL: baseImageURL,
            baseImageVersion: nil,
            baseImageBuildDate: nil,
            profileDiskURL: nil,
            profileHomeURL: nil,
            profileHomeImageURL: nil,
            isRunning: false,
            onResetDisk: {},
            onResetHome: {},
            onUpgradeHome: nil,
            onRestoreHome: nil
        )
    }
}

/// What each storage layer costs on the Mac that holds it.
struct StorageSizes: Sendable {
    var base: Int64 = 0
    var disk: Int64 = 0
    var home: Int64 = 0
    var homeMTime: Date?
    /// The ext4 home image's guest-visible size (0: no image).
    var homeCapacity: Int64 = 0

    /// Off the main thread: a virtiofs home is a directory walk.
    nonisolated static func measure(base: URL, disk: URL?, home: URL?, homeImage: URL?) -> StorageSizes {
        let b = (try? base.resourceValues(forKeys: [.fileAllocatedSizeKey]))
            .flatMap { $0.fileAllocatedSize }
            .map(Int64.init) ?? 0
        let d = disk.map { allocatedBytes(at: $0) } ?? 0
        // ext4 home: the image's allocated (sparse-aware) size — O(1),
        // and it's the real cost on the Mac. virtiofs home: the walk.
        let h = homeImage.map { allocatedBytes(at: $0) }
            ?? home.map { directoryBytes(at: $0) } ?? 0
        let mtime = (homeImage ?? home).flatMap { url -> Date? in
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            return attrs[.modificationDate] as? Date
        }
        let cap = homeImage.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
            .flatMap { ($0[.size] as? NSNumber)?.int64Value } ?? 0
        return StorageSizes(base: b, disk: d, home: h, homeMTime: mtime, homeCapacity: cap)
    }

    nonisolated static func allocatedBytes(at url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let v = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        if let n = v?.totalFileAllocatedSize { return Int64(n) }
        if let n = v?.fileAllocatedSize { return Int64(n) }
        return 0
    }

    nonisolated static func directoryBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        guard let it = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: nil) else {
            return 0
        }
        var total: Int64 = 0
        for case let u as URL in it {
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isRegularFile == true {
                if let n = v?.totalFileAllocatedSize { total &+= Int64(n) }
                else if let n = v?.fileAllocatedSize { total &+= Int64(n) }
            }
        }
        return total
    }
}

// MARK: - Env-file import model + review sheet

struct EnvImportState: Identifiable {
    let id = UUID()
    var fileName: String
    var recognized: [EnvRecognizedRow]
    var unrecognized: [EnvUnrecognizedRow]
    var importCount: Int {
        recognized.filter { $0.include }.count + unrecognized.filter { $0.include }.count
    }
    static let blank = EnvImportState(fileName: "", recognized: [], unrecognized: [])
}
struct EnvRecognizedRow: Identifiable {
    let id = UUID()
    let slot: EnvFileImport.Slot
    let name: String
    let value: String
    var include: Bool
    var note: String
    var gitUsername: String = ""
    var needsGitUsername: Bool { if case .gitToken = slot { return true } ; return false }
}
struct EnvUnrecognizedRow: Identifiable {
    let id = UUID()
    let name: String
    let value: String
    var include: Bool = true
    var hostsText: String = ""
}

/// The env-import review sheet, bound to the live `EnvImportState`. A separate
/// view (rather than an inline sheet closure) so its bindings always resolve to
/// the current state — an inline closure reading the parent's optional @State
/// captures a stale value and renders empty.
struct EnvImportReviewView: View {
    @Binding var state: EnvImportState
    var onCancel: () -> Void
    var onImport: () -> Void

    private static func masked(_ v: String) -> String {
        if v.count <= 8 { return String(repeating: "•", count: max(v.count, 1)) }
        return v.prefix(4) + "…" + v.suffix(4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "square.and.arrow.down").foregroundStyle(.tint)
                Text("Import from \(state.fileName)").font(.headline)
                Spacer()
                Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !state.recognized.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("RECOGNIZED").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach($state.recognized) { $row in recognizedRow($row) }
                        }
                    }
                    if !state.unrecognized.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("UNRECOGNIZED").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Text("Import these as generic tokens. Set the host(s) each one authenticates to so the fake is only swapped for the real value on those hosts. Leave blank to allow any host.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            ForEach($state.unrecognized) { $row in unrecognizedRow($row) }
                        }
                    }
                }
                .padding()
            }
            Divider()
            HStack {
                Spacer()
                Button("Import \(state.importCount) credential\(state.importCount == 1 ? "" : "s")") {
                    onImport()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.importCount == 0)
            }
            .padding()
        }
        .frame(width: 580, height: 560)
    }

    @ViewBuilder
    private func recognizedRow(_ row: Binding<EnvRecognizedRow>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle("", isOn: row.include).labelsHidden()
                VStack(alignment: .leading, spacing: 1) {
                    Text(EnvFileImport.displayName(for: row.wrappedValue.slot))
                        .font(.subheadline.weight(.medium))
                    Text("\(row.wrappedValue.name) = \(Self.masked(row.wrappedValue.value))")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    if !row.wrappedValue.note.isEmpty {
                        Text(row.wrappedValue.note).font(.caption2).foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            if row.wrappedValue.needsGitUsername {
                HStack(spacing: 6) {
                    Text("Git username").font(.caption).foregroundStyle(.secondary)
                    TextField("", text: row.gitUsername, prompt: Text("you"))
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                }
                .padding(.leading, 26)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func unrecognizedRow(_ row: Binding<EnvUnrecognizedRow>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle("", isOn: row.include).labelsHidden()
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.wrappedValue.name).font(.subheadline.weight(.medium).monospaced())
                    Text(Self.masked(row.wrappedValue.value)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                Text("Host(s)").font(.caption).foregroundStyle(.secondary)
                TextField("", text: row.hostsText,
                          prompt: Text("api.example.com, example.dev  (blank = any host)"))
                    .textFieldStyle(.roundedBorder)
            }
            .padding(.leading, 26)
        }
        .padding(.vertical, 4)
    }
}

/// What the editor's Models pane edits.
enum ModelsPaneMode {
    /// Preferences on this Mac: the global `ModelSettingsStore`, saved live.
    case globalStore
    /// Preferences for a REMOTE host: its global settings as fetched (keys
    /// redacted), edited as a draft and handed to `onSaveGlobalModels` on Save.
    case remoteGlobal(ModelSettings)
    /// A workspace editor: the workspace's override of `global` (this Mac's
    /// store, or the remote's settings for a fat-client editor).
    case workspace(global: ModelSettings)
}

struct ProfileEditorView: View {
    #if os(macOS)
    /// Content sizes of the windows hosting the editor (Preferences, the
    /// workspace editor): opened at `idealWindowSize`, resizable down to
    /// `minWindowSize`.
    static let minWindowSize = CGSize(width: 780, height: 600)
    static let idealWindowSize = CGSize(width: 880, height: 840)
    #endif
    @State private var draft: Profile
    /// Asks, as /ship goes back on in a workspace an earlier build switched
    /// off, whether to remove the "off" entries that build left in Claude
    /// Code's settings (Profile.claudeShipLegacyOff).
    @State private var askShipReclaim = false
    /// The saved home size, so picking the current size back leaves the
    /// profile unchanged (no restart prompt for a no-op).
    private var savedHomeImageGB: Int?
    /// `.remoteGlobal`: the remote's global model settings being edited.
    @State private var remoteGlobalDraft: ModelSettings = ModelSettings()
    /// Terminal bg/text as live `Color`s the ColorPicker binds to directly.
    /// Binding a ColorPicker to an inline `Binding(get:{Color(hex:…)},set:…)`
    /// round-trips through a freshly-built Color every render, and the picker
    /// never commits the pick — so colours silently stayed at the seeded
    /// default. A stable @State source + write-back on change fixes it.
    @State private var bgColor: Color
    @State private var fgColor: Color
    @State private var selectedCategory: EditorCategory = .general
    /// Bumped when an erase or reset in Resources changed the disks.
    @State private var storageRevision = 0
    /// `storageContext` measured again since the editor opened (after an
    /// erase, a boot, a stop); nil until then.
    @State private var liveStorage: ProfileStorageContext?
    /// Bumped when `liveStorage` arrives, so the storage stack re-measures it.
    @State private var storageGeneration = 0
    private var currentStorage: ProfileStorageContext? { liveStorage ?? storageContext }
    /// The pane a freshly opened Preferences editor starts on (set just before
    /// a workspace editor opens Preferences), consumed on init.
    static var pendingPreferencesCategory: EditorCategory?
    /// The pane a workspace editor opens on when it is opened FOR that pane
    /// (the Security Overview's "turn on" cells): consumed on init when the
    /// edited workspace matches.
    static var pendingWorkspaceCategory: (id: UUID, category: EditorCategory)?

    /// The pane a workspace editor opens on: the one asked for with it, else
    /// a pending one for this workspace.
    nonisolated static func openingCategory(requested: EditorCategory?, pending: (id: UUID, category: EditorCategory)?,
                                            profileID: UUID?) -> EditorCategory? {
        if let requested { return requested }
        guard let pending, let profileID, pending.id == profileID else { return nil }
        return pending.category
    }
    /// The sidebar's search.
    @State private var categorySearch = ""
    #if os(iOS) || os(visionOS)
    /// iPhone navigation stack: empty = the category list, one element = the
    /// pushed pane. (iPad keeps the two-pane split and never touches this.)
    @State private var phonePath: [EditorCategory] = []
    #endif
    /// Each agent's auth before local mode pinned it to `.local` (Bug#6), so
    /// turning local mode back off restores it instead of clobbering it.
    @State private var preLocalAuthModes: [Profile.Tool: Profile.AuthMode] = [:]
    private let isNew: Bool
    private let modelsPane: ModelsPaneMode?
    private let onSaveGlobalModels: ((ModelSettings) -> Void)?
    private let terminalDefaults: TerminalAppDefaults
    /// Where the profile's bytes live + how to reset them. Optional
    /// because the Preferences-window flavour of this editor binds to
    /// a template, which has no on-disk session — that flavour passes
    /// nil and the Storage section is hidden.
    private let storageContext: ProfileStorageContext?

    /// When non-nil (a remote/redacted profile), the Credentials and Guardrails
    /// panes list these server-computed credential refs instead of deriving them
    /// from `draft` — whose secrets are blanked on the wire, which would otherwise
    /// hide every secret-bearing credential. nil = local editor: derive from the draft.
    private let remoteCredentialRefs: [CredentialRef]?
    /// The other workspaces on this host, for the agents' reach policy.
    private let siblingWorkspaces: [WorkspaceRef]

    /// "Generate SSH key" toggle is decoupled from the model — only used
    /// to decide whether to call ssh-keygen on save.
    @State private var generateSSH: Bool
    /// Bumped on `.bromureSubscriptionStoresChanged` to re-read per-tool
    /// registration status after a register/forget (runs in another window).
    @State private var subscriptionRefreshTick = 0
    /// Live model list for the Fusion judge picker (fetched per provider).
    @State private var fusionJudgeModels: [String] = []
    @State private var fusionJudgeModelsLoading = false
    /// Model ids served by the workspace's custom engine (vLLM/Ollama …),
    /// probed when the Fusion pane appears so its local pickers can offer
    /// the server's models. Empty until probed / when unreachable — the
    /// pickers degrade to a free-typed id field.
    @State private var externalEngineModels: [String] = []

    /// Sheet state for the SSH-key import flow.
    @State private var importSheet: ImportSheetState?
    @State private var importError: String?
    /// Sheet state for "Add from host agent…".
    @State private var hostAgentSheet: HostAgentSheetState?
    /// Filled off the main thread when the caller did not pass a list.
    @State private var discoveredHostSockets: [String] = []
    /// This workspace's live consent decisions (Guardrails badges), polled
    /// from `consentGrants` while the pane is open.
    @State private var liveGrants: [String: ConsentGrantStatus] = [:]
    @State private var confirmBrowserRedownload = false
    /// Keys of the disclosure groups the user has expanded in the
    /// Credentials pane. All sections start collapsed — the user
    /// opens whichever one they need.
    @State private var expandedCredsSections: Set<String> = []
    #if os(macOS)
    @State private var discoveredSSOProfiles: [DiscoveredSSOProfile] = []
    @State private var awsFolderGranted: Bool = false
    #endif
    /// A remote editor's server, whose folders "Add folder…" browses. nil:
    /// this Mac runs the VMs.
    var hostFolders: HostFolderSource?
    /// A remote editor: the agents and providers its server knows.
    var hostOffer = HostOffer.everything
    @State private var showHostFolders = false

    /// The Credentials pane's add/edit sheet — either the type picker or one
    /// type's editor. Nil when nothing is presented.
    @State private var credSheet: CredentialSheet?
    /// The env-file import review flow. Nil when not importing.
    @State private var envImport = EnvImportState.blank
    @State private var showEnvImport = false
    @State private var showEnvFileImporter = false

    enum CredentialSheet: Identifiable {
        case picker
        case editor(CredentialEditorType)
        var id: String {
            switch self {
            case .picker:          return "picker"
            case .editor(let t):   return "editor:\(t.rawValue)"
            }
        }
    }

    struct ImportSheetState: Identifiable {
        let id = UUID()
        var sourceURL: URL
        var label: String
        var passphrase: String
    }

    /// A live consent decision for one credential, as the Guardrails pane
    /// shows it next to "Require approval to use".
    struct ConsentGrantStatus: Equatable {
        var denied: Bool
        var expiration: Date
        var sessionScoped: Bool
    }

    /// The host's consent broker, seen from the editor: this workspace's live
    /// grants by consent id, and the right-click actions on them. nil = no
    /// broker here (a new workspace, a remote editor) → no badges.
    struct ConsentGrantControls {
        var status: () async -> [String: ConsentGrantStatus]
        /// minutes nil = the rest of the session.
        var allow: (_ credentialID: String, _ displayName: String, _ minutes: Int?) async -> Void
        var deny: (_ credentialID: String, _ displayName: String, _ minutes: Int?) async -> Void
        var revoke: (_ credentialID: String) async -> Void
    }

    struct HostAgentSheetState: Identifiable {
        let id = UUID()
        /// A `hostAgentSocket` value: "" = bromure's SSH_AUTH_SOCK.
        var socket: String
        var keys: [ImportedSSHKey] = []
        /// `publicKeyText` of the rows ticked.
        var selected: Set<String> = []
        var error: String?
        var loaded = false
        /// A list is in flight. Distinct from `loaded` so editing the socket
        /// field does not show a spinner.
        var loading = false
    }

    let onSave: (Profile, _ generateSSH: Bool) -> Void
    let onCancel: () -> Void
    /// The firewall table changed: put those rules in force now (the host
    /// puts the opening ones back unless the editor is saved). nil: they
    /// apply on Save.
    let onFirewallEdited: ((String) -> Void)?
    /// Fires as the name is typed so a hosting NSWindow can keep its title bar
    /// in sync. SwiftUI's `navigationTitle` doesn't reach the window behind an
    /// NSHostingView, so the host is told explicitly.
    let onTitleChange: ((String) -> Void)?

    /// Synchronous import callback: returns the metadata to append on
    /// the draft profile, or throws. Provided by ACAppDelegate so the
    /// view doesn't need filesystem / Keychain access.
    let onImportSSHKey: ((URL, _ passphrase: String?, _ label: String) throws -> ImportedSSHKey)?
    /// Called when the user removes a row — frees the on-disk file +
    /// keychain entry. Provided by ACAppDelegate.
    let onRemoveSSHKey: ((ImportedSSHKey) -> Void)?
    /// Agent sockets to offer in "Add from host agent…" (`hostAgentSocket`
    /// values, "" first = SSH_AUTH_SOCK). Empty means the editor discovers
    /// them off the main thread when `onListHostAgentKeys` is set.
    let hostAgentSockets: [String]
    /// Lists the keys a host agent holds, ready to add. nil = not on the
    /// host (remote clients) → the button is disabled.
    let onListHostAgentKeys: (@Sendable (String) throws -> [ImportedSSHKey])?
    let consentGrants: ConsentGrantControls?
    /// Returns the date this profile/preferences' Claude subscription was
    /// captured (nil = not registered). A closure (not a value) so it's
    /// re-read live after a register/forget. nil = no proxy engine → hide.
    let claudeAccountSavedAt: (() -> Date?)?
    /// When the provider last rejected this credential's refresh, per tool.
    /// nil closure (or nil result) = believed good. Re-read on every render.
    let claudeReauthRequiredAt: (() -> Date?)?
    let codexReauthRequiredAt: (() -> Date?)?
    let grokReauthRequiredAt: (() -> Date?)?
    let kimiReauthRequiredAt: (() -> Date?)?
    #if os(macOS)
    /// Per provider: last host refresh, access-token expiry, unreadable store
    /// (Settings › Models). Set after init by the hosts that know it.
    var subscriptionHealth: ((ModelProvider) -> SubscriptionLoginHealth?)? = nil
    #endif
    /// Launch the "Register with Claude" flow (scope baked in by the caller).
    let onRegisterClaude: (() -> Void)?
    /// Forget the stored Claude credential for this scope.
    let onForgetClaude: (() -> Void)?
    /// ChatGPT / Codex counterparts of the three above.
    let codexAccountSavedAt: (() -> Date?)?
    let onRegisterCodex: (() -> Void)?
    let onForgetCodex: (() -> Void)?
    /// Fetch the available model ids for a provider (for the judge picker).
    /// `(provider, authMode, apiKey?, completion)` — host resolves the cred
    /// (API key here, or its subscription store) and calls back on the main
    /// actor with the model ids (empty on failure).
    let onFetchFusionModels: ((Profile.Tool, Profile.AuthMode, String?, @escaping ([String]) -> Void) -> Void)?
    /// Grok (xAI) counterparts.
    let grokAccountSavedAt: (() -> Date?)?
    let onRegisterGrok: (() -> Void)?
    let onForgetGrok: (() -> Void)?
    /// Kimi (Moonshot) counterparts.
    let kimiAccountSavedAt: (() -> Date?)?
    let onRegisterKimi: (() -> Void)?
    let onForgetKimi: (() -> Void)?
    /// Nous Portal (Hermes Agent) counterparts.
    let nousAccountSavedAt: (() -> Date?)?
    let nousReauthRequiredAt: (() -> Date?)?
    let onRegisterNous: (() -> Void)?
    let onForgetNous: (() -> Void)?
    /// Fat client only: a `RemoteModelBackend` (macOS) routing the Local Models
    /// pane to the remote server (RAM gate, downloads, installed state). Stored
    /// type-erased because Swift forbids `#if` in an init parameter list and
    /// `RemoteModelBackend` is macOS-only; the macOS pane casts it back.
    let localModelsRemoteAny: Any?
    /// See the init's `newHomeDefaultGB`.
    private let newHomeDefaultGB: Int?

    init(
        profile: Profile? = nil,
        isNew: Bool? = nil,
        terminalDefaults: TerminalAppDefaults,
        storageContext: ProfileStorageContext?,
        remoteCredentialRefs: [CredentialRef]? = nil,
        siblingWorkspaces: [WorkspaceRef] = [],
        onSave: @escaping (Profile, _ generateSSH: Bool) -> Void,
        onCancel: @escaping () -> Void,
        onFirewallEdited: ((String) -> Void)? = nil,
        onTitleChange: ((String) -> Void)? = nil,
        onImportSSHKey: ((URL, _ passphrase: String?, _ label: String) throws -> ImportedSSHKey)? = nil,
        onRemoveSSHKey: ((ImportedSSHKey) -> Void)? = nil,
        hostAgentSockets: [String] = [],
        onListHostAgentKeys: (@Sendable (String) throws -> [ImportedSSHKey])? = nil,
        consentGrants: ConsentGrantControls? = nil,
        claudeAccountSavedAt: (() -> Date?)? = nil,
        claudeReauthRequiredAt: (() -> Date?)? = nil,
        codexReauthRequiredAt: (() -> Date?)? = nil,
        grokReauthRequiredAt: (() -> Date?)? = nil,
        kimiReauthRequiredAt: (() -> Date?)? = nil,
        onRegisterClaude: (() -> Void)? = nil,
        onForgetClaude: (() -> Void)? = nil,
        codexAccountSavedAt: (() -> Date?)? = nil,
        onRegisterCodex: (() -> Void)? = nil,
        onForgetCodex: (() -> Void)? = nil,
        grokAccountSavedAt: (() -> Date?)? = nil,
        onRegisterGrok: (() -> Void)? = nil,
        onForgetGrok: (() -> Void)? = nil,
        kimiAccountSavedAt: (() -> Date?)? = nil,
        onRegisterKimi: (() -> Void)? = nil,
        onForgetKimi: (() -> Void)? = nil,
        nousAccountSavedAt: (() -> Date?)? = nil,
        nousReauthRequiredAt: (() -> Date?)? = nil,
        onRegisterNous: (() -> Void)? = nil,
        onForgetNous: (() -> Void)? = nil,
        onFetchFusionModels: ((Profile.Tool, Profile.AuthMode, String?, @escaping ([String]) -> Void) -> Void)? = nil,
        localModelsRemoteAny: Any? = nil,
        modelsPane: ModelsPaneMode? = nil,
        onSaveGlobalModels: ((ModelSettings) -> Void)? = nil,
        /// The pane to open on, asked for with this editor (not through the
        /// shared `pendingWorkspaceCategory`, which another open overwrote
        /// while a fat client's editor was still loading).
        initialCategory: EditorCategory? = nil,
        /// The size a new home gets on the Mac the workspace is created on,
        /// when that isn't this one (a fat client's new-workspace editor: the
        /// server's `GET /storage/defaults`). nil = measure this Mac.
        newHomeDefaultGB: Int? = nil
    ) {
        self.newHomeDefaultGB = newHomeDefaultGB
        self.onImportSSHKey = onImportSSHKey
        self.onRemoveSSHKey = onRemoveSSHKey
        self.hostAgentSockets = hostAgentSockets
        self.onListHostAgentKeys = onListHostAgentKeys
        self.consentGrants = consentGrants
        self.claudeAccountSavedAt = claudeAccountSavedAt
        self.claudeReauthRequiredAt = claudeReauthRequiredAt
        self.codexReauthRequiredAt = codexReauthRequiredAt
        self.grokReauthRequiredAt = grokReauthRequiredAt
        self.kimiReauthRequiredAt = kimiReauthRequiredAt
        self.onRegisterClaude = onRegisterClaude
        self.onForgetClaude = onForgetClaude
        self.codexAccountSavedAt = codexAccountSavedAt
        self.onRegisterCodex = onRegisterCodex
        self.onForgetCodex = onForgetCodex
        self.grokAccountSavedAt = grokAccountSavedAt
        self.onRegisterGrok = onRegisterGrok
        self.onForgetGrok = onForgetGrok
        self.kimiAccountSavedAt = kimiAccountSavedAt
        self.onRegisterKimi = onRegisterKimi
        self.onForgetKimi = onForgetKimi
        self.nousAccountSavedAt = nousAccountSavedAt
        self.nousReauthRequiredAt = nousReauthRequiredAt
        self.onRegisterNous = onRegisterNous
        self.onForgetNous = onForgetNous
        self.onFetchFusionModels = onFetchFusionModels
        self.localModelsRemoteAny = localModelsRemoteAny
        self.modelsPane = modelsPane
        self.onSaveGlobalModels = onSaveGlobalModels
        // E2E / doc-screenshot hook: open on a given pane ("Models", …).
        if let raw = ProcessInfo.processInfo.environment["BROMURE_EDITOR_CATEGORY"],
           let cat = EditorCategory(rawValue: raw) {
            _selectedCategory = State(initialValue: cat)
        }
        if storageContext == nil, localModelsRemoteAny == nil, modelsPane == nil,
           let pending = Self.pendingPreferencesCategory {
            Self.pendingPreferencesCategory = nil
            _selectedCategory = State(initialValue: pending)
        }
        if case .remoteGlobal(let initial)? = modelsPane {
            _remoteGlobalDraft = State(initialValue: initial)
        }
        var p = profile ?? Profile(name: "", tool: .claude, authMode: .token)
        let pending = Self.pendingWorkspaceCategory
        if let pending, profile?.id == pending.id { Self.pendingWorkspaceCategory = nil }
        if let cat = Self.openingCategory(requested: initialCategory, pending: pending, profileID: profile?.id) {
            _selectedCategory = State(initialValue: cat)
        }
        // New profiles: pre-fill custom appearance fields with Terminal.app
        // defaults so the editor opens with sensible, editable starting
        // values. We always render the editable fields (no inherit toggle).
        p.seedAppearance(from: terminalDefaults)
        _draft = State(initialValue: p)
        savedHomeImageGB = p.homeImageGB
        _bgColor = State(initialValue: Color(hex: p.customBackgroundHex ?? terminalDefaults.backgroundHex))
        _fgColor = State(initialValue: Color(hex: p.customForegroundHex ?? terminalDefaults.foregroundHex))
        // Caller-supplied isNew lets the picker pre-seed a draft from
        // the user's preferences template while still telling the
        // editor "this is a brand-new profile". Falls back to the
        // legacy `profile == nil` heuristic for back-compat with the
        // simpler "no draft, no template" call site.
        let resolvedIsNew = isNew ?? (profile == nil)
        // Existing keys: don't regen by default. New profile: regen
        // only if there's no key already on the draft (template fork).
        _generateSSH = State(initialValue: resolvedIsNew && p.sshPublicKey == nil)
        self.isNew = resolvedIsNew
        self.terminalDefaults = terminalDefaults
        self.storageContext = storageContext
        self.remoteCredentialRefs = remoteCredentialRefs
        self.siblingWorkspaces = siblingWorkspaces
        self.onSave = onSave
        self.onCancel = onCancel
        self.onFirewallEdited = onFirewallEdited
        self.onTitleChange = onTitleChange
    }

    /// Which categories show up in the sidebar. The Automation pane
    /// holds app-wide settings (UserDefaults), so it's only relevant
    /// when the editor is opened via Bromure → Preferences (where the
    /// caller doesn't pass a `storageContext`). On iOS the editor is
    /// always remote: Automation (this-machine UserDefaults) and Local
    /// Models (this-machine MLX catalog/downloads) don't apply.
    ///
    /// Models appears in BOTH Preferences (edits the global settings) and a
    /// workspace editor (edits that workspace's OVERRIDE of the global settings).
    /// Automation is app-wide UserDefaults, so it stays Preferences-only.
    /// The categories the sidebar search keeps (all when empty).
    private var searchedCategories: [EditorCategory] {
        let q = categorySearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return visibleCategories }
        return visibleCategories.filter { c in
            let hay = (NSLocalizedString(c.rawValue, comment: "") + " " + c.rawValue + " " + c.keywords
                       + " " + NSLocalizedString(c.group.rawValue, comment: "")).lowercased()
            return q.split(separator: " ").allSatisfy { hay.contains($0) }
        }
    }

    /// The editor targets a REMOTE server (fat-client workspace editors and
    /// remote Preferences): they pass no storage context either, but this Mac's
    /// app-wide settings (Automation, subnet, relay transport) aren't theirs.
    private var targetsRemote: Bool {
        #if os(macOS)
        if localModelsRemoteAny != nil || remoteCredentialRefs != nil { return true }
        if case .remoteGlobal? = modelsPane { return true }
        return false
        #else
        return true
        #endif
    }

    /// Bromure → Preferences on THIS Mac (no workspace, not a remote).
    private var isLocalPreferences: Bool { storageContext == nil && !targetsRemote }

    private var visibleCategories: [EditorCategory] {
        EditorCategory.allCases.filter { c in
            #if os(macOS)
            // Client only runs no agent here: This Mac's switch isn't offered
            // (the client-only menu's "Set Up Agents on This Mac…" leaves it).
            if c == .thisMac && ClientOnlyMode.isOn { return false }
            if c == .billing { return isLocalPreferences && CloudAccount.shared.entitlement != nil }
            return (c != .automation && c != .thisMac) || isLocalPreferences
            #else
            // iOS editor is always remote: this-machine Automation + Models panes
            // (MLX catalog / global store) don't apply.
            return c != .automation && c != .localModels && c != .thisMac && c != .billing
            #endif
        }
    }

    /// Optional-selection bridge for the sidebar List (the non-optional
    /// initializer is macOS-only). A tap elsewhere would write nil; keep the
    /// current category instead so the detail pane never goes blank.
    private var selectedCategoryOptional: Binding<EditorCategory?> {
        Binding(
            get: { selectedCategory },
            set: { if let c = $0 { selectedCategory = c } })
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(iOS) || os(visionOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                // A side-by-side split leaves ~160pt of detail on a phone —
                // every control wraps. Settings-style instead: the categories
                // are the first screen, each one pushes its own pane.
                phoneNavigator
            } else {
                splitLayout
            }
            #else
            splitLayout
            #endif

            // iPhone gets Cancel/Save as navigation-bar items instead (they
            // survive pushes; a sibling bar under a NavigationStack does not).
            #if os(iOS) || os(visionOS)
            if UIDevice.current.userInterfaceIdiom != .phone {
                Divider()
                bottomBar
            }
            #else
            Divider()
            bottomBar
            #endif
        }
        #if os(macOS)
        // Flexible, with a minimum that fits the whole sidebar (Security group
        // included) and the widest pane; the hosting window sizes to the ideal.
        .background(Color.platformWindowBackground)
        .frame(minWidth: Self.minWindowSize.width, idealWidth: Self.idealWindowSize.width,
               maxWidth: .infinity,
               minHeight: Self.minWindowSize.height, idealHeight: Self.idealWindowSize.height,
               maxHeight: .infinity)
        #endif
        // Title bar follows the name live, and is seeded on appear so a
        // pre-filled draft doesn't sit under a stale title until first keypress.
        .onAppear { onTitleChange?(editorTitleString) }
        .onChange(of: draft.name) { _, _ in onTitleChange?(editorTitleString) }
        #if os(macOS)
        // Its pane goes with the plan: signed out of bromure.io meanwhile.
        .onChange(of: CloudAccount.shared.entitlement == nil) { _, gone in
            if gone, selectedCategory == .billing { selectedCategory = .general }
        }
        #endif
        // Attach the import sheet at the root of the editor so it stays
        // in the hierarchy regardless of which sidebar category is
        // selected when the user kicks off `presentImportPicker`. When
        // it lived on `credentialsSection`, the switch-based detail
        // view occasionally rebuilt the sheet's host view between the
        // NSOpenPanel modal returning and the state mutation
        // propagating, producing an empty/white sheet.
        .sheet(item: $importSheet) { sheet in
            importSheetView(for: sheet)
        }
        .sheet(item: $hostAgentSheet) { _ in
            hostAgentSheetView
        }
        .task { await loadHostAgentSocketChoices() }
        .sheet(item: $credSheet) { sheet in
            credentialSheetView(sheet)
        }
        .sheet(isPresented: $showEnvImport) {
            EnvImportReviewView(
                state: $envImport,
                onCancel: { showEnvImport = false },
                onImport: { applyEnvImport() })
        }
        .fileImporter(isPresented: $showEnvFileImporter,
                      allowedContentTypes: [.data, .text, .plainText, .item],
                      allowsMultipleSelection: false) { result in
            handleEnvFilePicked(result)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .bromureACSelectEditorCategory)) { note in
            // ScriptCommands lower-cases the category name before
            // posting; EditorCategory rawValues are title-cased
            // (e.g. "General", "MCP"). Match case-insensitively, and
            // ignore spaces so a single-word key like "supplychain"
            // resolves to "Supply Chain" — the screenshot script uses
            // space-less keys to keep them out of output filenames.
            // A "preferences:" prefix targets only this Mac's Preferences editor.
            var raw = (note.object as? String)?
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
            if let r = raw, r.hasPrefix("preferences:") {
                raw = isLocalPreferences ? String(r.dropFirst("preferences:".count)) : nil
            }
            // "workspace:<uuid>:<category>" targets only that workspace's editor.
            if let r = raw, r.hasPrefix("workspace:") {
                let parts = r.split(separator: ":", maxSplits: 2).map(String.init)
                raw = parts.count == 3 && parts[1] == draft.id.uuidString.lowercased() && !isNew
                    ? parts[2] : nil
            }
            if let raw,
               let cat = EditorCategory.allCases.first(where: {
                   $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "") == raw
               }) {
                selectedCategory = cat
                #if os(iOS) || os(visionOS)
                if UIDevice.current.userInterfaceIdiom == .phone { phonePath = [cat] }
                #endif
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .bromureACPresentCredentialSheet)) { note in
            presentDebugCredentialSheet(note.object as? String ?? "")
        }
        // Bug#6: enabling local mode + choosing a model also configures the
        // workspace's agents to use it (auth → "Local model"), so it's not a
        // two-step "Local Models, then Agents" dance. Watches the two controls
        // the Local Models pane drives.
        .onChange(of: draft.modelRouting) { _, _ in syncAgentsForLocalModels() }
        .onChange(of: draft.activeModelID) { _, _ in syncAgentsForLocalModels() }
    }

    /// Built as `Text`, not a `String` ternary: `Text(someString)` picks the
    /// NON-localizing overload, so the ternary rendered "New workspace" in
    /// English even in locales that translate it. Only the literals are
    /// localized — a user's workspace name is passed through verbatim.
    private var editorTitle: Text {
        // Name first, in both modes: a new workspace that has been named is no
        // longer usefully described as "New workspace". `draft` is @State bound
        // to the name field, so this re-renders per keystroke by itself.
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return Text(name) }
        return isNew ? Text("New workspace") : Text("Edit workspace")
    }

    /// The same string as `editorTitle`, for a hosting NSWindow's title bar.
    /// Kept separate because `Text` deliberately avoids localizing a user's
    /// workspace name, and an NSWindow needs a plain String.
    private var editorTitleString: String {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return isNew
            ? NSLocalizedString("New workspace", comment: "editor title, unnamed")
            : NSLocalizedString("Edit workspace", comment: "editor title, unnamed")
    }

    /// Save: a remote Preferences window also hands back its global-models
    /// draft (the pane can't save it live the way the local store does).
    private func commitSave() {
        if case .remoteGlobal? = modelsPane { onSaveGlobalModels?(remoteGlobalDraft) }
        var out = draft
        out.homeImageGB = Self.homeSetting(out.homeImageGB, existingGB: homeCapacityGB, saved: savedHomeImageGB)
        draft = out
        onSave(out, generateSSH)
    }

    /// "Create" / "Save", localized. A bare `isNew ? "Create" : "Save"`
    /// is a String (not a LocalizedStringKey), so it skipped localization.
    private var saveTitle: String {
        isNew ? NSLocalizedString("Create", comment: "workspace editor: create button")
              : NSLocalizedString("Save", comment: "workspace editor: save button")
    }

    private var cancelTitle: String {
        NSLocalizedString("Cancel", comment: "workspace editor: cancel button")
    }

    /// The editor's footer buttons. Each one's name IS its visible Text
    /// label (`Text(verbatim:)` of the already-localized title), so VoiceOver
    /// and UI scripting read "Save" / "Cancel" / "Create" from the same view
    /// the user sees — no separate `.accessibilityLabel` override for a
    /// button style or shortcut wrapper to lose (QA read them as a bare
    /// "button"). The identifiers stay for scripts.
    ///
    /// On macOS that alone is not enough: out of process, a SwiftUI Button
    /// exposes its name only as AXAttributedDescription — no AXTitle, no
    /// AXDescription — so System Events read "missing value" / "button"
    /// whatever label modifiers it had. An AppKit element stands in for
    /// each (`appKitAccessibleButton`), carrying the plain description.
    private var bottomBar: some View {
        let cancelHint = NSLocalizedString("Closes the editor without saving changes", comment: "workspace editor: cancel button accessibility hint")
        let saveID = isNew ? "profileEditor.create" : "profileEditor.save"
        return HStack {
            Button(action: onCancel) { Text(verbatim: cancelTitle) }
                .keyboardShortcut(.cancelAction)
                #if os(macOS)
                .appKitAccessibleButton(cancelTitle, hint: cancelHint, identifier: "profileEditor.cancel",
                                        action: onCancel)
                #else
                .accessibilityHint(Text(cancelHint))
                .accessibilityIdentifier("profileEditor.cancel")
                #endif
            Spacer()
            Button(action: commitSave) { Text(verbatim: saveTitle) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
                #if os(macOS)
                .appKitAccessibleButton(saveTitle, identifier: saveID, enabled: isValid, action: commitSave)
                #else
                .accessibilityIdentifier(saveID)
                #endif
        }
        .padding(12)
    }

    /// macOS / iPad: sidebar + detail side by side.
    private var splitLayout: some View {
        HStack(spacing: 0) {
            // Sidebar. iOS has no non-optional List-selection initializer,
            // so it binds through an optional that ignores deselection.
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(NSLocalizedString("Search settings", comment: "preferences search"), text: $categorySearch)
                        .textFieldStyle(.plain)
                        .accessibilityLabel(Text(NSLocalizedString("Search settings", comment: "preferences search")))
                        .font(.system(size: 12.5))
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 4)
                List(selection: selectedCategoryOptional) {
                    ForEach(EditorCategory.Group.allCases, id: \.self) { group in
                        let cats = searchedCategories.filter { $0.group == group }
                        if !cats.isEmpty {
                            Section(LocalizedStringKey(group.rawValue)) {
                                ForEach(cats) { category in
                                    Label {
                                        Text(LocalizedStringKey(category.rawValue))
                                    } icon: {
                                        categoryIcon(category)
                                            .frame(width: 22, height: 22)
                                            .background(category.color.opacity(0.13),
                                                        in: RoundedRectangle(cornerRadius: 5))
                                    }
                                    .tag(category)
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                // The search lands on its first match.
                .onChange(of: categorySearch) { _, _ in
                    if let first = searchedCategories.first, !searchedCategories.contains(selectedCategory) {
                        selectedCategory = first
                    }
                }
            }
            // iOS renders sidebar rows in a larger type — 170pt wraps
            // "Credentials" / "Environment" into two lines there.
            #if os(macOS)
            .frame(width: 180)
            #else
            .frame(width: 230)
            #endif
            .background(Color.acSidebar)

            Divider()

            // Detail
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    editorTitle
                        .font(.title2.bold())
                    detailContent
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A pane wider than the space left must clip inside this column,
            // never widen the whole editor (which then centred in the window
            // and cut the sidebar and the value column off — B44).
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
    }

    #if os(iOS) || os(visionOS)
    /// iPhone: Settings-style — the category list is the whole first screen
    /// and each category pushes its own pane. The Cancel/Save bar stays below
    /// the stack, visible on every screen.
    private var phoneNavigator: some View {
        NavigationStack(path: $phonePath) {
            List {
                ForEach(EditorCategory.Group.allCases, id: \.self) { group in
                    let cats = visibleCategories.filter { $0.group == group }
                    if !cats.isEmpty {
                        Section(LocalizedStringKey(group.rawValue)) {
                            ForEach(cats) { category in
                                NavigationLink(value: category) {
                                    Label {
                                        Text(LocalizedStringKey(category.rawValue))
                                    } icon: {
                                        categoryIcon(category)
                                            .frame(width: 22, height: 22)
                                            .background(category.color.opacity(0.13),
                                                        in: RoundedRectangle(cornerRadius: 5))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(editorTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onCancel) { Text(verbatim: cancelTitle) }
                        .accessibilityIdentifier("profileEditor.cancel")
                }
                ToolbarItem(placement: .confirmationAction) { phoneSaveButton }
            }
            .navigationDestination(for: EditorCategory.self) { category in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        detailContent(for: category)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle(LocalizedStringKey(category.rawValue))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { phoneSaveButton }
                }
            }
        }
    }

    private var phoneSaveButton: some View {
        Button(action: commitSave) { Text(verbatim: saveTitle) }
            .disabled(!isValid)
            .accessibilityIdentifier(isNew ? "profileEditor.create" : "profileEditor.save")
    }
    #endif

    /// Keep agent auth in step with the Local Models pane (Bug#6). In local mode
    /// with a model chosen, every agent is pinned to the on-host engine; leaving
    /// local mode restores each agent's prior cloud auth.
    private func syncAgentsForLocalModels() {
        if draft.modelRouting == .local, draft.activeModelID != nil {
            if draft.authMode != .local { preLocalAuthModes[draft.tool] = draft.authMode }
            for s in draft.additionalTools where s.authMode != .local {
                preLocalAuthModes[s.tool] = s.authMode
            }
            draft.setAllAgentsLocal()
        } else {
            draft.clearAgentsLocal(restoring: preLocalAuthModes)
        }
    }

    private var detailContent: some View { detailContent(for: selectedCategory) }

    @ViewBuilder
    private func detailContent(for category: EditorCategory) -> some View {
        switch category {
        case .general:     generalSection
        case .localModels: localModelsSection
        case .fusion:      fusionSection
        case .squelch:     squelchSection
        case .folders:     foldersSection
        case .credentials: credentialsSection
        case .environment: environmentSection
        case .mcp:         mcpSection
        case .tracing:     tracingSection
        case .guardrails:       guardrailsSection
        case .firewall:         firewallSection
        case .supplyChain:      supplyChainSection
        case .promptInjection:  promptInjectionSection
        case .pii:              piiSection
        case .appearance:  appearanceSection
        case .browser:     browserSection
        case .resources:   resourcesSection
        case .thisMac:     thisMacSection
        case .automation:  automationSection
        case .billing:     billingSection
        }
    }

    @ViewBuilder
    private var billingSection: some View {
        #if os(macOS)
        CloudBillingView()
        #else
        EmptyView()
        #endif
    }

    /// This Mac (app-wide, Preferences only): agents without a VM.
    @ViewBuilder
    private var thisMacSection: some View {
        #if os(macOS)
        ThisMacSettingsView(openAgents: {
            (NSApp.delegate as? ACAppDelegate)?.showMachineAgents(nil)
        })
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private func categoryIcon(_ category: EditorCategory) -> some View {
        // NSImage renders the bundled SVG; UIImage can't, so iOS always takes
        // the SF-symbol fallback.
        #if os(macOS)
        if category == .mcp, let url = acResourceBundle.url(forResource: "mcp", withExtension: "svg", subdirectory: "icons"),
           let data = try? Data(contentsOf: url),
           let svgImage = NSImage(data: data) {
            Image(nsImage: svgImage)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 16, height: 16)
                .foregroundStyle(category.color)
        } else {
            Image(systemName: category.symbol)
                .font(.system(size: 12))
                .foregroundStyle(category.color)
        }
        #else
        Image(systemName: category.symbol)
            .font(.system(size: 12))
            .foregroundStyle(category.color)
        #endif
    }

    @ViewBuilder
    private var localModelsSection: some View {
        // The global "Models" pane: providers + tiers + local server + on-device
        // Global config in Preferences (storageContext == nil); a per-workspace
        // OVERRIDE of it in a workspace editor. Filtered out on iOS.
        #if os(macOS)
        switch resolvedModelsPane {
        case .globalStore:
            GlobalModelsSettingsView(subscription: modelsSubscriptionHooks)
        case .remoteGlobal:
            ModelsSettingsView(settings: $remoteGlobalDraft, subscription: modelsSubscriptionHooks,
                               hostOffer: hostOffer)
        case .workspace(let global):
            WorkspaceModelsSettingsView(override: $draft.modelOverride,
                                        globalSettings: global,
                                        subscription: modelsSubscriptionHooks,
                                        hostOffer: hostOffer)
        }
        #else
        EmptyView()
        #endif
    }

    #if os(macOS)
    /// The caller's pane mode, else the legacy rule: no storage context means
    /// Preferences on this Mac; a workspace overrides this Mac's global store.
    private var resolvedModelsPane: ModelsPaneMode {
        if let modelsPane { return modelsPane }
        return storageContext == nil ? .globalStore : .workspace(global: ModelSettingsStore.shared.settings)
    }

    /// Bridge the editor's per-tool subscription register/forget/savedAt closures
    /// to the Models pane's provider-keyed hooks. nil closures → no-op, so the
    /// pane hides sign-in for providers the host can't register here.
    private var modelsSubscriptionHooks: ModelsSubscriptionHooks {
        ModelsSubscriptionHooks(
            savedAt: { provider in
                switch provider {
                case .anthropic: return claudeAccountSavedAt?()
                case .openai:    return codexAccountSavedAt?()
                case .xai:       return grokAccountSavedAt?()
                case .moonshot:  return kimiAccountSavedAt?()
                case .nous:      return nousAccountSavedAt?()
                case .zai, .bedrock, .openrouter, .custom, .meta: return nil
                }
            },
            register: { provider in
                switch provider {
                case .anthropic: onRegisterClaude?()
                case .openai:    onRegisterCodex?()
                case .xai:       onRegisterGrok?()
                case .moonshot:  onRegisterKimi?()
                case .nous:      onRegisterNous?()
                case .zai, .bedrock, .openrouter, .custom, .meta: break
                }
            },
            forget: { provider in
                switch provider {
                case .anthropic: onForgetClaude?()
                case .openai:    onForgetCodex?()
                case .xai:       onForgetGrok?()
                case .moonshot:  onForgetKimi?()
                case .nous:      onForgetNous?()
                case .zai, .bedrock, .openrouter, .custom, .meta: break
                }
            },
            fetchModels: { provider, useSubscription, apiKey, completion in
                // Pull the provider's live model list (Fusion GETs its /v1/models)
                // with the credential the PANE holds — global or a workspace
                // override's own. Providers with no matching tool (z.ai, custom)
                // fall back to the static list — return empty.
                guard let tool = provider.fusionTool, let fetch = onFetchFusionModels else {
                    ModelsSettingsView.fetchCompatibleModels(provider, apiKey: apiKey, completion: completion)
                    return
                }
                fetch(tool, useSubscription ? .subscription : .token, apiKey, completion)
            },
            reauthAt: { provider in
                switch provider {
                case .anthropic: return claudeReauthRequiredAt?()
                case .openai:    return codexReauthRequiredAt?()
                case .xai:       return grokReauthRequiredAt?()
                case .moonshot:  return kimiReauthRequiredAt?()
                case .nous:      return nousReauthRequiredAt?()
                case .zai, .bedrock, .openrouter, .custom, .meta: return nil
                }
            },
            canRegister: { provider in
                switch provider {
                case .anthropic: return onRegisterClaude != nil
                case .openai:    return onRegisterCodex != nil
                case .xai:       return onRegisterGrok != nil
                case .moonshot:  return onRegisterKimi != nil
                case .nous:      return onRegisterNous != nil
                case .zai, .bedrock, .openrouter, .custom, .meta: return false
                }
            },
            canForget: { provider in
                switch provider {
                case .anthropic: return onForgetClaude != nil
                case .openai:    return onForgetCodex != nil
                case .xai:       return onForgetGrok != nil
                case .moonshot:  return onForgetKimi != nil
                case .nous:      return onForgetNous != nil
                case .zai, .bedrock, .openrouter, .custom, .meta: return false
                }
            },
            health: { provider in subscriptionHealth?(provider) },
            // Fat client: the custom server is tested by the remote, with
            // the key of the configuration this pane edits.
            probeServer: (localModelsRemoteAny as? RemoteModelBackend).map { remote in
                let scope = modelsProbeScope
                return { base, key in try await remote.probeServer(base, key, scope) }
            })
    }

    /// The configuration the Models pane edits, for a custom-server probe.
    private var modelsProbeScope: EngineProbeScope {
        switch resolvedModelsPane {
        case .globalStore, .remoteGlobal: return .global
        case .workspace: return .workspace(draft.id)
        }
    }
    #endif

    /// Local models installed on this machine (the fusion-leg / pinned-agent
    /// pickers). A mobile client has no local engine, so the list is empty and
    /// every "Local model" affordance renders greyed out — matching a Mac with
    /// nothing downloaded.
    private var installedLocalModels: [CatalogModel] {
        #if os(macOS)
        let models = CatalogStore.shared.effective().models
        // Fat client: the engine and its models live on the SERVER — gate the
        // Agents/Fusion local affordances on ITS installs, not this Mac's disk.
        if let remote = localModelsRemoteAny as? RemoteModelBackend {
            return models.filter { remote.isInstalled($0.repo) }
        }
        return models.filter { CatalogStore.shared.isInstalled(repo: $0.repo) }
        #else
        return []
        #endif
    }

    /// Whether a user-supplied engine (vLLM/Ollama, the Local Models
    /// "Custom server" option) serves this workspace's local models. Its
    /// model ids live on the server, so local affordances must not gate on
    /// the on-disk catalog being empty.
    private var usesExternalEngine: Bool { draft.localEngineBaseURL != nil }

    /// Ask the custom engine for its /v1/models ids (macOS only — the iOS
    /// editor keeps the free-typed field; ExternalEngine isn't in its
    /// shared subset). On the fat client the SERVER asks (the machine whose
    /// launches reach it); the client never contacts the engine itself.
    private func probeExternalEngineModels() {
        #if os(macOS)
        guard let base = draft.localEngineBaseURL else { return }
        let key = draft.localEngineAPIKey
        let id = draft.id
        let remote = localModelsRemoteAny as? RemoteModelBackend
        Task {
            let probed: [String]?
            if let remote { probed = try? await remote.probeServer(base.absoluteString, key, .workspace(id)) }
            else { probed = try? await ExternalEngine.listModels(base: base, apiKey: key) }
            if let models = probed,
               !models.isEmpty {
                await MainActor.run { externalEngineModels = models }
            }
        }
        #endif
    }

    /// Model chooser for a Fusion local slot. Catalog installs → picker of
    /// installed models; custom engine → picker of the server's probed ids
    /// (keeping a hand-typed/stale id selectable), or a plain id field when
    /// the probe returned nothing. An empty `label` hides the picker label.
    @ViewBuilder
    private func fusionLocalModelChooser(_ label: String,
                                         localModels: [CatalogModel],
                                         selection: Binding<String?>) -> some View {
        if usesExternalEngine {
            if externalEngineModels.isEmpty {
                TextField(label.isEmpty ? NSLocalizedString("Model id", comment: "fusion external model field") : label,
                          text: Binding(get: { selection.wrappedValue ?? "" },
                                        set: { selection.wrappedValue = $0 }),
                          prompt: Text(verbatim: "qwen3-coder:30b"))
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            } else {
                Picker(label, selection: Binding(
                    get: { selection.wrappedValue ?? externalEngineModels.first ?? "" },
                    set: { selection.wrappedValue = $0 })) {
                    ForEach(externalEngineModels, id: \.self) { Text($0).tag($0) }
                    if let cur = selection.wrappedValue, !cur.isEmpty,
                       !externalEngineModels.contains(cur) {
                        Text(cur).tag(cur)
                    }
                }
                .labelsHidden(label.isEmpty)
            }
        } else {
            Picker(label, selection: Binding(
                get: { selection.wrappedValue ?? localModels.first?.id ?? "" },
                set: { selection.wrappedValue = $0 })) {
                ForEach(localModels) { Text($0.displayName).tag($0.id) }
            }
            .labelsHidden(label.isEmpty)
        }
    }

    @ViewBuilder
    private var generalSection: some View {
        // macOS: every row goes through Form's two-column labeled pattern
        // (Picker(label, ...), LabeledContent, TextField(label, ...)) —
        // one right-aligned label column + one left-aligned control column,
        // the System Settings look. iOS: a Form is a List and collapses to
        // nothing inside the detail ScrollView, so the same rows render as
        // labeled VStack rows like every other pane.
        #if os(macOS)
        Form {
            // Preferences (= template) flavour: skip the Name field —
            // the template's name is forced to "Defaults" on save and
            // shouldn't be user-editable here.
            if draft.id != ProfileStore.templateID {
                TextField(NSLocalizedString("Name", comment: "Profile name field label"),
                          text: $draft.name)
            }

            colorPicker

            // (Keyboard layout / key-repeat rows removed with the
            // framebuffer: the native terminal path uses macOS input
            // directly, so there is no guest X keymap to configure.)

            closeActionPicker

            memorySaverToggle

            taskFinishPicker

            taskCheckPicker
            taskModelRows

            kimiApprovalsPicker

            // One machine's own: not a default for new ones.
            if draft.id != ProfileStore.templateID {
                Toggle(NSLocalizedString("Start this VM at login", comment: ""),
                       isOn: $draft.bootAtStartup)

                // A grouped Form draws an empty TextField borderless and
                // right-aligned — invisible until typed into. The prompt
                // makes the field visible.
                let notes = TextField(NSLocalizedString("Notes (optional)", comment: "Profile notes field label"),
                                      text: $draft.comments,
                                      prompt: Text(NSLocalizedString("Add a note about this workspace",
                                                                     comment: "Profile notes field placeholder")),
                                      axis: .vertical)
                    .lineLimit(2...6)
                #if os(macOS)
                // Markdown wants its lines: Shift-Return adds one.
                notes.shiftReturnInsertsNewline()
                #else
                notes
                #endif
            }

            // Delegation / @nickname reach: one machine's own policy.
            if draft.id != ProfileStore.templateID {
                Section { agentReachSection }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        #else
        VStack(alignment: .leading, spacing: 16) {
            if draft.id != ProfileStore.templateID {
                LabeledContent(NSLocalizedString("Name", comment: "Profile name field label")) {
                    TextField("", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 320)
                }
            }
            LabeledContent(NSLocalizedString("Color", comment: "Profile color picker label")) {
                colorPicker.labelsHidden()
            }
            LabeledContent(NSLocalizedString("When closing the window", comment: "")) {
                closeActionPicker.labelsHidden()
            }
            memorySaverToggle
            LabeledContent(NSLocalizedString("When a task is approved", comment: "task finish preference")) {
                taskFinishPicker.labelsHidden()
            }
            LabeledContent(NSLocalizedString("Check finished tasks", comment: "task check preference")) {
                taskCheckPicker.labelsHidden()
            }
            LabeledContent(NSLocalizedString("Kimi approvals", comment: "Kimi approvals setting")) {
                kimiApprovalsPicker.labelsHidden()
            }
            if draft.id != ProfileStore.templateID {
                Toggle(NSLocalizedString("Start this VM at login", comment: ""),
                       isOn: $draft.bootAtStartup)
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("Notes (optional)", comment: "Profile notes field label"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("", text: $draft.comments, axis: .vertical)
                        .lineLimit(2...6)
                        .textFieldStyle(.roundedBorder)
                }
                Divider()
                agentReachSection
            }
        }
        #endif
    }

    /// Memory saver (`Profile.memorySaver`): shut the VM down when idle.
    private var memorySaverToggle: some View {
        Toggle(isOn: $draft.memorySaver) {
            HStack(spacing: 6) {
                Text(NSLocalizedString("Memory saver", comment: "workspace setting: shut the VM down when idle"))
                InfoTip(verbatim: NSLocalizedString("When nothing has run in this workspace for 30 seconds — every agent idle, no other program, no container, no window showing it — its VM shuts down to give its memory back. Its sessions stay ready: your next message starts it again, and each agent picks its conversation up where it left off.",
                                                    comment: "Memory saver setting: explanation"))
            }
        }
    }

    /// How an approved coding task leaves the board. In Preferences (the
    /// template) it's the app-wide default; in a workspace, an override
    /// ("App default" follows Preferences).
    @ViewBuilder
    private var taskFinishPicker: some View {
        if draft.id == ProfileStore.templateID {
            Picker(NSLocalizedString("When a task is approved", comment: "task finish preference"),
                   selection: Binding(get: { draft.taskFinish ?? .merge },
                                      set: { draft.taskFinish = $0 })) {
                ForEach(TaskFinish.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .help(NSLocalizedString("What Review's main button does for a coding task: merge it into the branch it came from, or open a pull request. Each workspace and each task can choose otherwise.", comment: "task finish preference"))
        } else {
            Picker(NSLocalizedString("When a task is approved", comment: "task finish preference"),
                   selection: $draft.taskFinish) {
                Text(String(format: NSLocalizedString("App default (%@)", comment: "task finish preference"),
                            TaskFinish.appDefault.label))
                    .tag(TaskFinish?.none)
                ForEach(TaskFinish.allCases, id: \.self) { Text($0.label).tag(TaskFinish?.some($0)) }
            }
            .pickerStyle(.menu)
            .help(NSLocalizedString("What Review's main button does for coding tasks in this workspace. Each task can still choose otherwise.", comment: "task finish preference"))
        }
    }

    /// Whether a second agent checks finished coding tasks: the app-wide
    /// default in Preferences, an override in a workspace.
    @ViewBuilder
    private var taskCheckPicker: some View {
        let label = HStack(spacing: 6) {
            Text(NSLocalizedString("Check finished tasks", comment: "task check preference"))
            InfoTip(verbatim: TaskChecking.explanation)
        }
        if draft.id == ProfileStore.templateID {
            Toggle(isOn: Binding(get: { draft.taskCheck ?? false },
                                 set: { draft.taskCheck = $0 ? true : nil })) { label }
        } else {
            Picker(selection: $draft.taskCheck) {
                Text(String(format: NSLocalizedString("App default (%@)", comment: "task finish preference"),
                            TaskChecking.label(TaskChecking.appDefault)))
                    .tag(Bool?.none)
                Text(TaskChecking.label(true)).tag(Bool?.some(true))
                Text(TaskChecking.label(false)).tag(Bool?.some(false))
            } label: { label }
            .pickerStyle(.menu)
        }
    }

    /// The machine's other sources of models, for the sizes.
    private var taskModelGroups: [TaskModelGroup] {
        #if os(macOS)
        if let remote = localModelsRemoteAny as? RemoteModelBackend { return remote.taskModelGroups() }
        return TaskRoute.groups(ModelSettingsStore.shared.settings)
        #else
        return []
        #endif
    }

    /// The model each task size means: the app's choice, in Preferences.
    @ViewBuilder
    private var taskModelRows: some View {
        if draft.id == ProfileStore.templateID {
            TaskModelRows(chosen: $draft.taskModels, groups: taskModelGroups)
        }
    }

    /// How much Kimi Code asks before acting in this workspace. Never Ask
    /// by default: the VM and the host-side guardrails are the boundary.
    @ViewBuilder
    private var kimiApprovalsPicker: some View {
        Picker(NSLocalizedString("Kimi approvals", comment: "Kimi approvals setting"),
               selection: $draft.kimiApprovals) {
            ForEach(KimiApprovals.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.menu)
        .help(NSLocalizedString("Never ask: Kimi Code runs every command, edit and tool without stopping, and decides its own questions and plans — the workspace's VM and Bromure's guardrails are the safety boundary. Ask before sensitive actions (Kimi's “Ask When Needed” mode): ordinary commands and edits still run without asking; Kimi stops only before touching sensitive files (such as .env or SSH keys), running dangerous commands (such as rm -rf), or leaving Plan mode, and when it has a question for you. Applies from the next start or resume.", comment: "Kimi approvals setting"))
    }

    @ViewBuilder
    private var colorPicker: some View {
        Picker(NSLocalizedString("Color", comment: "Profile color picker label"),
               selection: $draft.color) {
            ForEach(ProfileColor.allCases, id: \.self) { c in
                HStack {
                    Circle().fill(c.swiftUIColor.gradient).frame(width: 12, height: 12)
                    Text(c.label)
                }
                .tag(c)
            }
        }
        .pickerStyle(.menu)
    }

    /// Choose what happens when the user closes a session window:
    /// suspend (save RAM to disk for instant resume — default), shut down
    /// (clean ACPI poweroff), or ask each time.
    @ViewBuilder
    private var closeActionPicker: some View {
        Picker(NSLocalizedString("When closing the window", comment: ""),
               selection: $draft.closeAction) {
            ForEach(Profile.CloseAction.allCases, id: \.self) { action in
                Text(action.displayName).tag(action)
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enable each agent you want available in this workspace. The one marked **Primary** auto-launches in the first tab; other enabled agents are installed and authenticated but you run them on demand from a new tab.")
                .font(.caption)
                .foregroundStyle(.secondary)

            // Local models the user can pin a tool to — the installed ones
            // (download more in the Local Models section). Empty → the
            // "Local model" auth option is greyed out, UNLESS a custom
            // engine (vLLM/Ollama/…) serves this workspace: its models live
            // on the server, not in the on-disk catalog.
            let localModels = installedLocalModels
            let externalEngineHost = draft.localEngineBaseURL
                .map { $0.host ?? $0.absoluteString }
            // The single model every "Local model" agent uses — the one
            // selected in the Local Models pane. Agents no longer pick
            // their own; this is shown read-only on each card. On a custom
            // engine the id is the server's own (no catalog entry), shown
            // verbatim.
            let activeLocalModelName = localModels
                .first(where: { $0.id == draft.activeModelID })?.displayName
                ?? (externalEngineHost != nil ? draft.activeModelID : nil)

            ForEach(hostOffer.tools(), id: \.self) { t in
                let sub = subscriptionInfo(for: t)
                ToolConfigCard(
                    tool: t,
                    isPrimary: draft.tool == t,
                    isEnabled: isToolEnabled(t),
                    spec: bindingForTool(t),
                    localModels: localModels,
                    externalEngineHost: externalEngineHost,
                    activeLocalModelName: activeLocalModelName,
                    bedrockModelID: $draft.bedrockModelID,
                    onToggleEnabled: { setToolEnabled(t, enabled: $0) },
                    onMakePrimary: { setPrimary(t) },
                    profileDirHint: profileDirHint,
                    subscriptionRegisteredAt: sub.savedAt,
                    subscriptionReauthRequiredAt: sub.reauthAt,
                    onRegisterSubscription: sub.onRegister,
                    onForgetSubscription: sub.onForget
                )
            }
        }
        // Re-read registration status when a register/forget completes (it runs
        // in a separate window), so the inline controls flip without reopening.
        .onReceive(NotificationCenter.default.publisher(
            for: .bromureSubscriptionStoresChanged)) { _ in
            subscriptionRefreshTick &+= 1
        }
    }

    /// Per-tool subscription registration status + actions, routed to the
    /// matching account closures supplied by the host. The savedAt closures are
    /// re-read on every render (bumped by `subscriptionRefreshTick`).
    private func subscriptionInfo(for tool: Profile.Tool)
        -> (savedAt: Date?, reauthAt: Date?, onRegister: (() -> Void)?, onForget: (() -> Void)?) {
        _ = subscriptionRefreshTick   // tie re-render to the refresh counter
        switch tool {
        case .claude: return (claudeAccountSavedAt?(), claudeReauthRequiredAt?(),
                              onRegisterClaude, onForgetClaude)
        case .codex:  return (codexAccountSavedAt?(), codexReauthRequiredAt?(),
                              onRegisterCodex, onForgetCodex)
        case .grok:   return (grokAccountSavedAt?(), grokReauthRequiredAt?(),
                              onRegisterGrok, onForgetGrok)
        case .kimi:   return (kimiAccountSavedAt?(), kimiReauthRequiredAt?(),
                              onRegisterKimi, onForgetKimi)
        // Hermes's subscription is Nous Portal's sign-in.
        case .hermes: return (nousAccountSavedAt?(), nousReauthRequiredAt?(),
                              onRegisterNous, onForgetNous)
        // omp is API-key only (no OAuth subscription) — nothing to register.
        // Muse Code: API key only until its Meta sign-in is kept on the host.
        case .omp, .muse: return (nil, nil, nil, nil)
        }
    }

    /// Which workspaces the agents here may reach: every one (a new
    /// workspace's default), or, with that off, only the ones ticked.
    /// Directional — the other workspace's own setting says whether its
    /// agents can reach back.
    @ViewBuilder
    private var agentReachSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reach")
                .font(.headline)
            Text("Agents in this workspace can hand work to agents elsewhere (a delegation runs in the other workspace) and ask a session there by its @nickname; files travel along. Which workspaces they may reach:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: Binding(
                get: { draft.agentReach == nil },
                set: { draft.agentReach = $0 ? nil : [] })) {
                Text("Every workspace")
            }
            .toggleStyle(.switch)
            if draft.agentReach != nil {
                if draft.agentReach?.isEmpty == true, !siblingWorkspaces.isEmpty {
                    Text("Agents here reach no other workspace until you tick one below (or turn on Every workspace).")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if siblingWorkspaces.isEmpty {
                    Text("No other workspace yet — agents here can only reach each other.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(siblingWorkspaces) { w in
                        Toggle(isOn: Binding(
                            get: { draft.agentReach?.contains(w.id) ?? false },
                            set: { on in
                                var set = draft.agentReach ?? []
                                if on { if !set.contains(w.id) { set.append(w.id) } }
                                else { set.removeAll { $0 == w.id } }
                                draft.agentReach = set
                            })) {
                            Text(w.name)
                        }
                        .toggleStyle(.switch)
                        .padding(.leading, 12)
                    }
                }
            }
        }
    }

    // MARK: - Fusion pane

    /// The draft as Fusion sees it: the workspace's effective model settings
    /// (Preferences › Models, or the remote's, with this workspace's override
    /// resolved over them) projected on — the same projection the launch
    /// staging and `makeFusionConfig` use. Legacy per-workspace credentials
    /// remain for providers the settings don't register. Read-only: Fusion
    /// choices are still written to `draft`.
    private var fusionEffectiveDraft: Profile {
        #if os(macOS)
        let settings: ModelSettings
        switch resolvedModelsPane {
        case .globalStore:           settings = ModelSettingsStore.shared.effective(for: draft)
        case .remoteGlobal:          settings = draft.modelOverride?.resolved(over: remoteGlobalDraft) ?? remoteGlobalDraft
        case .workspace(let global): settings = draft.modelOverride?.resolved(over: global) ?? global
        }
        let hooks = modelsSubscriptionHooks
        let subscribed = Set([ModelProvider.anthropic, .openai, .xai, .moonshot, .nous]
            .filter { hooks.savedAt($0) != nil })
        return draft.overlaidWithGlobalModels(settings, subscribed: subscribed)
        #else
        return draft
        #endif
    }

    @ViewBuilder
    private var fusionSection: some View {
        let effective = fusionEffectiveDraft
        let usable = effective.fusionUsableProviders
        // Installed local models, available as a fuse leg / judge backend.
        let localModels = installedLocalModels
        VStack(alignment: .leading, spacing: 12) {
            // Blurb.
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill").foregroundStyle(.yellow)
                    Text("Fusion").font(.body.weight(.semibold))
                    Text("BETA").font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange, in: Capsule())
                }
                Text("When engaged, Fusion answers each prompt with **multiple** models at once, has a judge model map where they agree, conflict, and each shine, then synthesizes a single best reply — delivered to Claude Code as if one model wrote it. Engage it per session from the ⚡ in the toolbar, shown while a machine's terminal tab is on screen.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Fusion runs on the **Claude Code** session (it intercepts Claude's API). It needs at least two configured agents below.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            // Models to fuse.
            Text("Models to fuse").font(.subheadline.weight(.medium))
            Text("Your Claude Code session is always one of the fused models; pick the others.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(hostOffer.tools().filter { $0 != .hermes }, id: \.self) { t in
                let ok = usable.contains(t)
                Toggle(isOn: Binding(
                    get: { draft.fusionLegs.contains(t) && ok },
                    set: { on in
                        if on { draft.fusionLegs.insert(t) } else { draft.fusionLegs.remove(t) }
                    })) {
                    HStack(spacing: 6) {
                        Image(systemName: t.sfSymbol).foregroundStyle(ok ? .primary : .secondary)
                        Text(fusionBackendLabel(t))
                        if !ok {
                            Group {
                                if t == .omp {
                                    Text("— needs an Anthropic, OpenAI or xAI API key for Oh My Pi (set it in Preferences › Models)")
                                } else {
                                    Text("— no cloud credential (set one up in Preferences › Models)")
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .platformCheckboxToggle()
                .disabled(!ok)
            }
            // Local model leg.
            fusionLocalLegRow(localModels: localModels)

            if !effective.fusionConfigurable {
                Text("Pick at least two models to fuse — your Claude Code session counts as one, so add one more (a cloud agent or a local model).")
                    .font(.caption).foregroundStyle(.orange)
            }

            Divider()

            // Judge.
            Text("Judge").font(.subheadline.weight(.medium))
            Text("The model that weighs the drafts and writes the final answer.")
                .font(.caption).foregroundStyle(.secondary)
            fusionJudgePickers(usable: usable, localModels: localModels)
        }
        .onAppear {
            ensureFusionJudgeDefaults(usable: usable)
            if usesExternalEngine, externalEngineModels.isEmpty {
                probeExternalEngineModels()
            }
        }
    }

    /// Backend-flavoured label for a cloud leg.
    private func fusionBackendLabel(_ t: Profile.Tool) -> String {
        switch t {
        case .claude: return NSLocalizedString("Claude Code (Anthropic) — your session", comment: "Fusion cloud leg label for the primary Claude session")
        case .codex:  return NSLocalizedString("Codex (OpenAI)", comment: "Fusion cloud leg label")
        case .grok:   return NSLocalizedString("Grok (xAI)", comment: "Fusion cloud leg label")
        case .kimi:   return NSLocalizedString("Kimi Code (Moonshot AI)", comment: "Fusion cloud leg label")
        case .omp:    return NSLocalizedString("Oh My Pi", comment: "Fusion cloud leg label")
        case .hermes: return NSLocalizedString("Hermes Agent", comment: "Fusion cloud leg label")
        case .muse:   return NSLocalizedString("Muse Code (Meta)", comment: "Fusion cloud leg label")
        }
    }

    /// The "Local model" fuse-leg row: a checkbox + model picker. Greyed out
    /// when no local model is installed AND no custom engine is configured;
    /// on a custom engine the model is one the SERVER serves (probed list,
    /// or a hand-typed id when the probe found nothing).
    @ViewBuilder
    private func fusionLocalLegRow(localModels: [CatalogModel]) -> some View {
        if localModels.isEmpty && !usesExternalEngine {
            HStack(spacing: 6) {
                Image(systemName: "cpu").foregroundStyle(.secondary)
                Text("Local model").foregroundStyle(.secondary)
                Text("— download one in Preferences › Models")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .opacity(0.6)
        } else {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(
                    // != nil, not !isEmpty: on a custom engine the default can
                    // be "" (probe pending, nothing typed yet) and the box
                    // must stay latched while the user types the id.
                    get: { draft.fusionLocalLeg != nil },
                    set: { on in
                        draft.fusionLocalLeg = on
                            ? (draft.fusionLocalLeg ?? localModels.first?.id
                               ?? draft.activeModelID ?? externalEngineModels.first ?? "")
                            : nil
                    })) {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu").foregroundStyle(.mint)
                        Text("Local model")
                    }
                }
                .platformCheckboxToggle()
                if draft.fusionLocalLeg != nil {
                    fusionLocalModelChooser("", localModels: localModels,
                                            selection: $draft.fusionLocalLeg)
                        .frame(maxWidth: 220)
                }
            }
        }
    }

    /// Provider + model pickers for the judge. Backends are the usable cloud
    /// providers plus "Local" (when a local model is installed or a custom
    /// engine is configured); cloud model lists are fetched live, local lists
    /// come from the installed catalog or the custom engine's /v1/models.
    @ViewBuilder
    private func fusionJudgePickers(usable: [Profile.Tool], localModels: [CatalogModel]) -> some View {
        HStack(spacing: 8) {
            Picker("Provider", selection: Binding(
                get: { draft.fusionJudgeLocal ? "local"
                        : (draft.fusionJudgeProvider?.rawValue ?? usable.first?.rawValue ?? "") },
                set: { tag in
                    if tag == "local" {
                        draft.fusionJudgeLocal = true
                        if draft.fusionJudgeModel == nil {
                            draft.fusionJudgeModel = draft.fusionLocalLeg ?? localModels.first?.id
                                ?? draft.activeModelID ?? externalEngineModels.first
                        }
                    } else {
                        draft.fusionJudgeLocal = false
                        draft.fusionJudgeProvider = Profile.Tool(rawValue: tag)
                        draft.fusionJudgeModel = nil
                        fusionJudgeModels = []
                        loadFusionJudgeModels()
                    }
                })) {
                ForEach(usable, id: \.self) { Text(fusionBackendLabel($0)).tag($0.rawValue) }
                if !localModels.isEmpty || usesExternalEngine { Text("Local").tag("local") }
            }
            .frame(maxWidth: 200)

            if draft.fusionJudgeLocal {
                fusionLocalModelChooser(NSLocalizedString("Model", comment: "fusion judge model"),
                                        localModels: localModels,
                                        selection: $draft.fusionJudgeModel)
            } else {
                if fusionJudgeModelsLoading { ProgressView().controlSize(.small) }
                Picker("Model", selection: Binding(
                    get: { draft.fusionJudgeModel ?? "" },
                    set: { draft.fusionJudgeModel = $0.isEmpty ? nil : $0 })) {
                    Text("(default)").tag("")
                    ForEach(fusionJudgeModels, id: \.self) { Text($0).tag($0) }
                    if let m = draft.fusionJudgeModel, !fusionJudgeModels.contains(m) {
                        Text(m).tag(m)
                    }
                }
            }
        }
        .disabled(usable.isEmpty && localModels.isEmpty && !usesExternalEngine)
    }

    private func ensureFusionJudgeDefaults(usable: [Profile.Tool]) {
        if !draft.fusionJudgeLocal && draft.fusionJudgeProvider == nil {
            draft.fusionJudgeProvider = usable.first
        }
        if !draft.fusionJudgeLocal && fusionJudgeModels.isEmpty { loadFusionJudgeModels() }
    }

    /// Fetch the cloud model list for the current judge provider via the host.
    /// (A local judge picks from the installed catalog, no fetch needed.)
    private func loadFusionJudgeModels() {
        let effective = fusionEffectiveDraft
        guard !draft.fusionJudgeLocal,
              let provider = draft.fusionJudgeProvider ?? effective.fusionUsableProviders.first,
              let fetch = onFetchFusionModels else { return }
        let spec = effective.allToolSpecs.first { $0.tool == provider }
        fusionJudgeModelsLoading = true
        fetch(provider, spec?.authMode ?? .token, spec?.apiKey) { models in
            fusionJudgeModels = models
            fusionJudgeModelsLoading = false
        }
    }

    /// The currently-applied set of enabled tools = primary + additional.
    private func isToolEnabled(_ t: Profile.Tool) -> Bool {
        t == draft.tool || draft.additionalTools.contains(where: { $0.tool == t })
    }

    /// Two-way binding to a tool's ToolSpec slot in `draft`. Reads return
    /// either the primary's spec or the matching additional entry; writes
    /// route to whichever slot the tool currently occupies. If the tool
    /// isn't enabled, reads return defaults and writes are no-ops (the UI
    /// disables editing in that case anyway).
    private func bindingForTool(_ t: Profile.Tool) -> Binding<Profile.ToolSpec> {
        Binding(
            get: {
                if t == self.draft.tool {
                    return Profile.ToolSpec(
                        tool: t,
                        authMode: self.draft.authMode,
                        apiKey: self.draft.apiKey,
                        localModelID: self.draft.activeModelID,
                        requireApproval: self.draft.apiKeyRequiresApproval,
                        ompProvider: self.draft.ompProvider,
                        ompBaseURL: self.draft.ompBaseURL,
                        ompModel: self.draft.ompModel)
                }
                if let s = self.draft.additionalTools.first(where: { $0.tool == t }) {
                    return s
                }
                return Profile.ToolSpec(tool: t)
            },
            set: { newValue in
                if t == self.draft.tool {
                    self.draft.authMode = newValue.authMode
                    self.draft.apiKey   = newValue.apiKey
                    self.draft.activeModelID = newValue.localModelID
                    self.draft.apiKeyRequiresApproval = newValue.requireApproval
                    self.draft.ompProvider = newValue.ompProvider
                    self.draft.ompBaseURL  = newValue.ompBaseURL
                    self.draft.ompModel    = newValue.ompModel
                } else if let i = self.draft.additionalTools.firstIndex(where: { $0.tool == t }) {
                    self.draft.additionalTools[i] = newValue
                }
                if newValue.tool == .claude {
                    self.draft.bedrockEnabled = newValue.authMode == .bedrock
                }
            }
        )
    }

    private func setToolEnabled(_ t: Profile.Tool, enabled: Bool) {
        if enabled {
            // Already primary or already in additionals → nothing to do.
            if t == draft.tool { return }
            if !draft.additionalTools.contains(where: { $0.tool == t }) {
                draft.additionalTools.append(Profile.ToolSpec(tool: t))
            }
        } else {
            // Disabling primary: promote some other enabled tool to primary
            // first; if none, we refuse (every profile must have ≥1 tool).
            if t == draft.tool {
                guard let next = draft.additionalTools.first else { return }
                draft.additionalTools.removeAll { $0.tool == next.tool }
                draft.tool     = next.tool
                draft.authMode = next.authMode
                draft.apiKey   = next.apiKey
            } else {
                draft.additionalTools.removeAll { $0.tool == t }
            }
        }
    }

    /// Swap the named tool into the primary slot, demoting the current
    /// primary into additionals (preserving its auth mode + key).
    private func setPrimary(_ t: Profile.Tool) {
        guard t != draft.tool else { return }
        // Snapshot the current primary so we can demote it.
        let oldPrimary = Profile.ToolSpec(
            tool: draft.tool, authMode: draft.authMode, apiKey: draft.apiKey
        )
        // Pull the new primary out of additionals (creating a default
        // entry if the user hadn't enabled it yet — common when they
        // click "Make primary" on a disabled card).
        let newPrimary: Profile.ToolSpec
        if let existing = draft.additionalTools.first(where: { $0.tool == t }) {
            newPrimary = existing
            draft.additionalTools.removeAll { $0.tool == t }
        } else {
            newPrimary = Profile.ToolSpec(tool: t)
        }
        // Promote.
        draft.tool     = newPrimary.tool
        draft.authMode = newPrimary.authMode
        draft.apiKey   = newPrimary.apiKey
        // Demote the old primary into additionals.
        draft.additionalTools.insert(oldPrimary, at: 0)
    }

    @ViewBuilder
    private var foldersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add your personal projects and folders to mount in this workspace. Each one keeps its name inside, and you can add up to 8.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if draft.folderPaths.isEmpty {
                Text("No folders shared.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ForEach(Array(draft.folderPaths.enumerated()), id: \.offset) { (idx, path) in
                    let readOnly = draft.isFolderReadOnly(path)
                    HStack(spacing: 6) {
                        Image(systemName: readOnly ? "lock.fill" : "folder")
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .font(.callout)
                            Text(path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Toggle(NSLocalizedString("Read-only", comment: "shared folder: the VM may only read it"),
                               isOn: Binding(
                                get: { draft.isFolderReadOnly(path) },
                                set: { on in
                                    draft.readOnlyFolderPaths.removeAll { Profile.isReadOnly(path, keys: [Profile.folderKey($0)]) }
                                    if on { draft.readOnlyFolderPaths.append(path) }
                                }))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .font(.caption)
                            .help(NSLocalizedString("The workspace can read this folder but not change it — enforced by the hypervisor, so nothing in the VM can write to it. Takes effect at the next start.",
                                                    comment: "shared folder read-only switch tooltip"))
                        Button {
                            draft.readOnlyFolderPaths.removeAll { Profile.isReadOnly(path, keys: [Profile.folderKey($0)]) }
                            draft.folderPaths.remove(at: idx)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(Color.platformTextBackground,
                                in: RoundedRectangle(cornerRadius: 6))
                }
            }

            HStack {
                Spacer()
                Button {
                    addFolder()
                } label: {
                    Label("Add folder…", systemImage: "plus")
                }
                .disabled(draft.folderPaths.count >= 8)
            }
        }
        .sheet(isPresented: $showHostFolders) {
            if let hostFolders { HostFolderPicker(source: hostFolders, onPick: shareFolder) }
        }
    }

    /// Config files carried over whole by the setup wizard. Listed so the user
    /// can see what a scan actually put in the VM — and drop any of it.
    @ViewBuilder
    private var importedFilesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Imported Config Files").font(.headline)
            ForEach(draft.importedConfigFiles) { f in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("~/" + f.path).font(.system(size: 12, design: .monospaced))
                        Text(importedFileSubtitle(f))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        draft.importedConfigFiles.removeAll { $0.path == f.path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(Text("Remove this file from the workspace"))
                }
                .padding(8)
                .background(Color.platformTextBackground, in: RoundedRectangle(cornerRadius: 6))
            }
            Text("Copied into the VM as-is. Secrets were left out — those come in as credentials above, so the VM only ever sees a fake.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func importedFileSubtitle(_ f: ImportedConfigFile) -> String {
        var bits = [String(format: NSLocalizedString("%d setting(s)", comment: ""),
                           ConfigScan.settingCount(f.contents))]
        if f.strippedSecrets > 0 {
            bits.append(String(format: NSLocalizedString("%d secret(s) left out", comment: ""),
                               f.strippedSecrets))
        }
        if !f.disabled.isEmpty {
            bits.append(String(format: NSLocalizedString("%@ disabled", comment: "setting names"),
                               f.disabled.joined(separator: ", ")))
        }
        return bits.joined(separator: " · ")
    }

    @ViewBuilder
    private var credentialsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Git identity (always visible — short, used by ~all profiles, and
            // carries no secret so it isn't a "credential" in the list below).
            VStack(alignment: .leading, spacing: 6) {
                Text("Git Identity").font(.headline)
                TextField("user.name", text: $draft.gitUserName, prompt: Text("Your Name"))
                    .textFieldStyle(.roundedBorder)
                TextField("user.email", text: $draft.gitUserEmail, prompt: Text(verbatim: "you@example.com"))
                    .textFieldStyle(.roundedBorder)
                Text("Written to ~/.gitconfig in the VM. Leave both blank to keep git's defaults.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if !draft.importedConfigFiles.isEmpty {
                Divider()
                importedFilesSection
            }

            Divider()

            // Only what's configured — grouped by category. Real values stay on
            // the host; the "ask before use" control lives in the Guardrails pane.
            // A remote/redacted profile has its secrets blanked, so use the
            // server-computed ref list to enumerate (else every cred would hide).
            let groups = draft.credentialsByCategory(remoteCredentialRefs ?? draft.configuredCredentials())
            if groups.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "key.slash").font(.title2).foregroundStyle(.secondary)
                    Text("No credentials yet").font(.subheadline.weight(.medium))
                    Text("Add an API key, token, or SSH key — or import an env file. Real values stay on your Mac; the VM only ever holds a fake.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 18)
            } else {
                ForEach(groups, id: \.0) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.0.title.uppercased())
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(group.1) { ref in configuredCredentialRow(ref) }
                    }
                }
            }

            HStack {
                Button { credSheet = .picker } label: {
                    Label("Add credential", systemImage: "plus")
                }
                Button { beginEnvImport() } label: {
                    Label("Import env file…", systemImage: "square.and.arrow.down")
                }
                Spacer()
            }
            .buttonStyle(.bordered).controlSize(.small).padding(.top, 2)

            #if os(macOS)
            if draft.usesOpenShellPolicy {
                Divider()
                OpenShellCredentialsSection(draft: $draft)
            }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One configured-credential summary row: icon, title, host(s), and an
    /// edit/remove menu. Tapping opens the type's editor (or Preferences › Models
    /// for agent API keys, which are configured there).
    @ViewBuilder
    private func configuredCredentialRow(_ ref: CredentialRef) -> some View {
        let hosts = draft.credentialHosts(ref)
        HStack(spacing: 8) {
            Image(systemName: ref.symbol).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(draft.credentialTitle(ref)).font(.subheadline)
                if !hosts.isEmpty {
                    Text(hosts.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Menu {
                Button(ref.editorType == .agents
                       ? NSLocalizedString("Edit in Models…", comment: "Credentials pane: agent API key row menu item; opens Preferences › Models")
                       : NSLocalizedString("Edit…", comment: "")) {
                    openCredentialEditor(ref)
                }
                if ref.editorType != .agents {
                    Button("Remove", role: .destructive) { removeCredential(ref) }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 22, height: 18).contentShape(Rectangle())
            }
            .platformBorderlessMenuStyle().fixedSize()
        }
        .padding(.vertical, 5).padding(.horizontal, 8)
        .background(Color.platformTextBackground.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { openCredentialEditor(ref) }
    }

    private func openCredentialEditor(_ ref: CredentialRef) {
        if ref.editorType == .agents {
            // Agent API keys live in the global model settings (Preferences ›
            // Models). Preferences and remote editors switch their own pane; a
            // local workspace editor opens Preferences on that pane.
            #if os(macOS)
            if isLocalPreferences || targetsRemote {
                selectedCategory = .localModels
                return
            }
            Self.pendingPreferencesCategory = .localModels
            (NSApp.delegate as? ACAppDelegate)?.openPreferencesAction(nil)
            // Preferences was already open: its editor doesn't re-init. The
            // "preferences:" prefix keeps this workspace editor where it is.
            NotificationCenter.default.post(name: .bromureACSelectEditorCategory,
                                            object: "preferences:" + EditorCategory.localModels.rawValue)
            #else
            selectedCategory = .localModels
            #endif
        } else {
            credSheet = .editor(ref.editorType)
        }
    }

    private func removeCredential(_ ref: CredentialRef) {
        switch ref {
        case .git(let u):          draft.gitHTTPSCredentials.removeAll { $0.id == u }
        case .manual(let u):       draft.manualTokens.removeAll { $0.id == u }
        case .docker(let u):       draft.dockerRegistries.removeAll { $0.id == u }
        case .database(let u):     draft.httpDatabases.removeAll { $0.id == u }
        case .kube(let u):         draft.kubeconfigs.removeAll { $0.id == u }
        case .importedSSHKey(let u): draft.importedSSHKeys.removeAll { $0.id == u }
        case .aws:                 draft.awsCredentials = AWSCredentials()
        case .digitalOcean:        draft.digitalOceanToken = ""
        case .linear:              draft.linearToken = ""
        case .twilio:              draft.twilioCredential = TwilioCredential()
        case .managedSSHKey:       draft.sshPublicKey = nil; generateSSH = false
        case .primaryToolKey, .additionalTool: break   // configured in Preferences › Models
        }
    }


    private func databaseCount(_ engine: HTTPDatabaseEndpoint.Engine) -> Int {
        draft.httpDatabases.filter { $0.engine == engine && $0.isUsable }.count
    }

    // MARK: - Add / edit credential sheet

    @ViewBuilder
    private func credentialSheetView(_ sheet: CredentialSheet) -> some View {
        switch sheet {
        case .picker:          addCredentialPicker
        case .editor(let type): credentialEditorSheet(type)
        }
    }

    private var addCredentialPicker: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Add credential").font(.headline)
                Spacer()
                Button("Cancel") { credSheet = nil }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    // Agent API keys are configured in Preferences › Models, so the
                    // picker offers everything else.
                    ForEach(CredentialEditorType.allCases.filter { $0 != .agents }) { type in
                        Button { credSheet = .editor(type) } label: {
                            HStack(spacing: 11) {
                                Image(systemName: type.symbol)
                                    .foregroundStyle(.tint).frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(type.title).font(.subheadline.weight(.medium))
                                    Text(type.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 9).padding(.horizontal, 14).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            Text(NSLocalizedString("Agent API keys (Anthropic, OpenAI, xAI, …) are configured in Preferences › Models.", comment: "add credential footer"))
                .font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .frame(width: 460, height: 520)
    }

    @ViewBuilder
    private func credentialEditorSheet(_ type: CredentialEditorType) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: type.symbol).foregroundStyle(.tint)
                Text(type.title).font(.headline)
                Spacer()
                Button("Done") { credSheet = nil }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    credentialEditorBody(type)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 560, height: 560)
    }

    @ViewBuilder
    private func credentialEditorBody(_ type: CredentialEditorType) -> some View {
        switch type {
        case .agents:
            EmptyView()
        case .git:
            VStack(alignment: .leading, spacing: 16) {
                gitProviderEditor("GitHub", "github.com", { isGitHub($0.host) })
                gitProviderEditor("GitLab", "gitlab.com", { isGitLab($0.host) })
                gitProviderEditor("Bitbucket", "bitbucket.org", { isBitbucket($0.host) })
            }
        case .ssh:          sshKeySubsection
        case .aws:          awsSubsection
        case .digitalOcean: digitalOceanSubsection
        case .linear:       linearSubsection
        case .twilio:       twilioSubsection
        case .kubernetes:   kubernetesSubsection
        case .docker:       dockerRegistriesSubsection
        case .database:
            VStack(alignment: .leading, spacing: 18) {
                databaseGroupEditor(.postgres)
                databaseGroupEditor(.mysql)
                databaseGroupEditor(.mongoDataAPI)
                databaseGroupEditor(.clickHouse)
                databaseGroupEditor(.elasticsearch)
            }
        case .manual:       otherTokensSubsection
        }
    }

    @ViewBuilder
    private func gitProviderEditor(_ name: String, _ host: String,
                                   _ filter: @escaping (GitHTTPSCredential) -> Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.subheadline.weight(.semibold))
            gitTokenSubsection(displayName: name, defaultHost: host, filter: filter)
        }
    }

    @ViewBuilder
    private func databaseGroupEditor(_ engine: HTTPDatabaseEndpoint.Engine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(engine.displayName).font(.subheadline.weight(.semibold))
            databaseSubsection(engine)
        }
    }

    // MARK: - Import env file

    private func beginEnvImport() { showEnvFileImporter = true }

    /// Debug/screenshot hook: present a Credentials-pane sheet without a click.
    /// "picker", "editor:<type>", or "envimport" (with synthesized demo rows).
    private func presentDebugCredentialSheet(_ spec: String) {
        switch spec {
        case "picker":
            credSheet = .picker
        case "envimport":
            // Drive the REAL parse→classify→populate path with a sample file.
            // Deferred off the notification tick so the state set lands in a
            // clean update cycle (the file-picker flow already does this).
            let sample = """
                export OPENAI_API_KEY=sk-proj-abcdef1234567890
                export GH_TOKEN='ghp_wxyz9876543210'
                AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE
                GRRR_ANOTHER_KEY=s3cret-value-abcdef   # unknown service
                WIDGET_TOKEN="wgt_0123456789"
                """
            importEnvText(sample, fileName: "sample.env")
        default:
            if spec.hasPrefix("editor:"),
               let t = CredentialEditorType(rawValue: String(spec.dropFirst("editor:".count))) {
                credSheet = .editor(t)
            }
        }
    }

    private func handleEnvFilePicked(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            importError = "Couldn't read \(url.lastPathComponent) as text."
            return
        }
        importEnvText(text, fileName: url.lastPathComponent)
    }

    /// Parse env text, classify against known credentials, and present the
    /// review sheet. Shared by the file picker and the debug hook.
    private func importEnvText(_ text: String, fileName: String) {
        let cls = EnvFileImport.classify(EnvFileImport.parse(text))
        let recognized: [EnvRecognizedRow] = cls.recognized.map { pair in
            let already = isSlotConfigured(pair.slot)
            return EnvRecognizedRow(
                slot: pair.slot, name: pair.variable.name, value: pair.variable.value,
                include: !already,
                note: already ? "Already configured — check to overwrite." : "",
                gitUsername: draft.gitUserName)
        }
        let unrecognized = cls.unrecognized.map { EnvUnrecognizedRow(name: $0.name, value: $0.value) }
        if recognized.isEmpty && unrecognized.isEmpty {
            importError = "No importable variables found in \(fileName)."
            return
        }
        envImport = EnvImportState(fileName: fileName,
                                   recognized: recognized, unrecognized: unrecognized)
        showEnvImport = true
    }

    private func isSlotConfigured(_ slot: EnvFileImport.Slot) -> Bool {
        switch slot {
        case .toolKey(let t):
            #if os(macOS)
            return agentKeyImportSettings.credential(ModelProvider.native(for: t))?.isUsable ?? false
            #else
            if draft.tool == t { return !(draft.apiKey ?? "").isEmpty }
            return draft.additionalTools.contains { $0.tool == t && !($0.apiKey ?? "").isEmpty }
            #endif
        case .gitToken(let host):
            return draft.gitHTTPSCredentials.contains { $0.host == host && $0.isUsable }
        case .digitalOcean: return !draft.digitalOceanToken.isEmpty
        case .linear:       return !draft.linearToken.isEmpty
        case .awsAccessKeyID, .awsSecretAccessKey, .awsSessionToken:
            return draft.awsCredentials.isUsable
        case .twilioSID, .twilioSecret:
            return draft.twilioCredential.isUsable
        }
    }



    private func applyEnvImport() {
        let state = envImport
        var awsAccess = "", awsSecret = "", awsSession = "", awsAny = false
        var twilioSID = "", twilioSecret = "", twilioAny = false
        for row in state.recognized where row.include {
            // A 1Password reference can't ride the typed-credential path (those
            // are never resolved host-side) — route it to a manual token, which
            // exports a fake and swaps in the op-resolved secret. Keep the tool
            // on token auth so it actually uses the exported key.
            if let opRef = OnePasswordCLI.reference(in: row.value) {
                draft.manualTokens.append(.init(
                    name: row.name, realValue: opRef, envVarName: row.name, hostFilters: []))
                if case .toolKey(let t) = row.slot, draft.tool == t { draft.authMode = .token }
                continue
            }
            switch row.slot {
            case .toolKey(let t):
                #if os(macOS)
                // Agent keys live in the model settings (Preferences › Models),
                // not the legacy per-workspace fields launch no longer reads.
                importAgentKey(row.value, for: t)
                #else
                if draft.tool == t {
                    draft.apiKey = row.value; draft.authMode = .token
                } else if let i = draft.additionalTools.firstIndex(where: { $0.tool == t }) {
                    draft.additionalTools[i].apiKey = row.value
                    draft.additionalTools[i].authMode = .token
                } else {
                    draft.additionalTools.append(.init(tool: t, authMode: .token, apiKey: row.value))
                }
                #endif
            case .gitToken(let host):
                let user = row.gitUsername.trimmingCharacters(in: .whitespaces)
                if let i = draft.gitHTTPSCredentials.firstIndex(where: { $0.host == host }) {
                    draft.gitHTTPSCredentials[i].token = row.value
                    if !user.isEmpty { draft.gitHTTPSCredentials[i].username = user }
                } else {
                    draft.gitHTTPSCredentials.append(.init(host: host, username: user, token: row.value))
                }
            case .digitalOcean: draft.digitalOceanToken = row.value
            case .linear:       draft.linearToken = row.value
            case .awsAccessKeyID:    awsAccess = row.value; awsAny = true
            case .awsSecretAccessKey: awsSecret = row.value; awsAny = true
            case .awsSessionToken:   awsSession = row.value; awsAny = true
            case .twilioSID:         twilioSID = row.value; twilioAny = true
            case .twilioSecret:      twilioSecret = row.value; twilioAny = true
            }
        }
        if awsAny {
            draft.awsCredentials.authMode = .staticKeys
            if !awsAccess.isEmpty { draft.awsCredentials.accessKeyID = awsAccess }
            if !awsSecret.isEmpty { draft.awsCredentials.secretAccessKey = awsSecret }
            if !awsSession.isEmpty { draft.awsCredentials.sessionToken = awsSession }
        }
        if twilioAny {
            if !twilioSID.isEmpty { draft.twilioCredential.sid = twilioSID }
            if !twilioSecret.isEmpty { draft.twilioCredential.secret = twilioSecret }
        }
        for row in state.unrecognized where row.include {
            let hosts = row.hostsText
                .split(whereSeparator: { $0 == "," || $0 == " " })
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            // Store the normalized bare `op://…` reference (never the secret)
            // when the value is a 1Password reference; otherwise the literal.
            let stored = OnePasswordCLI.reference(in: row.value) ?? row.value
            draft.manualTokens.append(.init(
                name: row.name, realValue: stored, envVarName: row.name, hostFilters: hosts))
        }
        showEnvImport = false
    }

    #if os(macOS)
    /// The model settings an imported agent API key lands in: this Mac's global
    /// store (Preferences or a local workspace — like onboarding's import), the
    /// remote's global draft (remote Preferences), or a remote workspace's own
    /// override layer (its global store lives on the server).
    private var agentKeyImportSettings: ModelSettings {
        switch resolvedModelsPane {
        case .remoteGlobal: return remoteGlobalDraft
        case .workspace(let global) where targetsRemote:
            return draft.modelOverride?.resolved(over: global) ?? global
        default: return ModelSettingsStore.shared.settings
        }
    }

    /// Put an imported agent API key on the agent's native provider, keeping
    /// the rest of that provider's credential.
    private func importAgentKey(_ key: String, for tool: Profile.Tool) {
        let provider = ModelProvider.native(for: tool)
        func put(_ s: inout ModelSettings) {
            if let i = s.providers.firstIndex(where: { $0.provider == provider }) {
                s.providers[i].apiKey = key
            } else {
                s.providers.append(ProviderCredential(provider: provider, apiKey: key))
            }
        }
        switch resolvedModelsPane {
        case .remoteGlobal: put(&remoteGlobalDraft)
        case .workspace where targetsRemote:
            var o = draft.modelOverride ?? ModelOverride()
            put(&o.settings)
            draft.modelOverride = o
        default: ModelSettingsStore.shared.update { put(&$0) }
        }
    }
    #endif

    // MARK: - Disclosure helper


    // MARK: - Per-provider host predicates

    private func isGitHub(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "github.com" || h.hasSuffix(".github.com")
    }
    private func isGitLab(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "gitlab.com" || h.hasPrefix("gitlab.")
    }
    private func isBitbucket(_ host: String) -> Bool {
        host.lowercased() == "bitbucket.org"
    }

    // MARK: - SSH

    @ViewBuilder
    private var sshKeySubsection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // ed25519 keypair (auto-generated, lives only on the host)
            VStack(alignment: .leading, spacing: 6) {
                Text("Bromure-generated keypair")
                    .font(.subheadline.weight(.semibold))
                if isNew {
                    Toggle("Generate an ed25519 keypair", isOn: $generateSSH)
                    Text("The public key will be displayed below after the workspace is saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let pub = draft.sshPublicKey {
                    HStack {
                        Text("ed25519 keypair on file.")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Toggle("Regenerate", isOn: $generateSSH)
                    }
                    Text("Public key (paste into github.com/settings/keys):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(pub)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.platformTextBackground)
                            .cornerRadius(6)
                    }
                    .frame(height: 70)
                    HStack {
                        Button("Copy") {
                            platformCopyToPasteboard(pub)
                        }
                        Button("Open GitHub keys page") {
                            if let url = URL(string: "https://github.com/settings/keys") {
                                platformOpenURL(url)
                            }
                        }
                        Spacer()
                    }
                } else {
                    Toggle("Generate an ed25519 keypair", isOn: $generateSSH)
                }
                if draft.sshPublicKey != nil || generateSSH {
                }
            }

            Divider()

            importedSSHKeysSubsection
        }
    }

    // MARK: - Git tokens (per provider, sharing one model)

    @ViewBuilder
    private func gitTokenSubsection(displayName: String,
                                    defaultHost: String,
                                    filter: @escaping (GitHTTPSCredential) -> Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Personal access tokens for git over HTTPS. Stored encrypted on the host; the proxy swaps them onto outbound requests so the VM only ever holds the fake. `gh` and `glab` pick up GH_TOKEN / GITLAB_TOKEN env automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)

            let entries = draft.gitHTTPSCredentials.enumerated()
                .filter { filter($0.element) }

            if entries.isEmpty {
                Text("No \(displayName) tokens configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                // Bind by credential ID, never by the enumerated index: two
                // filtered subsections (GitHub + GitLab) render disjoint slices
                // of the SAME array at once, so a `remove(at: idx)` in one left
                // the other's live rows holding stale original indices — the
                // next binding re-eval before the ForEach rebuilt subscripted
                // past the end and trapped (a silent process exit). An
                // id-keyed binding tolerates the array shifting under it.
                ForEach(entries.map(\.element), id: \.id) { cred in
                    HTTPSCredentialRow(
                        credential: gitCredentialBinding(id: cred.id),
                        onRemove: { draft.gitHTTPSCredentials.removeAll { $0.id == cred.id } },
                        onOpenTokenPage: openTokenPage(for:)
                    )
                }
            }

            HStack {
                Spacer()
                Button {
                    draft.gitHTTPSCredentials.append(
                        GitHTTPSCredential(host: defaultHost,
                                           username: gitUserNameSuggestion(),
                                           token: ""))
                    expandedCredsSections.insert(disclosureKey(for: defaultHost))
                } label: {
                    Label("Add token", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        }
    }
    /// A stable, id-keyed binding into `gitHTTPSCredentials` — safe to hold
    /// across array mutations (unlike an index binding). The getter returns a
    /// harmless empty credential if the row was just removed, so a stale
    /// closure re-eval can't trap.
    private func gitCredentialBinding(id: GitHTTPSCredential.ID) -> Binding<GitHTTPSCredential> {
        Binding(
            get: { draft.gitHTTPSCredentials.first { $0.id == id } ?? GitHTTPSCredential() },
            set: { v in
                if let i = draft.gitHTTPSCredentials.firstIndex(where: { $0.id == id }) {
                    draft.gitHTTPSCredentials[i] = v
                }
            })
    }

    private func disclosureKey(for host: String) -> String {
        if isGitHub(host)    { return "github" }
        if isGitLab(host)    { return "gitlab" }
        if isBitbucket(host) { return "bitbucket" }
        return ""
    }
    private func gitUserNameSuggestion() -> String {
        let n = draft.gitUserName.trimmingCharacters(in: .whitespaces)
        return (!n.isEmpty && !n.contains(" ")) ? n : ""
    }

    // MARK: - Kubernetes

    @ViewBuilder
    private var kubernetesSubsection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Each context produces a synthetic ~/.kube/config in the VM with throwaway client certs / placeholder bearer tokens. Real credentials live on the host; the proxy substitutes them on the wire when the VM talks to the API server. Exec-plugin contexts are polled on the host so kubectl always sees a fresh token.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if draft.kubeconfigs.isEmpty {
                Text("No Kubernetes contexts configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(draft.kubeconfigs.enumerated()), id: \.element.id) { (idx, _) in
                    KubeconfigRow(
                        entry: $draft.kubeconfigs[idx],
                        onRemove: { draft.kubeconfigs.remove(at: idx) }
                    )
                }
            }

            HStack {
                Spacer()
                #if os(macOS)
                Button {
                    importKubeconfigFile()
                } label: {
                    Label("Import file…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderless)
                #endif
                Button {
                    draft.kubeconfigs.append(KubeconfigEntry(name: "context-\(draft.kubeconfigs.count + 1)"))
                } label: {
                    Label("Add context", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    #if os(macOS)
    /// Open-panel + parse + append. Shows an error sheet if the file
    /// isn't a kubeconfig or YAML parsing failed.
    private func importKubeconfigFile() {
        let panel = NSOpenPanel()
        panel.title = NSLocalizedString("Import kubeconfig", comment: "")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = []  // anything — kubeconfigs have no canonical UTI
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kube", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let parsed = try KubeconfigImport.parse(text)
            if parsed.isEmpty {
                presentImportError("No contexts were found in this file.")
                return
            }
            draft.kubeconfigs.append(contentsOf: parsed)
        } catch {
            presentImportError(error.localizedDescription)
        }
    }

    private func presentImportError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Couldn't import kubeconfig", comment: "")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }
    #endif

    // MARK: - DigitalOcean

    @ViewBuilder
    private var digitalOceanSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Personal access token from cloud.digitalocean.com → API → Generate New Token. Injected into the VM as `DIGITALOCEAN_ACCESS_TOKEN` env + `~/.config/doctl/config.yaml` — `doctl auth init` is unnecessary, you're already logged in.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                SecureField("dop_v1_…", text: $draft.digitalOceanToken)
                    .textFieldStyle(.roundedBorder)
                Button {
                    if let url = URL(string: "https://cloud.digitalocean.com/account/api/tokens") {
                        platformOpenURL(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("Open DigitalOcean token page in your browser")
            }
        }
    }

    // MARK: - Linear

    @ViewBuilder
    private var linearSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Personal API key from linear.app → Settings → API. Injected into the VM as `LINEAR_API_KEY` env — the Linear SDK, MCP servers and CLI tools pick it up automatically. Swapped fake→real only on requests to linear.app.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                SecureField("lin_api_…", text: $draft.linearToken)
                    .textFieldStyle(.roundedBorder)
                Button {
                    if let url = URL(string: "https://linear.app/settings/api") {
                        platformOpenURL(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("Open Linear API settings in your browser")
            }
        }
    }

    // MARK: - Twilio

    @ViewBuilder
    private var twilioSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Account SID + Auth Token from console.twilio.com (or an API Key SID `SK…` + its secret). Injected into the VM as `TWILIO_ACCOUNT_SID` + `TWILIO_AUTH_TOKEN` env with a FAKE secret; the proxy swaps it to the real value on requests to twilio.com. The SID is identity (it rides in the request URL), so it isn't secret; the token is.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Account SID (AC…) or API Key SID (SK…)", text: $draft.twilioCredential.sid)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 6) {
                SecureField("Auth Token / API Key secret", text: $draft.twilioCredential.secret)
                    .textFieldStyle(.roundedBorder)
                Button {
                    if let url = URL(string: "https://console.twilio.com/") {
                        platformOpenURL(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("Open the Twilio Console in your browser")
            }
            requireApprovalToggle(isOn: $draft.twilioCredential.requireApproval)
        }
    }

    // MARK: - "Require approval to use" toggle

    /// Compact checkbox that flips a credential's `requireApproval`
    /// flag. When on, the host pops a consent dialog the first time
    /// any session tries to use the credential; the user picks 5 min /
    /// 1 hr / rest of session / deny. Off by default.
    @ViewBuilder
    private func requireApprovalToggle(isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(NSLocalizedString("Require approval to use", comment: ""))
                .font(.caption)
        }
        .platformCheckboxToggle()
        .controlSize(.small)
        .help(NSLocalizedString(
            "Pop a confirmation dialog the first time this credential is used in a session. Off by default.",
            comment: ""))
    }

    // MARK: - AWS

    @ViewBuilder
    private var awsSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(NSLocalizedString("Auth method", comment: ""),
                   selection: $draft.awsCredentials.authMode) {
                Text(NSLocalizedString("Static keys", comment: ""))
                    .tag(AWSAuthMode.staticKeys)
                Text(NSLocalizedString("SSO / Identity Center", comment: ""))
                    .tag(AWSAuthMode.ssoProfile)
            }
            .pickerStyle(.segmented)
            .padding(.bottom, 4)

            switch draft.awsCredentials.authMode {
            case .staticKeys:
                awsStaticKeysFields
            case .ssoProfile:
                awsSSOFields
            }

        }
    }

    @ViewBuilder
    private var awsStaticKeysFields: some View {
        Text("Access key + secret from IAM → Users → Security credentials. The real secret never reaches the VM at all — `~/.aws/config` points at a `credential_process` helper that vends the real access key with a *fake* secret, so the SDK signs a doomed request. The host's MITM proxy strips that signature and re-signs with the real material before the request leaves your Mac. `aws`, terraform, boto3 etc. work out of the box; if anything bypasses the proxy, AWS rejects with InvalidSignatureException — fail-closed.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        LabeledContent(NSLocalizedString("Access key ID", comment: "")) {
            TextField("AKIA…", text: $draft.awsCredentials.accessKeyID)
                .textFieldStyle(.roundedBorder)
                .textContentType(.username)
                .disableAutocorrection(true)
        }

        LabeledContent(NSLocalizedString("Secret access key", comment: "")) {
            SecureField("•••• ••••", text: $draft.awsCredentials.secretAccessKey)
                .textFieldStyle(.roundedBorder)
        }

        LabeledContent(NSLocalizedString("Session token", comment: "")) {
            SecureField(NSLocalizedString("Optional — STS only", comment: ""),
                        text: $draft.awsCredentials.sessionToken)
                .textFieldStyle(.roundedBorder)
        }

        LabeledContent(NSLocalizedString("Default region", comment: "")) {
            TextField("us-east-1", text: $draft.awsCredentials.region)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
        }

        HStack(spacing: 6) {
            Spacer()
            Button {
                if let url = URL(string: "https://console.aws.amazon.com/iam/home#/security_credentials") {
                    platformOpenURL(url)
                }
            } label: {
                Label(NSLocalizedString("Open IAM credentials page", comment: ""),
                      systemImage: "arrow.up.right.square")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
    }

    #if !os(macOS)
    /// SSO discovery reads ~/.aws on the machine that RUNS the workspaces; a
    /// mobile client can't browse the server's filesystem, so the profile is
    /// typed in directly (the host resolves it at session start, as always).
    @ViewBuilder
    private var awsSSOFields: some View {
        Text("Authenticate via AWS IAM Identity Center (SSO). Enter the SSO profile name as it appears in the server's ~/.aws/config; the server resolves it at session start.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        LabeledContent(NSLocalizedString("SSO profile", comment: "")) {
            TextField("my-sso-profile", text: $draft.awsCredentials.ssoProfileName)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
        }
        LabeledContent(NSLocalizedString("Default region", comment: "")) {
            TextField("us-east-1", text: $draft.awsCredentials.region)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
        }
    }
    #else
    @ViewBuilder
    private var awsSSOFields: some View {
        Text("Authenticate via AWS IAM Identity Center (SSO). Grant access to your ~/.aws directory, then select an SSO profile. On session start, if your cached token is expired, your browser will open for login.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if !awsFolderGranted {
            Button {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".aws", isDirectory: true)
                panel.message = NSLocalizedString(
                    "Grant Bromure read access to your AWS configuration directory.",
                    comment: "")
                panel.prompt = NSLocalizedString("Grant Access", comment: "")
                if panel.runModal() == .OK, let url = panel.url {
                    awsFolderGranted = true
                    discoveredSSOProfiles = AWSConfigParser.discover(
                        configPath: url.appendingPathComponent("config").path)
                }
            } label: {
                Label(NSLocalizedString("Grant access to ~/.aws", comment: ""),
                      systemImage: "folder.badge.plus")
            }
            .controlSize(.large)
        } else {
            HStack {
                Picker(NSLocalizedString("SSO profile", comment: ""),
                       selection: $draft.awsCredentials.ssoProfileName) {
                    Text("Select a profile…").tag("")
                    ForEach(discoveredSSOProfiles) { profile in
                        Text(profile.name).tag(profile.name)
                    }
                }
                .frame(maxWidth: 240)

                Button {
                    discoveredSSOProfiles = AWSConfigParser.discover()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(NSLocalizedString("Refresh profiles", comment: ""))
            }
            .onAppear {
                if discoveredSSOProfiles.isEmpty {
                    let found = AWSConfigParser.discover()
                    if !found.isEmpty {
                        discoveredSSOProfiles = found
                        awsFolderGranted = true
                    }
                }
            }
            .onChange(of: draft.awsCredentials.ssoProfileName) { _, newValue in
                if let match = discoveredSSOProfiles.first(where: { $0.name == newValue }) {
                    draft.awsCredentials.ssoAccountId = match.ssoAccountID
                    draft.awsCredentials.ssoRoleName = match.ssoRoleName
                    if draft.awsCredentials.region.isEmpty {
                        draft.awsCredentials.region = match.region
                    }
                }
            }
        }
    }
    #endif


    // MARK: - Container Registries (Docker / GHCR / GitLab CR / private)

    @ViewBuilder
    private var dockerRegistriesSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Per-registry HTTP Basic auth for `docker pull` / `docker push`. The real password is never written into the VM — bromure puts a fake `base64(\"<user>:<derived>\")` in `~/.docker/config.json`, and the proxy substitutes the real value on the wire when the request hits the matching registry host.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if draft.dockerRegistries.isEmpty {
                Text("No registries configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                ForEach(Array(draft.dockerRegistries.enumerated()), id: \.element.id) { (idx, _) in
                    DockerRegistryRow(
                        cred: $draft.dockerRegistries[idx],
                        onRemove: { draft.dockerRegistries.remove(at: idx) }
                    )
                    Divider()
                }
            }

            HStack {
                Menu {
                    Button("Docker Hub (docker.io)") {
                        addDockerRegistry(host: "docker.io")
                    }
                    Button("GitHub Container Registry (ghcr.io)") {
                        addDockerRegistry(host: "ghcr.io")
                    }
                    Button("GitLab Container Registry (registry.gitlab.com)") {
                        addDockerRegistry(host: "registry.gitlab.com")
                    }
                    Button("Quay (quay.io)") {
                        addDockerRegistry(host: "quay.io")
                    }
                    Divider()
                    Button(NSLocalizedString("Other host…", comment: "")) {
                        addDockerRegistry(host: "")
                    }
                } label: {
                    Label(NSLocalizedString("Add", comment: ""), systemImage: "plus")
                }
                .platformBorderlessMenuStyle()
                .fixedSize()

                #if os(macOS)
                Button {
                    importDockerConfigFile()
                } label: {
                    Label(NSLocalizedString("Import config.json…", comment: ""),
                          systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderless)
                .help(NSLocalizedString(
                    "Pull entries from an existing ~/.docker/config.json. Entries that delegate to credsStore / credHelpers are skipped — those passwords live in the OS keychain, not in the file.",
                    comment: ""))
                #endif

                Spacer()
            }
        }
    }

    private func addDockerRegistry(host: String) {
        draft.dockerRegistries.append(
            DockerRegistryCredential(host: host, username: "", password: ""))
    }

    // MARK: - HTTPS databases (Mongo Data API / ClickHouse / Elasticsearch)

    private func databaseBlurb(_ engine: HTTPDatabaseEndpoint.Engine) -> String {
        switch engine {
        case .mongoDataAPI:
            return "MongoDB Atlas Data API endpoints. The real API key never enters the VM — bromure injects a fake under your env var(s) and swaps it for the real key on requests to the endpoint host. Set the Guardrails mode under the Guardrails panel: deleteOne/deleteMany are destructive, insert/update are writes, find/aggregate are reads."
        case .clickHouse:
            return "ClickHouse HTTP-interface endpoints (self-hosted or Cloud). The real credential stays on the host; a fake rides in the VM. Guardrails classify the SQL: DROP/TRUNCATE/DELETE (and ALTER…DELETE) are destructive, INSERT/CREATE are writes, SELECT/SHOW are reads."
        case .elasticsearch:
            return "Elasticsearch endpoints. The real credential stays on the host. Guardrails classify by method + path: DELETE and _delete_by_query are destructive, _search/_count/_msearch are reads, _bulk/index/_update are writes."
        case .postgres:
            return "PostgreSQL servers. The agent connects to the real host with a fake password; Bromure signs in with the real one, records each statement in the trace, and applies the Guardrails mode: DROP/TRUNCATE/DELETE are destructive, INSERT/UPDATE/CREATE are writes, SELECT is a read. Read-only also makes the server enforce it."
        case .mysql:
            return "MySQL and MariaDB servers. The agent connects to the real host with a fake password; Bromure signs in with the real one, records each statement in the trace, and applies the Guardrails mode. Read-only also makes the server enforce it."
        }
    }

    @ViewBuilder
    private func databaseSubsection(_ engine: HTTPDatabaseEndpoint.Engine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(databaseBlurb(engine))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            let matching = draft.httpDatabases.filter { $0.engine == engine }
            if matching.isEmpty {
                Text("No endpoints configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                ForEach(matching) { db in
                    if let idx = draft.httpDatabases.firstIndex(where: { $0.id == db.id }) {
                        DatabaseEndpointRow(
                            endpoint: $draft.httpDatabases[idx],
                            sharedNames: HTTPDatabaseEndpoint.sharedNames(of: db, in: draft.httpDatabases),
                            onRemove: { draft.httpDatabases.removeAll { $0.id == db.id } }
                        )
                        Divider()
                    }
                }
            }

            HStack {
                Button {
                    addDatabase(engine: engine)
                } label: {
                    Label(NSLocalizedString("Add", comment: ""), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
        }
    }

    private func addDatabase(engine: HTTPDatabaseEndpoint.Engine) {
        // Sensible per-engine defaults for the auth shape.
        let auth: HTTPDatabaseEndpoint.AuthKind
        switch engine {
        case .mongoDataAPI:  auth = .apiKey   // Mongo Data API: `api-key` header
        case .clickHouse:    auth = .basic    // ClickHouse: HTTP Basic (user/pass)
        case .elasticsearch: auth = .basic    // Elastic: Basic or ApiKey
        case .postgres, .mysql:
            draft.httpDatabases.append(.newWire(engine: engine, existing: draft.httpDatabases))
            return
        }
        draft.httpDatabases.append(
            HTTPDatabaseEndpoint(engine: engine, auth: auth))
    }

    #if os(macOS)
    /// Open-panel + parse a Docker config.json. For each entry under
    /// `auths`, decode the `auth` field (`base64("user:password")`),
    /// translate the JSON key back to a hostname, and append a new
    /// `DockerRegistryCredential` to the draft. Entries that use
    /// `credsStore` / `credHelpers` are skipped — those passwords live
    /// in the host's OS keychain, not in the file. Always reports a
    /// summary alert so the user knows what landed.
    private func importDockerConfigFile() {
        let panel = NSOpenPanel()
        panel.title = NSLocalizedString("Import Docker config.json", comment: "")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".docker", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let parsed: DockerConfigImport.Result
        do {
            let data = try Data(contentsOf: url)
            parsed = try DockerConfigImport.parse(data)
        } catch {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Couldn't import config.json",
                                                   comment: "")
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
            return
        }

        // Skip duplicates: same (host, username) pair already in the
        // draft is left alone (the user can edit it manually).
        var added = 0
        for entry in parsed.entries {
            let dup = draft.dockerRegistries.contains {
                $0.host.lowercased() == entry.host.lowercased()
                    && $0.username == entry.username
            }
            if dup { continue }
            draft.dockerRegistries.append(DockerRegistryCredential(
                host: entry.host,
                username: entry.username,
                password: entry.password))
            added += 1
        }

        let alert = NSAlert()
        alert.messageText = added == 1
            ? NSLocalizedString("Imported 1 registry", comment: "")
            : String(format: NSLocalizedString("Imported %d registries",
                                                comment: ""), added)
        var info = ""
        if parsed.skippedHelper > 0 {
            info = parsed.skippedHelper == 1
                ? NSLocalizedString(
                    "Skipped 1 entry stored in credsStore / credHelpers (the password lives in the OS keychain, not in the file).",
                    comment: "")
                : String(format: NSLocalizedString(
                    "Skipped %d entries stored in credsStore / credHelpers (passwords live in the OS keychain, not in the file).",
                    comment: ""), parsed.skippedHelper)
        }
        if added == 0 && info.isEmpty {
            info = NSLocalizedString("No usable auth entries found.", comment: "")
        }
        alert.informativeText = info
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }
    #endif


    // MARK: - Other API keys (formerly Manual token rules under Advanced)

    @ViewBuilder
    private var otherTokensSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NSLocalizedString("Add credentials for any API that Bromure doesn't handle automatically (Anthropic, OpenAI, GitHub, GitLab, DigitalOcean and Kubernetes already are). The agent inside the VM only ever sees a fake token (`brm_…`); when a request leaves the VM, Bromure swaps the fake back to your real key on the way out — so your real secret never enters the sandbox.", comment: ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if draft.manualTokens.isEmpty {
                Text(NSLocalizedString("No extra credentials yet.", comment: ""))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(draft.manualTokens.enumerated()), id: \.element.id) { (idx, _) in
                    ManualTokenRow(
                        token: $draft.manualTokens[idx],
                        onRemove: { draft.manualTokens.remove(at: idx) }
                    )
                }
            }
            HStack {
                Spacer()
                // Ready-made keys for Hermes Agent's integrations: the name,
                // variable and hosts filled in, only the key to paste. One
                // already added isn't offered twice.
                Menu {
                    ForEach(ManualToken.hermesIntegrationPresets) { preset in
                        Button(preset.name) { draft.manualTokens.append(preset.token) }
                            .disabled(draft.manualTokens.contains { $0.envVarName == preset.envVarName })
                    }
                } label: {
                    Label(NSLocalizedString("Hermes integration", comment: "menu of ready-made API keys for Hermes Agent's web search, image, voice… integrations"),
                          systemImage: "paperplane")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .help(NSLocalizedString("Add the API key of a service Hermes Agent's tools use (web search, cloud browser, images, voice, memory). Hermes only ever sees a stand-in.", comment: ""))
                Button {
                    draft.manualTokens.append(ManualToken())
                } label: {
                    Label(NSLocalizedString("Add credential", comment: ""), systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var importedSSHKeysSubsection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Imported SSH keys")
                    .font(.headline)
                Spacer()
                Button {
                    presentImportPicker()
                } label: {
                    Label("Import…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(onImportSSHKey == nil)
                Button {
                    openHostAgentSheet(socket: hostSocketChoices.first ?? "")
                } label: {
                    Label("From host agent…", systemImage: "key.radiowaves.forward")
                }
                .buttonStyle(.borderless)
                .disabled(onListHostAgentKeys == nil)
            }
            Text("Point bromure at any existing SSH private key (RSA, ed25519, ecdsa) — encrypted ones included. The key is loaded into the per-workspace bromure ssh-agent at every session launch; passphrases are stored in the macOS Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("A key that can't be copied — on a YubiKey, in gpg-agent, Secretive or 1Password — can be picked from that ssh-agent instead. The VM sees only the keys you pick, and their signatures are made by the agent on your Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if draft.importedSSHKeys.isEmpty {
                Text("No imported keys.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(draft.importedSSHKeys.enumerated()), id: \.element.id) { (idx, key) in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: key.isFromHostAgent
                                  ? "key.radiowaves.forward.fill" : "key.horizontal.fill")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(key.label).font(.callout)
                                    if let socket = key.hostAgentSocket {
                                        Text(Self.hostAgentSocketName(socket))
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .help("Signed by the ssh-agent on your Mac; never copied.")
                                    }
                                    if key.hasPassphrase {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .help("Passphrase is in your macOS Keychain.")
                                    }
                                }
                                Text(key.publicKeyText.isEmpty
                                     ? key.filename
                                     : key.publicKeyText.split(separator: " ").prefix(1).joined()
                                       + " " + (key.publicKeyText.split(separator: " ").dropFirst().last.map(String.init) ?? ""))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                onRemoveSSHKey?(key)
                                draft.importedSSHKeys.removeAll { $0.id == key.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(8)
                    .background(Color.platformTextBackground,
                                in: RoundedRectangle(cornerRadius: 6))
                }
            }
            if let err = importError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func importSheetView(for sheet: ImportSheetState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import SSH key")
                .font(.title3.bold())
            Text(sheet.sourceURL.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            TextField("Label", text: Binding(
                get: { importSheet?.label ?? sheet.label },
                set: { importSheet?.label = $0 }
            ), prompt: Text("personal, work, deploy, …"))
                .textFieldStyle(.roundedBorder)

            SecureField("Passphrase (leave blank if none)", text: Binding(
                get: { importSheet?.passphrase ?? "" },
                set: { importSheet?.passphrase = $0 }
            ))
                .textFieldStyle(.roundedBorder)

            Text("Passphrases (if any) are stored in the macOS Keychain — bromure-ac fetches via SSH_ASKPASS at session launch and never logs the value.")
                .font(.caption)
                .foregroundStyle(.tertiary)

            HStack {
                Spacer()
                Button("Cancel") {
                    importSheet = nil
                }
                .keyboardShortcut(.cancelAction)
                Button("Import") {
                    completeImport(sheet: importSheet ?? sheet)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(onImportSSHKey == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    /// The "Add from host agent…" sheet: pick an agent socket, tick keys.
    @ViewBuilder
    private var hostAgentSheetView: some View {
        let state = hostAgentSheet ?? HostAgentSheetState(socket: "")
        let alreadyAdded = Set(draft.importedSSHKeys.compactMap { k in
            k.isFromHostAgent ? Self.publicKeyBlobText(k.publicKeyText) : nil
        })
        VStack(alignment: .leading, spacing: 12) {
            Text("Add keys from a host ssh-agent")
                .font(.title3.bold())
            HStack {
                TextField("Agent socket", text: Binding(
                    get: { hostAgentSheet?.socket ?? "" },
                    set: {
                        hostAgentSheet?.socket = $0
                        hostAgentSheet?.loaded = false
                        hostAgentSheet?.loading = false
                    }
                ), prompt: Text("SSH_AUTH_SOCK"))
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit { openHostAgentSheet(socket: hostAgentSheet?.socket ?? "") }
                if hostSocketChoices.count > 1 {
                    Menu {
                        ForEach(hostSocketChoices, id: \.self) { socket in
                            Button(Self.hostAgentSocketName(socket)) {
                                openHostAgentSheet(socket: socket)
                            }
                        }
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                    .fixedSize()
                }
                Button("Load") { openHostAgentSheet(socket: hostAgentSheet?.socket ?? "") }
            }
            Text("Empty = Bromure's SSH_AUTH_SOCK (the macOS agent, unless Bromure was started from a shell). For a YubiKey behind gpg-agent, use ~/.gnupg/S.gpg-agent.ssh.")
                .font(.caption)
                .foregroundStyle(.tertiary)

            if state.loading {
                Text("Loading keys…")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let err = state.error {
                Text(err).font(.caption).foregroundStyle(.red)
            } else if state.loaded && state.keys.isEmpty {
                Text("This agent holds no keys. Plug in the security key, or check the socket.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(state.keys, id: \.publicKeyText) { key in
                let added = alreadyAdded.contains(Self.publicKeyBlobText(key.publicKeyText))
                Toggle(isOn: Binding(
                    get: { added || (hostAgentSheet?.selected.contains(key.publicKeyText) ?? false) },
                    set: { on in
                        if on { hostAgentSheet?.selected.insert(key.publicKeyText) }
                        else { hostAgentSheet?.selected.remove(key.publicKeyText) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(key.label).font(.callout)
                        Text(key.publicKeyText.split(separator: " ").first.map(String.init) ?? "")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(added)
            }

            HStack {
                Spacer()
                Button("Cancel") { hostAgentSheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    for key in state.keys where state.selected.contains(key.publicKeyText)
                        && !alreadyAdded.contains(Self.publicKeyBlobText(key.publicKeyText)) {
                        draft.importedSSHKeys.append(key)
                    }
                    hostAgentSheet = nil
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(state.selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    /// Passed-in sockets, or the list discovered in the background.
    private var hostSocketChoices: [String] {
        hostAgentSockets.isEmpty ? discoveredHostSockets : hostAgentSockets
    }

    /// `gpgconf` and `stat` stay off the main thread. Remote editors pass
    /// no lister, so they never scan this Mac.
    private func loadHostAgentSocketChoices() async {
        #if os(macOS)
        guard onListHostAgentKeys != nil, hostAgentSockets.isEmpty else { return }
        let found = await HostAgentClient.candidateHostSocketsDetached()
        if !Task.isCancelled { discoveredHostSockets = found }
        #endif
    }

    /// (Re)load the sheet's key list from `socket`, opening it if needed.
    /// The agent query blocks (bounded); it runs off the main thread.
    private func openHostAgentSheet(socket: String) {
        guard let lister = onListHostAgentKeys else { return }
        if hostAgentSheet == nil {
            var state = HostAgentSheetState(socket: socket)
            state.loading = true
            hostAgentSheet = state
        } else {
            hostAgentSheet?.socket = socket
            hostAgentSheet?.keys = []
            hostAgentSheet?.selected = []
            hostAgentSheet?.error = nil
            hostAgentSheet?.loaded = false
            hostAgentSheet?.loading = true
        }
        Task {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<([ImportedSSHKey], String?), Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        cont.resume(returning: (try lister(socket), nil))
                    } catch {
                        cont.resume(returning: ([], error.localizedDescription))
                    }
                }
            }
            guard hostAgentSheet?.socket == socket else { return }
            hostAgentSheet?.keys = outcome.0
            hostAgentSheet?.selected = []
            hostAgentSheet?.error = outcome.1
            hostAgentSheet?.loaded = true
            hostAgentSheet?.loading = false
        }
    }

    /// "SSH_AUTH_SOCK" for "", else the path as stored.
    static func hostAgentSocketName(_ socket: String) -> String {
        socket.isEmpty ? "SSH_AUTH_SOCK" : socket
    }

    /// The base64 blob field of an OpenSSH public-key line — identity
    /// without the comment.
    static func publicKeyBlobText(_ line: String) -> String {
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? String(parts[1]) : line
    }

    private func presentImportPicker() {
        // Host-side only: reads a private key off the machine that runs the
        // workspaces. Remote clients pass onImportSSHKey == nil, which
        // disables the Import button, so this can never be reached on iOS.
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Import"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        panel.message = "Pick the private key file (e.g. id_ed25519, id_rsa)."
        if panel.runModal() == .OK, let url = panel.url {
            // Defer the state mutation past the NSOpenPanel modal
            // teardown. Setting `importSheet` synchronously inside the
            // same call frame as `runModal()` returning races with
            // SwiftUI's sheet presentation machinery on macOS — the
            // sheet appears, but its content view is sometimes built
            // against a stale state snapshot, producing an empty/white
            // dialog.
            DispatchQueue.main.async {
                importSheet = ImportSheetState(
                    sourceURL: url,
                    label: url.lastPathComponent,
                    passphrase: ""
                )
            }
        }
        #endif
    }

    private func completeImport(sheet: ImportSheetState) {
        guard let importer = onImportSSHKey else { return }
        do {
            let imported = try importer(
                sheet.sourceURL,
                sheet.passphrase.isEmpty ? nil : sheet.passphrase,
                sheet.label.trimmingCharacters(in: .whitespaces)
            )
            draft.importedSSHKeys.append(imported)
            importError = nil
            importSheet = nil
        } catch {
            importError = "Import failed: \(error.localizedDescription)"
        }
    }

    private func openTokenPage(for host: String) {
        let h = host.lowercased()
        let urlString: String?
        if h == "github.com" || h.hasSuffix(".github.com") {
            urlString = "https://github.com/settings/tokens"
        } else if h == "gitlab.com" || h.hasPrefix("gitlab.") {
            urlString = "https://gitlab.com/-/user_settings/personal_access_tokens"
        } else if h == "bitbucket.org" {
            urlString = "https://bitbucket.org/account/settings/app-passwords/"
        } else {
            urlString = nil
        }
        if let s = urlString, let url = URL(string: s) {
            platformOpenURL(url)
        }
    }

    @ViewBuilder
    private var browserSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This workspace has an embedded Chromium browser its agents can drive (navigate, click, type, screenshot, read the network log and console) through the built-in `browser` MCP server. The browser runs in its own disposable VM.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Toggle(isOn: Binding(get: { !draft.browserDisabled }, set: { draft.browserDisabled = !$0 })) {
                        Label("Web browser", systemImage: "globe")
                            .font(.subheadline.weight(.semibold))
                    }
                    InfoTip("The browser runs in its own VM, outside this workspace's network policy: an agent driving it can reach any website, whatever the policy allows. Turn it off for a sandboxed workspace whose agents must stay inside its allowed list — the browser pane stays empty and the agents' `browser` tools refuse. Takes effect at once; a running browser is closed.")
                }
                if draft.browserDisabled {
                    Text("Off: no browser for the user or the agents.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if draft.effectiveStrictSandbox || draft.usesOpenShellPolicy {
                    Text("This workspace is sandboxed, but the browser isn't: it can reach any website.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $draft.browserPersistent) {
                    Label("Stay signed in to websites", systemImage: "person.badge.key.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Text("Off (default) → the browser starts from a clean profile every time and forgets everything when the window closes — fully ephemeral. On → cookies, logins, and history are kept on an encrypted per-workspace disk (~/Library/Application Support/BromureAC/browser-profiles/), so the agent stays signed in to sites between sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(draft.browserDisabled)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("PERMISSIONS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Toggle(isOn: $draft.browserAllowUploads) {
                    Label("Allow file uploads", systemImage: "arrow.up.doc.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Toggle(isOn: $draft.browserAllowDownloads) {
                    Label("Allow file downloads", systemImage: "arrow.down.doc.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Toggle(isOn: $draft.browserWebcam) {
                    Label("Allow camera", systemImage: "video.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Toggle(isOn: $draft.browserMicrophone) {
                    Label("Allow microphone", systemImage: "mic.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Text("Uploads and downloads are on by default. The camera and microphone are off by default — turning one on exposes that host device to pages the browser (and the agent) opens, and keeps WebRTC enabled. Changes take effect the next time the browser opens; an open browser is restarted to apply them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(draft.browserDisabled)

            Divider()

            browserImageSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Browser base image (app-wide): status + a (Re)download button
    /// driving the shared BrowserImageInstaller — the same install the
    /// browser pane triggers on first open, so progress started in one
    /// place is visible in the other. The image lives on the machine that
    /// runs the browser VMs, so a mobile client has nothing to manage here.
    #if !os(macOS)
    @ViewBuilder
    private var browserImageSection: some View { EmptyView() }
    #else
    @ViewBuilder
    private var browserImageSection: some View {
        let installer = BrowserImageInstaller.shared
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Label("Browser image", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                switch installer.phase {
                case .running:
                    EmptyView()
                case .idle, .failed:
                    switch installer.installedSource {
                    case .sharedWithBromureWeb:
                        // Bromure Web owns it. Only when it's stale do we
                        // offer AC's own copy — which then wins over the
                        // shared one (BrowserImageInstaller.resolve).
                        if installer.installedIsOutdated {
                            Button("Download Current Version") {
                                Task { await BrowserImageInstaller.shared.install() }
                            }
                        }
                    case .downloadedByAC where installer.installedIsOutdated:
                        Button("Update") {
                            Task { await BrowserImageInstaller.shared.install() }
                        }
                    case .downloadedByAC:
                        Button("Re-download") { confirmBrowserRedownload = true }
                            .confirmationDialog(
                                "Re-download the browser image?",
                                isPresented: $confirmBrowserRedownload
                            ) {
                                Button("Re-download") {
                                    Task { await BrowserImageInstaller.shared.install() }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("Downloads a fresh copy (a few GB) and replaces the current image. Open browser sessions keep running and pick up the new image next time they start.")
                            }
                    case nil:
                        Button("Download Now") {
                            Task { await BrowserImageInstaller.shared.install() }
                        }
                    }
                }
            }

            if installer.phase == .running {
                HStack(spacing: 8) {
                    Text(installer.progress.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(String(format: "%.0f%%", installer.progress.progress * 100))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: installer.progress.progress, total: 1.0)
                    .progressViewStyle(.linear)
            } else {
                Text(browserImageCaption(installer))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if installer.installedIsOutdated, let note = browserImageOutdatedNote(installer) {
                    Label(note, systemImage: "exclamationmark.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed(let message) = installer.phase {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Why the image is flagged outdated, and what to do about it.
    private func browserImageOutdatedNote(_ installer: BrowserImageInstaller) -> String? {
        let have = installer.installedVersion.map { "v\($0)" } ?? String(localized: "an unknown version")
        let want = "v\(BrowserImageInstaller.currentVersion)"
        switch installer.installedSource {
        case .sharedWithBromureWeb:
            return String(localized: "Outdated: the shared image is \(have); this version of Agentic Coding uses \(want). Open Bromure and let it update its browser image, or download the current version for Agentic Coding only (used instead of the shared one until Bromure catches up).")
        case .downloadedByAC:
            return String(localized: "Outdated: this image is \(have); the current version is \(want). Update to download it.")
        case nil:
            return nil
        }
    }

    private func browserImageCaption(_ installer: BrowserImageInstaller) -> String {
        let size = installer.installedDiskSize.map { " (\($0))" } ?? ""
        switch installer.installedSource {
        case .sharedWithBromureWeb:
            return String(localized: "Installed by Bromure Web\(size) — shared with Agentic Coding, managed by the Bromure app.")
        case .downloadedByAC:
            return String(localized: "Installed\(size) — downloaded from dl.bromure.io into ~/Library/Application Support/BromureAC/browser.")
        case nil:
            return String(localized: "Not installed. Downloaded automatically the first time a workspace opens the browser, or download it now.")
        }
    }
    #endif

    @ViewBuilder
    private var tracingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Trace level for the proxy. Off by default — opt-in
            // because higher levels write encrypted body files to
            // ~/Library/Application Support/BromureAC/traces/.
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Session trace", systemImage: "doc.text.magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Picker("", selection: $draft.traceLevel) {
                        ForEach(TraceLevel.allCases, id: \.self) { level in
                            Text(level.displayName).tag(level)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 200)
                }
                Text("Off → nothing recorded. Activity → metadata only (host, status, latency, swap report, leak warnings). AI request details → also captures bodies for known LLM hosts (Anthropic, OpenAI, Google, Cohere, Mistral, Perplexity, x.ai, Groq, Replicate, HuggingFace). Everything → bodies for every host. Bodies are AES-GCM encrypted with the same keychain key as workspace secrets. View it in Window › Trace Inspector… (⇧⌘I).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Private mode: opt-out of bromure.io streaming for this
            // profile. Independent of the local trace level above —
            // the trace inspector keeps recording per the picker;
            // only the upstream metadata feed is suppressed. Hidden
            // entirely on Macs that aren't enrolled with bromure.io
            // because the toggle has no observable effect there: with
            // no workspace to stream to, "private" is the only mode.
            if BACEnrollmentStore.load() != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $draft.privateMode) {
                        Label("Private mode", systemImage: "eye.slash")
                            .font(.subheadline.weight(.semibold))
                    }
                    .toggleStyle(.switch)
                    Text("Sessions running under this workspace normally stream metadata (tools, files, commands, token usage) to your workspace. Turn this on to keep this workspace's activity local — neither the title-bar indicator nor the admin's session list will see anything from this workspace. The local trace inspector is unaffected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Subscription-token swap state. The proxy prompts on
            // first detection and persists `.declined` here when the
            // user clicks "Never for this profile" — surface a reset
            // so the user can change their mind without editing JSON.
            // Hide the row when state is `.unset` (default) so we
            // don't add a permanent control for something the user
            // hasn't interacted with yet.
            if draft.subscriptionTokenSwap != .unset {
                subscriptionTokenSwapRow(
                    title: "Claude subscription token swap",
                    state: draft.subscriptionTokenSwap,
                    outboundHost: "anthropic.com",
                    onReset: { draft.subscriptionTokenSwap = .unset })
            }
            if draft.codexTokenSwap != .unset {
                subscriptionTokenSwapRow(
                    title: "Codex subscription token swap",
                    state: draft.codexTokenSwap,
                    outboundHost: "chatgpt.com",
                    onReset: { draft.codexTokenSwap = .unset })
            }

            // Manual tokens moved to Credentials → Other API keys.

            // App-wide: this Mac's Preferences only.
            #if os(macOS)
            if isLocalPreferences {
                Divider()
                SecurityHistorySettingsView()
            }
            #endif
        }
    }

    @ViewBuilder
    private func subscriptionTokenSwapRow(title: String,
                                          state: SubscriptionTokenSwapState,
                                          outboundHost: String,
                                          onReset: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: "key.viewfinder")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(state == .accepted ? "Active" : "Declined")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(state == .accepted
                 ? "The proxy is keeping the real OAuth tokens on this Mac and serving fakes inside the VM."
                 : "You said \u{201C}Never\u{201D} on the swap prompt for this workspace. Reset to be asked again next time the VM sends a real token to \(outboundHost).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(state == .accepted
                   ? "Forget swap (re-prompt next session)"
                   : "Re-enable prompt") {
                onReset()
            }
            .controlSize(.small)
        }
    }

    /// The home image's size now, GiB — nil before it exists.
    private var homeCapacityGB: Int? {
        if let r = currentStorage?.remoteSizes {
            return r.homeCapacity > 0 ? Int(r.homeCapacity >> 30) : nil
        }
        guard let u = currentStorage?.profileHomeImageURL ?? currentStorage?.homeImageFile,
              let n = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber
        else { return nil }
        return Int(n.int64Value >> 30)
    }

    /// The size shown before the home exists — what the workspace will be
    /// created with when no size is set. A workspace on another Mac is sized
    /// there (`SessionDisk.homeImageTargetBytes` runs on the server, from its
    /// free space): its editor shows the server's number, never this Mac's,
    /// which could say 8 GB where the server makes 16 or the reverse.
    private var defaultHomeGB: Int {
        Self.homeDefault(given: newHomeDefaultGB, server: currentStorage?.defaultHomeGB,
                         local: { Self.localDefaultHomeGB })
    }

    /// The default's source, in order: the one the editor was given, the
    /// server's (a remote workspace's storage), else this Mac's.
    static func homeDefault(given: Int?, server: Int?, local: () -> Int) -> Int {
        given ?? server ?? local()
    }

    private static var localDefaultHomeGB: Int {
        #if os(macOS)
        SessionDisk.newHomeDefaultGB()
        #else
        16
        #endif
    }

    /// Smallest home a workspace can be created with, GiB (what
    /// SessionDisk clamps a setting to).
    static let minHomeGB = 8

    /// Grow-only: a running VM can't see its disk grow, so a bigger size
    /// lands at the workspace's next start (the host grows the image, the
    /// guest grows the filesystem). Before the image exists (a new
    /// workspace, or one whose home was erased) any size from 8 GB is
    /// fine: it's created at that size on the next boot.
    /// The size field's numbers: `current` (the image's size, or the
    /// default before it exists), the `floor` it can't go below (that size,
    /// or 8 GB before it exists), and what a typed or stepped value becomes
    /// (nil = keep following the default).
    struct HomeSizeBounds: Equatable {
        let current: Int
        let floor: Int
        init(existingGB: Int?, defaultGB: Int) {
            current = existingGB ?? defaultGB
            floor = existingGB ?? ProfileEditorView.minHomeGB
        }
        func shown(_ setting: Int?) -> Int { setting.map { max($0, floor) } ?? current }
        func setting(for value: Int, saved: Int?) -> Int? {
            let gb = min(1024, max(floor, value))
            return (gb == current && saved == nil) ? nil : gb
        }
    }

    /// Re-read the storage (the snapshot's own `remeasure`), then hold the
    /// size setting to the image that is there now.
    @MainActor
    private func remeasureStorage() async {
        let asked = storageRevision
        guard let fresh = await storageContext?.remeasure?(),
              Self.remeasureLands(asked: asked, now: storageRevision, cancelled: Task.isCancelled)
        else { return }
        liveStorage = fresh
        storageGeneration += 1
        clampHomeSetting()
    }

    /// Whether a remeasure's answer is still the newest. A start or stop
    /// bumps the revision and cancels the task, but a fat client's fetch
    /// still came back -- a slower one from before the image existed, after
    /// a newer one, put the floor back at 8 GB (Finding CWE-362, "A slower
    /// home-size remeasure can drop the floor back below the image").
    static func remeasureLands(asked: Int, now: Int, cancelled: Bool) -> Bool {
        !cancelled && asked == now
    }

    /// A setting below the existing image is raised to its size: the disk
    /// layer never shrinks an image, so a smaller stored number would only
    /// resurface as the size of the next home after an erase.
    private func clampHomeSetting() {
        let gb = Self.homeSetting(draft.homeImageGB, existingGB: homeCapacityGB, saved: savedHomeImageGB)
        if gb != draft.homeImageGB { draft.homeImageGB = gb }
    }

    /// `setting` held to an existing image of `existingGB` (nil = none yet).
    static func homeSetting(_ setting: Int?, existingGB: Int?, saved: Int?) -> Int? {
        guard let existingGB, let setting, setting < existingGB else { return setting }
        return HomeSizeBounds(existingGB: existingGB, defaultGB: existingGB).setting(for: setting, saved: saved)
    }

    private var homeSizeSection: some View {
        _ = storageRevision   // re-read the image after an erase or reset
        let existing = homeCapacityGB
        let bounds = HomeSizeBounds(existingGB: existing, defaultGB: defaultHomeGB)
        let (current, floor) = (bounds.current, bounds.floor)
        let chosen = bounds.shown(draft.homeImageGB)
        // Any whole GB from the floor up to 1 TB; below an existing
        // image's size it clamps (the image only grows — shrinking would
        // cut the filesystem short).
        let size = Binding<Int>(
            get: { chosen },
            set: { v in draft.homeImageGB = bounds.setting(for: v, saved: savedHomeImageGB) })
        return VStack(alignment: .leading, spacing: 6) {
            Text("Home folder size")
                .font(.headline)
            HStack(spacing: 6) {
                TextField("", value: size, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 72)
                Text(verbatim: "GB")
                Stepper("", value: size, in: floor...1024, step: 8)
                    .labelsHidden()
            }
            Text(existing == nil
                 ? String(format: NSLocalizedString("From %d GB up to 1024 GB. The home is created at this size when the workspace first starts; after that it can grow but not shrink. The disk image only takes the space its files use.", comment: "home folder size, before the home exists"), floor)
                 : String(format: NSLocalizedString("From %d GB (its current size — a home can't shrink) up to 1024 GB. A bigger home takes effect the next time the workspace starts. The disk image only takes the space its files use.", comment: "home folder size"), current))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var resourcesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Storage stack: top of the pane because it's the "loud"
            // visual + the destructive actions live here.
            VStack(alignment: .leading, spacing: 6) {
                Text("Storage")
                    .font(.headline)
                Text("Three layers stack to make this workspace's environment. The bottom is shared and immutable; the top two are yours and can be erased independently.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let currentStorage {
                    StorageStackView(
                        isNewProfile: isNew,
                        context: currentStorage,
                        onStorageChanged: { storageRevision += 1 }
                    )
                    .id(storageGeneration)   // a fresh context: measure it again
                } else {
                    Text("Storage controls only apply to real workspaces. They appear in each workspace's editor when you create or edit one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Each time the pane shows, after an erase or reset, and when the
            // workspace starts or stops, the storage is measured again.
            .task(id: storageRevision) { await remeasureStorage() }
            .onReceive(NotificationCenter.default.publisher(for: .bromureWorkspaceStorageChanged)) { note in
                if (note.object as? UUID) == draft.id { storageRevision += 1 }
            }

            if draft.homeModel == .ext4 {
                Divider()
                homeSizeSection
            }

            Divider()

            // Memory
            VStack(alignment: .leading, spacing: 6) {
                Text("Memory")
                    .font(.headline)
                Stepper(value: $draft.memoryGB, in: 2...32, step: 2) {
                    Text("VM RAM: \(draft.memoryGB) GB")
                }
                Text("Bump this if Claude / Codex feels sluggish or rust builds OOM.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()


            // Network
            VStack(alignment: .leading, spacing: 6) {
                Text("Network")
                    .font(.headline)
                Picker("", selection: $draft.networkMode) {
                    ForEach(Profile.NetworkMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                #if os(macOS)
                .pickerStyle(.radioGroup)
                #else
                .pickerStyle(.segmented)
                #endif
                .labelsHidden()

                if draft.networkMode == .bridged {
                    // Enumerating bridgeable interfaces needs Virtualization.framework
                    // on the machine that RUNS the VMs; a remote client keeps
                    // whatever interface id is on the profile and lets the server
                    // resolve (or fall back to NAT) at launch.
                    #if os(macOS)
                    let interfaces = VZBridgedNetworkInterface.networkInterfaces
                    if interfaces.isEmpty {
                        Text("No bridged interfaces available. Bromure AC will fall back to NAT at launch.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Picker("Interface", selection: Binding(
                            get: { draft.bridgedInterfaceID ?? interfaces.first?.identifier ?? "" },
                            set: { draft.bridgedInterfaceID = $0 }
                        )) {
                            ForEach(interfaces, id: \.identifier) { iface in
                                Text(iface.localizedDisplayName ?? iface.identifier)
                                    .tag(iface.identifier)
                            }
                        }
                        Text("The VM gets a LAN-routable IP via DHCP on the chosen interface.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    #else
                    Text("The VM gets a LAN-routable IP via DHCP on an interface the server picks (it falls back to NAT when none is bridgeable).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif
                } else {
                    Text("VM sits behind NAT. Egress works; nothing on your LAN can reach it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Workspace subnet is app-wide, not per-workspace — show it only in
            // this Mac's Preferences, like the Automation pane. (Never for a
            // remote: these panels drive THIS machine's VM subnet / relay
            // transport defaults, which a remote client doesn't have.)
            #if os(macOS)
            if isLocalPreferences {
                Divider()
                SubnetSettingsView()
                Divider()
                RelayTransportSettingsView()
            }
            #endif
        }
    }

    @ViewBuilder
    private var environmentSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            #if os(macOS)
            // Preferences only (this Mac's, or a remote's): the global
            // description every workspace's agents get.
            switch resolvedModelsPane {
            case .globalStore:
                GlobalAgentEnvironmentEditor()
                Divider()
            case .remoteGlobal:
                AgentEnvironmentEditor(text: $remoteGlobalDraft.agentEnvironment)
                Divider()
            case .workspace:
                EmptyView()
            }
            #endif
            environmentVariables
        }
    }

    private var environmentVariables: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Variables").font(.headline)
            Text("Plain `KEY=VALUE` pairs exported into every shell in the VM via `proxy.env` (sourced from `.bashrc`). No proxy substitution — values land on the VM verbatim, so don't put secrets here. Good for log levels, feature flags, build toggles.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if draft.environmentVariables.isEmpty {
                Text("No environment variables configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(draft.environmentVariables.enumerated()), id: \.element.id) { (idx, _) in
                    EnvironmentVariableRow(
                        entry: $draft.environmentVariables[idx],
                        onRemove: { draft.environmentVariables.remove(at: idx) }
                    )
                }
            }
            HStack {
                Spacer()
                Button {
                    draft.environmentVariables.append(EnvironmentVariable())
                } label: {
                    Label("Add variable", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    // MARK: - Automation (app-wide, Preferences only)

    /// Hosts the `automation.enabled` / `automation.port` /
    /// `automation.bindAddress` toggles. These drive `ACAutomationServer`,
    /// which in turn powers `Tests/ac-e2e.mjs` (via HTTP) and the
    /// `bromure-ac mcp` stdio subcommand (which wraps the same HTTP API).
    /// Settings are stored in UserDefaults, NOT the profile JSON.
    @ViewBuilder
    private var automationSection: some View {
        // App-wide UserDefaults of the machine running bromure-ac; the pane is
        // filtered out of visibleCategories on iOS.
        #if !os(macOS)
        EmptyView()
        #else
        automationSectionBody
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var automationSectionBody: some View {
        let store = AutomationDefaultsStore()
        VStack(alignment: .leading, spacing: 16) {
            Text("Automation API & MCP server")
                .font(.headline)
            Text("Bromure AC exposes an HTTP API on the loopback interface that lets external tools manage workspaces and sessions. The bundled `bromure-ac mcp` subcommand wraps the same surface for AI agents (Claude Code, Claude Desktop). These settings apply app-wide.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: store.enabledBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable automation server")
                    // Split the ternary — `Text(condition ? "a" : "b")`
                    // resolves to the non-localizing `Text(some String)`
                    // overload when one branch has a String interpolation,
                    // so we end up bypassing the strings table. Two
                    // `Text("literal \(var)")` calls each hit LocalizedStringKey.
                    if store.enabled {
                        Text("Listening on \(store.bindAddress):\(store.port). Toggling this off stops the server immediately; the MCP subcommand will no longer reach the app.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Off — the HTTP API and the MCP subcommand are unavailable.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)

            Divider()

            HStack(spacing: 8) {
                Text("Port")
                    .frame(width: 100, alignment: .trailing)
                TextField("", value: store.portBinding, formatter: Self.portFormatter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                Text("(default: 9223)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }

            HStack(spacing: 8) {
                Text("Bind address")
                    .frame(width: 100, alignment: .trailing)
                TextField("127.0.0.1", text: store.bindAddressBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                if store.bindAddress != "127.0.0.1" && !store.bindAddress.isEmpty {
                    Label("Non-loopback bind exposes the API to the network. The MCP server has no auth.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Spacer()
            }

            Text("Port and bind address take effect the next time the server starts. Toggling the switch off and on applies them now.")
                .font(.caption2)
                .foregroundStyle(.tertiary)

            Divider()

            Text("MCP client configuration")
                .font(.headline)
            Text("Add this to `~/.config/claude-code/.mcp.json` (or your MCP client's equivalent):")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.mcpConfigSnippet)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.platformTextBackground,
                            in: RoundedRectangle(cornerRadius: 6))

            Spacer()
        }
        .padding(.top, 4)
    }

    private static let portFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.allowsFloats = false
        f.minimum = 1
        f.maximum = 65535
        return f
    }()

    private static let mcpConfigSnippet: String =
        #"""
        {
          "mcpServers": {
            "bromure-ac": {
              "command": "/Applications/Bromure Agentic Coding.app/Contents/MacOS/bromure-ac",
              "args": ["mcp"]
            }
          }
        }
        """#
    #endif

    // MARK: - MCP servers

    private var mcpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MCP servers give your agent access to external tools and context. Configs are translated into the right format for each agent (Claude Code, Codex, Grok, Kimi and omp) and injected into the VM at boot.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if draft.mcpServers.isEmpty {
                Text("No MCP servers configured.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(draft.mcpServers.enumerated()), id: \.element.id) { (idx, _) in
                    MCPServerRow(
                        server: $draft.mcpServers[idx],
                        onRemove: { draft.mcpServers.remove(at: idx) }
                    )
                }
            }
            HStack {
                Spacer()
                Button {
                    draft.mcpServers.append(MCPServer())
                } label: {
                    Label("Add server", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
        }
    }


    @ViewBuilder
    private var guardrailsSection: some View {
        // macOS wraps in its own ScrollView; on iOS the editor detail is
        // already a ScrollView, and nesting a second vertical one both fights
        // scrolling and clips the trailing toggles.
        guardrailsScrollWrapper {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 4) {
                    Text("How this workspace's credentials may be used.")
                        .font(.caption).foregroundStyle(.secondary)
                    InfoTip("Guardrails govern how this workspace's configured credentials are used. **Ask before use** pops a host-side confirmation the first time a credential is used in a session. A **write policy** strips or blocks destructive operations on the wire — enforced in the proxy, so a compromised agent can't bypass it. Only credentials you've configured appear here.\n\nA write policy is per service, so two credentials for the same service (e.g. two GitHub tokens) share one policy.")
                }

                let refs = remoteCredentialRefs ?? draft.configuredCredentials()
                if refs.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "shield.slash").font(.title2).foregroundStyle(.secondary)
                        Text("No credentials to guard").font(.subheadline.weight(.medium))
                        Text("Add credentials in the Credentials pane.")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 22)
                } else {
                    ForEach(refs) { ref in
                        guardrailCredentialRow(ref)
                        Divider()
                    }
                }

                Divider().padding(.vertical, 4)
                settingRow(caption: "A leaked credential is still blocked and logged; only the pop-up goes away.",
                           info: "By default, when a session credential is seen heading to a host it wasn't minted for, Bromure pauses the VM and pops up a compromise alert. Turn this on to suppress that modal. The leak is STILL blocked and still recorded in the Security Timeline — only the interruption goes away. Applies live, no restart.") {
                    Toggle("Don't alert on credential exfiltration", isOn: $draft.disableExfiltrationAlerts)
                }

                Divider().padding(.vertical, 4)
                Text("Protections").font(.headline)
                VStack(alignment: .leading, spacing: 10) {
                    settingRow(caption: "The agent asks you instead of retrying or finding a way round.",
                               info: "When the firewall or the sandbox blocks something an agent tried, the agent is told what was blocked and why, and to ask you rather than retry or find another way round. Without it, an agent sees only a failed connection or “permission denied” and may keep trying. Claude Code reads it right after the command that hit the block; other agents get it when their turn ends. Until you choose, it's on while the workspace uses an OpenShell policy.") {
                        Toggle("Tell the agent when policy blocks it",
                               isOn: Binding(get: { draft.tellsAgentOnDeny }, set: { draft.tellAgentOnDeny = $0 }))
                    }
                    settingRow(caption: "Claude Code commits, pushes, opens a pull request and keeps fixing it until you merge.",
                               info: "Claude Code's /ship commits your work, pushes it, opens a pull request on GitHub and reviews it, then watches it: it fixes failing checks, conflicts and review comments and pushes again until you merge. /steward starts the watch on a pull request already open. It pushes with this workspace's GitHub token, under your name. While a watch runs, the session says “Watching PR #…” and your Mac stays awake; right-click the session to stop it. Turn this off and both commands are gone from Claude Code here. Takes effect the next time this workspace starts.") {
                        Toggle("Allow /ship and /steward",
                               isOn: Binding(get: { !draft.claudeShipDisabled }, set: { on in
                                   if on, draft.claudeShipDisabled, draft.claudeShipLegacyOff { askShipReclaim = true }
                                   draft.claudeShipDisabled = !on
                                   // A re-enable not applied yet doesn't outlive the switch going off.
                                   if !on { draft.claudeShipReclaimToken = nil }
                               }))
                        .confirmationDialog("Turn /ship and /steward back on in Claude Code too?",
                                            isPresented: $askShipReclaim, titleVisibility: .visible) {
                            // The safe answer first (the default).
                            Button("Leave Claude Code's Settings") { draft.claudeShipLegacyOff = false }
                            Button("Turn Them Back On") {
                                // Only while the switch is still on: the answer is for this re-enable.
                                guard !draft.claudeShipDisabled else { return }
                                draft.claudeShipReclaimToken = UUID().uuidString
                                draft.claudeShipLegacyOff = false
                            }
                        } message: {
                            Text("An earlier version of Bromure turned them off in this workspace's Claude Code settings, the same way you can turn a skill off yourself, so Bromure can't tell which it was. Turn them back on only if you didn't turn them off yourself.")
                        }
                    }
                    settingRow(caption: "Flags a session that behaves suspiciously; Quarantine also cuts its network and pauses it.",
                               info: "Watches the session as a whole from outside the VM — bursts of blocked requests, credentials that don't belong, tampering, new destinations once the session has settled, and outbound volume far above its own baseline (counted at the network switch, independently of the proxy). Past a threshold within a minute it records a detection finding; in Quarantine it also cuts the VM's network and pauses it in milliseconds, then asks you. Applies live.") {
                        Picker("Agent watchdog", selection: $draft.watchdogMode) {
                            Text("Off").tag("off")
                            Text("Alert").tag("alert")
                            Text("Quarantine").tag("quarantine")
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 360)
                    }

                    settingRow(caption: "Blocks any credential Bromure didn't put there itself.",
                               info: "Blocks any request that carries a credential Bromure didn't put there — an API key or token the agent found in a file, an environment dump or a git config, or guessed. Bromure's own credentials still flow to the hosts they're bound to, and tokens a site issues inside the VM (a login, an OAuth flow) can be sent back to that site. A blocked request raises the compromise alert; Allow approves that one credential for the session. Strict mode inspects every HTTP(S) request, so transparent interception stays on and the no-MITM list is ignored. Raw TCP (SSH, databases) can't be inspected: deny it with the firewall. Applies live.") {
                        Toggle("Only allow credentials Bromure injects (strict mode)", isOn: $draft.strictCredentials)
                            .disabled(Profile.organizationRequiresStrictCredentials)
                    }
                    if draft.strictCredentials, !draft.unboundCredentialNames.isEmpty {
                        Label(NSLocalizedString("Give these credentials a host filter before saving (strict mode doesn't allow credentials usable on any host): ", comment: "strict mode")
                              + draft.unboundCredentialNames.joined(separator: ", "),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    settingRow(caption: "For clients that break when Bromure intercepts them; proxy-aware tools still go through Bromure.",
                               info: "Transparent interception (on by default) diverts the VM's HTTP/HTTPS into Bromure at the network layer, so the proxy sees the traffic even when a client doesn't use the proxy env vars. Turn it off and that forced divert stops: raw sockets and cert-pinned clients (Signal and similar) reach the real network — and the real upstream cert — directly. This does NOT disable the proxy itself: HTTP(S)_PROXY stays set, so proxy-aware tools (apt/git/pip/curl/node…) and the agent's own API calls still go through Bromure and keep credential/token swap, tracing, and guardrails. Applies live, no restart. Use for a workspace with a client that breaks under transparent interception.") {
                        Toggle("Disable transparent interception", isOn: $draft.disableTransparentProxy)
                            .disabled(draft.strictCredentials)
                    }

                    settingRow(caption: "Lets the agent skip one host's certificate check with a header.",
                               info: "A lighter escape hatch than full passthrough. When a request to a self-signed / private-CA host fails validation, the agent can retry it with the header `X-bromure-insecure: yes` to skip validating THAT upstream's certificate. Interception, tracing, and the leak guard stay on, and Bromure injects no real credential on such a request (only the guest's fakes go out). Every use is recorded in the Security Timeline. On by default (it only acts when the guest explicitly sends the header); turn it off to forbid the header outright.") {
                        Toggle("Allow per-request insecure bypass (X-bromure-insecure)",
                               isOn: $draft.guardrails.allowInsecureBypass)
                    }

                    trustedCertificatesEditor
                }
            }
            .padding(.bottom, 8)
        }
        .task {
            guard let controls = consentGrants else { return }
            while !Task.isCancelled {
                liveGrants = await controls.status()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The Firewall pane: the workspace's outbound-connection rules (pf-style
    /// egress policy) and the interception switches that decide what the proxy
    /// gets to see. Split out of Guardrails, which is about credentials.
    @ViewBuilder
    private var firewallSection: some View {
        guardrailsScrollWrapper {
            VStack(alignment: .leading, spacing: 12) {
                // The pf-rules table editor needs the real EgressPolicy
                // model (SandboxEngine, macOS-only). The fat client
                // mirrors profiles but neither edits nor enforces egress
                // rules, so the pane simply omits the table there.
                #if os(macOS)
                FirewallEditor(draft: $draft, onEdited: onFirewallEdited)
                #else
                Text(NSLocalizedString("Outbound connection rules are edited on the Mac that runs this workspace.", comment: "Firewall pane, remote client"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                #endif

            }
            .padding(.bottom, 8)
        }
    }

    /// Guardrails → Trusted upstream certificates: user-pinned leaf
    /// certificates for self-signed / private endpoints. Unlike the
    /// `X-bromure-insecure` header, a pinned host keeps credential injection —
    /// and only the user can add a pin here, never the guest (GitHub #65).
    @ViewBuilder
    private var trustedCertificatesEditor: some View {
        settingRow(caption: "Trusts a self-signed server's exact certificate, so credentials still reach it.",
                   info: "For an internal server with a self-signed or private-CA certificate that should still get real credentials. Enter its hostname and the SHA-256 fingerprint of the certificate it presents (`openssl s_client -connect host:443 </dev/null | openssl x509 -noout -fingerprint -sha256`, or the fingerprint a browser's certificate viewer shows). When that host presents exactly this certificate, Bromure trusts it like any valid one and swaps and injects credentials as usual. Any other certificate is checked normally. Check the fingerprint against the server itself before pinning it: only you can add a pin, never the agent. Applies live.") {
            Text("Trusted upstream certificates")
        }
        VStack(alignment: .leading, spacing: 6) {
            ForEach($draft.guardrails.trustedCertificates) { $cert in
                HStack(spacing: 6) {
                    TextField("internal.example.com", text: $cert.host)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .frame(width: 180)
                    TextField("SHA-256 fingerprint", text: $cert.sha256)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .font(.system(.caption, design: .monospaced))
                    if cert.normalizedHost == nil
                        || TrustedUpstreamCertificate.normalizeFingerprint(cert.sha256) == nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help(Text("Needs a hostname and a 64-character SHA-256 fingerprint; ignored until then."))
                    }
                    Button {
                        draft.guardrails.trustedCertificates.removeAll { $0.id == cert.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button {
                draft.guardrails.trustedCertificates.append(
                    TrustedUpstreamCertificate(host: "", sha256: ""))
            } label: {
                Label("Add certificate", systemImage: "plus")
            }
        }
    }

    /// A setting with one line of caption under it and its full explanation
    /// behind an ⓘ.
    @ViewBuilder
    private func settingRow<C: View>(caption: LocalizedStringKey, info: LocalizedStringKey,
                                     @ViewBuilder _ control: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                control()
                InfoTip(info)
            }
            Text(caption).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func guardrailsScrollWrapper<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        #if os(macOS)
        ScrollView { content() }
        #else
        content()
        #endif
    }

    /// One configured credential in the Guardrails pane: ask-before-use, plus a
    /// write-policy picker where the credential's service has one.
    @ViewBuilder
    private func guardrailCredentialRow(_ ref: CredentialRef) -> some View {
        let hosts = draft.credentialHosts(ref)
        #if os(macOS)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: ref.symbol).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(draft.credentialTitle(ref)).font(.subheadline.weight(.medium))
                    if !hosts.isEmpty {
                        Text(hosts.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if let mode = guardrailModeBinding(for: ref) {
                    Picker("", selection: mode) {
                        ForEach(GuardrailsPolicy.Mode.allCases, id: \.self) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: 176)
                }
            }
            approvalLine(ref)
                .padding(.leading, 26)
        }
        .padding(.vertical, 3)
        #else
        // iOS menu pickers render their label in body-size tinted text — at a
        // fixed 176pt it wrapped to two lines and bled over the approval
        // switch. Give the policy its own labeled row instead, sized naturally.
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: ref.symbol).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(draft.credentialTitle(ref)).font(.subheadline.weight(.medium))
                    if !hosts.isEmpty {
                        Text(hosts.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
            }
            if let mode = guardrailModeBinding(for: ref) {
                HStack(spacing: 8) {
                    Text("Write policy").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: mode) {
                        ForEach(GuardrailsPolicy.Mode.allCases, id: \.self) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .font(.subheadline)
                    .fixedSize()
                }
                .padding(.leading, 26)
            }
            approvalLine(ref)
                .padding(.leading, 26)
        }
        .padding(.vertical, 4)
        #endif
    }

    /// "Require approval to use", plus — while the credential has a live
    /// grant or remembered deny — a badge counting it down. Right-click to
    /// allow or deny for a fresh 5 min / 1 hr / the session, or revoke so the next
    /// use asks again. Acts on the running session at once (grants aren't
    /// profile settings, so nothing waits for Save).
    @ViewBuilder
    private func approvalLine(_ ref: CredentialRef) -> some View {
        let isOn = approvalBinding(for: ref)
        let line = HStack(spacing: 6) {
            requireApprovalToggle(isOn: isOn)
            if isOn.wrappedValue, let status = liveGrants[draft.consentCredentialID(ref)] {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    grantBadge(status, now: ctx.date)
                }
            }
        }
        if let controls = consentGrants, isOn.wrappedValue {
            line.contextMenu { grantMenu(ref, controls: controls) }
        } else {
            line
        }
    }

    @ViewBuilder
    private func grantBadge(_ status: ConsentGrantStatus, now: Date) -> some View {
        if status.sessionScoped && status.denied {
            Text(NSLocalizedString("denied this session", comment: "guardrails deny badge"))
                .font(.caption2).foregroundStyle(.red).lineLimit(1)
                .help(NSLocalizedString("Refused without asking until the workspace stops. Right-click to change or revoke.", comment: ""))
        } else if status.sessionScoped {
            Text(NSLocalizedString("allowed this session", comment: "guardrails grant badge"))
                .font(.caption2).foregroundStyle(.blue).lineLimit(1)
                .help(NSLocalizedString("Allowed until the workspace stops. Right-click to change or revoke.", comment: ""))
        } else if now < status.expiration {
            let left = Self.grantRemaining(status.expiration.timeIntervalSince(now))
            let until = status.expiration.formatted(date: .omitted, time: .shortened)
            if status.denied {
                Text(String(format: NSLocalizedString("denied · %@", comment: "guardrails deny badge; %@ = time left"), left))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.red).lineLimit(1)
                    .help(String(format: NSLocalizedString("Refused without asking until %@. Right-click to allow or to ask again.", comment: ""), until))
            } else {
                Label(left, systemImage: "clock")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.orange).lineLimit(1)
                    .help(String(format: NSLocalizedString("Allowed without asking until %@. Right-click to extend or revoke.", comment: ""), until))
            }
        }
    }

    @ViewBuilder
    private func grantMenu(_ ref: CredentialRef, controls: ConsentGrantControls) -> some View {
        let id = draft.consentCredentialID(ref)
        let name = draft.credentialTitle(ref)
        let act: (@escaping () async -> Void) -> Void = { action in
            Task { @MainActor in
                await action()
                liveGrants = await controls.status()
            }
        }
        Button(NSLocalizedString("Allow for 5 minutes", comment: "")) {
            act { await controls.allow(id, name, 5) }
        }
        Button(NSLocalizedString("Allow for 1 hour", comment: "")) {
            act { await controls.allow(id, name, 60) }
        }
        Button(NSLocalizedString("Allow for the rest of the session", comment: "")) {
            act { await controls.allow(id, name, nil) }
        }
        Divider()
        Button(NSLocalizedString("Deny for 5 minutes", comment: "")) {
            act { await controls.deny(id, name, 5) }
        }
        Button(NSLocalizedString("Deny for 1 hour", comment: "")) {
            act { await controls.deny(id, name, 60) }
        }
        Button(NSLocalizedString("Deny for the rest of the session", comment: "")) {
            act { await controls.deny(id, name, nil) }
        }
        if liveGrants[id] != nil {
            Divider()
            Button(NSLocalizedString("Revoke — ask next time", comment: ""), role: .destructive) {
                act { await controls.revoke(id) }
            }
        }
    }

    /// "4m" / "1h 05m" / "45s" — rounded up, so a grant never reads 0 early.
    static func grantRemaining(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        if s < 60 { return "\(s)s" }
        let m = (s + 59) / 60
        if m < 60 { return "\(m)m" }
        return String(format: "%dh %02dm", m / 60, m % 60)
    }

    /// A `Binding<Bool>` into a configured credential's `requireApproval` flag,
    /// hiding the per-struct vs. profile-scalar asymmetry.
    private func approvalBinding(for ref: CredentialRef) -> Binding<Bool> {
        switch ref {
        case .primaryToolKey:        return $draft.apiKeyRequiresApproval
        case .additionalTool(let t): return approvalArray(\.additionalTools, id: t, flag: \.requireApproval)
        case .git(let u):            return approvalArray(\.gitHTTPSCredentials, id: u, flag: \.requireApproval)
        case .manual(let u):         return approvalArray(\.manualTokens, id: u, flag: \.requireApproval)
        case .docker(let u):         return approvalArray(\.dockerRegistries, id: u, flag: \.requireApproval)
        case .database(let u):       return approvalArray(\.httpDatabases, id: u, flag: \.requireApproval)
        case .kube(let u):           return approvalArray(\.kubeconfigs, id: u, flag: \.requireApproval)
        case .importedSSHKey(let u): return approvalArray(\.importedSSHKeys, id: u, flag: \.requireApproval)
        case .aws:                   return $draft.awsCredentials.requireApproval
        case .digitalOcean:          return $draft.digitalOceanTokenRequiresApproval
        case .linear:                return $draft.linearTokenRequiresApproval
        case .twilio:                return $draft.twilioCredential.requireApproval
        case .managedSSHKey:         return $draft.sshKeyRequiresApproval
        }
    }

    private func approvalArray<T: Identifiable>(
        _ path: WritableKeyPath<Profile, [T]>, id: T.ID,
        flag: WritableKeyPath<T, Bool>) -> Binding<Bool> {
        Binding(
            get: { draft[keyPath: path].first { $0.id == id }?[keyPath: flag] ?? false },
            set: { v in
                if let i = draft[keyPath: path].firstIndex(where: { $0.id == id }) {
                    draft[keyPath: path][i][keyPath: flag] = v
                }
            })
    }

    /// The write-policy `Mode` binding for a credential whose service has one
    /// (git forge, AWS, DigitalOcean, Docker, Kubernetes, databases); nil for
    /// plain API keys / SSH keys / manual tokens.
    private func guardrailModeBinding(for ref: CredentialRef) -> Binding<GuardrailsPolicy.Mode>? {
        switch ref {
        case .git(let u):
            guard let host = draft.gitHTTPSCredentials.first(where: { $0.id == u })?.host.lowercased()
            else { return nil }
            if host == "github.com" || host.hasSuffix(".github.com") { return $draft.guardrails.github }
            // Same hosts as `Profile.enforcedGuardrails` (a policy shown here
            // is one the proxy enforces, and the other way round).
            if host == "gitlab.com" || host.hasSuffix(".gitlab.com") || host.hasPrefix("gitlab.") {
                return $draft.guardrails.gitlab
            }
            if host == "bitbucket.org" || host.hasSuffix(".bitbucket.org") { return $draft.guardrails.bitbucket }
            return nil
        case .aws:          return $draft.guardrails.aws
        case .digitalOcean: return $draft.guardrails.digitalOcean
        case .docker:       return $draft.guardrails.docker
        case .kube:         return $draft.guardrails.kubernetes
        case .database(let u):
            return Binding(
                get: { draft.httpDatabases.first { $0.id == u }?.guardrail ?? .off },
                set: { v in
                    if let i = draft.httpDatabases.firstIndex(where: { $0.id == u }) {
                        draft.httpDatabases[i].guardrail = v
                    }
                })
        default: return nil
        }
    }


    // MARK: - Squelch section

    @ViewBuilder
    private var squelchSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Label(NSLocalizedString("Squelch", comment: "Squelch: feature name"),
                                  systemImage: EditorCategory.squelch.symbol)) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(NSLocalizedString("Trim the noise out of command output before the model reads it", comment: "Squelch toggle"),
                           isOn: $draft.squelch.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            #if os(macOS)
            if draft.id != ProfileStore.templateID, let summary = SquelchLedger.shared.summary(draft.id) {
                GroupBox(label: Label(NSLocalizedString("Saved so far", comment: "Squelch: savings"), systemImage: "chart.bar.fill")) {
                    VStack(alignment: .leading, spacing: 10) {
                        SquelchTallyRow(title: draft.name, tally: summary.total)
                        if !summary.commands.isEmpty {
                            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                                ForEach(summary.commands, id: \.name) { e in
                                    GridRow {
                                        Text(e.name).font(.system(size: 11.5, design: .monospaced)).lineLimit(1)
                                        Text(String(format: NSLocalizedString("%@ tokens", comment: "session header"),
                                                    SquelchFormat.tokens(e.tally.savedTokens)))
                                            .monospacedDigit()
                                        Text(SquelchFormat.percent(e.tally.savedFraction)).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    .font(.system(size: 11.5))
                                }
                            }
                        }
                        SquelchDaysChart(days: summary.days)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            #endif

            Text(SquelchHome.tokenNote)
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text(NSLocalizedString("Inspired by", comment: "Squelch: credit, followed by the project's link"))
                Link(destination: URL(string: "https://github.com/rtk-ai/rtk")!) {
                    Text(verbatim: "rtk — Rust Token Killer (rtk-ai), Apache-2.0")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - Supply Chain section

    @ViewBuilder
    private var piiSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(NSLocalizedString("Before the agent's conversation leaves the Mac, Bromure swaps the personal data in it — names, emails, phone numbers, card and ID numbers, street addresses — for realistic stand-ins, and puts the real values back in the replies. The model provider never sees them; the agent and your files keep the real thing. Detection runs on-device with the built-in Rampart model.", comment: "PII protection explanation"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox(label: Label(NSLocalizedString("Protection", comment: "PII protection"),
                                  systemImage: "person.crop.circle.badge.checkmark")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(NSLocalizedString("Swap personal data for stand-ins before it reaches the model", comment: "PII protection toggle"),
                           isOn: $draft.pii.enabled)
                        .onChange(of: draft.pii.enabled) { _, isOn in
                            guard isOn else { return }
                            // The model lives where the proxy runs; a remote
                            // client just saves the flag.
                            #if os(macOS)
                            PromptInjectionModelDownloader.start(.piiRampart) { ok in
                                if !ok { draft.pii.enabled = false }
                            }
                            #endif
                        }
                    Divider()
                    Group {
                        Toggle(NSLocalizedString("People's names", comment: "PII category"), isOn: $draft.pii.names)
                        Toggle(NSLocalizedString("Email addresses and phone numbers", comment: "PII category"), isOn: $draft.pii.contact)
                        Toggle(NSLocalizedString("Card, bank account and tax numbers", comment: "PII category"), isOn: $draft.pii.financial)
                        Toggle(NSLocalizedString("SSNs, passports, driver's licenses and other IDs", comment: "PII category"), isOn: $draft.pii.governmentIDs)
                        Toggle(NSLocalizedString("Street addresses (city, state and postal code are kept)", comment: "PII category"), isOn: $draft.pii.addresses)
                    }
                    .disabled(!draft.pii.enabled)
                }
                .padding(8)
            }

            Text(NSLocalizedString("Source code is left to the pattern rules (emails, cards, SSNs) — names in code are almost always identifiers. Each swap is counted in the Security Timeline; the values themselves are never logged.", comment: "PII protection footnote"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // CC BY 4.0 attribution for the detector model.
            Link(destination: URL(string: "https://huggingface.co/nationaldesignstudio/rampart")!) {
                Text(verbatim: "Rampart — National Design Studio, CC BY 4.0")
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var promptInjectionSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(NSLocalizedString("Bromure scans the agent's AI traffic on-device for injected instructions — nothing leaves the Mac. Each detector uses a local model, downloaded from bromure.io the first time you enable it.", comment: ""))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox(label: Label(NSLocalizedString("Detectors", comment: ""),
                                  systemImage: "brain")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(NSLocalizedString("Detect prompt injection in source code", comment: ""),
                           isOn: $draft.promptInjection.detectSourceInjection)
                        // Checking the box asks the user to confirm the
                        // download (and its disk cost), then downloads with a
                        // progress panel — right away, so the model is ready by
                        // the time a VM runs. Declining/failing reverts the box,
                        // since the detector is a no-op without its model.
                        .onChange(of: draft.promptInjection.detectSourceInjection) { _, isOn in
                            guard isOn else { return }
                            // The detector model lives on the machine that runs
                            // the proxy; a remote client just saves the flag and
                            // the server downloads on demand.
                            #if os(macOS)
                            PromptInjectionModelDownloader.start(.promptGuard) { ok in
                                if !ok { draft.promptInjection.detectSourceInjection = false }
                            }
                            #endif
                        }
                    Text(NSLocalizedString("Scores the file contents, web pages, and tool output the agent reads (Prompt Guard). Catches “ignore previous instructions / exfiltrate secrets” hidden in a rogue repository. Downloads ~272 MB on first enable.", comment: ""))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Toggle(NSLocalizedString("Detect rogue instructions in CLAUDE.md files and similar", comment: ""),
                           isOn: $draft.promptInjection.detectRulesInjection)
                        .onChange(of: draft.promptInjection.detectRulesInjection) { _, isOn in
                            guard isOn else { return }
                            #if os(macOS)
                            PromptInjectionModelDownloader.start(.claudeMdGuard) { ok in
                                if !ok { draft.promptInjection.detectRulesInjection = false }
                            }
                            #endif
                        }
                    Text(NSLocalizedString("Scores the instruction / settings files every agent loads as authority: CLAUDE.md (Claude Code), AGENTS.md (Codex, Kimi and omp) and GROK.md (Grok), plus their nested and global variants. Downloads ~571 MB on first enable.", comment: "Prompt injection: rules-file detector"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }

            GroupBox(label: Label(NSLocalizedString("When an injection is detected", comment: ""),
                                  systemImage: "exclamationmark.triangle")) {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("", selection: $draft.promptInjection.onDetection) {
                        ForEach(PromptInjectionPolicy.Action.allCases, id: \.self) { a in
                            Text(a.displayName).tag(a)
                        }
                    }
                    .platformRadioGroupPickerStyle()
                    .labelsHidden()
                    .disabled(!draft.promptInjection.isActive)
                    Text(NSLocalizedString("“Log but continue” records detections to the Security Timeline. “Ask me what to do” pauses the request and shows the flagged text. “Block” fails the request outright.", comment: ""))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private var supplyChainSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(NSLocalizedString("Bromure scans every package fetch (npm, PyPI, Cargo, RubyGems, Maven, NuGet, Go modules, Packagist) through the host MITM and applies these policies before the agent sees the response. The in-VM `.npmrc` / `pip.conf` can only further restrict these settings — they cannot loosen them. Use the per-package allowlists for surgical overrides.", comment: ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox(label: Label(NSLocalizedString("Age gate", comment: ""),
                                  systemImage: "calendar")) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(NSLocalizedString("Refuse packages younger than the cutoff", comment: ""),
                           isOn: $draft.supplyChain.ageGateEnabled)
                    HStack {
                        Text(NSLocalizedString("Minimum age:", comment: ""))
                        Stepper(value: $draft.supplyChain.ageGateDays, in: 0...90) {
                            Text(String(format: NSLocalizedString("%d days", comment: ""),
                                        draft.supplyChain.ageGateDays))
                                .frame(minWidth: 80, alignment: .leading)
                        }
                        .disabled(!draft.supplyChain.ageGateEnabled)
                    }
                    Text(NSLocalizedString("Floating refs (`latest`, semver ranges) silently resolve to the newest version older than the cutoff. Pinned references to too-fresh versions get a 451 with a clear Bromure error.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    allowlistEditor(
                        title: NSLocalizedString("Exempt packages (format: `npm:axios` or just `axios`)", comment: ""),
                        list: $draft.supplyChain.ageGateAllowlist)
                }
                .padding(8)
            }

            GroupBox(label: Label(NSLocalizedString("OSV vulnerability check", comment: ""),
                                  systemImage: "ladybug")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(NSLocalizedString("Look up packages on api.osv.dev (free, no key required)", comment: ""),
                           isOn: $draft.supplyChain.osvEnabled)
                    Picker(NSLocalizedString("Block at severity:", comment: ""),
                           selection: $draft.supplyChain.osvSeverity) {
                        ForEach(SupplyChainPolicy.Severity.allCases, id: \.self) { s in
                            Text(s.displayName).tag(s)
                        }
                    }
                    .disabled(!draft.supplyChain.osvEnabled)
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    Text(NSLocalizedString("Aggregates GitHub Advisory Database + PyPI advisories + Go's database + RubySec etc. Off by default — a low-severity CVE in a transitive subpackage shouldn't interrupt a workflow.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }

            GroupBox(label: Label(NSLocalizedString("Package filtering", comment: ""),
                                  systemImage: "checkmark.shield")) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: $draft.supplyChain.packageFilter) {
                        ForEach(SupplyChainPolicy.PackageFilter.allCases, id: \.self) { f in
                            Text(f.displayName).tag(f)
                        }
                    }
                    .platformRadioGroupPickerStyle()
                    .labelsHidden()
                    Text(NSLocalizedString("One provider at a time: socket.dev vets each package against its reputation database before Bromure lets the fetch through; Depi replaces the npm registry outright — every npm fetch is re-routed to its filtering registry.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if draft.supplyChain.packageFilter == .socketDev {
                        Divider().padding(.vertical, 4)
                        HStack {
                            Text(NSLocalizedString("API key:", comment: ""))
                            SecureField("", text: $draft.supplyChain.socketAPIKey)
                                .textFieldStyle(.roundedBorder)
                            Link(destination: URL(string: "https://socket.dev/dashboard/settings/api-tokens")!) {
                                HStack(spacing: 2) {
                                    Text(NSLocalizedString("Get an API key", comment: ""))
                                    Image(systemName: "arrow.up.forward.square")
                                }
                                .font(.caption)
                            }
                        }
                        Text(NSLocalizedString("The key is stored host-side only — Bromure never exports it into the VM. Calls go directly to api.socket.dev from the host's MITM proxy.", comment: ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle(NSLocalizedString("Block compromised packages (rogue install scripts, malware-flagged, typosquats, suspicious telemetry)", comment: ""),
                               isOn: $draft.supplyChain.socketBlockCompromised)
                            .disabled(draft.supplyChain.socketAPIKey.isEmpty)
                        Toggle(NSLocalizedString("Block packages with known CVEs", comment: ""),
                               isOn: $draft.supplyChain.socketBlockCVE)
                            .disabled(draft.supplyChain.socketAPIKey.isEmpty)
                        Picker(NSLocalizedString("CVE block threshold:", comment: ""),
                               selection: $draft.supplyChain.socketCVESeverity) {
                            ForEach(SupplyChainPolicy.Severity.allCases, id: \.self) { s in
                                Text(s.displayName).tag(s)
                            }
                        }
                        .disabled(!draft.supplyChain.socketBlockCVE || draft.supplyChain.socketAPIKey.isEmpty)
                        .pickerStyle(.menu)
                        .frame(maxWidth: 280)
                    }

                    if draft.supplyChain.packageFilter == .depi {
                        Divider().padding(.vertical, 4)
                        HStack {
                            Text(NSLocalizedString("API key:", comment: ""))
                            SecureField("", text: $draft.supplyChain.depiAPIKey)
                                .textFieldStyle(.roundedBorder)
                            Link(destination: URL(string: "https://www.landh.tech/")!) {
                                HStack(spacing: 2) {
                                    Text(NSLocalizedString("Get an API key", comment: ""))
                                    Image(systemName: "arrow.up.forward.square")
                                }
                                .font(.caption)
                            }
                        }
                        Text(NSLocalizedString("Every npm registry request from the VM is re-routed to Depi's secure registry (depi-npm-proxy.landh.tech), authenticated host-side with this key — Bromure never exports it into the VM. If Depi rejects the key, the install fails with a clear error and Bromure alerts you.", comment: ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if draft.supplyChain.depiAPIKey.isEmpty {
                            Label(NSLocalizedString("Enter an API key — Depi stays off without one.", comment: ""),
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(label: Label(NSLocalizedString("Install scripts", comment: ""),
                                  systemImage: "scroll")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(NSLocalizedString("Strip preinstall / install / postinstall / prepare from npm tarballs on the fly", comment: ""),
                           isOn: $draft.supplyChain.stripInstallScripts)
                    Text(NSLocalizedString("Bromure rewrites the tarball, removes the script keys from `package.json`, and updates the registry metadata hash so npm's verification still passes for unpinned installs. Some packages (binding compilers — better-sqlite3, node-canvas, …) legitimately need install scripts; add them to the allowlist below.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    allowlistEditor(
                        title: NSLocalizedString("Allow install scripts for (format: `npm:better-sqlite3`)", comment: ""),
                        list: $draft.supplyChain.stripAllowlist)
                }
                .padding(8)
            }

            GroupBox(label: Label(NSLocalizedString("Lockfile-pinned installs", comment: ""),
                                  systemImage: "lock.fill")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(NSLocalizedString("Prompt before passing lockfile-pinned tarballs through unmodified (`npm ci`, `pip --require-hashes`)", comment: ""),
                           isOn: $draft.supplyChain.lockfilePrompt)
                    Text(NSLocalizedString("These installs use cryptographic integrity hashes baked into a lockfile — Bromure can't rewrite them without breaking verification. When this is on, the first lockfile-pinned fetch in a batch pops a host dialog (Allow once / 15 min / for the session / Don't allow); the entire batch follows the decision.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }

            // GitHub issue #54: a package a reputation check blocks, that
            // the user trusts, without turning the checks off.
            GroupBox(label: Label(NSLocalizedString("Trusted packages", comment: "supply chain settings: reputation allowlist"),
                                  systemImage: "checkmark.shield")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("When OSV or socket.dev blocks a package, Bromure asks whether to install it anyway (for this session, or always). Packages you always allow are listed here; their downloads skip those checks. A socket.dev malware verdict is never overridden.", comment: "supply chain settings: reputation allowlist"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    allowlistEditor(
                        title: NSLocalizedString("Install despite reputation warnings (format: `npm:workerd`)", comment: "supply chain settings: reputation allowlist"),
                        list: $draft.supplyChain.reputationAllowlist)
                }
                .padding(8)
            }
        }
        .padding(16)
        .onReceive(NotificationCenter.default.publisher(for: .bromureSupplyChainAllowlistChanged)) { note in
            // Allowed elsewhere while this editor is open (the Security
            // window, an override prompt): adopt it, so this older draft
            // can't drop it on Save.
            guard (note.object as? UUID) == draft.id, let entry = note.userInfo?["entry"] as? String,
                  !draft.supplyChain.reputationAllowlist.contains(where: { $0.lowercased() == entry.lowercased() })
            else { return }
            draft.supplyChain.reputationAllowlist.append(entry)
        }
    }

    /// Compact list-editor reused for the per-package allowlists.
    /// One entry per row, "+/-" buttons, no header chrome — keeps the
    /// settings panel from drowning in nested groups.
    @ViewBuilder
    private func allowlistEditor(title: String, list: Binding<[String]>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium))
            ForEach(Array(list.wrappedValue.enumerated()), id: \.offset) { (idx, value) in
                HStack {
                    TextField("", text: Binding(
                        get: { list.wrappedValue[idx] },
                        set: { list.wrappedValue[idx] = $0 }))
                        .textFieldStyle(.roundedBorder)
                    Button(action: {
                        var copy = list.wrappedValue
                        copy.remove(at: idx)
                        list.wrappedValue = copy
                    }) {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                }
            }
            Button(action: {
                list.wrappedValue.append("")
            }) {
                Label(NSLocalizedString("Add entry", comment: ""),
                      systemImage: "plus.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Font
            HStack(spacing: 12) {
                Text("Font").frame(width: 110, alignment: .trailing)
                Picker("", selection: Binding(
                    get: { draft.customFontFamily ?? terminalDefaults.fontFamily },
                    set: { draft.customFontFamily = $0 }
                )) {
                    ForEach(fontFamiliesForPicker, id: \.self) { fam in
                        Text(fam).tag(fam)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                Stepper(value: Binding(
                    get: { draft.customFontSize ?? terminalDefaults.fontSize },
                    set: { draft.customFontSize = $0 }
                ), in: 8...32) {
                    Text("\(draft.customFontSize ?? terminalDefaults.fontSize) pt")
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 50)
                }
            }

            // Cursor
            HStack(spacing: 12) {
                Text("Cursor").frame(width: 110, alignment: .trailing)
                Picker("", selection: $draft.cursorShape) {
                    ForEach(Profile.CursorShape.allCases, id: \.self) { shape in
                        Text(shape.displayName).tag(shape)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                Toggle("Blinking", isOn: $draft.cursorBlink)
                Spacer()
            }

            // Colors
            HStack(spacing: 24) {
                Text("Colors").frame(width: 110, alignment: .trailing)
                ColorPicker("Background", selection: $bgColor, supportsOpacity: false)
                    .onChange(of: bgColor) { draft.customBackgroundHex = bgColor.hexString }
                ColorPicker("Text", selection: $fgColor, supportsOpacity: false)
                    .onChange(of: fgColor) { draft.customForegroundHex = fgColor.hexString }
                Spacer()
            }

            // Opacity
            HStack(spacing: 12) {
                Text("Opacity").frame(width: 110, alignment: .trailing)
                Slider(value: $draft.windowOpacity, in: 0.3...1.0)
                    .frame(maxWidth: 240)
                Text("\(Int(draft.windowOpacity * 100))%")
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 44)
            }

            Divider().padding(.vertical, 4)

            HStack {
                Text("Defaults are seeded from your macOS Terminal.app profile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset to Terminal.app") {
                    draft.customFontFamily = "JetBrains Mono"
                    draft.customFontSize = terminalDefaults.fontSize
                    draft.customBackgroundHex = terminalDefaults.backgroundHex
                    draft.customForegroundHex = terminalDefaults.foregroundHex
                    bgColor = Color(hex: terminalDefaults.backgroundHex)
                    fgColor = Color(hex: terminalDefaults.foregroundHex)
                }
            }
        }
    }

    /// Fixed-width font families on this device, sorted. A terminal only makes
    /// sense in a monospace font, so we keep just the fixed-pitch families.
    /// We also exclude families whose name starts with `.` — those are
    /// macOS-internal identifiers (`.AppleSystemUIFontMonospaced`, …) that
    /// Linux fontconfig can't resolve, so picking one would silently fall
    /// back in the terminal.
    static let allFontFamilies: [String] = {
        platformMonospacedFontFamilies()
            .filter { !$0.hasPrefix(".") }
    }()

    /// Fonts that always exist in the *guest* image even when the host doesn't
    /// have them registered: JetBrains Mono (installed via apt) and the SF Mono
    /// families copied from Terminal.app at image-build time ("SF Mono" and
    /// "SF Mono Terminal"). `NSFont(name:)` returns nil for these on most Macs,
    /// so they'd never survive the host isFixedPitch filter — add them
    /// explicitly so they're selectable and resolve in the guest's fontconfig.
    static let guestBundledFonts = ["JetBrains Mono", "SF Mono", "SF Mono Terminal"]

    /// The list shown in the Picker — host monospace families plus the
    /// guest-bundled fonts, always including the currently-selected family so
    /// the Picker never shows blank.
    private var fontFamiliesForPicker: [String] {
        var set = Set(Self.allFontFamilies)
        set.formUnion(Self.guestBundledFonts)
        let current = draft.customFontFamily ?? terminalDefaults.fontFamily
        if !current.isEmpty { set.insert(current) }
        return set.sorted()
    }

    private func addFolder() {
        // Folder paths live on the machine that runs the VMs: a remote editor
        // browses that one's disk (HostFolderPicker), not this device's.
        if hostFolders != nil { showHostFolders = true; return }
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        if panel.runModal() == .OK {
            for url in panel.urls { shareFolder(url.path) }
        }
        #endif
    }

    private func shareFolder(_ path: String) {
        if !draft.folderPaths.contains(path), draft.folderPaths.count < 8 { draft.folderPaths.append(path) }
    }

    private var profileDirHint: String {
        "~/Library/Application Support/BromureAC/profiles/\(draft.id.uuidString.prefix(8))…/"
    }

    private var isValid: Bool {
        // Only the name is required to save. Empty API key is allowed
        // (token mode users may want to paste the key after creation;
        // subscription mode never needs one).
        guard !draft.name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        #if os(macOS)
        // A broken OpenShell policy fails closed (no network but the provider
        // layer), so it can't be saved; the editor shows why.
        if draft.usesOpenShellPolicy, (try? OpenShellPolicy.parse(draft.networkPolicy)) == nil { return false }
        // …and must fit inside the organization boundary.
        if draft.usesOpenShellPolicy,
           OpenShellGovernance.shared.check(policyYAML: draft.networkPolicy,
                                            providerRules: draft.openShellProviderRules)?.passed == false {
            return false
        }
        #endif
        // Strict credential mode binds every credential to its hosts; a custom
        // token with no host filter would be injected anywhere.
        if draft.strictCredentials, !draft.unboundCredentialNames.isEmpty { return false }
        return true
    }

    @ViewBuilder
    private func section<Content: View>(
        _ title: String,
        systemImage: String,
        color: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                GradientIcon(symbol: systemImage, color: color)
                Text(title).font(.headline)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .padding(.leading, 30)
        }
    }


}

// MARK: - Local Models (docs/local-models.md)

// The pane drives THIS machine's MLX catalog, downloads, and RAM gating —
// macOS-only (iOS filters the category out of the editor sidebar).
#if os(macOS)

/// The "Local Models" settings pane: an "Enable local models" master
/// toggle, a Local/Hybrid mode picker, and the curated MLX catalog with
/// RAM-fit gating — models that won't fit this Mac are greyed out and
/// unselectable (§5.3). The inference engine is bundled (in-process MLX),
/// so there's nothing to install. Downloads are immediate side effects
/// (global, not per-profile); the routing mode + active-model selection
/// persist on Save.
/// Routes the Local Models pane to a REMOTE server (the fat client). When set,
/// the RAM-fit gate, installed/download state and the download actions all
/// target the machine the engine runs on, not this Mac. All reads are closures
/// so they observe the mirrored controller live; nil = manage this machine.
@MainActor
struct RemoteModelBackend {
    var unifiedMemGB: () -> Int
    var state: (_ repo: String) -> ModelDownloadManager.State?
    var isInstalled: (_ repo: String) -> Bool
    var download: (_ model: CatalogModel) -> Void
    var cancel: (_ repo: String) -> Void
    var discard: (_ repo: String) -> Void
    var remove: (_ model: CatalogModel) -> Void
    /// Every repo installed on the server — including ones pulled outside
    /// the curated catalog (`model pull <any HF repo>`), which the pane must
    /// list or they're invisible and unselectable from the client.
    var installedRepos: () -> [String]
    var removeRepo: (_ repo: String) -> Void
    var installedSizeGB: (_ repo: String) -> Double?
    /// "Test Connection" for a custom inference server (vLLM, Ollama, …): the
    /// SERVER probes it — the machine whose launches use it, from its own
    /// address — and returns the model ids or throws its error. The client
    /// never contacts that server itself.
    /// `scope`: the configuration being tested, whose stored key a redacted
    /// one stands for.
    var probeServer: (_ baseURL: String, _ apiKey: String?, _ scope: EngineProbeScope) async throws -> [String]
    /// The models its tasks can run on besides the agents' own.
    var taskModelGroups: () -> [TaskModelGroup] = { [] }
}

/// A custom-server probe that failed on the remote (its reason, verbatim).
struct RemoteProbeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct LocalModelsSettingsView: View {
    @Binding var routing: Profile.Routing
    @Binding var activeModelID: String?
    /// User-supplied OpenAI-compatible engine (vLLM/Ollama/…) serving this
    /// profile's local models. nil/empty → the built-in in-process engine.
    @Binding var engineURL: String?
    @Binding var engineKey: String?
    /// Every distinct local model this profile would load at once — for the
    /// combined-memory warning (the engine can serve several in parallel).
    var selectedModelIDs: [String] = []
    /// Non-nil on the fat client: manage the REMOTE server's models instead of
    /// this machine's (RAM gate, downloads, installed state all go remote).
    var remote: RemoteModelBackend? = nil
    /// The workspace whose engine this is (a remote probe uses its stored key).
    var profileID: UUID? = nil

    private var hostGB: Int { remote?.unifiedMemGB() ?? HostMemory.unifiedMemoryGB() }
    // The curated catalog is a static list, identical on host and client, so
    // the rows come from here either way; only fit/installed/download differ.
    private let catalog = CatalogStore.shared.effective()

    // Data access + actions, routed to the server when `remote` is set.
    private func modelState(_ repo: String) -> ModelDownloadManager.State? {
        // No ?? fallthrough: with a remote backend, a repo with NO server
        // state (download finished) must not fall back to THIS Mac's manager,
        // whose launch-time interrupted-scan can surface a stale local
        // partial ("interrupted at 5 GB" for a model that completed remotely).
        if remote != nil { return remote?.state(repo) }
        return downloads.state(repo: repo)
    }
    private func modelInstalled(_ repo: String) -> Bool {
        _ = refreshTick   // local Remove bumps this to force a disk re-read
        return remote?.isInstalled(repo) ?? CatalogStore.shared.isInstalled(repo: repo)
    }
    private func cancelDownload(_ repo: String) {
        if let r = remote { r.cancel(repo) } else { downloads.cancel(repo: repo) }
    }
    private func discardDownload(_ repo: String) {
        if let r = remote { r.discard(repo) } else { downloads.discard(repo: repo) }
    }

    /// Combined memory of all distinct local models that would load at once.
    private var combinedMemGB: Int {
        selectedModelIDs.reduce(0) { $0 + (CatalogStore.shared.resolve($1)?.minUnifiedMemGB ?? 0) }
    }

    // Download progress lives in the shared manager so it survives leaving
    // and re-entering this pane (and so the VM-launch path can see it).
    private let downloads = ModelDownloadManager.shared

    /// Bumped when a model is removed to force the rows to re-read
    /// `CatalogStore.isInstalled` — that lookup hits disk and isn't observable,
    /// so without this the row keeps showing "Installed" after a Remove and the
    /// button appears to do nothing.
    @State private var refreshTick = 0

    /// "Enable local models" ↔ routing ≠ cloud. Turning it on defaults to Local.
    private var enableLocal: Binding<Bool> {
        Binding(
            get: { routing != .cloud },
            set: { on in
                if on {
                    if routing == .cloud { routing = .local }
                } else {
                    routing = .cloud
                }
            })
    }

    private var modeSelection: Binding<Profile.Routing> {
        Binding(get: { routing == .cloud ? .local : routing },
                set: { routing = $0 })
    }

    // MARK: Custom engine (bring your own vLLM / Ollama)

    /// Sticky picker selection; nil until touched → derived from whether a
    /// URL is saved. What persists is the URL itself: choosing Built-in
    /// clears it, and a custom selection with no URL falls back to built-in
    /// at launch.
    @State private var customEngineSelected: Bool?
    @State private var engineModels: [String] = []
    @State private var engineProbe: EngineProbeState = .idle
    private enum EngineProbeState: Equatable {
        case idle, probing
        case ok(Int)            // reachable; model count
        case failed(String)
    }

    private var usesCustomEngine: Bool {
        customEngineSelected ?? (engineURL?.isEmpty == false)
    }

    private var engineSelection: Binding<Bool> {
        Binding(get: { usesCustomEngine },
                set: { custom in
                    customEngineSelected = custom
                    if !custom {
                        engineURL = nil
                        engineKey = nil
                        engineProbe = .idle
                        engineModels = []
                    }
                })
    }

    private var normalizedEngineBase: URL? { Profile.normalizedEngineBase(engineURL) }

    /// Optional-String binding → TextField binding ("" ↔ nil).
    private func optionalText(_ b: Binding<String?>) -> Binding<String> {
        Binding(get: { b.wrappedValue ?? "" },
                set: { b.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    /// One call does both jobs: reachability check + model list. On the fat
    /// client this fetches from the CLIENT Mac, so a server-loopback URL can
    /// fail here yet work at launch — the manual model-id field covers that.
    private func probeEngine() {
        guard let base = normalizedEngineBase else { return }
        engineProbe = .probing
        let key = engineKey
        let remote = remote
        Task {
            do {
                // Fat client: the server tests it (its network, its address).
                let models: [String]
                if let remote { models = try await remote.probeServer(base.absoluteString, key, .workspace(profileID)) }
                else { models = try await ExternalEngine.listModels(base: base, apiKey: key) }
                await MainActor.run { engineModels = models; engineProbe = .ok(models.count) }
            } catch {
                await MainActor.run { engineModels = []; engineProbe = .failed(error.localizedDescription) }
            }
        }
    }

    @ViewBuilder private var engineSection: some View {
        Section {
            Picker("Engine", selection: engineSelection) {
                Text("Built-in — models run on this Mac").tag(false)
                Text("Custom server — your own vLLM, Ollama, …").tag(true)
            }
            .pickerStyle(.radioGroup)
            if usesCustomEngine {
                TextField("Server URL", text: optionalText($engineURL),
                          prompt: Text(verbatim: "http://127.0.0.1:11434"))
                SecureField("API key (optional)", text: optionalText($engineKey))
                HStack(spacing: 8) {
                    Button("Test Connection") { probeEngine() }
                        .disabled(normalizedEngineBase == nil || engineProbe == .probing)
                    switch engineProbe {
                    case .idle:
                        EmptyView()
                    case .probing:
                        ProgressView().controlSize(.small)
                    case .ok(let n):
                        Label(String(format: NSLocalizedString("Connected — %d model(s) available", comment: "custom engine probe ok"), n),
                              systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.green)
                    case .failed:
                        EmptyView()
                    }
                }
                // Its own row, wrapped in full: the server's reason is the
                // part that matters, and beside the button it was cut off.
                if case .failed(let why) = engineProbe {
                    Label(why, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        } footer: {
            Text(usesCustomEngine
                 ? "Any OpenAI-compatible server works — vLLM, Ollama, LM Studio, llama-server, on this Mac or another machine. Agents keep speaking their native APIs; Bromure translates in between."
                 : "The built-in engine runs MLX models in-process — nothing to install.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var customModelSection: some View {
        Section {
            TextField("Model id", text: optionalText($activeModelID),
                      prompt: Text(verbatim: "qwen3-coder:30b"))
            ForEach(engineModels, id: \.self) { id in
                HStack(spacing: 10) {
                    Image(systemName: activeModelID == id ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(activeModelID == id ? Color.accentColor : Color.secondary)
                    Text(id).font(.callout)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { activeModelID = id }
            }
        } header: {
            Text("Model")
        } footer: {
            Text("The id the server reports at /v1/models — test the connection to list them, or type one. On Ollama, pull the model first.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { if engineModels.isEmpty, engineProbe == .idle { probeEngine() } }
    }

    var body: some View {
        // Establish a dependency on refreshTick so a Remove re-runs the rows'
        // `installed` lookup (CatalogStore.isInstalled is a non-observable disk read).
        let _ = refreshTick
        return Form {
            Section {
                Toggle(isOn: enableLocal) {
                    Text("Enable local models")
                    Text("Run a coding model on this Mac instead of the cloud.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if routing != .cloud {
                Section {
                    Text("Every request runs on this Mac — nothing leaves the machine. Replies are private but bounded by the model you can fit in memory.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                engineSection

                if usesCustomEngine {
                    customModelSection
                }

                if !usesCustomEngine, combinedMemGB > 0, combinedMemGB > Int(Double(hostGB) * 0.85) {
                    Section {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                // Ternary Text(cond ? a : b) with interpolation resolves to
                                // the non-localizing Text(String) overload, so format explicitly.
                                Text(combinedMemGB > hostGB
                                     ? String(format: NSLocalizedString("Selected local models need ~%d GB together — more than this Mac's %d GB.", comment: "combined-memory warning, over budget"), combinedMemGB, hostGB)
                                     : String(format: NSLocalizedString("Selected local models need ~%d GB together, close to this Mac's %d GB.", comment: "combined-memory warning, near budget"), combinedMemGB, hostGB))
                                Text("They run in parallel (one engine, several models), so their memory adds up. Drop one, or pick smaller models.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(combinedMemGB > hostGB ? .red : .orange)
                        }
                    }
                }

                if !usesCustomEngine {
                    Section {
                        ForEach(catalog.sortedForDisplay) { model in
                            modelRow(model)
                        }
                    } header: {
                        Text("Models  ·  \(hostGB) GB unified memory")
                    } footer: {
                        Text("Greyed-out models need more memory than this Mac has.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    let extras = extraInstalledRepos()
                    if !extras.isEmpty {
                        Section {
                            ForEach(extras, id: \.self) { repo in
                                extraRepoRow(repo)
                            }
                        } header: {
                            Text("Installed outside the catalog")
                        } footer: {
                            Text("Pulled directly by repo (`model pull`) — fully usable, just not curated.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    /// Installed repos absent from the curated catalog — server-side on the
    /// fat client, this machine's otherwise.
    private func extraInstalledRepos() -> [String] {
        _ = refreshTick
        let curated = Set(catalog.models.map(\.repo))
        let repos = remote?.installedRepos() ?? CatalogStore.shared.installedRepos()
        return repos.filter { !curated.contains($0) }.sorted()
    }

    @ViewBuilder private func extraRepoRow(_ repo: String) -> some View {
        let isActive = (activeModelID == repo)
        HStack(spacing: 10) {
            Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .onTapGesture { activeModelID = repo }
            VStack(alignment: .leading, spacing: 2) {
                Text(repo).font(.callout)
                let gb = remote != nil
                    ? (remote?.installedSizeGB(repo) ?? 0)
                    : Double(CatalogStore.shared.installedBytes(repo: repo)) / 1_000_000_000
                if gb > 0.01 {
                    Text(String(format: "%.1f GB on disk", gb))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(NSLocalizedString("Remove", comment: ""), role: .destructive) {
                if let r = remote { r.removeRepo(repo) }
                else { try? CatalogStore.shared.removeInstalled(repo: repo) }
                if activeModelID == repo { activeModelID = nil }
                refreshTick += 1
            }
            .buttonStyle(.borderless).controlSize(.small)
        }
    }

    // MARK: Model row

    @ViewBuilder private func modelRow(_ model: CatalogModel) -> some View {
        let fit = RAMFitGate.fit(model: model, hostUnifiedMemGB: hostGB)
        let wontFit = (fit == .wontFit)
        let isActive = (activeModelID == model.id)
        let state = modelState(model.repo)
        // "Installed" only when fully downloaded — never while a pull is
        // still running (isInstalled checks completeness).
        let installed = (state == nil) && modelInstalled(model.repo)

        HStack(spacing: 10) {
            // Active-model radio (only meaningful when it fits).
            Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .onTapGesture { if !wontFit { activeModelID = model.id } }

            tierBadge(ModelCatalog.tier(forMinMemGB: model.minUnifiedMemGB))

            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayName).font(.callout)
                HStack(spacing: 6) {
                    Text(fit.badge)
                        .foregroundStyle(fit == .fits ? .green : (fit == .tight ? .orange : .secondary))
                    Text("· \(Int(model.downloadGB)) GB")
                    if model.toolCalling == .verified {
                        Label("tools", systemImage: "checkmark.seal.fill").labelStyle(.titleAndIcon)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }

            Spacer()

            modelAction(model: model, state: state, installed: installed, wontFit: wontFit)
        }
        .opacity(wontFit ? 0.45 : 1)
        .disabled(wontFit)
        .padding(.vertical, 2)
    }

    @ViewBuilder private func modelAction(model: CatalogModel,
                                          state: ModelDownloadManager.State?,
                                          installed: Bool, wontFit: Bool) -> some View {
        switch state {
        case .downloading(let frac, let label):
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    ProgressView(value: frac).progressViewStyle(.linear).frame(width: 110)
                    Text(label).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button {
                    cancelDownload(model.repo)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Stop download")
            }
        case .interrupted(let onDisk, let total):
            // A pull the app didn't finish (crash/kill). Offer to resume it
            // (HubDownloader skips files already on disk) or discard the
            // partial. (Bug#2.)
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Interrupted").font(.caption2).foregroundStyle(.orange)
                    Text(total > 0 ? ProgressBar.bytesLabel(onDisk, total)
                                   : ByteCountFormatter.string(fromByteCount: onDisk, countStyle: .file))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Resume") { startDownload(model) }.controlSize(.small)
                Button {
                    discardDownload(model.repo)
                } label: {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Discard the partial download")
            }
        case .failed(let msg):
            HStack(spacing: 6) {
                Button("Retry") { startDownload(model) }.controlSize(.small)
            }
            .help(msg)
        case nil:
            if installed {
                Menu {
                    Button("Remove", role: .destructive) { removeModel(model) }
                } label: {
                    Label("Installed", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                .platformBorderlessMenuStyle().fixedSize()
            } else {
                Button("Download") { startDownload(model) }
                    .controlSize(.small)
                    .disabled(wontFit)
            }
        }
    }

    @ViewBuilder private func tierBadge(_ tier: String) -> some View {
        Text(tier)
            .font(.caption2.bold().monospaced())
            .frame(width: 26, height: 18)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
    }

    // MARK: Actions (immediate side effects)

    private func startDownload(_ model: CatalogModel) {
        if let r = remote {
            r.download(model)
        } else {
            downloads.start(repo: model.repo,
                            totalBytes: Int64(model.downloadGB * 1_000_000_000))
        }
        if activeModelID == nil { activeModelID = model.id }
    }

    private func removeModel(_ model: CatalogModel) {
        if let r = remote {
            r.remove(model)
        } else {
            do {
                try CatalogStore.shared.removeInstalled(repo: model.repo)
            } catch {
                FileHandle.standardError.write(Data(
                    "[models] remove \(model.repo) failed: \(error)\n".utf8))
            }
        }
        if activeModelID == model.id { activeModelID = nil }
        refreshTick += 1   // force the row to re-read isInstalled (see refreshTick)
    }
}
#endif

// MARK: - Credential field label helpers

/// Bold caption that sits above a credential input, naming the field.
/// Shared by every credential row so the labelling stays consistent.
/// The passed string is localized here, so call sites pass plain English.
private func credFieldLabel(_ text: String) -> some View {
    Text(NSLocalizedString(text, comment: "credential field label"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
}

/// Small tertiary line under a credential input explaining what to type.
/// The passed string is localized here, so call sites pass plain English.
private func credFieldHint(_ text: String) -> some View {
    Text(NSLocalizedString(text, comment: "credential field hint"))
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .fixedSize(horizontal: false, vertical: true)
}

// MARK: - Manual token row (Advanced)

/// One editable row for the Advanced→Manual tokens list. Pairs a name
/// + env var + real value (masked) + optional host filter.
private struct ManualTokenRow: View {
    @Binding var token: ManualToken
    var onRemove: () -> Void

    @State private var revealReal: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Name — the display label for this entry, plus the remove button.
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    credFieldLabel("Name")
                    Spacer()
                    Button(action: onRemove) {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Remove this credential", comment: ""))
                }
                TextField("", text: $token.name,
                          prompt: Text(NSLocalizedString("e.g. Stripe (sandbox)", comment: "")))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                credFieldHint("A name for you to recognise this entry. Shown here only — never sent anywhere.")
            }

            // Real secret — the actual key (masked), OR a 1Password `op://`
            // reference (shown in the clear, since only the path is stored).
            let isOpRef = OnePasswordCLI.reference(in: token.realValue) != nil
            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel(isOpRef ? "1Password reference" : "Real secret")
                HStack(spacing: 6) {
                    ZStack {
                        if isOpRef || revealReal {
                            TextField("", text: $token.realValue,
                                      prompt: Text(isOpRef ? "op://vault/item/field" : "sk_live_…"))
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("", text: $token.realValue, prompt: Text("sk_live_…"))
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .labelsHidden()
                    if !isOpRef {
                        Button {
                            revealReal.toggle()
                        } label: {
                            Image(systemName: revealReal ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(revealReal
                              ? NSLocalizedString("Hide value", comment: "")
                              : NSLocalizedString("Show value", comment: ""))
                    }
                }
                if isOpRef {
                    credFieldHint("A 1Password secret reference (op://…). Only this path is stored — Bromure resolves the secret with the op CLI at launch and refreshes it every 2 minutes; the VM only ever sees a fake.")
                    if !OnePasswordCLI.isInstalled {
                        Button {
                            if let url = URL(string: OnePasswordCLI.installURL) {
                                platformOpenURL(url)
                            }
                        } label: {
                            Label(NSLocalizedString("Get 1Password CLI", comment: ""),
                                  systemImage: "arrow.up.right.square")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                } else {
                    credFieldHint("Your real API key. Stays on macOS — the VM only ever sees a fake stand-in. You can also paste a 1Password reference (op://vault/item/field).")
                }
            }

            // Env var — the variable the fake is exported under inside the VM.
            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Environment variable")
                TextField("", text: $token.envVarName, prompt: Text("STRIPE_API_KEY"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                credFieldHint("The agent reads the fake token from this variable inside the VM. Leave blank to inject nothing and copy it in yourself.")
            }

            // Hosts — restrict where the fake is swapped back to the real key.
            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("API host(s) (optional)")
                HostListField(hosts: $token.hostFilters,
                              prompt: "api.stripe.com, api.example.com")
                credFieldHint("Hostnames only, comma-separated, no https:// or path. The real key is substituted only on requests to these hosts and their subdomains. Leave blank to allow any host. The key is never sent over plain HTTP, unless you write the host as http://host:port.")
            }

        }
        .padding(10)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Environment variable row

private struct EnvironmentVariableRow: View {
    @Binding var entry: EnvironmentVariable
    var onRemove: () -> Void

    var body: some View {
        let nameTrim = entry.name.trimmingCharacters(in: .whitespaces)
        let nameInvalid = !nameTrim.isEmpty && !EnvironmentVariable.isValidName(nameTrim)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Name", text: $entry.name, prompt: Text("MY_ENV_VAR"))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Text("=")
                    .foregroundStyle(.tertiary)
                TextField("Value", text: $entry.value, prompt: Text("1"))
                    .textFieldStyle(.roundedBorder)
                Button(action: onRemove) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this variable")
            }
            if nameInvalid {
                Text("Name must match `[A-Za-z_][A-Za-z0-9_]*` to be exported.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - MCP server row

private struct MCPServerRow: View {
    @Binding var server: MCPServer
    var onRemove: () -> Void
    @State private var showJSON = false
    @State private var isAuthorizing = false
    @State private var authError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Name", text: $server.name, prompt: Text("my-server"))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                if !showJSON {
                    Picker("", selection: $server.transport) {
                        ForEach(MCPServer.Transport.allCases, id: \.self) { t in
                            Text(t.rawValue.uppercased()).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                }
                Toggle("", isOn: $server.enabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help(LocalizedStringKey(server.enabled ? "Enabled" : "Disabled"))
                Spacer()
                Button {
                    if !showJSON && server.rawJSON.isEmpty {
                        server.rawJSON = generateJSON()
                    } else if showJSON {
                        server.rawJSON = ""
                    }
                    showJSON.toggle()
                } label: {
                    Image(systemName: showJSON ? "slider.horizontal.3" : "curlybraces")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help(LocalizedStringKey(showJSON ? "Switch to form" : "Edit as JSON"))
                Button(action: onRemove) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this server")
            }
            if showJSON {
                jsonEditor
            } else {
                formFields
            }
        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
        .opacity(server.enabled ? 1.0 : 0.6)
        .onAppear {
            if !server.rawJSON.isEmpty { showJSON = true }
        }
    }

    @ViewBuilder
    private var formFields: some View {
        switch server.transport {
        case .stdio:
            HStack(spacing: 6) {
                TextField("Command", text: $server.command, prompt: Text("npx"))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 140)
                TextField("Arguments", text: Binding(
                    get: { server.arguments.joined(separator: " ") },
                    set: { server.arguments = $0.components(separatedBy: " ").filter { !$0.isEmpty } }
                ), prompt: Text(verbatim: "-y @upstash/context7-mcp"))
                    .textFieldStyle(.roundedBorder)
            }
        case .http:
            TextField("URL", text: $server.url, prompt: Text(verbatim: "https://mcp.example.com/mcp"))
                .textFieldStyle(.roundedBorder)
            DisclosureGroup("Authentication") {
                VStack(alignment: .leading, spacing: 6) {
                    // OAuth section
                    if !server.url.isEmpty {
                        HStack(spacing: 8) {
                            if server.oauthState != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("Authorized")
                                    .font(.caption)
                                if let exp = server.oauthState?.expiresAt {
                                    Text("expires \(exp, style: .relative)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Re-authorize") { authorizeOAuth() }
                                    .font(.caption)
                                    .disabled(isAuthorizing)
                                Button("Revoke") {
                                    server.oauthState = nil
                                    server.bearerToken = ""
                                }
                                .font(.caption)
                                .foregroundStyle(.red)
                            } else {
                                #if os(macOS)
                                Button(LocalizedStringKey(isAuthorizing ? "Authorizing\u{2026}" : "Authorize with OAuth\u{2026}")) {
                                    authorizeOAuth()
                                }
                                .font(.caption)
                                .disabled(isAuthorizing)
                                if let err = authError {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                #else
                                // The OAuth dance runs on the Mac that injects
                                // the token (localhost callback listener).
                                Text("Authorize OAuth from the desktop app; a static token works from here.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                #endif
                            }
                        }
                        Divider()
                        Text("Or enter a static token:")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    // Manual token fields
                    HStack(spacing: 6) {
                        Text("Env var name")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 80, alignment: .trailing)
                        TextField("", text: $server.bearerTokenEnvVar,
                                  prompt: Text("e.g. FIGMA_OAUTH_TOKEN"))
                            .textFieldStyle(.roundedBorder)
                            .disabled(server.oauthState != nil)
                    }
                    if !server.bearerTokenEnvVar.isEmpty {
                        HStack(spacing: 6) {
                            Text("Token")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 80, alignment: .trailing)
                            if server.oauthState != nil {
                                Text("Managed by OAuth")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                SecureField("", text: $server.bearerToken,
                                            prompt: Text("Never sent to VM — swapped by proxy"))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
            .font(.caption)
        }
    }

    private func authorizeOAuth() {
        // The broker runs a localhost callback listener + browser dance on the
        // machine that will inject the token — host-side only. On iOS the
        // Authorize button is hidden (see oauthSupported).
        #if os(macOS)
        guard !isAuthorizing else { return }
        isAuthorizing = true
        authError = nil
        Task { @MainActor in
            defer { isAuthorizing = false }
            do {
                let broker = MCPOAuthBroker()
                let result = try await broker.authorizeServer(url: server.url, existingState: server.oauthState)
                server.oauthState = MCPOAuthState(
                    clientID: result.clientID,
                    clientSecret: result.clientSecret,
                    authorizationEndpoint: result.authorizationEndpoint,
                    tokenEndpoint: result.tokenEndpoint,
                    registrationEndpoint: result.registrationEndpoint,
                    accessToken: result.accessToken,
                    refreshToken: result.refreshToken,
                    expiresAt: result.expiresIn.map {
                        Date().addingTimeInterval(TimeInterval($0))
                    },
                    callbackPort: result.callbackPort
                )
                server.bearerToken = result.accessToken
                if server.bearerTokenEnvVar.isEmpty {
                    let sanitized = server.name
                        .uppercased()
                        .replacingOccurrences(of: " ", with: "_")
                        .replacingOccurrences(of: "-", with: "_")
                    server.bearerTokenEnvVar = "MCP_OAUTH_\(sanitized)"
                }
            } catch MCPOAuthBroker.BrokerError.authorizationCancelled {
                // User cancelled — no error to show.
            } catch {
                authError = error.localizedDescription
            }
        }
        #endif
    }

    private var jsonEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Raw JSON config — passed directly to the agent's MCP config file.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextEditor(text: $server.rawJSON)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 80, maxHeight: 160)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(Color.platformControlBackground)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(jsonValid ? Color.clear : Color.red.opacity(0.5))
                )
            if !jsonValid {
                Text("Invalid JSON")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
    }

    private var jsonValid: Bool {
        guard !server.rawJSON.isEmpty,
              let data = server.rawJSON.data(using: .utf8) else { return true }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    private func generateJSON() -> String {
        var obj: [String: Any] = [:]
        switch server.transport {
        case .stdio:
            obj["command"] = server.command
            if !server.arguments.isEmpty { obj["args"] = server.arguments }
        case .http:
            obj["type"] = "http"
            obj["url"] = server.url
            if !server.bearerTokenEnvVar.isEmpty {
                obj["bearerTokenEnvVar"] = server.bearerTokenEnvVar
            }
        }
        let env = server.environment.filter(\.isUsable)
        if !env.isEmpty {
            obj["env"] = env.reduce(into: [String: String]()) { $0[$1.name] = $1.value }
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]
        ), let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }
}

// MARK: - Storage stack

/// Three stacked rows that make explicit the "OS image → per-profile
/// disk → per-profile home" layering. Top of the stack is closest to
/// the user (their home dir); bottom is the shared, immutable base.
/// The two top layers carry destructive "Erase / Reset" actions; the
/// base is documented as rebuild-via-app-menu only.
private struct StorageStackView: View {
    let isNewProfile: Bool
    let context: ProfileStorageContext
    /// An erase or reset changed the disks under the editor: the home size
    /// field's floor follows the image (gone after an erase, so a smaller
    /// home can be picked), and nothing else would redraw it.
    var onStorageChanged: () -> Void = {}

    /// Run a storage action, then re-measure and tell the editor.
    private func changing(_ action: @escaping () -> Void) -> () -> Void {
        { action(); onStorageChanged(); Task { await refreshSizes() } }
    }

    /// Computed asynchronously on view appear so a huge npm-global tree
    /// doesn't block the editor's first paint.
    @State private var diskBytes: Int64?
    @State private var homeBytes: Int64?
    @State private var homeMTime: Date?
    @State private var baseBytes: Int64?

    /// A remote workspace (fat client): shown, not erased from here.
    private var remote: Bool { context.remoteSizes != nil }
    private static let remoteHelp = NSLocalizedString(
        "Erasing and restoring storage is done on the server Mac.", comment: "storage, fat client")

    var body: some View {
        VStack(spacing: 0) {
            // Top — your home dir.
            StorageLayerRow(
                accent: .orange,
                symbol: "house.fill",
                title: NSLocalizedString("Your home folder", comment: ""),
                subtitle: context.profileHomeImageURL != nil
                    ? NSLocalizedString("Project clones, dotfiles, .ssh keys, npm-global, .cargo, shell history — on a private ext4 disk image that shrinks as files are deleted.", comment: "")
                    : NSLocalizedString("Project clones, dotfiles, .ssh keys, npm-global, .cargo, shell history, anything in /home/ubuntu.", comment: ""),
                metadata: homeMetadata,
                size: homeBytes,
                action: isNewProfile
                    ? nil
                    : .init(
                        label: NSLocalizedString("Erase home…", comment: ""),
                        role: .destructive,
                        enabled: !remote && !context.isRunning
                            && (context.profileHomeURL != nil
                                || context.profileHomeImageURL != nil),
                        disabledHelp: remote ? Self.remoteHelp : context.isRunning
                            ? NSLocalizedString("Close the session window first.", comment: "")
                            : NSLocalizedString("Created on first launch.", comment: ""),
                        handler: changing(context.onResetHome)
                      ),
                // One slot, model-exclusive: legacy homes offer the upgrade,
                // ext4 homes offer the checkpoint rollback.
                secondaryAction: {
                    if isNewProfile { return nil }
                    if context.onUpgradeHome != nil {
                        return .init(
                            label: NSLocalizedString("Upgrade storage…", comment: ""),
                            role: nil,
                            enabled: !remote && !context.isRunning,
                            disabledHelp: remote ? Self.remoteHelp
                                : NSLocalizedString("Close the session window first.", comment: ""),
                            handler: { context.onUpgradeHome?() })
                    }
                    if context.onRestoreHome != nil {
                        return .init(
                            label: NSLocalizedString("Restore home…", comment: ""),
                            role: nil,
                            enabled: !remote && !context.isRunning,
                            disabledHelp: remote ? Self.remoteHelp
                                : NSLocalizedString("Close the session window first.", comment: ""),
                            handler: { context.onRestoreHome?() })
                    }
                    return nil
                }()
            )

            Divider()

            // Middle — per-profile system disk (CoW clone).
            StorageLayerRow(
                accent: .blue,
                symbol: "internaldrive.fill",
                title: NSLocalizedString("Workspace system disk", comment: ""),
                subtitle: NSLocalizedString("A read-write copy of the base OS, just for this workspace. Holds anything you `sudo apt install`, edits to /etc and /var, system-level config.", comment: "Storage layer subtitle — per-workspace system disk"),
                metadata: diskMetadata,
                size: diskBytes,
                action: isNewProfile
                    ? nil
                    : .init(
                        label: NSLocalizedString("Reset to base…", comment: ""),
                        role: .destructive,
                        enabled: !remote && !context.isRunning && context.profileDiskURL != nil,
                        disabledHelp: remote ? Self.remoteHelp : context.isRunning
                            ? NSLocalizedString("Close the session window first.", comment: "")
                            : NSLocalizedString("Created on first launch.", comment: ""),
                        handler: changing(context.onResetDisk)
                      )
            )

            Divider()

            // Bottom — shared base OS image. Read-only, no per-profile
            // action — rebuild lives in the app menu, intentionally
            // distant because it affects every profile.
            StorageLayerRow(
                accent: .gray,
                symbol: "cube.fill",
                title: NSLocalizedString("Base OS image", comment: ""),
                subtitle: NSLocalizedString("Ubuntu Noble + Node, Claude Code, Codex, gh, glab, fonts. Shared by every workspace, immutable at runtime.", comment: "Storage layer subtitle — shared base OS image"),
                metadata: baseMetadata,
                size: baseBytes,
                action: nil,
                bottomNote: NSLocalizedString("Rebuild via the app menu (∼5–10 min).", comment: "Base OS image rebuild note"),
                noteHelp: NSLocalizedString("Affects every workspace, so it's parked outside this editor.", comment: "Base OS image rebuild help")
            )
        }
        .background(Color.platformWindowBackground,
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.gray.opacity(0.18), lineWidth: 1)
        )
        .task {
            await refreshSizes()
        }
    }

    private var homeMetadata: String {
        if isNewProfile { return NSLocalizedString("Created on first launch.", comment: "") }
        guard context.profileHomeURL != nil || context.profileHomeImageURL != nil else {
            return NSLocalizedString("Not yet created.", comment: "Storage layer status — home not created yet")
        }
        if let mtime = homeMTime {
            return String(format: NSLocalizedString("Active %@.", comment: "Storage layer status — recently active, arg is a relative age"), relativeAge(of: mtime))
        }
        return NSLocalizedString("Quiet — no recent activity.", comment: "Storage layer status — home idle")
    }

    private var diskMetadata: String {
        if isNewProfile { return NSLocalizedString("Created on first launch.", comment: "") }
        guard context.profileDiskURL != nil else { return NSLocalizedString("Not yet cloned.", comment: "Storage layer status — disk not cloned yet") }
        if let v = context.baseImageVersion {
            return String(format: NSLocalizedString("Cloned from base v%@.", comment: "Storage layer status — disk cloned from base version, arg is version stamp"), v)
        }
        return NSLocalizedString("Cloned from base.", comment: "Storage layer status — disk cloned from base")
    }

    private var baseMetadata: String {
        var parts: [String] = []
        if let v = context.baseImageVersion { parts.append("v\(v)") }
        if let d = context.baseImageBuildDate {
            parts.append(String(format: NSLocalizedString("built %@", comment: "Storage layer status — base image build date, arg is a date"), Self.dateFormatter.string(from: d)))
        }
        return parts.isEmpty ? NSLocalizedString("Built once per app version.", comment: "Storage layer status — base image build cadence") : parts.joined(separator: " · ")
    }

    @MainActor
    private func refreshSizes() async {
        // Off-main computation, then push back. Keeps the editor
        // interactive even if the home walk takes a beat.
        if let r = context.remoteSizes {
            (baseBytes, diskBytes, homeBytes, homeMTime) = (r.base, r.disk, r.home, r.homeMTime)
            return
        }
        let baseURL = context.baseImageURL
        let diskURL = context.profileDiskURL
        let homeURL = context.profileHomeURL
        let homeImageURL = context.profileHomeImageURL
        let m = await Task.detached(priority: .utility) {
            StorageSizes.measure(base: baseURL, disk: diskURL, home: homeURL, homeImage: homeImageURL)
        }.value
        let (b, d, h) = (m.base, m.disk, m.home)
        homeMTime = m.homeMTime
        baseBytes = b
        diskBytes = d
        homeBytes = h
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    /// "2 minutes ago", "yesterday", "last week" — short, human.
    private func relativeAge(of date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }
}

private struct StorageLayerRow: View {
    struct Action {
        var label: String
        var role: ButtonRole?
        var enabled: Bool
        var disabledHelp: String?
        var handler: () -> Void
    }

    let accent: Color
    let symbol: String
    let title: String
    let subtitle: String
    let metadata: String
    let size: Int64?
    let action: Action?
    /// Optional non-destructive action rendered left of `action` (e.g. the
    /// home row's "Upgrade storage…").
    var secondaryAction: Action? = nil
    var bottomNote: String? = nil
    var noteHelp: String? = nil

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB, .useKB]
        f.includesUnit = true
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Colored left edge — visually identifies the layer.
            Rectangle()
                .fill(accent.gradient)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: symbol)
                        .foregroundStyle(accent)
                        .font(.body)
                        .frame(width: 18)
                    Text(title)
                        .font(.body.weight(.semibold))
                    Spacer()
                    Text(sizeLabel)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Text(metadata)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if let secondaryAction {
                        Button(role: secondaryAction.role) {
                            secondaryAction.handler()
                        } label: {
                            Text(secondaryAction.label)
                        }
                        .controlSize(.small)
                        .disabled(!secondaryAction.enabled)
                        .help(secondaryAction.enabled ? "" : (secondaryAction.disabledHelp ?? ""))
                    }
                    if let action {
                        Button(role: action.role) {
                            action.handler()
                        } label: {
                            Text(action.label)
                        }
                        .controlSize(.small)
                        .disabled(!action.enabled)
                        .help(action.enabled ? "" : (action.disabledHelp ?? ""))
                    }
                }

                if let bottomNote {
                    Text(bottomNote)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .help(noteHelp ?? "")
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
        }
    }

    private var sizeLabel: String {
        guard let size else { return "—" }
        if size == 0 { return "—" }
        return Self.byteFormatter.string(fromByteCount: size)
    }
}

// MARK: - Per-tool config card

/// One agent's row in the Agent pane. Header has the tool icon, name,
/// the enable toggle, and a "Primary" pill (radio-style: clicking on a
/// non-primary card promotes it). Body shows auth mode + API key when
/// the tool is enabled.
private struct ToolConfigCard: View {
    let tool: Profile.Tool
    let isPrimary: Bool
    let isEnabled: Bool
    @Binding var spec: Profile.ToolSpec
    /// Installed local models. Empty → the "Local model" option is greyed
    /// out. Used only to gate the radio; agents don't pick from this list.
    let localModels: [CatalogModel]
    /// Host of the workspace's user-supplied inference server (the Local
    /// Models "Custom server" engine — vLLM, Ollama, …). Non-nil keeps
    /// "Local model" selectable with an empty catalog: the models live on
    /// that server, nothing needs downloading on this Mac.
    let externalEngineHost: String?
    /// Display name of the profile's active local model (chosen in the
    /// Local Models pane). Every agent in `.local` mode runs on it.
    let activeLocalModelName: String?
    @Binding var bedrockModelID: String
    let onToggleEnabled: (Bool) -> Void
    let onMakePrimary: () -> Void
    let profileDirHint: String
    /// Date this tool's subscription was registered host-side (nil = not yet).
    /// Drives the inline Register / Re-register+Forget controls on the
    /// Subscription radio row. `onRegisterSubscription == nil` hides them.
    let subscriptionRegisteredAt: Date?
    /// Non-nil when the provider REJECTED this credential's refresh — the
    /// sign-in is dead and only re-registering fixes it.
    var subscriptionReauthRequiredAt: Date? = nil
    let onRegisterSubscription: (() -> Void)?
    let onForgetSubscription: (() -> Void)?

    /// omp is provider-agnostic: a provider picker (+ optional custom base URL
    /// and model override) so switching provider or going local is one click.
    @ViewBuilder private var ompProviderControls: some View {
        Picker(NSLocalizedString("Provider", comment: "omp upstream provider"),
               selection: Binding(get: { spec.effectiveOmpProvider },
                                  set: { spec.ompProvider = $0 })) {
            ForEach(spec.tool == .hermes ? Profile.OmpProvider.allCases : Profile.OmpProvider.ompChoices,
                    id: \.self) { p in
                Text(p.displayName).tag(p)
            }
        }
        if spec.effectiveOmpProvider == .custom {
            TextField(NSLocalizedString("OpenAI-compatible base URL (https://…/v1)",
                                        comment: "omp custom provider base URL"),
                      text: Binding(get: { spec.ompBaseURL ?? "" },
                                    set: { spec.ompBaseURL = $0 }))
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
        }
        TextField(NSLocalizedString("Model (optional — e.g. opus, gpt-5.2)",
                                    comment: "omp --model override"),
                  text: Binding(get: { spec.ompModel ?? "" },
                                set: { spec.ompModel = $0 }))
            .textFieldStyle(.roundedBorder)
            .disableAutocorrection(true)
        Text(tool == .hermes
             ? NSLocalizedString("Hermes Agent runs on the provider you pick here, with its API key below — or choose **Local model** above to run on this Mac. Switch anytime.",
                                 comment: "Hermes Agent provider help")
             : NSLocalizedString("omp works with 60+ providers. Pick one and paste its API key below — or choose **Local model** above to run on this Mac. Switch anytime.",
                                 comment: "omp provider help"))
            .font(.caption).foregroundStyle(.secondary)
    }

    /// The base-URL env var this tool reads, for the explanatory caption.
    private var localBaseURLEnvName: String {
        switch tool {
        case .claude: return "ANTHROPIC_BASE_URL"
        case .codex:  return "OPENAI_BASE_URL"
        case .grok:   return "XAI_BASE_URL"
        // Kimi reads no base-URL env var — its provider (and the local
        // override) is config-driven; KIMI_MODEL_BASE_URL is the closest
        // equivalent and is what the local-mode exports set.
        case .kimi:   return "KIMI_MODEL_BASE_URL"
        case .omp:    return "ANTHROPIC_BASE_URL"
        case .hermes: return "OPENAI_BASE_URL"
        // Never local (ModelAgent.runsOtherProviders); the picker hides it.
        case .muse:   return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: tool.sfSymbol)
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(.purple.gradient, in: RoundedRectangle(cornerRadius: 5))
                Text(tool.displayName)
                    .font(.body.weight(.medium))
                Spacer()
                if isPrimary {
                    Label("Primary", systemImage: "star.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.orange.gradient, in: Capsule())
                } else if isEnabled {
                    Button("Make primary") { onMakePrimary() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Toggle("", isOn: Binding(get: { isEnabled }, set: onToggleEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if isEnabled {
                // Custom radio group so the Subscription row can carry an inline
                // Register / Re-register+Forget control.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Profile.AuthMode.allCases, id: \.self) { m in
                        if m == .bedrock && tool != .claude {
                            EmptyView()
                        } else if (m == .subscription || m == .local) && tool == .muse {
                            // Muse Code: Meta's API by key only (its sign-in
                            // isn't kept on the host yet), never a local model.
                            EmptyView()
                        } else if m == .subscription && tool == .omp {
                            // omp is API-key only (no OAuth subscription);
                            // Hermes's subscription is its Nous Portal sign-in.
                            EmptyView()
                        } else {
                            let localDisabled = (m == .local && localModels.isEmpty
                                                 && externalEngineHost == nil)
                            HStack(spacing: 8) {
                                Button { spec.authMode = m } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: spec.authMode == m
                                              ? "largecircle.fill.circle" : "circle")
                                            .foregroundStyle(spec.authMode == m
                                                             ? Color.accentColor : Color.secondary)
                                        Text(m.displayName).foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(localDisabled)
                                .opacity(localDisabled ? 0.45 : 1)

                                if localDisabled {
                                    Text("— download a model in Local Models")
                                        .font(.caption).foregroundStyle(.secondary)
                                }

                                if m == .subscription, let onRegister = onRegisterSubscription {
                                    if subscriptionRegisteredAt != nil {
                                        if subscriptionReauthRequiredAt != nil {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundStyle(.orange).controlSize(.small)
                                            Text(NSLocalizedString("Sign-in expired", comment: "subscription needs re-registration"))
                                                .font(.caption).foregroundStyle(.orange)
                                        } else {
                                            Image(systemName: "checkmark.seal.fill")
                                                .foregroundStyle(.green).controlSize(.small)
                                        }
                                        Button(NSLocalizedString("Re-register…", comment: "")) { onRegister() }
                                            .buttonStyle(.borderless).controlSize(.small)
                                        if let onForget = onForgetSubscription {
                                            Button(NSLocalizedString("Forget", comment: ""),
                                                   role: .destructive) { onForget() }
                                                .buttonStyle(.borderless).controlSize(.small)
                                        }
                                    } else {
                                        Button(NSLocalizedString("Register…", comment: "")) { onRegister() }
                                            .buttonStyle(.borderless).controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                }

                switch spec.authMode {
                case .token:
                    if tool.switchesProvider { ompProviderControls }
                    SecureField(
                        envVarPlaceholder,
                        text: Binding(
                            get: { spec.apiKey ?? "" },
                            set: { spec.apiKey = $0 }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                case .subscription:
                    EmptyView()
                case .bedrock:
                    Text("Claude Code will authenticate via AWS Bedrock using the credentials configured in the AWS section below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LabeledContent(NSLocalizedString("Default Model ID", comment: "")) {
                        TextField("us.anthropic.claude-sonnet-4-6-v1:0",
                                  text: $bedrockModelID)
                            .textFieldStyle(.roundedBorder)
                            .disableAutocorrection(true)
                    }
                    Text("Configure AWS credentials (SSO or static keys) in the Credentials → AWS section.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .local:
                    if let host = externalEngineHost {
                        Text("Runs on your inference server at \(host) — \(tool.displayName) is pointed at it through \(localBaseURLEnvName). The model is the one selected in **Local Models**\(activeLocalModelName.map { ": \($0)" } ?? " — pick one there.")")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if localModels.isEmpty {
                        Text("No local models installed yet. Enable and download one in the Local Models section.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Runs on this Mac via the local engine — \(tool.displayName) is pointed at it through \(localBaseURLEnvName). The model is the one selected in **Local Models**\(activeLocalModelName.map { ": \($0)" } ?? ".")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isEnabled ? Color.platformTextBackground : Color.platformWindowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isPrimary ? Color.orange.opacity(0.45) : Color.gray.opacity(0.2),
                        lineWidth: isPrimary ? 1.5 : 1)
        )
        .opacity(isEnabled ? 1.0 : 0.7)
    }

    private var envVarPlaceholder: String {
        switch tool {
        case .claude: return "Anthropic API key"
        case .codex:  return "OpenAI API key"
        case .grok:   return "xAI API key"
        case .kimi:   return "Moonshot API key"
        case .muse:   return "Meta API key"
        // Provider-agnostic; the adjacent provider selector clarifies which
        // key this is. Neutral placeholder avoids implying a specific vendor.
        case .omp, .hermes: return "API key"
        }
    }
}

// MARK: - Kubernetes context row

/// One editable row for a KubeconfigEntry. Shows name + server inline;
/// expands to reveal CA, namespace, and the auth-method-specific
/// fields (token / cert+key / exec command + args).
private struct KubeconfigRow: View {
    @Binding var entry: KubeconfigEntry
    var onRemove: () -> Void

    @State private var expanded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Server").frame(width: 80, alignment: .trailing)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        TextField("https://k8s.example.com:6443",
                                  text: $entry.serverURL)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack(alignment: .top, spacing: 6) {
                        Text("CA cert").frame(width: 80, alignment: .trailing)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            TextEditor(text: $entry.caCertPEM)
                                .font(.system(.caption, design: .monospaced))
                                .frame(height: 60)
                                .border(Color.secondary.opacity(0.25))
                            Text("Optional. Leave blank to trust the Bromure CA only (the proxy still validates the upstream).")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    HStack(spacing: 6) {
                        Text("Namespace").frame(width: 80, alignment: .trailing)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        TextField("default", text: $entry.namespace)
                            .textFieldStyle(.roundedBorder)
                    }
                    Divider()
                    authPicker
                    authFields
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox.fill")
                        .foregroundStyle(.secondary)
                    TextField("context-name", text: $entry.name)
                        .textFieldStyle(.plain)
                        .font(.callout.weight(.semibold))
                    if !entry.serverURL.isEmpty {
                        Text(entry.serverURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    authBadge
                    Button(action: onRemove) {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless)
                }
            }
        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }

    private var authBadge: some View {
        Text(authLabel)
            .font(.caption2)
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(authColor.gradient))
    }
    private var authLabel: String {
        switch entry.auth {
        case .bearerToken:  return NSLocalizedString("token", comment: "")
        case .clientCert:   return NSLocalizedString("cert", comment: "")
        case .execPlugin:   return NSLocalizedString("exec", comment: "")
        }
    }
    private var authColor: Color {
        switch entry.auth {
        case .bearerToken:  return .blue
        case .clientCert:   return .green
        case .execPlugin:   return .purple
        }
    }

    @ViewBuilder
    private var authPicker: some View {
        HStack(spacing: 6) {
            Text("Auth").frame(width: 80, alignment: .trailing)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { authKind },
                set: { switchAuthKind(to: $0) }
            )) {
                Text("Bearer token").tag("token")
                Text("Client certificate").tag("cert")
                Text("Exec plugin").tag("exec")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
    private var authKind: String {
        switch entry.auth {
        case .bearerToken: return "token"
        case .clientCert:  return "cert"
        case .execPlugin:  return "exec"
        }
    }
    private func switchAuthKind(to kind: String) {
        switch kind {
        case "token": entry.auth = .bearerToken("")
        case "cert":  entry.auth = .clientCert(certPEM: "", keyPEM: "")
        case "exec":  entry.auth = .execPlugin(command: "", args: [], refreshSeconds: 600)
        default: break
        }
    }

    @ViewBuilder
    private var authFields: some View {
        switch entry.auth {
        case .bearerToken(let t):
            HStack(spacing: 6) {
                Text("Token").frame(width: 80, alignment: .trailing)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                SecureField("eyJ… or sa-…", text: Binding(
                    get: { t }, set: { entry.auth = .bearerToken($0) }))
                    .textFieldStyle(.roundedBorder)
            }
        case .clientCert(let cert, let key):
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Text("Cert PEM").frame(width: 80, alignment: .trailing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextEditor(text: Binding(
                        get: { cert },
                        set: { entry.auth = .clientCert(certPEM: $0, keyPEM: key) }))
                        .font(.system(.caption, design: .monospaced))
                        .frame(height: 60)
                        .border(Color.secondary.opacity(0.25))
                }
                HStack(alignment: .top, spacing: 6) {
                    Text("Key PEM").frame(width: 80, alignment: .trailing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextEditor(text: Binding(
                        get: { key },
                        set: { entry.auth = .clientCert(certPEM: cert, keyPEM: $0) }))
                        .font(.system(.caption, design: .monospaced))
                        .frame(height: 60)
                        .border(Color.secondary.opacity(0.25))
                }
            }
        case .execPlugin(let cmd, let args, let secs):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Command").frame(width: 80, alignment: .trailing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextField("/usr/local/bin/aws", text: Binding(
                        get: { cmd },
                        set: { entry.auth = .execPlugin(command: $0, args: args, refreshSeconds: secs) }))
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 6) {
                    Text("Args").frame(width: 80, alignment: .trailing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextField("eks get-token --cluster-name foo (space-separated)",
                              text: Binding(
                                get: { args.joined(separator: " ") },
                                set: { newVal in
                                    let parts = newVal.split(separator: " ").map(String.init)
                                    entry.auth = .execPlugin(command: cmd, args: parts, refreshSeconds: secs)
                                }))
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 6) {
                    Text("Refresh").frame(width: 80, alignment: .trailing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Stepper(value: Binding(
                        get: { secs },
                        set: { entry.auth = .execPlugin(command: cmd, args: args, refreshSeconds: $0) }),
                            in: 60...3600, step: 60) {
                        Text("\(secs / 60) min")
                            .font(.caption.monospaced())
                    }
                    Spacer()
                }
                Text("Bromure runs this command on the host every refresh interval, parses the kubectl ExecCredential JSON, and feeds the resulting token into the proxy's swap map. The VM's kubectl never executes the plugin.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - HTTPS credential row

/// One editable row in the HTTPS-tokens list. Host is a free text field
/// (so self-hosted GitLab / Gitea work) but we surface a "create token"
/// link for the well-known forges. Token is masked by default.
private struct HTTPSCredentialRow: View {
    @Binding var credential: GitHTTPSCredential
    var onRemove: () -> Void
    var onOpenTokenPage: (String) -> Void

    @State private var revealToken: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Host")
                HStack(spacing: 6) {
                    Image(systemName: hostSymbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    TextField("", text: $credential.host, prompt: Text("github.com"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                    Button {
                        onOpenTokenPage(credential.host)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Open this host's token-creation page in your browser", comment: ""))
                    .disabled(!hasKnownTokenPage)

                    Button(action: onRemove) {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Remove this credential", comment: ""))
                }
                credFieldHint("The git host these credentials sign in to. Works with self-hosted GitLab / Gitea too.")
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Username")
                    TextField("", text: $credential.username, prompt: Text("octocat"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Personal access token")
                    HStack(spacing: 6) {
                        ZStack {
                            if revealToken {
                                TextField("", text: $credential.token, prompt: Text("ghp_…"))
                                    .textFieldStyle(.roundedBorder)
                            } else {
                                SecureField("", text: $credential.token, prompt: Text("ghp_…"))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .labelsHidden()
                        Button {
                            revealToken.toggle()
                        } label: {
                            Image(systemName: revealToken ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(revealToken
                              ? NSLocalizedString("Hide token", comment: "")
                              : NSLocalizedString("Show token", comment: ""))
                    }
                }
            }
        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }

    private var hostSymbol: String {
        let h = credential.host.lowercased()
        if h == "github.com" || h.hasSuffix(".github.com") { return "cat.fill" }
        if h == "gitlab.com" || h.hasPrefix("gitlab.")     { return "fox.fill" }
        return "globe"
    }

    private var hasKnownTokenPage: Bool {
        let h = credential.host.lowercased()
        return h == "github.com" || h.hasSuffix(".github.com")
            || h == "gitlab.com" || h.hasPrefix("gitlab.")
            || h == "bitbucket.org"
    }
}

// MARK: - HTTPS database endpoint row

private struct DatabaseEndpointRow: View {
    @Binding var endpoint: HTTPDatabaseEndpoint
    /// Variables another endpoint exports too (only one reaches the VM).
    var sharedNames: [String] = []
    var onRemove: () -> Void

    @State private var revealSecret: Bool = false

    private var envVarsText: Binding<String> {
        Binding(
            get: { endpoint.envVars.joined(separator: ", ") },
            set: { raw in
                endpoint.envVars = raw
                    .split(whereSeparator: { $0 == "," || $0 == " " || $0.isNewline || $0 == "\t" })
                    .map(String.init)
            }
        )
    }

    private var hostPrompt: String {
        switch endpoint.engine {
        case .mongoDataAPI:  return "data.mongodb-api.com"
        case .clickHouse:    return "myhost.clickhouse.cloud:8443 or self-hosted host"
        case .elasticsearch: return "my-deployment.es.io"
        case .postgres:      return "db.example.com"
        case .mysql:         return "db.example.com"
        }
    }
    private var secretPrompt: String {
        switch endpoint.auth {
        case .basic:  return "password"
        case .apiKey: return "API key"
        case .bearer: return "bearer token"
        }
    }
    private var envVarPrompt: String {
        switch endpoint.engine {
        case .mongoDataAPI:  return "MONGODB_API_KEY"
        case .clickHouse:    return "CLICKHOUSE_PASSWORD"
        case .elasticsearch: return "ELASTIC_PASSWORD"
        case .postgres:      return "PGPASSWORD"
        case .mysql:         return "MYSQL_PWD"
        }
    }

    private var portText: Binding<String> {
        Binding(
            get: { endpoint.port.map(String.init) ?? "" },
            set: { endpoint.port = Int($0.trimmingCharacters(in: .whitespaces)) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    credFieldLabel("Name (optional)")
                    Spacer()
                    Button(action: onRemove) {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Remove this endpoint", comment: ""))
                }
                TextField("", text: $endpoint.name,
                          prompt: Text(NSLocalizedString("e.g. Production cluster", comment: "")))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                credFieldHint("A name for you to recognise this endpoint. Shown here only.")
            }

            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Host")
                TextField("", text: $endpoint.host, prompt: Text(hostPrompt))
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .labelsHidden()
                credFieldHint(endpoint.engine.isWire
                    ? "The server's hostname, as the agent connects to it. Bromure always signs in to this name, whatever address the agent dials."
                    : "The hostname the agent connects to — no https:// or path. Both the credential swap and Guardrails scope to this host, so self-hosted instances work.")
            }

            if endpoint.engine.isWire {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        credFieldLabel("Port")
                        TextField("", text: portText,
                                  prompt: Text(endpoint.engine.defaultPort.map(String.init) ?? ""))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        credFieldLabel("Database (optional)")
                        TextField("", text: $endpoint.database, prompt: Text("app"))
                            .textFieldStyle(.roundedBorder)
                            .disableAutocorrection(true)
                            .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        credFieldLabel("TLS to the server")
                        Picker("", selection: $endpoint.tls) {
                            ForEach(HTTPDatabaseEndpoint.WireTLS.allCases, id: \.self) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Authentication")
                    Picker("", selection: $endpoint.auth) {
                        ForEach(HTTPDatabaseEndpoint.AuthKind.allCases, id: \.self) { a in
                            Text(a.displayName).tag(a)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            if endpoint.auth == .basic || endpoint.engine.isWire {
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Username")
                    TextField("", text: $endpoint.username, prompt: Text("default"))
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .labelsHidden()
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Secret")
                HStack(spacing: 6) {
                    ZStack {
                        if revealSecret {
                            TextField("", text: $endpoint.secret, prompt: Text(secretPrompt))
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("", text: $endpoint.secret, prompt: Text("•••• ••••"))
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    .labelsHidden()
                    Button {
                        revealSecret.toggle()
                    } label: {
                        Image(systemName: revealSecret ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(revealSecret
                          ? NSLocalizedString("Hide secret", comment: "")
                          : NSLocalizedString("Show secret", comment: ""))
                }
                credFieldHint("Your real secret. Stays on macOS — the VM only ever sees a fake stand-in.")
            }

            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Environment variable(s)")
                TextField("", text: envVarsText, prompt: Text(envVarPrompt))
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .labelsHidden()
                credFieldHint("Variable(s) the fake secret is exported under in the VM — comma-separated for more than one. Reference these from your code / connection string.")
            }

            if endpoint.engine.isWire {
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Connection URL variable (optional)")
                    TextField("", text: $endpoint.urlEnvVar, prompt: Text("DATABASE_URL"))
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .labelsHidden()
                    credFieldHint("Receives a full connection URL (user, fake password, host, port, database).")
                }
            }

            if !sharedNames.isEmpty {
                Label(String(format: NSLocalizedString("Another endpoint also exports %@. Only one value reaches the VM: give this endpoint its own name.", comment: "database endpoint"),
                             sharedNames.joined(separator: ", ")),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Docker registry row

private struct DockerRegistryRow: View {
    @Binding var cred: DockerRegistryCredential
    var onRemove: () -> Void

    @State private var revealPassword: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                credFieldLabel("Registry host")
                HStack(spacing: 6) {
                    Image(systemName: hostSymbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    TextField("", text: $cred.host, prompt: Text("ghcr.io"))
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .labelsHidden()
                    Button(action: onRemove) {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Remove this registry", comment: ""))
                }
                credFieldHint("The registry you docker pull / push to, e.g. ghcr.io or a private registry host.")
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Username")
                    TextField("", text: $cred.username, prompt: Text("octocat"))
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 3) {
                    credFieldLabel("Password or token")
                    HStack(spacing: 6) {
                        ZStack {
                            if revealPassword {
                                TextField("", text: $cred.password,
                                          prompt: Text("ghp_…"))
                                    .textFieldStyle(.roundedBorder)
                            } else {
                                SecureField("", text: $cred.password,
                                            prompt: Text("•••• ••••"))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .labelsHidden()
                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(revealPassword
                              ? NSLocalizedString("Hide password", comment: "")
                              : NSLocalizedString("Show password", comment: ""))
                    }
                }
            }
        }
        .padding(8)
        .background(Color.platformTextBackground,
                    in: RoundedRectangle(cornerRadius: 6))
    }

    private var hostSymbol: String {
        let h = cred.host.lowercased()
        if h == "ghcr.io"                            { return "cat.fill" }
        if h.contains("gitlab")                      { return "fox.fill" }
        if h == "docker.io" || h == "index.docker.io" { return "cube.box.fill" }
        return "shippingbox.fill"
    }
}

// MARK: - SSH-key viewer

struct SSHKeyView: View {
    let profileName: String
    let publicKey: String
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SSH public key — \(profileName)")
                .font(.title3.bold())
            Text("Paste this into github.com/settings/keys (or your hosting provider's equivalent). The matching private key lives only inside this workspace.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                Text(publicKey)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.platformTextBackground)
                    .cornerRadius(6)
            }
            .frame(height: 80)

            HStack {
                Button("Copy to clipboard") {
                    platformCopyToPasteboard(publicKey)
                }
                Button("Open GitHub keys page") {
                    if let url = URL(string: "https://github.com/settings/keys") {
                        platformOpenURL(url)
                    }
                }
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 540, height: 280)
    }
}

// MARK: - Automation defaults bridge

// Preferences-only panels: they configure THIS machine's VM subnet, relay
// transport default, and automation server — none of which exist on iOS.
#if os(macOS)

/// App-wide workspace-subnet control (Preferences → Resources). Toggles this
/// install onto a private random /24 in 172.16.0.0/12 and lets the user
/// re-randomize it, so multiple bromures don't all collide on 192.168.64.0/24
/// when a rich client mirrors several remotes. Changes apply on the next launch
/// (or immediately if no workspace VM has booted yet this session).
@MainActor
private struct SubnetSettingsView: View {
    @AppStorage("vmnet.useRandom172") private var useRandom = false
    @State private var subnet = VMNetSwitch.savedRandom172BaseString()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Workspace subnet")
                .font(.headline)
            Toggle(isOn: Binding(
                get: { useRandom },
                set: { on in
                    useRandom = on
                    if on {
                        VMNetSwitch.ensureRandom172Base()
                        subnet = VMNetSwitch.savedRandom172BaseString()
                        VMNetSwitch.shared.setSubnetStrategy(.randomClassB172)
                    }
                })) {
                Text("Use a private subnet (avoids clashes across remotes)")
            }
            if useRandom {
                HStack(spacing: 8) {
                    Text("\(subnet ?? "—")/24")
                        .font(.system(.body, design: .monospaced))
                    Button("Randomize") {
                        VMNetSwitch.rerollRandom172Base()
                        subnet = VMNetSwitch.savedRandom172BaseString()
                    }
                }
            }
            Text("Each install normally uses 192.168.64.0/24, which collides when the rich client mirrors more than one remote. A private 172.16.x.x subnet keeps them distinct. Changes apply the next time your workspaces start.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// App-wide P2P transport preference: opt into the UDP relay (RelayARQ over
/// TURN-UDP), off by default. Shown only in Preferences (the Resources pane);
/// bound to the same `p2p.udpRelay.enabled` key `P2PRelayConfig` reads, so the
/// dialer offers UDP relay candidates only while this is on.
private struct RelayTransportSettingsView: View {
    @AppStorage("p2p.udpRelay.enabled") private var udpRelayEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Remote transport")
                .font(.headline)
            Toggle(isOn: $udpRelayEnabled) {
                Text("UDP relay transport (experimental)")
            }
            Text("When a remote connection falls back to the relay, prefer a UDP path (RelayARQ) that resists packet loss better than the TCP relay, dropping back to TCP when UDP is blocked. Applies to new connections; the relay server must also have UDP transport enabled.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Read/write the app-wide automation settings stored in UserDefaults,
/// and live-toggle the HTTP server on the AC delegate when the user flips
/// the switch. Used only by the Preferences "Automation" pane.
@MainActor
private struct AutomationDefaultsStore {
    private let std = UserDefaults.standard

    var enabled: Bool {
        // Defaults to false (opt-in). Matches the delegate's
        // `startAutomationServerIfNeeded` gate.
        std.bool(forKey: "automation.enabled")
    }
    var port: Int {
        let n = std.integer(forKey: "automation.port")
        return n > 0 ? n : 9223
    }
    var bindAddress: String {
        std.string(forKey: "automation.bindAddress") ?? "127.0.0.1"
    }

    var enabledBinding: Binding<Bool> {
        Binding(
            get: { self.enabled },
            set: { on in
                self.std.set(on, forKey: "automation.enabled")
                guard let d = NSApp.delegate as? ACAppDelegate else { return }
                if on {
                    d.startAutomationServerIfNeeded()
                } else {
                    d.stopAutomationServer()
                }
            }
        )
    }

    var portBinding: Binding<Int> {
        Binding(
            get: { self.port },
            set: { v in self.std.set(max(1, min(65535, v)), forKey: "automation.port") }
        )
    }

    var bindAddressBinding: Binding<String> {
        Binding(
            get: { self.bindAddress },
            set: { v in
                self.std.set(v.isEmpty ? "127.0.0.1" : v, forKey: "automation.bindAddress")
            }
        )
    }
}

#endif

extension ProfileEditorView {
    /// A remote editor: shared folders are picked on its server.
    func withHostFolders(_ source: HostFolderSource?) -> ProfileEditorView {
        var copy = self
        copy.hostFolders = source
        return copy
    }

    /// A remote editor: only the agents and providers its server knows.
    func withHostOffer(_ offer: HostOffer) -> ProfileEditorView {
        var copy = self
        copy.hostOffer = offer
        return copy
    }
}

#if os(macOS)
extension ProfileEditorView {
    /// Attach the per-provider sign-in health Settings › Models shows.
    func withSubscriptionHealth(_ f: ((ModelProvider) -> SubscriptionLoginHealth?)?) -> ProfileEditorView {
        var copy = self
        copy.subscriptionHealth = f
        return copy
    }
}
#endif

/// A comma/space-separated host list typed as free text. The text is the
/// field's own state — parsed into `hosts` as you type, never re-formatted
/// under the cursor (a computed join/split binding ate the "," and " " the
/// moment they were typed, so a second host ran into the first: #39).
struct HostListField: View {
    @Binding var hosts: [String]
    var prompt: String
    @State private var text: String = ""

    static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == " " || $0.isNewline || $0 == "\t" })
            .map { String($0) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        TextField("", text: $text, prompt: Text(prompt))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .onAppear { text = hosts.joined(separator: ", ") }
            .onChange(of: text) { _, new in
                let parsed = Self.parse(new)
                if parsed != hosts { hosts = parsed }
            }
            .onChange(of: hosts) { _, new in
                // Changed elsewhere (not by typing here): show it.
                if Self.parse(text) != new { text = new.joined(separator: ", ") }
            }
    }
}

/// An ⓘ beside a setting that shows its full explanation in a popover, so a
/// settings pane reads as one short line per setting.
struct InfoTip: View {
    private let text: Text
    @State private var shown = false

    init(_ key: LocalizedStringKey) { text = Text(key) }
    init(verbatim s: String) { text = Text(verbatim: s) }

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(Text("More about this setting"))
        .accessibilityLabel(Text("More about this setting"))
        .popover(isPresented: $shown, arrowEdge: .trailing) {
            text.font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 340, alignment: .leading)
                .padding(14)
        }
    }
}

/// Preferences' rows for the model each task size means, one per agent.
struct TaskModelRows: View {
    @Binding var chosen: [String: [String: String]]?
    /// Models of other sources a size can mean too.
    var groups: [TaskModelGroup] = []

    var body: some View {
        ForEach(TaskModels.tools, id: \.self) { tool in
            LabeledContent {
                HStack(spacing: 6) {
                    ForEach(TaskSize.allCases, id: \.self) { size in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(size.label).font(.system(size: 10)).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            HStack(spacing: 2) {
                                if let r = TaskRoute(model(tool, size).wrappedValue) {
                                    Text(r.model).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .help(r.model)
                                        .frame(height: 22)
                                } else {
                                    TextField(size.label, text: model(tool, size),
                                              prompt: Text(NSLocalizedString("Agent's own model", comment: "task size preference")))
                                        .labelsHidden()
                                        .textFieldStyle(.roundedBorder)
                                        .multilineTextAlignment(.leading)
                                }
                                if !groups.isEmpty { sources(tool, size) }
                            }
                        }
                        .frame(width: 125)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(String(format: NSLocalizedString("Task sizes: %@", comment: "task size preference; %@ = agent name"), tool.displayName))
                    InfoTip(verbatim: TaskSize.explanation)
                }
            }
        }
    }

    /// Another source's model for a size, or back to a name typed in.
    private func sources(_ tool: Profile.Tool, _ size: TaskSize) -> some View {
        Menu {
            Button(TaskModels.defaults[tool.rawValue]?[size.rawValue]
                   ?? NSLocalizedString("Agent's own model", comment: "task size preference")) {
                model(tool, size).wrappedValue = TaskModels.defaults[tool.rawValue]?[size.rawValue] ?? ""
            }
            ForEach(groups, id: \.place) { g in
                Section(g.name) {
                    ForEach(g.models, id: \.self) { m in
                        Button(m) { model(tool, size).wrappedValue = TaskRoute(place: g.place, model: m)?.text ?? "" }
                    }
                }
            }
        } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(NSLocalizedString("Other models", comment: "task size preference: menu"))
    }

    private func model(_ tool: Profile.Tool, _ size: TaskSize) -> Binding<String> {
        Binding(get: { chosen?[tool.rawValue]?[size.rawValue] ?? TaskModels.defaults[tool.rawValue]?[size.rawValue] ?? "" },
                set: {
                    var m = TaskModels(chosen)
                    m.set(tool, size, $0)
                    chosen = m.chosen
                })
    }
}
