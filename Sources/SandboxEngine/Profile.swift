import Foundation

/// Preset profile colors.
public enum ProfileColor: String, Codable, CaseIterable, Equatable {
    case blue, red, green, orange, purple, pink, teal, gray

    /// Display name for the UI.
    public var label: String {
        rawValue.capitalized
    }
}

/// A named browser profile with its own settings and optional persistent storage.
public struct Profile: Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var comments: String
    public var color: ProfileColor?
    public var settings: ProfileSettings
    public var createdAt: Date
    public var lastUsedAt: Date?

    public init(name: String, comments: String = "", color: ProfileColor? = .blue, settings: ProfileSettings = ProfileSettings()) {
        self.id = UUID()
        self.name = name
        self.comments = comments
        self.color = color
        self.settings = settings
        self.createdAt = Date()
    }

    /// Whether this profile keeps data between sessions.
    public var isPersistent: Bool {
        settings.persistent
    }

    /// Whether this profile uses encrypted persistent storage.
    public var isEncrypted: Bool {
        settings.persistent && settings.encryptOnDisk
    }

    // Migration: decode old `isPersistent` field as `encryptOnDisk`
    enum CodingKeys: String, CodingKey {
        case id, name, comments, color, settings, createdAt, lastUsedAt
        case isPersistent  // legacy key
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        comments = try c.decodeIfPresent(String.self, forKey: .comments) ?? ""
        color = try c.decodeIfPresent(ProfileColor.self, forKey: .color)
        settings = try c.decodeIfPresent(ProfileSettings.self, forKey: .settings) ?? ProfileSettings()
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)

        // Migrate legacy isPersistent → persistent + encryptOnDisk
        if let legacy = try c.decodeIfPresent(Bool.self, forKey: .isPersistent), legacy {
            settings.persistent = true
            settings.encryptOnDisk = true
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(comments, forKey: .comments)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encode(settings, forKey: .settings)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastUsedAt, forKey: .lastUsedAt)
    }
}

/// A custom root CA certificate stored as PEM in the profile JSON.
public struct CustomRootCA: Codable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var pem: String

    public init(name: String, pem: String) {
        self.name = name
        self.pem = pem
    }
}

public struct UserExtension: Codable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var extensionID: String
    public var enabled: Bool = true
    public var curated: Bool

    public init(name: String, extensionID: String, curated: Bool = false) {
        self.name = name
        self.extensionID = extensionID
        self.curated = curated
    }
}

/// VPN mode for the browser session.
public enum VPNMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// No VPN — direct connection.
    case none
    /// Cloudflare WARP (SOCKS5 proxy inside the guest).
    case cloudflareWarp
    /// WireGuard (full network tunnel inside the guest, works with any provider).
    case wireGuard
    /// IKEv2/IPsec (full network tunnel via strongSwan, supports EAP/cert/PSK).
    case ikev2
    /// OpenVPN (full network tunnel via the openvpn client; user pastes a
    /// .ovpn config, optionally with username/password auth).
    case openVPN
}

/// Which browser binary the session launches. The Ubuntu image bakes
/// all of them: Chromium (native deb), and official Google Chrome and
/// Brave (catalog postinstall steps). A persistent profile disk holds the browser's
/// user-data-dir, whose content belongs to whichever browser wrote it —
/// the editor locks this choice once that disk exists.
public enum BrowserChoice: String, Codable, CaseIterable, Equatable, Sendable {
    case chromium
    case chrome
    case brave

    public var displayName: String {
        switch self {
        case .chromium: return "Chromium"
        case .chrome: return "Google Chrome"
        case .brave: return "Brave"
        }
    }
}

/// IKEv2 authentication method.
public enum IKEv2AuthMethod: String, Codable, CaseIterable, Equatable, Sendable {
    /// EAP-MSCHAPv2 (username/password).
    case eap
    /// X.509 certificate (mutual TLS with client cert).
    case certificate
    /// Pre-shared key.
    case psk
}

/// Trace verbosity level for HTTP session recording.
public enum TraceLevel: Int, Codable, CaseIterable, Sendable {
    case disabled = 0
    case basic = 1     // timestamp, method, URL, status, duration
    case headers = 2   // basic + request/response headers + post data
    case full = 3      // headers + response body

    /// Verbosity the cloud uploader should ship at when this level is set
    /// on a managed profile. `.disabled` has no cloud equivalent — callers
    /// must gate on enablement before reading this.
    public var cloudLevel: CloudTracePolicy.Level {
        switch self {
        case .disabled, .basic: return .basic
        case .headers:          return .headers
        case .full:             return .full
        }
    }
}

/// Webcam capture quality — maps to AVCaptureSession presets.
public enum WebcamQuality: String, Codable, CaseIterable, Sendable {
    case low = "low"
    case medium = "medium"
    case high = "high"

