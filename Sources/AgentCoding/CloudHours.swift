import AppKit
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
        /// Hours used per hour on: 2 for a VM with twice the plan's memory.
        var rate: Double = 1
    }
    /// Bought on top of the plan's; used only once the month's are gone.
    struct Extra: Equatable {
        var left: Double
        /// Of the packs not used up yet.
        var bought: Double
    }
    enum Trial: Equatable {
        /// Its clock starts with the first VM.
        case ready
        case on(ends: Date)
        case over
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
    var extra: Extra?
    var trial: Trial?
    /// The server suspends the VMs when no hours are left.
    var suspends: Bool
    /// When it is time to warn: part of the month's hours, and hours left.
    var warnAt = 0.8
    var warnLeft = 5.0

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
                      hours: max(0, h), rate: max(1, hours(r["rate"]) ?? 1))
        }
        others = max(0, hours(o["others"]) ?? 0)
        if let e = o["extra"] as? [String: Any], let left = hours(e["left"]), left > 0 {
            extra = Extra(left: left, bought: max(left, hours(e["bought"]) ?? left))
        }
        suspends = o["suspends"] as? Bool == true
    }

    /// With the trial, which is told beside it.
    static func read(_ o: [String: Any], now: Date = Date()) -> CloudHours? {
        var h = CloudHours(o["hours"])
        if let t = o["trial"] as? [String: Any] {
            // The cloud's own servers say `ends`, bromure.io `endsAt`.
            let ends = BromureCloud.date(t["ends"]) ?? BromureCloud.date(t["endsAt"])
            h?.trial = t["ended"] != nil || ends.map { $0 <= now } == true ? .over : ends.map { .on(ends: $0) } ?? .ready
        }
        if let p = o["policy"] as? [String: Any] {
            if let v = (p["warnPercent"] as? NSNumber)?.doubleValue, (1...100).contains(v) { h?.warnAt = v / 100 }
            if let v = (p["warnHoursLeft"] as? NSNumber)?.doubleValue, (0...1000).contains(v) { h?.warnLeft = v }
        }
        return h
    }

    var fraction: Double { min(1, used / included) }
    /// The month's and the extra ones.
    var left: Double { max(0, included - used) + (extra?.left ?? 0) }
    var level: Level {
        if left <= 0 || trial == .over { return .out }
        // A trial is short: five hours are most of it.
        if trial == nil, left <= warnLeft { return .low }
        return extra == nil && used >= included * warnAt ? .low : .fine
    }
    /// The month's are gone, extra ones aren't.
    var onExtra: Bool { extra != nil && used >= included }

    /// Tenths, rounded down: it never says that all are used before they are.
    static func text(_ h: Double) -> String { tenths(h).formatted(.number.precision(.fractionLength(0...1))) }
    private static func tenths(_ h: Double) -> Double { (h * 10 + 0.000001).rounded(.down) / 10 }

    /// What is left of the hours as `text` shows them: the two add up.
    var leftText: String {
        String(format: NSLocalizedString("%@ hours left.", comment: "cloud hours"), Self.text(max(0, included - Self.tenths(used)) + Self.tenths(extra?.left ?? 0)))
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
        switch trial {
        case .ready?: return NSLocalizedString("The trial starts with your first VM.", comment: "cloud hours")
        case .on(let ends)?:
            return String(format: NSLocalizedString("The trial ends %@.", comment: "cloud hours: a day of the week and time"),
                          ends.formatted(.dateTime.weekday(.wide).hour().minute()))
        case .over?: return NSLocalizedString("The trial is over.", comment: "cloud hours")
        case nil: break
        }
        if unpaid { return NSLocalizedString("Resets when your payment goes through.", comment: "cloud hours") }
        return resetDay.map { String(format: NSLocalizedString("Resets %@.", comment: "cloud hours: a day, like January 14"), $0) }
    }

    /// Under the bar.
    var note: String {
        let first: String? = switch level {
        case .fine: nil
        case .low: leftText
        case .out: trial == .over ? nil : NSLocalizedString("All hours are used.", comment: "cloud hours")
        }
        return [first, resetText].compactMap { $0 }.joined(separator: " ")
    }
}

