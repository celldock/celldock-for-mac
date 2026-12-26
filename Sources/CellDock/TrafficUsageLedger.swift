import Foundation

struct TrafficAmount: Codable, Equatable, Sendable {
    var received: UInt64 = 0
    var sent: UInt64 = 0

    var total: UInt64 { received &+ sent }

    static func += (lhs: inout Self, rhs: Self) {
        lhs.received &+= rhs.received
        lhs.sent &+= rhs.sent
    }
}

/// What traffic is charged to: one SIM (or eSIM profile) in one module.
struct TrafficUsageLine: Codable, Hashable, Sendable {
    let moduleIMEI: String
    let iccid: String
}

enum TrafficUsageWindow: String, CaseIterable, Identifiable, Sendable {
    case today, last24Hours, last7Days, last30Days, billingCycle, all

    var id: String { rawValue }

    /// Start of the window, or nil for everything. The day-based windows count
    /// whole local days including today.
    func start(now: Date, billingDay: Int, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .today: return today
        case .last24Hours: return now.addingTimeInterval(-24 * 3_600)
        case .last7Days: return calendar.date(byAdding: .day, value: -6, to: today)
        case .last30Days: return calendar.date(byAdding: .day, value: -29, to: today)
        case .billingCycle:
            return TrafficBillingCycle.interval(containing: now, billingDay: billingDay, calendar: calendar)?.start
        case .all: return nil
        }
    }
}

enum TrafficBillingCycle {
    /// The cycle that contains `date`. A billing day the month does not have
    /// (the 31st in April) falls on that month's last day.
    static func interval(containing date: Date, billingDay: Int, calendar: Calendar) -> DateInterval? {
        guard let month = calendar.dateInterval(of: .month, for: date)?.start,
              let thisStart = start(inMonth: month, billingDay: billingDay, calendar: calendar) else { return nil }
        let offset = date >= thisStart ? 1 : -1
        guard let otherMonth = calendar.date(byAdding: .month, value: offset, to: month),
              let other = start(inMonth: otherMonth, billingDay: billingDay, calendar: calendar) else { return nil }
        return DateInterval(start: min(thisStart, other), end: max(thisStart, other))
    }

    private static func start(inMonth month: Date, billingDay: Int, calendar: Calendar) -> Date? {
        guard let days = calendar.range(of: .day, in: .month, for: month)?.count else { return nil }
        return calendar.date(byAdding: .day, value: min(max(billingDay, 1), days) - 1, to: month)
    }
}

/// Turns interface counters into the bytes moved between two samples.
enum TrafficCounterDelta {
    static func amount(
        previous: NetworkInterfaceByteCounters,
        current: NetworkInterfaceByteCounters
    ) -> TrafficAmount {
        // Both counters restart together when the interface is re-created. One
        // of them going back without wrapping is enough to know that it was.
        let wasReset = isReset(previous.received, current.received) ||
            isReset(previous.sent, current.sent)
        if wasReset {
            return TrafficAmount(received: UInt64(current.received), sent: UInt64(current.sent))
        }
        return TrafficAmount(
            received: UInt64(current.received &- previous.received),
            sent: UInt64(current.sent &- previous.sent)
        )
    }

    /// The 32-bit counters of macOS wrap every 4 GB, which can only cross from
    /// the top quarter to the bottom quarter between two close samples.
    private static func isReset(_ previous: UInt32, _ current: UInt32) -> Bool {
        current < previous && !(previous >= UInt32.max / 4 * 3 && current <= UInt32.max / 4)
    }
}

/// Tracks per-module interface counter baselines so switching SIM slots or
/// eSIM profiles on the same module (where `CFUN=0/1` reloads the SIM without
/// tearing down the USB ECM interface) never attributes the previous SIM's
/// trailing bytes to the newly active SIM.
struct TrafficCounterTracker: Equatable {
    private struct Baseline: Equatable {
        let bsdName: String
        let iccid: String
        let counters: NetworkInterfaceByteCounters
    }

    /// Keyed by IMEI and kept while a module is away, so that what it moved
    /// right after coming back with the same SIM is not lost.
    private var baselines: [String: Baseline] = [:]

