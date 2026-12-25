import Combine
import Foundation
import OSLog

private let trafficLogger = Logger(subsystem: "app.celldock.mac", category: "TrafficUsage")

extension ModemSnapshot {
    /// nil until both the module and its SIM have been read.
    var trafficUsageLine: TrafficUsageLine? {
        guard let moduleIMEI, !moduleIMEI.isEmpty, let simICCID, !simICCID.isEmpty else { return nil }
        return TrafficUsageLine(moduleIMEI: moduleIMEI, iccid: simICCID)
    }
}

/// Records the traffic of every module's network interface while CellDock
/// runs. The interface counters restart when a module is plugged in again and
/// do not know about SIMs, so only the differences are kept.
@MainActor
final class TrafficUsageStore: ObservableObject {
    @Published private(set) var ledger = TrafficUsageLedger()
    @Published private(set) var sessionAmounts: [TrafficUsageLine: TrafficAmount] = [:]
    /// Keyed by ICCID: a plan belongs to the SIM, whichever module it is in.
    @Published private(set) var plans: [String: TrafficPlan]

    private static let sampleInterval: TimeInterval = 5
    private static let saveInterval: TimeInterval = 60
    private static let plansKey = "TrafficUsagePlans.v1"

    private unowned let appState: AppState
    private let fileURL: URL
    private let defaults: UserDefaults
    /// Keyed by IMEI and kept while a module is away, so that what it moved
    /// right after coming back is not lost.
    private var baselines: [String: (bsdName: String, counters: NetworkInterfaceByteCounters)] = [:]
    private var timer: Timer?
    private var lastSave = Date()
    private var needsSave = false

    init(appState: AppState, defaults: UserDefaults = .standard) {
        self.appState = appState
        self.defaults = defaults
        fileURL = AppDataDirectory.userApplicationSupport().appendingPathComponent("traffic-usage.json")
        plans = defaults.data(forKey: Self.plansKey).flatMap {
            try? JSONDecoder().decode([String: TrafficPlan].self, from: $0)
        } ?? [:]
        load()
    }

    func start() {
        guard timer == nil else { return }
        sample()
        let timer = Timer(timeInterval: Self.sampleInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        sample()
        save()
    }

    func plan(for line: TrafficUsageLine) -> TrafficPlan { plans[line.iccid] ?? TrafficPlan() }

    func setPlan(_ plan: TrafficPlan, for line: TrafficUsageLine) {
        plans[line.iccid] = plan
        if let data = try? JSONEncoder().encode(plans) { defaults.set(data, forKey: Self.plansKey) }
    }

    func amount(for line: TrafficUsageLine, window: TrafficUsageWindow, now: Date = Date()) -> TrafficAmount {
        ledger.total(
            for: line, window: window, now: now,
            billingDay: plan(for: line).billingDay, calendar: .current
        )
    }

    func csv(for line: TrafficUsageLine, window: TrafficUsageWindow, now: Date = Date()) -> String {
        TrafficUsageLedger.csv(
            ledger.entries(
                for: line, window: window, now: now,
                billingDay: plan(for: line).billingDay, calendar: .current
            ),
            timeZone: .current
        )
    }

    private func sample() {
        let now = Date()
        var updated = ledger
        for module in appState.cellularModules {
            guard let line = module.modem.trafficUsageLine,
                  module.network.isHardwarePresent,
                  let bsdName = module.network.bsdName, !bsdName.isEmpty,
                  let counters = NetworkInterfaceCounterReader.read(interfaceName: bsdName) else { continue }
            if let baseline = baselines[line.moduleIMEI], baseline.bsdName == bsdName {
                let amount = TrafficCounterDelta.amount(previous: baseline.counters, current: counters)
                if amount.total > 0 {
                    updated.record(amount, for: line, at: now, calendar: .current)
                    sessionAmounts[line, default: TrafficAmount()] += amount
                }
            }
            baselines[line.moduleIMEI] = (bsdName, counters)
        }
        if updated != ledger {
            ledger = updated
            needsSave = true
        }
        if now.timeIntervalSince(lastSave) >= Self.saveInterval { save() }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            ledger = try JSONDecoder().decode(TrafficUsageLedger.self, from: Data(contentsOf: fileURL))
        } catch {
            // Keep the unreadable file instead of overwriting the history.
            trafficLogger.error("Traffic history could not be read: \(error.localizedDescription, privacy: .public)")
            let aside = fileURL.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
        }
    }

    private func save() {
        lastSave = Date()
        guard needsSave else { return }
        ledger.compact(now: lastSave, calendar: .current)
        do {
            try JSONEncoder().encode(ledger).write(to: fileURL, options: .atomic)
            needsSave = false
        } catch {
            // needsSave stays set, so the next interval tries again.
            trafficLogger.error("Traffic history could not be saved: \(error.localizedDescription, privacy: .public)")
        }
    }
}
