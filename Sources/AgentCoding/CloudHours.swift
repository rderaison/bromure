import SwiftUI

// MARK: - The hours of a cloud plan
//
// A plan has a number of hours a month, and each running VM uses them. The
// counter is at the foot of the sidebar of an environment's mirror. A server
// that sets no hours says nothing of them, and nothing is shown.

/// `quota.hours` in the server's API. Read leniently.
struct CloudHours: Equatable {
    struct VM: Equatable, Identifiable {
        var id: String
        /// Empty: it was deleted.
        var name: String
        var hours: Double
    }
    enum Level { case fine, low, out }

    var used: Double
    var included: Double
    /// Midnight UTC of the day the count starts over.
    var resets: Date?
    /// The month is over and the next isn't paid for: the count goes on.
    var unpaid: Bool
    /// This person's, those that used most first.
    var vms: [VM]
    /// What colleagues on the same account used.
    var others: Double

    init?(_ v: Any?) {
        func hours(_ v: Any?) -> Double? { (v as? NSNumber).map(\.doubleValue).flatMap { abs($0) < 1e6 ? $0 : nil } }
        guard let o = v as? [String: Any], let included = hours(o["included"]), included > 0,
              let used = hours(o["used"]) else { return nil }
        self.included = included
        self.used = max(0, used)
        resets = BromureCloud.date(o["resets"])
        unpaid = o["unpaid"] as? Bool == true
        var seen: Set<String> = []
        vms = (o["byVM"] as? [[String: Any]] ?? []).compactMap { r in
            guard let id = r["id"] as? String, !id.isEmpty, let h = hours(r["hours"]), seen.insert(id).inserted else { return nil }
            return VM(id: id, name: r["deleted"] as? Bool == true ? "" : (r["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                      hours: max(0, h))
        }
        others = max(0, hours(o["others"]) ?? 0)
    }

    var fraction: Double { min(1, used / included) }
    var level: Level { used >= included ? .out : used >= included * 0.8 ? .low : .fine }

    /// Tenths, rounded down: it never says that all are used before they are.
    static func text(_ h: Double) -> String { tenths(h).formatted(.number.precision(.fractionLength(0...1))) }
    private static func tenths(_ h: Double) -> Double { (h * 10 + 0.000001).rounded(.down) / 10 }

    /// What is left of the hours as `text` shows them: the two add up.
    var leftText: String {
        String(format: NSLocalizedString("%@ hours left.", comment: "cloud hours"), Self.text(max(0, included - Self.tenths(used))))
    }

    /// The day as the server means it: in the Americas, midnight UTC is
    /// still the day before.
    var resetDay: String? {
        guard let resets else { return nil }
        var f = Date.FormatStyle.dateTime.month(.wide).day()
        f.timeZone = TimeZone(secondsFromGMT: 0)!
        f.calendar = Calendar(identifier: .gregorian)
        return resets.formatted(f)
    }

    var resetText: String? {
        if unpaid { return NSLocalizedString("Resets when your payment goes through.", comment: "cloud hours") }
        return resetDay.map { String(format: NSLocalizedString("Resets %@.", comment: "cloud hours: a day, like January 14"), $0) }
    }

    /// Under the bar.
    var note: String {
        let first: String? = switch level {
        case .fine: nil
        case .low: leftText
        case .out: NSLocalizedString("All hours are used.", comment: "cloud hours")
        }
        return [first, resetText].compactMap { $0 }.joined(separator: " ")
    }
}

/// When to ask for the quota: about once a minute where there are hours to
/// show, seldom where there were none, and at once when a VM went on or off.
struct CloudHoursPace {
    private var asked: Date?
    private var running: Set<UUID> = []

    mutating func isDue(now: Date, hasHours: Bool, running: Set<UUID>) -> Bool {
        let changed = running != self.running
        let wait: TimeInterval = changed ? 5 : hasHours ? 60 : 600
        if let asked, now.timeIntervalSince(asked) < wait { return false }
        asked = now
        self.running = running
        return true
    }
}

// MARK: - Views

private extension CloudHours.Level {
    var color: Color {
        switch self {
        case .fine: .accentColor
        case .low: .orange
        case .out: .red
        }
    }
}

private struct HoursBar: View {
    let fraction: Double
    var color: Color
    var height: CGFloat
    var body: some View {
        GeometryReader { g in
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: fraction > 0 ? max(height, g.size.width * fraction) : 0)
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// At the foot of the sidebar; empty without hours.
struct CloudHoursFooter: View {
    let cloud: CloudMirror
    @State private var open = false

    var body: some View {
        if let h = cloud.quota?.hours {
            Button { open.toggle() } label: { CloudHoursCard(hours: h) }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Show what each VM used", comment: "cloud hours"))
                .popover(isPresented: $open, arrowEdge: .trailing) {
                    CloudHoursDetail(hours: h, running: Set((cloud.quota?.running ?? []).map(\.id)), manage: cloud.quota?.manageURL)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
        }
    }
}

struct CloudHoursCard: View {
    let hours: CloudHours

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(NSLocalizedString("Cloud hours", comment: "cloud hours")).font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 0)
                Text(Self.count(hours)).font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit()
            }
            .lineLimit(1)
            HoursBar(fraction: hours.fraction, color: hours.level.color, height: 5)
            if !hours.note.isEmpty {
                Text(hours.note).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// "62.5 of 150", the first of them large.
    static func count(_ h: CloudHours) -> AttributedString {
        let used = CloudHours.text(h.used)
        var s = AttributedString(String(format: NSLocalizedString("%1$@ of %2$@", comment: "cloud hours: used, included"),
                                        used, CloudHours.text(h.included)))
        if let r = s.range(of: used) {
            s[r].font = .system(size: 14, weight: .semibold)
            s[r].foregroundColor = .primary
        }
        return s
    }
}

struct CloudHoursDetail: View {
    let hours: CloudHours
    let running: Set<String>
    let manage: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(CloudHours.text(hours.used)).font(.system(size: 30, weight: .semibold)).monospacedDigit()
                    Text(String(format: NSLocalizedString("of %@ hours used", comment: "cloud hours"), CloudHours.text(hours.included)))
                        .font(.system(size: 13))
                }
                Text([hours.level == .out ? nil : hours.leftText,
                      hours.resetText].compactMap { $0 }.joined(separator: " "))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HoursBar(fraction: hours.fraction, color: hours.level.color, height: 6)
            if !hours.vms.isEmpty || hours.others > 0 {
                Divider()
                if hours.vms.count > 9 { ScrollView { list }.frame(height: 230) } else { list }
                Divider()
            }
            Text(NSLocalizedString("Hours count while a VM is on: two VMs on for an hour use 2 hours. Sleeping VMs use none.", comment: "cloud hours")
                 + " " + NSLocalizedString("A VM stays on while its agent works or waits for you.", comment: "cloud hours"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let manage {
                HStack {
                    Spacer()
                    Button("Manage Plan…") { NSWorkspace.shared.open(manage) }
                }
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(hours.vms) { vm in
                row(vm.name.isEmpty ? NSLocalizedString("Deleted VM", comment: "cloud hours") : vm.name, vm.hours, on: running.contains(vm.id))
            }
            if hours.others > 0 {
                row(NSLocalizedString("Others on your account", comment: "cloud hours"), hours.others, on: false)
            }
        }
    }

    private func row(_ name: String, _ h: Double, on: Bool) -> some View {
        let most = max(hours.vms.map(\.hours).max() ?? 0, hours.others, 0.1)
        return HStack(spacing: 8) {
            Circle().fill(on ? AnyShapeStyle(.green) : AnyShapeStyle(.quaternary)).frame(width: 7, height: 7)
                .accessibilityLabel(on ? NSLocalizedString("Running", comment: "cloud hours: a VM that runs") : "")
                .accessibilityHidden(!on)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            HoursBar(fraction: h / most, color: .accentColor.opacity(0.75), height: 4).frame(width: 74)
            Text(CloudHours.text(h)).monospacedDigit().frame(width: 44, alignment: .trailing)
        }
        .font(.system(size: 12))
        .accessibilityElement(children: .combine)
    }
}
