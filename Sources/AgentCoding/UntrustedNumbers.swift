import Foundation

// Numbers that come from a guest, a model server, or a file either can write.
// Swift traps on an overflowing sum and on Int(_:) of a Double out of range,
// and a trap here takes the host app or the daemon down with every workspace
// on it. So such a number goes through one of these first.

/// `a + b`, held at Int's bounds instead of trapping.
func saturatingSum(_ a: Int, _ b: Int) -> Int {
    let (r, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b > 0 ? .max : .min) : r
}

/// A count as reported by something untrusted: 0 up to a billion.
func boundedCount(_ n: Int) -> Int { min(max(0, n), 1_000_000_000) }

/// A time interval's whole seconds, whatever dates it came from.
func wholeSeconds(_ t: TimeInterval) -> Int {
    guard !t.isNaN else { return 0 }
    return Int(min(max(t, -1e15), 1e15))
}

/// The date of an epoch time a log states; nil when no clock would say it
/// (before 1970, after the year 9999).
func loggedDate(epoch s: Double) -> Date? {
    (0..<253_402_300_800).contains(s) ? Date(timeIntervalSince1970: s) : nil
}