    public var label: String {
        switch self {
        case .low: "Low (640\u{00d7}480)"
        case .medium: "Medium (1280\u{00d7}720)"
        case .high: "High (1920\u{00d7}1080)"
        }
    }
}

/// Webcam overlay effects (city/time, name badge, logo, face swap).
public struct WebcamEffects: Codable, Equatable, Sendable {
    /// City name shown in the top-left corner.
    public var cityName: String = ""
    /// IANA time zone identifier (e.g. "America/New_York").
    public var timeZoneIdentifier: String = ""
    /// Display name shown in the bottom-right corner (TV anchor style).
    public var displayName: String = ""
    /// Job title shown below the name in the badge (black text on white).
    public var displayTitle: String = ""
    /// PNG data for the logo shown in the top-right corner.
    public var logoPNGData: Data?
    /// Font family name (e.g. "Helvetica Neue", "SF Pro").
    public var fontFamily: String = "Helvetica Neue"
    /// Font size as a percentage of video height (default 4.5 ≈ height/22).
    public var fontSizePercent: Double = 4.5

    /// Whether face swap is enabled.
    public var faceSwapEnabled: Bool = false
    /// PNG data of the face image to swap onto the user's face.
    public var faceSwapImageData: Data?

    public init() {}

    /// Whether any effect is configured.
    public var hasAnyEffect: Bool {
        !cityName.isEmpty || !displayName.isEmpty || !displayTitle.isEmpty || logoPNGData != nil || faceSwapActive
    }

    /// Whether face swap is fully configured and ready.
    public var faceSwapActive: Bool {
        faceSwapEnabled && faceSwapImageData != nil
    }
}

/// Per-profile settings. Hardware settings (memory, CPU, audio) are app-wide
/// and read from UserDefaults at VM creation time.
public struct ProfileSettings: Codable, Equatable {
    // Browser
    public var homePage: String = "https://bromure.io/hello"
    public var enableGPU: Bool = true
    public var enableMetalRenderer: Bool = true
    public var enableWebGL: Bool = false
    public var enableZeroCopy: Bool = true
    /// Decode video in the guest GPU (VA-API over VirGL) instead of on
    /// the CPU. Only takes effect where the VirGL video device is present.
    public var hardwareVideoDecode: Bool = true
    public var enableSmoothScrolling: Bool = true
    /// One renderer process per site (Chromium's strict site isolation).
    /// Off = Chromium's partial isolation (sites you log into still get
    /// their own process). Measured on an ad-heavy page: 70 renderer
    /// processes and ~2.1 GB used with it on, 5 and ~1.4 GB with it off.
    public var strictSiteIsolation: Bool = true
    /// The User-Agent string the browser presents. New profiles present as
    /// Chrome on macOS (`defaultUserAgent`). Empty = the guest's built-in
    /// Linux Chrome identity; profiles saved before the field existed decode
    /// to that, so they don't change. For a macOS or Windows string the
    /// guest also makes Client Hints and navigator.platform match
    /// (config-agent's BROWSER_IDENTITIES + identity-agent.py).
    public var userAgent: String = ProfileSettings.defaultUserAgent
    /// The User-Agent every new profile starts with.
    public static let defaultUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36"
    /// Chrome on Windows, in Chrome's reduced form.
    public static let windowsUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36"
    /// Identities offered in Profile Settings. The guest keeps these on the
    /// installed browser's version (Chrome/<major>.0.0.0); any other string
    /// is applied verbatim.
    public static let userAgentPresets: [(name: String, userAgent: String)] = [
        ("macOS", defaultUserAgent),
        ("Windows", windowsUserAgent),
    ]
    /// Whether `userAgent` is one of the presets, whose Chrome version the
    /// guest replaces with the installed one.
    public static func userAgentTracksBrowser(_ userAgent: String) -> Bool {
        userAgentPresets.contains { $0.userAgent == userAgent.trimmingCharacters(in: .whitespaces) }
    }
    /// Which browser the session launches (Chromium, Google Chrome or Brave).
    public var browser: BrowserChoice = .chromium

    // Network
    public var enableAdBlocking: Bool = false
    /// VPN mode — replaces the legacy `enableWarp` bool.
    public var vpnMode: VPNMode = .none
    /// Auto-connect WARP on session start (only used when vpnMode == .cloudflareWarp).
    public var warpAutoConnect: Bool = true
    /// Raw WireGuard .conf file content (only used when vpnMode == .wireGuard).
    /// Migrated to Keychain — this field is cleared on save.
    public var wireGuardConfig: String = ""
    /// Auto-connect WireGuard on session start (only used when vpnMode == .wireGuard).
    public var wireGuardAutoConnect: Bool = true

    // IKEv2
    public var ikev2Server: String = ""
    public var ikev2RemoteID: String = ""
    public var ikev2AuthMethod: IKEv2AuthMethod = .eap
    public var ikev2Username: String = ""
    public var ikev2UseDNS: Bool = true
    public var ikev2AutoConnect: Bool = true
    public var ikev2ProxyHost: String = ""
    public var ikev2ProxyPort: Int = 0
    public var ikev2ProxyUsername: String = ""
    public var ikev2ProxyPassword: String = ""