/// When the user is told, also with the window hidden: an agent may work
/// unattended. Once each, until the hours start over or more were bought.
struct CloudHoursWarning: Codable, Equatable {
    enum Stage: Int, Codable { case none, most, few, out }
    private var period = ""
    private var stage = Stage.none

    static func stage(_ h: CloudHours) -> Stage {
        switch h.level {
        case .fine: .none
        case .out: .out
        case .low: h.trial == nil && h.left <= h.warnLeft ? .few : .most
        }
    }

    /// What to tell now, if anything.
    mutating func next(_ h: CloudHours) -> Stage? {
        let period = h.trial != nil ? "trial" : h.resets.map { "\(Int($0.timeIntervalSince1970))" } ?? ""
        let now = Self.stage(h), before = period == self.period ? stage : .none
        self.period = period
        stage = now
        return now.rawValue > before.rawValue ? now : nil
    }

    static func text(_ h: CloudHours) -> (title: String, body: String) {
        let title = h.level == .out ? (h.trial == .over ? NSLocalizedString("The trial is over.", comment: "cloud hours")
                                       : NSLocalizedString("All hours are used.", comment: "cloud hours")) : h.leftText
        var body = [h.trial == .over ? nil : h.resetText]
        if h.suspends {
            body.append(h.level == .out ? NSLocalizedString("Your VMs are suspended. Nothing in them is lost.", comment: "cloud hours")
                        : NSLocalizedString("When none are left, your VMs are suspended.", comment: "cloud hours"))
        }
        return (title, body.compactMap { $0 }.joined(separator: " "))
    }

    private static func key(_ base: String) -> String { "cloudHoursWarned." + base }
    static func load(_ base: String) -> CloudHoursWarning {
        UserDefaults.standard.data(forKey: key(base)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
    }
    func save(_ base: String) { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key(base)) }
    static func forget(_ base: String) { UserDefaults.standard.removeObject(forKey: key(base)) }
}

/// When to ask for the quota: about once a minute where there are hours to
/// show, seldom where there were none, and at once when a VM went on or off.
/// Unseen, only for the warnings.
struct CloudHoursPace {
    private var asked: Date?
    private var running: Set<UUID> = []

    mutating func isDue(now: Date, hasHours: Bool, running: Set<UUID>, seen: Bool = true) -> Bool {
        if !seen, !hasHours || running.isEmpty { return false }
        let changed = running != self.running
        let wait: TimeInterval = !seen ? 300 : changed ? 5 : hasHours ? 60 : 600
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

private extension CloudHours {
    /// Quiet once the extra hours are the ones that count.
    var monthColor: Color { onExtra ? .accentColor.opacity(0.45) : level.color }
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
            VStack(spacing: 7) {
                Button { open.toggle() } label: { CloudHoursCard(hours: h) }
                    .buttonStyle(.plain)
                    .help(NSLocalizedString("Show what each VM used", comment: "cloud hours"))
                    .popover(isPresented: $open, arrowEdge: .trailing) {
                        CloudHoursDetail(hours: h, running: Set((cloud.quota?.running ?? []).map(\.id)),
                                         manage: cloud.quota?.manageURL, buy: cloud.quota?.buyURL)
                    }
                if h.level != .fine, let buy = cloud.quota?.buyURL { BuyHoursButton(url: buy) }
            }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
        }
    }
}

private struct BuyHoursButton: View {
    let url: URL
    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            Text(NSLocalizedString("Buy More Hours…", comment: "cloud hours")).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }
}

/// What is left of the extra hours, under the month's.
private struct ExtraHours: View {
    let extra: CloudHours.Extra
    let low: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(NSLocalizedString("Extra hours", comment: "cloud hours")).font(.system(size: 11.5, weight: .semibold))
            Spacer(minLength: 0)
            Text(String(format: NSLocalizedString("%@ left", comment: "cloud hours: extra hours"), CloudHours.text(extra.left)))
                .font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit()
        }
        .lineLimit(1)
        HoursBar(fraction: (extra.bought - extra.left) / extra.bought, color: low ? .orange : .teal, height: 5)
    }
}

