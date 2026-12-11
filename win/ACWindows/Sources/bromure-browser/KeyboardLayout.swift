import Foundation
import WinSDK

/// Match Keyboard Layout (macOS: KeyboardBridge): the window's active
/// Windows keyboard layout as the guest's XKB layout, sent to the image's
/// keyboard-agent.py (vsock 5006: "us", "fr", "ch:fr"...) when the window
/// gets the keyboard and whenever the layout changes. Keys reach the guest
/// as positions, so the guest's layout decides the characters.
enum KeyboardLayout {
    /// The calling thread's active layout (call on the window's thread), as
    /// "layout" or "layout:variant"; nil when it has no XKB counterpart.
    static func current() -> String? {
        var buf = [WCHAR](repeating: 0, count: Int(KL_NAMELENGTH))
        guard GetKeyboardLayoutNameW(&buf) else { return nil }
        let klid = String(decodingCString: buf, as: UTF16.self).uppercased()
        if let exact = byKLID[klid] { return exact }
        // A layout id we don't list: its language's usual layout.
        return byLanguage[String(klid.suffix(4))]
    }

    /// Windows keyboard layout ids (KLID) and their XKB layouts.
    static let byKLID: [String: String] = [
        "00000409": "us", "00020409": "us:intl", "00010409": "us:dvorak", "00030409": "us:dvorak-l",
        "00040409": "us:dvorak-r", "00000809": "gb", "00001809": "ie", "00011009": "ca:multix", "00001009": "ca",
        "0000040C": "fr", "0001040C": "fr:bepo", "0000080C": "be", "0000100C": "ch:fr", "00000C0C": "ca:fr-legacy",
        "00000407": "de", "00010407": "de", "00000807": "ch", "00000C07": "at",
        "00000410": "it", "00010410": "it", "0000040A": "es", "0001040A": "es", "0000080A": "latam",
        "00000816": "pt", "00000416": "br", "00010416": "br:abnt2",
        "00000413": "nl", "00000813": "be", "00000406": "dk", "00000414": "no", "0000041D": "se", "0000083B": "se",
        "0000040B": "fi", "0000040F": "is", "00000415": "pl", "00010415": "pl", "00000405": "cz", "00010405": "cz:qwerty",
        "0000041B": "sk", "0000040E": "hu", "00000418": "ro", "00010418": "ro:std", "00000424": "si", "0000041A": "hr",
        "00000C1A": "rs", "0000081A": "rs:latin", "00000402": "bg", "00000419": "ru", "00000422": "ua", "00000423": "by",
        "00000408": "gr", "0000041F": "tr", "0001041F": "tr:f", "0000040D": "il", "00000401": "ara", "00000429": "ir",
        "00000411": "jp", "00000412": "kr", "00000804": "cn", "00000404": "tw", "00000439": "in", "0000041E": "th",
        "0000042A": "vn", "00000425": "ee", "00000426": "lv", "00000427": "lt",
    ]
    /// By language (a KLID's last four digits), for the ids not listed.
    static let byLanguage: [String: String] = [
        "0409": "us", "0809": "gb", "040C": "fr", "080C": "be", "100C": "ch:fr", "0407": "de", "0807": "ch",
        "0410": "it", "040A": "es", "0816": "pt", "0416": "br", "0413": "nl", "0406": "dk", "0414": "no",
        "041D": "se", "040B": "fi", "0415": "pl", "0405": "cz", "0419": "ru", "0411": "jp", "0412": "kr",
    ]
}
