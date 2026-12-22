import ArgumentParser
import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import SwiftUI

@main
struct Bromure: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bromure",
        abstract: "Run a browser in an isolated, ephemeral VM.",
        subcommands: [Launch.self, Init.self, Run.self, Setup.self, Test.self, MCP.self, Enroll.self, Unenroll.self, ListEnrollments.self,
                      InitFossImage.self, BuildProvisioner.self, VerifyImage.self, VerifyBrowsers.self,
                      GPUDemo.self, GPUBrowser.self, MultiGPUBrowser.self],
        defaultSubcommand: Launch.self
    )

    /// Strip Apple-internal flags (e.g. -AppleLanguages, -AppleLocale) from
    /// CommandLine.arguments so ArgumentParser doesn't reject them.
    /// This lets `bromure -AppleLanguages "(fr)"` work for locale testing.
    static func main() {
        // Ignore SIGPIPE process-wide, mirroring BromureAC.main. The app
        // write()s to raw BSD sockets outside NIO (the package proxy, the
        // clipboard/file vsock bridges); a peer that closes mid-write delivers
        // SIGPIPE, whose default disposition kills the process with no crash
        // report (a plain signal termination, not a Mach exception).
        // AlpinePackageProxy.start() installs this too, but only when that
        // proxy starts — every socket write before then was unprotected.
        signal(SIGPIPE, SIG_IGN)

        // Strip Apple-internal flags (e.g. -AppleLanguages, -AppleLocale) so
        // ArgumentParser doesn't reject them. Lets `bromure -AppleLanguages "(fr)"` work.
        let args = Array(CommandLine.arguments.dropFirst()) // drop argv[0]
        var filtered: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if arg.hasPrefix("-Apple") { skipNext = true; continue }
            filtered.append(arg)
        }
        // Offscreen window renders for the user manual (hidden verb).
        if filtered.first == "__shot-ui" {
            ManualShots.run(Array(filtered.dropFirst()))
        }
        Self.main(filtered)
    }
}

// MARK: - Launch: Open the GUI app (default)

struct Launch: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open Bromure."
    )

    func run() throws {
        // Copy localization .lproj directories from the SPM module bundle into
        // the main app bundle's Resources so SwiftUI's Text() can find them.
        // In release builds, build.sh handles this; this covers debug builds.
        Self.installLocalizations()

        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        if osVersion.majorVersion < 14 {
            print("Error: Bromure requires macOS 14 (Sonoma) or later.")
            print("You are running macOS \(osVersion.majorVersion).\(osVersion.minorVersion).")
            throw ExitCode.failure
        }

        MainActor.assumeIsolated {
            VMPool.webcamResolutionProbe = WebcamBridge.queryCameraResolution(cameraID:quality:)

            let app = NSApplication.shared
            app.setActivationPolicy(.regular)

            let state = AppState()
            let delegate = GUIAppDelegate(state: state)

            app.delegate = delegate

            app.run()
            _ = delegate
        }
    }

    /// SPM resource bundle, checking Contents/Resources/ for app bundles.
    /// SPM's auto-generated accessor checks Bundle.main.bundleURL (the .app root),
    /// but codesign requires resources in Contents/Resources/.
    private static let resourceBundle: Bundle = {
        let bundleName = "bromure_bromure"
        if let resourceURL = Bundle.main.resourceURL,
           let bundle = Bundle(url: resourceURL.appendingPathComponent("\(bundleName).bundle")) {
            return bundle
        }
        return Bundle.module
    }()

    /// Copy .lproj directories from SPM's Bundle.module into Bundle.main's
    /// Resources directory so SwiftUI's Text() localization works.
    /// In release builds build.sh does this at build time; this handles debug.
    private static func installLocalizations() {
        let moduleBundle = Self.resourceBundle
        guard let mainResources = Bundle.main.resourceURL else { return }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: moduleBundle.bundleURL,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in contents where url.pathExtension == "lproj" {
            let dest = mainResources.appendingPathComponent(url.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.copyItem(at: url, to: dest)
            }
        }
    }
}