    // OpenVPN
    /// Raw .ovpn config file content (only used when vpnMode == .openVPN).
    public var openVPNConfig: String = ""
    /// Username for configs that use `auth-user-pass` (optional; cert-only
    /// configs leave this blank). Password is keychain-backed.
    public var openVPNUsername: String = ""
    /// Auto-connect OpenVPN on session start (only used when vpnMode == .openVPN).
    public var openVPNAutoConnect: Bool = true

    // Proxy
    public var proxyHost: String = ""
    public var proxyPort: Int = 0
    public var proxyUsername: String = ""
    public var proxyPassword: String = ""

    // Enterprise — Chrome Enterprise Core (Google Workspace) enrollment
    // token; requires browser == .chrome (Chromium has no CBCM client).
    public var chromeEnrollmentToken: String = ""

    /// Whether a custom proxy is configured.
    public var hasProxy: Bool {
        !proxyHost.isEmpty && proxyPort > 0
    }

    // Security — clipboard
    public var enableClipboardSharing: Bool = false

    // Security — file transfer
    public var canUpload: Bool = false
    public var canDownload: Bool = false
    public var virusTotalEnabled: Bool = false
    public var virusTotalAPIKey: String?
    public var blockThreats: Bool = true
    public var blockUnscannable: Bool = false

    // Security — network
    public var blockMalwareSites: Bool = false

    // Security — phishing
    public var phishingWarning: Bool = false

    // Integration — Keychain
    public var keychainPasskeys: Bool = false
    public var keychainPasswords: Bool = false

    // Security — screen capture
    public var blockScreenCapture: Bool = false

    // Cross-session
    public var enableLinkSender: Bool = false

    // Network isolation
    public var isolateFromLAN: Bool = false
    public var restrictPorts: Bool = false
    public var allowedPorts: String = "80,443"

    // Per-profile network interface override.
    // "" = use global setting, "nat" = force NAT, interface name (e.g. "en0") = bridge on that interface.
    public var networkInterface: String = ""

    // Media
    public var enableAudio: Bool = true
    public var audioVolume: Int = 100
    public var enableWebcam: Bool = false
    public var webcamQuality: WebcamQuality = .high
    public var enableMicrophone: Bool = false
    public var webcamDeviceID: String?
    public var microphoneDeviceID: String?
    public var speakerDeviceID: String?

    // Webcam effects
    public var webcamEffects: WebcamEffects = WebcamEffects()

    // Certificates
    public var rootCAs: [CustomRootCA] = []

    // User extensions
    public var extensionsEnabled: Bool = false
    public var userExtensions: [UserExtension] = []

    // Input
    public var matchKeyboardLayout: Bool = true  // dynamically sync host keyboard layout

    // Locale
    public var locale: String?  // nil = auto-detect from OS

    // Automation
    public var allowAutomation: Bool = false

    // Native macOS browser chrome (a.k.a. "Native Tabs" in the UI): hide
    // Chromium's tab strip + omnibox via host-side framebuffer cropping
    // and render tabs/URL/share controls as native macOS toolbar items.
    // Tab state flows over vsock. Default `true` so new profiles and any
    // legacy profile saved before this field existed both opt in.
    public var nativeChrome: Bool = true

    // Printing: when on, ⌘P in the browser captures the active tab as a
    // PDF (via CDP Page.printToPDF) and hands it to macOS's print system.
    // On for new profiles (the file flow stays RAM-only); a profile saved
    // before the setting existed keeps it off (see init(from:)).
    public var allowPrinting: Bool = true

    // Trace
    public var traceLevel: TraceLevel = .disabled
    public var traceAutoStart: Bool = true  // start tracing when session opens

    // Advanced
    public var persistent: Bool = false
    public var encryptOnDisk: Bool = false

    public init() {}

    enum CodingKeys: String, CodingKey {
        case homePage, enableGPU, enableMetalRenderer, enableWebGL, enableZeroCopy, hardwareVideoDecode, enableSmoothScrolling, strictSiteIsolation, userAgent, browser
        case enableAdBlocking, enableWarp, warpAutoConnect
        case vpnMode, wireGuardConfig, wireGuardAutoConnect
        case ikev2Server, ikev2RemoteID, ikev2AuthMethod, ikev2Username, ikev2UseDNS, ikev2AutoConnect
        case ikev2ProxyHost, ikev2ProxyPort, ikev2ProxyUsername, ikev2ProxyPassword
        case openVPNConfig, openVPNUsername, openVPNAutoConnect
        case proxyHost, proxyPort, proxyUsername, proxyPassword
        case chromeEnrollmentToken
        case enableClipboardSharing
        case canUpload, canDownload, virusTotalEnabled, virusTotalAPIKey, blockThreats, blockUnscannable
        case blockMalwareSites, phishingWarning
        case keychainPasskeys, keychainPasswords
        case keychainIntegration  // legacy: migrated to keychainPasskeys + keychainPasswords
        case blockScreenCapture, enableLinkSender
        case isolateFromLAN, restrictPorts, allowedPorts, networkInterface
        case enableAudio, audioVolume, enableWebcam, webcamQuality, enableMicrophone
        case webcamDeviceID, microphoneDeviceID, speakerDeviceID, webcamEffects
        case rootCAs, extensionsEnabled, userExtensions, matchKeyboardLayout, locale, allowAutomation
        case traceLevel, traceAutoStart, persistent, encryptOnDisk
        case nativeChrome, allowPrinting
    }

