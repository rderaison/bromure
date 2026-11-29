import Foundation

/// Client-only install: this Mac only mirrors remote Bromure servers (the fat
/// client). Chosen on the first-run wizard's welcome step, instead of VMs or
/// This Mac. While it's on:
///
/// - launch lands on the "Connect to Remote Bromure" window — no setup
///   window, no home, no base image;
/// - there's no menu-bar item and no login item (nothing local runs, so
///   nothing needs to stay up in the background);
/// - the app quits once its last window closes.
///
/// "Set Up Agents on This Mac…" (the Workspace menu, the connect window)
/// reopens the wizard; finishing it with VMs and/or This Mac turns this off.
enum ClientOnlyMode {
    static let key = "clientOnly.enabled"

    static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
