import Foundation
import SandboxEngine
import WinSDK

/// The claim-time config config-agent.py reads (vsock 5000): a port of
/// macOS's VMPool.applyConfig, from the same VMConfig (Profile.toVMConfig).
/// What differs on Windows is the host's: the graphics backend (VirGL or
/// software, the device the VM got), the display scale (Windows', fractional),
/// the profile disk (a SCSI disk, not a file on a virtiofs share), and no
/// managed-profile mTLS yet.
enum GuestConfig {
    struct Host {
        var graphicsBackend = "software"
        var displayScale = 1.0
        var profileDisk: (device: String, mount: String, key: String?)?
        var nativeChrome = true
        var url: String?
        var webcamSize = (width: 1280, height: 720)
    }

    static func build(_ config: VMConfig, host: Host) -> [String: Any] {
        var cfg: [String: Any] = ["chromeURL": host.url ?? config.homePage]

        if let disk = host.profileDisk {
            cfg["profileDisk"] = true
            cfg["profileMount"] = disk.mount
            cfg["profileDir"] = disk.mount
            cfg["profileDiskDevice"] = disk.device
            if let key = disk.key { cfg["profileDiskKey"] = key }
        }
        if config.forceDarkMode { cfg["darkMode"] = true }
        // Squid always runs (unless a custom proxy is set).
        if config.proxyHost == nil { cfg["useProxy"] = true }
        cfg["graphicsBackend"] = config.enableGPU ? host.graphicsBackend : "software"
        if !config.enableGPU { cfg["disableGPU"] = true }
        if !config.enableWebGL { cfg["disableWebGL"] = true }
        if config.enableGPU { cfg["gpuAccel"] = true }
        if config.enableZeroCopy { cfg["zeroCopy"] = true }
        if !config.hardwareVideoDecode { cfg["disableHardwareVideoDecode"] = true }
        if config.enableSmoothScrolling { cfg["smoothScrolling"] = true }
        if config.phishingWarning { cfg["phishingGuard"] = true }
        // No Cmd key on Windows: Ctrl is Ctrl.
        if config.enableFileTransfer { cfg["fileTransfer"] = true }
        if config.enableClipboardSharing { cfg["clipboard"] = true }
        if config.enablePasskeys { cfg["passkeys"] = true }
        if config.enablePasswords { cfg["passwords"] = true }
        if config.blockMalwareSites { cfg["blockMalware"] = true }
        if config.enableAdBlocking { cfg["adBlocking"] = true }
        if config.browser == .chrome { cfg["browser"] = "chrome" }
        if let token = config.chromeEnrollmentToken { cfg["chromeEnrollmentToken"] = token }
        cfg["currentTime"] = Int(Date().timeIntervalSince1970)
        // Windows' keyboard repeat (SPI_GETKEYBOARDDELAY: 0-3 is 250-1000 ms;
        // SPI_GETKEYBOARDSPEED: 0-31 is about 2.5-30 Hz).
        let (delayMs, rateHz) = keyRepeat()
        cfg["keyRepeatDelayMs"] = delayMs
        cfg["keyRepeatRateHz"] = rateHz
        if config.vpnMode == .cloudflareWarp { cfg["enableWarp"] = true }
        if config.warpAutoConnect { cfg["warpAutoConnect"] = true }
        if config.vpnMode == .wireGuard, let wg = config.wireGuardConfig, !wg.isEmpty {
            cfg["enableWireGuard"] = true
            cfg["wireGuardConfig"] = wg
            if config.wireGuardAutoConnect { cfg["wireGuardAutoConnect"] = true }
        }
        if let server = config.ikev2Server, !server.isEmpty {
            cfg["enableIKEv2"] = true
            cfg["ikev2Server"] = server
            if let v = config.ikev2RemoteID { cfg["ikev2RemoteID"] = v }
            if let v = config.ikev2AuthMethod { cfg["ikev2AuthMethod"] = v }
            if let v = config.ikev2Username { cfg["ikev2Username"] = v }
            if let v = config.ikev2Password { cfg["ikev2Password"] = v }
            if let v = config.ikev2PSK { cfg["ikev2PSK"] = v }
            if let v = config.ikev2ClientCert { cfg["ikev2ClientCert"] = v }
            if let v = config.ikev2CertPassphrase { cfg["ikev2CertPassphrase"] = v }
            cfg["ikev2UseDNS"] = config.ikev2UseDNS
            if config.ikev2AutoConnect { cfg["ikev2AutoConnect"] = true }
            if let ph = config.ikev2ProxyHost, !ph.isEmpty, let pp = config.ikev2ProxyPort, pp > 0 {
                cfg["ikev2ProxyHost"] = ph
                cfg["ikev2ProxyPort"] = pp
                if let u = config.ikev2ProxyUsername { cfg["ikev2ProxyUsername"] = u }
                if let p = config.ikev2ProxyPassword { cfg["ikev2ProxyPassword"] = p }
            }
        }
        if config.vpnMode == .openVPN, let ovpn = config.openVPNConfig, !ovpn.isEmpty {
            cfg["enableOpenVPN"] = true
            cfg["openVPNConfig"] = ovpn
            if let u = config.openVPNUsername { cfg["openVPNUsername"] = u }
            if let p = config.openVPNPassword { cfg["openVPNPassword"] = p }
            if config.openVPNAutoConnect { cfg["openVPNAutoConnect"] = true }
        }
        if let ph = config.proxyHost, let pp = config.proxyPort {
            cfg["proxyHost"] = ph
            cfg["proxyPort"] = pp
            if let u = config.proxyUsername { cfg["proxyUsername"] = u }
            if let p = config.proxyPassword { cfg["proxyPassword"] = p }
        }
        if config.enableLinkSender { cfg["linkSender"] = true }
        if config.enableWebcam {
            cfg["webcam"] = true
            cfg["webcamWidth"] = host.webcamSize.width
            cfg["webcamHeight"] = host.webcamSize.height
        }
        if config.enableAudio {
            cfg["audio"] = true
            // Always (macOS sends it only below 100): unset, the guest keeps
            // WirePlumber's default of 40% (cubic: 6% of the level).
            cfg["audioVolume"] = min(max(config.audioVolume, 0), 100)
        }
        if config.enableMicrophone { cfg["microphone"] = true }
        if config.blockDownloads { cfg["blockDownloads"] = true }
        // Native chrome needs tab-agent's DevTools access (macOS: automation on).
        if config.enableAutomation || host.nativeChrome { cfg["automation"] = true }
        if host.nativeChrome { cfg["nativeChrome"] = true }
        if config.allowPrinting && host.nativeChrome { cfg["allowPrinting"] = true }
        if config.traceLevel != .disabled { cfg["traceLevel"] = config.traceLevel.rawValue }
        if !config.rootCAs.isEmpty { cfg["rootCAs"] = config.rootCAs }
        cfg["locale"] = config.locale
        let ids = config.userExtensionIDs.filter { $0.count == 32 && $0.allSatisfy { ("a"..."p").contains($0) } }
        if !ids.isEmpty { cfg["userExtensionIDs"] = ids }
        cfg["displayScale"] = host.displayScale
        if DebugShell.enabled { cfg["debugShell"] = true }
        var flags = ProcessInfo.processInfo.environment["BROMURE_EXTRA_CHROME_FLAGS"] ?? ""
        if !config.enableGPU, config.enableWebGL { flags += " --enable-unsafe-swiftshader" }
        if !config.strictSiteIsolation { flags += " --disable-site-isolation-trials --test-type" }
        flags = flags.trimmingCharacters(in: .whitespaces)
        if !flags.isEmpty { cfg["extraChromeFlags"] = flags }
        // Empty: the guest's Linux identity; a preset follows the installed
        // Chrome's version (and the guest matches Client Hints to it).
        cfg["userAgent"] = config.userAgent
        if ProfileSettings.userAgentTracksBrowser(config.userAgent) { cfg["userAgentTracksBrowser"] = true }
        return cfg
    }

    static func keyRepeat() -> (Int, Int) {
        var delay: UInt32 = 1, speed: UInt32 = 31
        _ = SystemParametersInfoW(UINT(SPI_GETKEYBOARDDELAY), 0, &delay, 0)
        _ = SystemParametersInfoW(UINT(SPI_GETKEYBOARDSPEED), 0, &speed, 0)
        let delayMs = 250 * (Int(delay) + 1)
        let rateHz = max(2, Int((2.5 + Double(speed) * (27.5 / 31)).rounded()))
        return (delayMs, rateHz)
    }
}