    // Custom decoder so that adding new fields doesn't break existing profiles.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProfileSettings()
        homePage = try c.decodeIfPresent(String.self, forKey: .homePage) ?? defaults.homePage
        enableGPU = try c.decodeIfPresent(Bool.self, forKey: .enableGPU) ?? defaults.enableGPU
        enableMetalRenderer = try c.decodeIfPresent(Bool.self, forKey: .enableMetalRenderer) ?? defaults.enableMetalRenderer
        enableWebGL = try c.decodeIfPresent(Bool.self, forKey: .enableWebGL) ?? defaults.enableWebGL
        enableZeroCopy = try c.decodeIfPresent(Bool.self, forKey: .enableZeroCopy) ?? defaults.enableZeroCopy
        hardwareVideoDecode = try c.decodeIfPresent(Bool.self, forKey: .hardwareVideoDecode) ?? defaults.hardwareVideoDecode
        enableSmoothScrolling = try c.decodeIfPresent(Bool.self, forKey: .enableSmoothScrolling) ?? defaults.enableSmoothScrolling
        strictSiteIsolation = try c.decodeIfPresent(Bool.self, forKey: .strictSiteIsolation) ?? defaults.strictSiteIsolation
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent) ?? ""
        browser = try c.decodeIfPresent(BrowserChoice.self, forKey: .browser) ?? defaults.browser
        enableAdBlocking = try c.decodeIfPresent(Bool.self, forKey: .enableAdBlocking) ?? defaults.enableAdBlocking
        // Migration: legacy enableWarp bool → vpnMode enum
        let legacyEnableWarp = try c.decodeIfPresent(Bool.self, forKey: .enableWarp) ?? false
        if let decoded = try c.decodeIfPresent(VPNMode.self, forKey: .vpnMode) {
            vpnMode = decoded
        } else {
            vpnMode = legacyEnableWarp ? .cloudflareWarp : .none
        }
        warpAutoConnect = try c.decodeIfPresent(Bool.self, forKey: .warpAutoConnect) ?? defaults.warpAutoConnect
        wireGuardConfig = try c.decodeIfPresent(String.self, forKey: .wireGuardConfig) ?? defaults.wireGuardConfig
        wireGuardAutoConnect = try c.decodeIfPresent(Bool.self, forKey: .wireGuardAutoConnect) ?? defaults.wireGuardAutoConnect
        ikev2Server = try c.decodeIfPresent(String.self, forKey: .ikev2Server) ?? defaults.ikev2Server
        ikev2RemoteID = try c.decodeIfPresent(String.self, forKey: .ikev2RemoteID) ?? defaults.ikev2RemoteID
        ikev2AuthMethod = try c.decodeIfPresent(IKEv2AuthMethod.self, forKey: .ikev2AuthMethod) ?? defaults.ikev2AuthMethod
        ikev2Username = try c.decodeIfPresent(String.self, forKey: .ikev2Username) ?? defaults.ikev2Username
        ikev2UseDNS = try c.decodeIfPresent(Bool.self, forKey: .ikev2UseDNS) ?? defaults.ikev2UseDNS
        ikev2AutoConnect = try c.decodeIfPresent(Bool.self, forKey: .ikev2AutoConnect) ?? defaults.ikev2AutoConnect
        ikev2ProxyHost = try c.decodeIfPresent(String.self, forKey: .ikev2ProxyHost) ?? defaults.ikev2ProxyHost
        ikev2ProxyPort = try c.decodeIfPresent(Int.self, forKey: .ikev2ProxyPort) ?? defaults.ikev2ProxyPort
        ikev2ProxyUsername = try c.decodeIfPresent(String.self, forKey: .ikev2ProxyUsername) ?? defaults.ikev2ProxyUsername
        ikev2ProxyPassword = try c.decodeIfPresent(String.self, forKey: .ikev2ProxyPassword) ?? defaults.ikev2ProxyPassword
        openVPNConfig = try c.decodeIfPresent(String.self, forKey: .openVPNConfig) ?? defaults.openVPNConfig
        openVPNUsername = try c.decodeIfPresent(String.self, forKey: .openVPNUsername) ?? defaults.openVPNUsername
        openVPNAutoConnect = try c.decodeIfPresent(Bool.self, forKey: .openVPNAutoConnect) ?? defaults.openVPNAutoConnect
        proxyHost = try c.decodeIfPresent(String.self, forKey: .proxyHost) ?? defaults.proxyHost
        proxyPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort) ?? defaults.proxyPort
        proxyUsername = try c.decodeIfPresent(String.self, forKey: .proxyUsername) ?? defaults.proxyUsername
        proxyPassword = try c.decodeIfPresent(String.self, forKey: .proxyPassword) ?? defaults.proxyPassword
        chromeEnrollmentToken = try c.decodeIfPresent(String.self, forKey: .chromeEnrollmentToken) ?? defaults.chromeEnrollmentToken
        enableClipboardSharing = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardSharing) ?? defaults.enableClipboardSharing
        canUpload = try c.decodeIfPresent(Bool.self, forKey: .canUpload) ?? defaults.canUpload
        canDownload = try c.decodeIfPresent(Bool.self, forKey: .canDownload) ?? defaults.canDownload
        virusTotalEnabled = try c.decodeIfPresent(Bool.self, forKey: .virusTotalEnabled) ?? defaults.virusTotalEnabled
        virusTotalAPIKey = try c.decodeIfPresent(String.self, forKey: .virusTotalAPIKey)
        blockThreats = try c.decodeIfPresent(Bool.self, forKey: .blockThreats) ?? defaults.blockThreats
        blockUnscannable = try c.decodeIfPresent(Bool.self, forKey: .blockUnscannable) ?? defaults.blockUnscannable
        blockMalwareSites = try c.decodeIfPresent(Bool.self, forKey: .blockMalwareSites) ?? defaults.blockMalwareSites
        phishingWarning = try c.decodeIfPresent(Bool.self, forKey: .phishingWarning) ?? defaults.phishingWarning
        keychainPasskeys = try c.decodeIfPresent(Bool.self, forKey: .keychainPasskeys) ?? defaults.keychainPasskeys
        keychainPasswords = try c.decodeIfPresent(Bool.self, forKey: .keychainPasswords) ?? defaults.keychainPasswords
        // Migrate legacy keychainIntegration → both passkeys + passwords
        if let legacy = try c.decodeIfPresent(Bool.self, forKey: .keychainIntegration), legacy {
            keychainPasskeys = true
            keychainPasswords = true
        }
        blockScreenCapture = try c.decodeIfPresent(Bool.self, forKey: .blockScreenCapture) ?? defaults.blockScreenCapture
        enableLinkSender = try c.decodeIfPresent(Bool.self, forKey: .enableLinkSender) ?? defaults.enableLinkSender
        isolateFromLAN = try c.decodeIfPresent(Bool.self, forKey: .isolateFromLAN) ?? defaults.isolateFromLAN
        restrictPorts = try c.decodeIfPresent(Bool.self, forKey: .restrictPorts) ?? defaults.restrictPorts
        allowedPorts = try c.decodeIfPresent(String.self, forKey: .allowedPorts) ?? defaults.allowedPorts
        networkInterface = try c.decodeIfPresent(String.self, forKey: .networkInterface) ?? defaults.networkInterface
        enableAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? defaults.enableAudio
        audioVolume = try c.decodeIfPresent(Int.self, forKey: .audioVolume) ?? defaults.audioVolume
        enableWebcam = try c.decodeIfPresent(Bool.self, forKey: .enableWebcam) ?? defaults.enableWebcam
        webcamQuality = try c.decodeIfPresent(WebcamQuality.self, forKey: .webcamQuality) ?? defaults.webcamQuality
        enableMicrophone = try c.decodeIfPresent(Bool.self, forKey: .enableMicrophone) ?? defaults.enableMicrophone
        webcamDeviceID = try c.decodeIfPresent(String.self, forKey: .webcamDeviceID)
        microphoneDeviceID = try c.decodeIfPresent(String.self, forKey: .microphoneDeviceID)
        speakerDeviceID = try c.decodeIfPresent(String.self, forKey: .speakerDeviceID)
        webcamEffects = try c.decodeIfPresent(WebcamEffects.self, forKey: .webcamEffects) ?? defaults.webcamEffects
        rootCAs = try c.decodeIfPresent([CustomRootCA].self, forKey: .rootCAs) ?? defaults.rootCAs
        extensionsEnabled = try c.decodeIfPresent(Bool.self, forKey: .extensionsEnabled) ?? defaults.extensionsEnabled
        userExtensions = try c.decodeIfPresent([UserExtension].self, forKey: .userExtensions) ?? defaults.userExtensions
        matchKeyboardLayout = try c.decodeIfPresent(Bool.self, forKey: .matchKeyboardLayout) ?? defaults.matchKeyboardLayout
        locale = try c.decodeIfPresent(String.self, forKey: .locale)
        allowAutomation = try c.decodeIfPresent(Bool.self, forKey: .allowAutomation) ?? defaults.allowAutomation
        traceLevel = try c.decodeIfPresent(TraceLevel.self, forKey: .traceLevel) ?? defaults.traceLevel
        traceAutoStart = try c.decodeIfPresent(Bool.self, forKey: .traceAutoStart) ?? defaults.traceAutoStart
        persistent = try c.decodeIfPresent(Bool.self, forKey: .persistent) ?? defaults.persistent
        encryptOnDisk = try c.decodeIfPresent(Bool.self, forKey: .encryptOnDisk) ?? defaults.encryptOnDisk
        nativeChrome = try c.decodeIfPresent(Bool.self, forKey: .nativeChrome) ?? defaults.nativeChrome
        allowPrinting = try c.decodeIfPresent(Bool.self, forKey: .allowPrinting) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(homePage, forKey: .homePage)
        try c.encode(enableGPU, forKey: .enableGPU)
        try c.encode(enableMetalRenderer, forKey: .enableMetalRenderer)
        try c.encode(enableWebGL, forKey: .enableWebGL)
        try c.encode(enableZeroCopy, forKey: .enableZeroCopy)
        try c.encode(hardwareVideoDecode, forKey: .hardwareVideoDecode)
        try c.encode(enableSmoothScrolling, forKey: .enableSmoothScrolling)
        try c.encode(strictSiteIsolation, forKey: .strictSiteIsolation)
        try c.encode(userAgent, forKey: .userAgent)
        try c.encode(browser, forKey: .browser)
        try c.encode(enableAdBlocking, forKey: .enableAdBlocking)
        try c.encode(vpnMode, forKey: .vpnMode)
        // Keep encoding enableWarp for compatibility with older app versions reading this profile
        try c.encode(vpnMode == .cloudflareWarp, forKey: .enableWarp)
        try c.encode(warpAutoConnect, forKey: .warpAutoConnect)
        try c.encode(wireGuardConfig, forKey: .wireGuardConfig)
        try c.encode(wireGuardAutoConnect, forKey: .wireGuardAutoConnect)
        try c.encode(ikev2Server, forKey: .ikev2Server)
        try c.encode(ikev2RemoteID, forKey: .ikev2RemoteID)
        try c.encode(ikev2AuthMethod, forKey: .ikev2AuthMethod)
        try c.encode(ikev2Username, forKey: .ikev2Username)
        try c.encode(ikev2UseDNS, forKey: .ikev2UseDNS)
        try c.encode(ikev2AutoConnect, forKey: .ikev2AutoConnect)
        try c.encode(ikev2ProxyHost, forKey: .ikev2ProxyHost)
        try c.encode(ikev2ProxyPort, forKey: .ikev2ProxyPort)
        try c.encode(ikev2ProxyUsername, forKey: .ikev2ProxyUsername)
        try c.encode(ikev2ProxyPassword, forKey: .ikev2ProxyPassword)
        try c.encode(openVPNConfig, forKey: .openVPNConfig)
        try c.encode(openVPNUsername, forKey: .openVPNUsername)
        try c.encode(openVPNAutoConnect, forKey: .openVPNAutoConnect)
        try c.encode(proxyHost, forKey: .proxyHost)
        try c.encode(proxyPort, forKey: .proxyPort)
        try c.encode(proxyUsername, forKey: .proxyUsername)
        try c.encode(proxyPassword, forKey: .proxyPassword)
        try c.encode(chromeEnrollmentToken, forKey: .chromeEnrollmentToken)
        try c.encode(enableClipboardSharing, forKey: .enableClipboardSharing)
        try c.encode(canUpload, forKey: .canUpload)
        try c.encode(canDownload, forKey: .canDownload)
        try c.encode(virusTotalEnabled, forKey: .virusTotalEnabled)
        try c.encodeIfPresent(virusTotalAPIKey, forKey: .virusTotalAPIKey)
        try c.encode(blockThreats, forKey: .blockThreats)
        try c.encode(blockUnscannable, forKey: .blockUnscannable)
        try c.encode(blockMalwareSites, forKey: .blockMalwareSites)
        try c.encode(phishingWarning, forKey: .phishingWarning)
        try c.encode(keychainPasskeys, forKey: .keychainPasskeys)
        try c.encode(keychainPasswords, forKey: .keychainPasswords)
        // Don't encode legacy keychainIntegration
        try c.encode(blockScreenCapture, forKey: .blockScreenCapture)
        try c.encode(enableLinkSender, forKey: .enableLinkSender)
        try c.encode(isolateFromLAN, forKey: .isolateFromLAN)
        try c.encode(restrictPorts, forKey: .restrictPorts)
        try c.encode(allowedPorts, forKey: .allowedPorts)
        try c.encode(networkInterface, forKey: .networkInterface)
        try c.encode(enableAudio, forKey: .enableAudio)
        try c.encode(audioVolume, forKey: .audioVolume)
        try c.encode(enableWebcam, forKey: .enableWebcam)
        try c.encode(webcamQuality, forKey: .webcamQuality)
        try c.encode(enableMicrophone, forKey: .enableMicrophone)
        try c.encodeIfPresent(webcamDeviceID, forKey: .webcamDeviceID)
        try c.encodeIfPresent(microphoneDeviceID, forKey: .microphoneDeviceID)
        try c.encodeIfPresent(speakerDeviceID, forKey: .speakerDeviceID)
        try c.encode(webcamEffects, forKey: .webcamEffects)
        try c.encode(rootCAs, forKey: .rootCAs)
        try c.encode(extensionsEnabled, forKey: .extensionsEnabled)
        try c.encode(userExtensions, forKey: .userExtensions)
        try c.encode(matchKeyboardLayout, forKey: .matchKeyboardLayout)
        try c.encodeIfPresent(locale, forKey: .locale)
        try c.encode(allowAutomation, forKey: .allowAutomation)
        try c.encode(traceLevel, forKey: .traceLevel)
        try c.encode(traceAutoStart, forKey: .traceAutoStart)
        try c.encode(persistent, forKey: .persistent)
        try c.encode(encryptOnDisk, forKey: .encryptOnDisk)
        try c.encode(nativeChrome, forKey: .nativeChrome)
        try c.encode(allowPrinting, forKey: .allowPrinting)
    }

    /// Convert to a VMConfig for VM creation.
    /// Merges per-profile settings with app-wide hardware settings from UserDefaults.
    public func toVMConfig(profileID: UUID? = nil) -> VMConfig {
        let defaults = UserDefaults.standard
        let memGB = defaults.integer(forKey: "vm.memoryGB")
        let cpus = defaults.integer(forKey: "vm.cpuCount")
        let defaultMemGB: Int = {
            let hostMemGB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
            if hostMemGB < 18 { return 2 }
            if hostMemGB < 36 { return 3 }
            return 4
        }()

        let appearancePref = defaults.string(forKey: "vm.appearance") ?? "system"
        let forceDark: Bool
        switch appearancePref {
        case "dark": forceDark = true
        case "light": forceDark = false
        default: forceDark = VMConfig.detectDarkMode()
        }

        // Custom proxy overrides VPN and ad blocking
        let effectiveVPNMode: VPNMode = hasProxy ? .none : vpnMode
        let effectiveAdBlocking = hasProxy ? false : enableAdBlocking

        let isTestSuite = ProcessInfo.processInfo.environment["BROMURE_TEST_SUITE"] != nil

        return VMConfig(
            cpuCount: cpus > 0 ? cpus : nil,
            memorySize: UInt64(max(memGB > 0 ? memGB : defaultMemGB, 1)) * 1024 * 1024 * 1024,
            enableAudio: enableAudio,
            audioVolume: audioVolume,
            vpnMode: effectiveVPNMode,
            warpAutoConnect: effectiveVPNMode == .cloudflareWarp && warpAutoConnect,
            wireGuardConfig: effectiveVPNMode == .wireGuard ? resolveWireGuardConfig(profileID: profileID) : nil,
            wireGuardAutoConnect: effectiveVPNMode == .wireGuard && wireGuardAutoConnect,
            ikev2Server: effectiveVPNMode == .ikev2 && !ikev2Server.isEmpty ? ikev2Server : nil,
            ikev2RemoteID: effectiveVPNMode == .ikev2 ? (ikev2RemoteID.isEmpty ? ikev2Server : ikev2RemoteID) : nil,
            ikev2AuthMethod: effectiveVPNMode == .ikev2 ? ikev2AuthMethod.rawValue : nil,
            ikev2Username: effectiveVPNMode == .ikev2 && ikev2AuthMethod == .eap ? ikev2Username : nil,
            ikev2Password: effectiveVPNMode == .ikev2 && ikev2AuthMethod == .eap ? profileID.flatMap { VPNKeychain.retrieve(profileID: $0, key: VPNKeychain.ikev2Password) } : nil,
            ikev2PSK: effectiveVPNMode == .ikev2 && ikev2AuthMethod == .psk ? profileID.flatMap { VPNKeychain.retrieve(profileID: $0, key: VPNKeychain.ikev2PSK) } : nil,
            ikev2ClientCert: effectiveVPNMode == .ikev2 && ikev2AuthMethod == .certificate ? profileID.flatMap { VPNKeychain.retrieve(profileID: $0, key: VPNKeychain.ikev2Cert) } : nil,
            ikev2CertPassphrase: effectiveVPNMode == .ikev2 && ikev2AuthMethod == .certificate ? profileID.flatMap { VPNKeychain.retrieve(profileID: $0, key: VPNKeychain.ikev2CertPass) } : nil,
            ikev2UseDNS: ikev2UseDNS,
            ikev2AutoConnect: effectiveVPNMode == .ikev2 && ikev2AutoConnect,
            ikev2ProxyHost: effectiveVPNMode == .ikev2 && !ikev2ProxyHost.isEmpty ? ikev2ProxyHost : nil,
            ikev2ProxyPort: effectiveVPNMode == .ikev2 && ikev2ProxyPort > 0 ? ikev2ProxyPort : nil,
            ikev2ProxyUsername: effectiveVPNMode == .ikev2 && !ikev2ProxyUsername.isEmpty ? ikev2ProxyUsername : nil,
            ikev2ProxyPassword: effectiveVPNMode == .ikev2 && !ikev2ProxyPassword.isEmpty ? ikev2ProxyPassword : nil,
            openVPNConfig: effectiveVPNMode == .openVPN ? resolveOpenVPNConfig(profileID: profileID) : nil,
            openVPNUsername: effectiveVPNMode == .openVPN && !openVPNUsername.isEmpty ? openVPNUsername : nil,
            openVPNPassword: effectiveVPNMode == .openVPN && !openVPNUsername.isEmpty ? profileID.flatMap { VPNKeychain.retrieve(profileID: $0, key: VPNKeychain.openVPNPassword) } : nil,
            openVPNAutoConnect: effectiveVPNMode == .openVPN && openVPNAutoConnect,
            forceDarkMode: forceDark,
            enableAdBlocking: effectiveAdBlocking,
            swapCmdCtrl: defaults.object(forKey: "vm.swapCmdCtrl") as? Bool ?? true,
            homePage: homePage,
            userAgent: userAgent,
            browser: browser,
            chromeEnrollmentToken: browser == .chrome && !chromeEnrollmentToken.isEmpty
                ? chromeEnrollmentToken : nil,
            enableGPU: enableGPU,
            enableMetalRenderer: enableMetalRenderer,
            enableWebGL: enableGPU ? enableWebGL : false,  // WebGL requires GPU
            enableZeroCopy: enableZeroCopy,
            hardwareVideoDecode: hardwareVideoDecode,
            enableSmoothScrolling: enableSmoothScrolling,
            strictSiteIsolation: strictSiteIsolation,
            blockMalwareSites: blockMalwareSites,
            enableFileTransfer: canUpload || canDownload,
            phishingWarning: phishingWarning,
            enableClipboardSharing: enableClipboardSharing,
            enablePasskeys: keychainPasskeys,
            enablePasswords: keychainPasswords,
            enableLinkSender: enableLinkSender,
            enableWebcam: enableWebcam,
            webcamQuality: webcamQuality,
            enableMicrophone: enableMicrophone,
            webcamDeviceID: webcamDeviceID,
            microphoneDeviceID: microphoneDeviceID,
            speakerDeviceID: speakerDeviceID,
            webcamEffects: webcamEffects,
            rootCAs: rootCAs.map(\.pem),
            isolateFromLAN: isolateFromLAN,
            allowedPorts: restrictPorts ? allowedPorts : nil,
            networkInterface: networkInterface.isEmpty ? nil : networkInterface,
            proxyHost: hasProxy ? proxyHost : nil,
            proxyPort: hasProxy ? proxyPort : nil,
            proxyUsername: hasProxy && !proxyUsername.isEmpty ? proxyUsername : nil,
            proxyPassword: hasProxy && !proxyPassword.isEmpty ? proxyPassword : nil,
            blockDownloads: !canDownload,
            enableAutomation: defaults.bool(forKey: "automation.enabled") || nativeChrome,
            nativeChrome: nativeChrome,
            nativeChromeInset: nativeChrome
                ? VMConfig.defaultNativeChromeInset(forDisplayScale: VMConfig.resolvedDisplayScale())
                : 0,
            allowPrinting: allowPrinting && nativeChrome,
            testSuite: isTestSuite,
            traceLevel: traceLevel,
            matchKeyboardLayout: matchKeyboardLayout,
            extraKernelOptions: defaults.string(forKey: "vm.extraKernelOptions") ?? VMConfig.defaultExtraKernelOptions,
            locale: locale,
            userExtensionIDs: extensionsEnabled ? userExtensions.filter(\.enabled).map(\.extensionID) : []
        )
    }

    /// Resolve WireGuard config: try keychain first, fall back to in-memory field.
    private func resolveWireGuardConfig(profileID: UUID?) -> String? {
        if let id = profileID, let fromKeychain = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.wgConfig) {
            return fromKeychain.isEmpty ? nil : fromKeychain
        }
        return wireGuardConfig.isEmpty ? nil : wireGuardConfig
    }

    /// Resolve OpenVPN config: try keychain first, fall back to in-memory field.
    private func resolveOpenVPNConfig(profileID: UUID?) -> String? {
        if let id = profileID, let fromKeychain = VPNKeychain.retrieve(profileID: id, key: VPNKeychain.openVPNConfig) {
            return fromKeychain.isEmpty ? nil : fromKeychain
        }
        return openVPNConfig.isEmpty ? nil : openVPNConfig
    }
}
