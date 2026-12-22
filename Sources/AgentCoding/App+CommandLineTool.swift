import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Installing `bromure-cli`.

extension ACAppDelegate {
    // MARK: - `bromure-cli` command-line tool

    /// App menu › "Install Command-Line Tool…": symlink
    /// `/usr/local/bin/bromure-cli` → this app's binary so the user can drive
    /// Bromure from the terminal. Opt-in only — never offered at launch.
    @objc func installCLIAction(_ sender: Any?) {
        let linkPath = "/usr/local/bin/bromure-cli"
        guard Bundle.main.bundleURL.pathExtension == "app",
              let exe = Bundle.main.executableURL?.path else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "The command-line tool can only be installed from the Bromure app bundle.", comment: "")
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "Install the “bromure-cli” command-line tool?", comment: "")
        alert.informativeText = NSLocalizedString(
            "This creates a symlink at /usr/local/bin/bromure-cli so you can drive Bromure from the terminal (vm, exec, trace, …). It needs your admin password once.",
            comment: "")
        alert.addButton(withTitle: NSLocalizedString("Install", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installCLISymlink(target: exe, at: linkPath)
    }

    /// Surface a first-resolution failure of a 1Password `op://` reference:
    /// install instructions when the CLI is missing, otherwise the op error.
    /// GUI-only — a headless agent or a server a fat client is mirroring just
    /// logs (the modal would block the control server on the launch path).
    @MainActor func presentOnePasswordError(_ error: OnePasswordCLI.OpError, profileName: String) {
        guard canPresentBlockingModal else {
            FileHandle.standardError.write(Data(
                "[1password] \(error.errorDescription ?? "\(error)") — workspace \(profileName)\n".utf8))
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch error {
        case .notInstalled:
            alert.messageText = NSLocalizedString("1Password CLI not found", comment: "")
            alert.informativeText = String(format: NSLocalizedString(
                "“%@” uses a 1Password secret reference (op://…), but the 1Password CLI (op) isn't installed or isn't on the path. Install it, sign in, then restart the workspace.",
                comment: ""), profileName)
            alert.addButton(withTitle: NSLocalizedString("Get 1Password CLI", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: OnePasswordCLI.installURL) {
                NSWorkspace.shared.open(url)
            }
        case .readFailed:
            alert.messageText = String(format: NSLocalizedString(
                "Couldn't load a 1Password secret for “%@”", comment: ""), profileName)
            alert.informativeText = (error.errorDescription ?? "") + "\n\n" + NSLocalizedString(
                "Make sure you're signed in to 1Password (run `op signin`) and the referenced item exists, then restart the workspace.",
                comment: "")
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
        }
    }

    /// Create the symlink via AppleScript so macOS shows the standard admin
    /// authorization prompt (no embedded privileged helper needed), then report
    /// the outcome (a cancelled admin prompt is silent).
    @MainActor private func installCLISymlink(target: String, at linkPath: String) {
        let cmd = "mkdir -p /usr/local/bin && ln -sf \\\"\(target)\\\" \(linkPath)"
        let script = "do shell script \"\(cmd)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error {
            // -128 = the user cancelled the admin prompt; anything else is a real
            // failure worth logging (but never block startup over it).
            let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
            if code != -128 {
                FileHandle.standardError.write(Data(
                    "[cli] symlink install failed: \(error)\n".utf8))
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = NSLocalizedString(
                    "Couldn't install the command-line tool", comment: "")
                alert.informativeText = (error[NSAppleScript.errorMessage] as? String) ?? "\(error)"
                alert.runModal()
            }
        } else {
            FileHandle.standardError.write(Data(
                "[cli] installed \(linkPath) → \(target)\n".utf8))
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "Command-line tool installed", comment: "")
            alert.informativeText = String(format: NSLocalizedString(
                "Run “%@ --help” in Terminal to get started.", comment: ""), "bromure-cli")
            alert.runModal()
        }
    }
}