struct CloudHoursCard: View {
    let hours: CloudHours

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(hours.trial == nil ? NSLocalizedString("Cloud hours", comment: "cloud hours")
                     : NSLocalizedString("Cloud trial", comment: "cloud hours")).font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 0)
                Text(Self.count(hours)).font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit()
            }
            .lineLimit(1)
            HoursBar(fraction: hours.fraction, color: hours.monthColor, height: 5)
            if let e = hours.extra { ExtraHours(extra: e, low: hours.level == .low) }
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
    var buy: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(CloudHours.text(hours.used)).font(.system(size: 30, weight: .semibold)).monospacedDigit()
                    Text(String(format: NSLocalizedString("of %@ hours used", comment: "cloud hours"), CloudHours.text(hours.included)))
                        .font(.system(size: 13))
                }
                Text([hours.level == .out || hours.extra != nil ? nil : hours.leftText,
                      hours.resetText].compactMap { $0 }.joined(separator: " "))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HoursBar(fraction: hours.fraction, color: hours.monthColor, height: 6)
            if let e = hours.extra {
                VStack(alignment: .leading, spacing: 6) {
                    ExtraHours(extra: e, low: hours.level == .low)
                    Text(NSLocalizedString("Used once the month’s hours are gone. What is left carries over.", comment: "cloud hours: extra hours"))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !hours.vms.isEmpty || hours.others > 0 {
                Divider()
                if hours.vms.count > 9 { ScrollView { list }.frame(height: 230) } else { list }
                Divider()
            }
            Text(NSLocalizedString("Hours count while a VM is on: two VMs on for an hour use 2 hours. Sleeping VMs use none.", comment: "cloud hours")
                 + " " + NSLocalizedString("A VM stays on while its agent works or waits for you.", comment: "cloud hours")
                 + (hours.vms.contains { $0.rate > 1 } ? " " + NSLocalizedString("Larger VMs use hours faster.", comment: "cloud hours") : ""))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if manage != nil || buy != nil {
                HStack {
                    Spacer()
                    if let buy, hours.level != .fine {
                        Button(NSLocalizedString("Buy More Hours…", comment: "cloud hours")) { NSWorkspace.shared.open(buy) }
                    }
                    if let manage {
                        Button(hours.trial == nil ? NSLocalizedString("Manage Plan…", comment: "cloud hours")
                               : NSLocalizedString("Subscribe…", comment: "cloud")) { NSWorkspace.shared.open(manage) }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(hours.vms) { vm in
                row(vm.name.isEmpty ? NSLocalizedString("Deleted VM", comment: "cloud hours") : vm.name, vm.hours, on: running.contains(vm.id), rate: vm.rate)
            }
            if hours.others > 0 {
                row(NSLocalizedString("Others on your account", comment: "cloud hours"), hours.others, on: false)
            }
        }
    }

    private func row(_ name: String, _ h: Double, on: Bool, rate: Double = 1) -> some View {
        let most = max(hours.vms.map(\.hours).max() ?? 0, hours.others, 0.1)
        return HStack(spacing: 8) {
            Circle().fill(on ? AnyShapeStyle(.green) : AnyShapeStyle(.quaternary)).frame(width: 7, height: 7)
                .accessibilityLabel(on ? NSLocalizedString("Running", comment: "cloud hours: a VM that runs") : "")
                .accessibilityHidden(!on)
            Text(name).lineLimit(1).truncationMode(.middle)
            if rate > 1 {
                Text("×" + rate.formatted(.number.precision(.fractionLength(0...1)))).font(.system(size: 11)).foregroundStyle(.secondary)
                    .help(String(format: NSLocalizedString("Uses %@ hours for each hour it is on: it has more memory.", comment: "cloud hours"),
                                 rate.formatted(.number.precision(.fractionLength(0...1)))))
            }
            Spacer(minLength: 6)
            HoursBar(fraction: h / most, color: .accentColor.opacity(0.75), height: 4).frame(width: 74)
            Text(CloudHours.text(h)).monospacedDigit().frame(width: 44, alignment: .trailing)
        }
        .font(.system(size: 12))
        .accessibilityElement(children: .combine)
    }
}