    mutating func sample(
        line: TrafficUsageLine,
        bsdName: String,
        counters: NetworkInterfaceByteCounters
    ) -> TrafficAmount {
        let previous = baselines[line.moduleIMEI]
        baselines[line.moduleIMEI] = Baseline(
            bsdName: bsdName,
            iccid: line.iccid,
            counters: counters
        )
        guard let previous,
              previous.bsdName == bsdName,
              previous.iccid == line.iccid else {
            return TrafficAmount()
        }
        return TrafficCounterDelta.amount(previous: previous.counters, current: counters)
    }
}

/// Traffic per line and hour. Hours older than the retention are folded into
/// one entry per day, which keeps the file small and every window exact.
struct TrafficUsageLedger: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let line: TrafficUsageLine
        let start: Date
        var amount: TrafficAmount
    }

    private(set) var entries: [Entry] = []

    mutating func record(_ amount: TrafficAmount, for line: TrafficUsageLine, at date: Date, calendar: Calendar) {
        guard amount.total > 0, let hour = calendar.dateInterval(of: .hour, for: date)?.start else { return }
        if let index = entries.lastIndex(where: { $0.start == hour && $0.line == line }) {
            entries[index].amount += amount
        } else {
            entries.append(Entry(line: line, start: hour, amount: amount))
        }
    }

    func total(
        for line: TrafficUsageLine,
        window: TrafficUsageWindow,
        now: Date,
        billingDay: Int,
        calendar: Calendar
    ) -> TrafficAmount {
        entries(for: line, window: window, now: now, billingDay: billingDay, calendar: calendar)
            .reduce(into: TrafficAmount()) { $0 += $1.amount }
    }

    func entries(
        for line: TrafficUsageLine,
        window: TrafficUsageWindow,
        now: Date,
        billingDay: Int,
        calendar: Calendar
    ) -> [Entry] {
        let start = window.start(now: now, billingDay: billingDay, calendar: calendar)
        // The rolling window starts inside an hour; count that whole hour.
        let firstHour = start.flatMap { calendar.dateInterval(of: .hour, for: $0)?.start }
        return entries
            .filter { $0.line == line && (firstHour == nil || $0.start >= firstHour!) }
            .sorted { $0.start < $1.start }
    }

    mutating func compact(now: Date, hourlyRetentionDays: Int = 62, calendar: Calendar) {
        guard let cutoff = calendar.date(
            byAdding: .day, value: -hourlyRetentionDays, to: calendar.startOfDay(for: now)
        ) else { return }
        var result: [Entry] = []
        var days: [String: Int] = [:]
        for entry in entries {
            guard entry.start < cutoff else {
                result.append(entry)
                continue
            }
            let day = calendar.startOfDay(for: entry.start)
            let key = "\(day.timeIntervalSince1970)|\(entry.line.moduleIMEI)|\(entry.line.iccid)"
            if let index = days[key] {
                result[index].amount += entry.amount
            } else {
                days[key] = result.count
                result.append(Entry(line: entry.line, start: day, amount: entry.amount))
            }
        }
        entries = result
    }

    static func csv(_ entries: [Entry], timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        let rows = entries.map { entry in
            [
                formatter.string(from: entry.start),
                digits(entry.line.moduleIMEI),
                digits(entry.line.iccid),
                String(entry.amount.received),
                String(entry.amount.sent),
                String(entry.amount.total),
            ].joined(separator: ",")
        }
        return (["period_start,module_imei,iccid,received_bytes,sent_bytes,total_bytes"] + rows)
            .joined(separator: "\r\n") + "\r\n"
    }

    /// Identifiers come from the card; keep separators and formulas out.
    private static func digits(_ value: String) -> String {
        value.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

/// The plan of one SIM, entered by the person.
struct TrafficPlan: Codable, Equatable, Sendable {
    var billingDay = 1
    /// 0 means no allowance is set.
    var allowanceGB: Double = 0

    var allowanceBytes: Double { allowanceGB * 1_000_000_000 }

    func usedFraction(_ amount: TrafficAmount) -> Double? {
        allowanceGB > 0 ? Double(amount.total) / allowanceBytes : nil
    }
}
