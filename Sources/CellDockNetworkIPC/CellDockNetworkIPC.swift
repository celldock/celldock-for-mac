import Darwin
import Foundation

public enum CellDockNetworkIPC {
    public static let protocolVersion = 12
    /// Bump only when the privileged helper implementation itself must be
    /// replaced. Keeping this independent from the app build prevents UI-only
    /// rebuilds and code-signing changes from requesting administrator access.
    /// Bump whenever either the helper or its installed VoWiFi runtime changes;
    /// the identity mismatch is what makes the app run the authenticated
    /// installer and replace both root-owned executables atomically.
    public static let helperBuildVersion = 18
    public static let helperIdentity = "CellDock Network Helper/\(helperBuildVersion)"
    public static let helperLabel = "app.celldock.mac.network.helper"
    public static let helperExecutableName = "CellDockNetworkHelper"
    public static let voWiFiRuntimeExecutableName = "CellDockVoWiFiRuntime"
    public static let launchDaemonPlistName = "app.celldock.mac.network.helper.plist"
}

/// USB identities whose CDC-ECM interface CellDock may manage, shared by the
/// app and the privileged helper so both sides accept the same hardware.
public enum CellDockModemNetworkIdentity {
    public struct USBIdentity: Equatable, Sendable {
        public let vendorID: Int
        public let productID: Int
    }

    public static let supportedUSBIdentities: [USBIdentity] = [
        // Quectel QDC507, EC20, EC25 and EG25.
        USBIdentity(vendorID: 0x2C7C, productID: 0x0125),
        // Quectel EC21 and EG21 in ECM mode (usbnet 1).
        USBIdentity(vendorID: 0x2C7C, productID: 0x0121),
        // Quectel RM520N-GL in ECM mode (usbnet 1).
        USBIdentity(vendorID: 0x2C7C, productID: 0x0801)
    ]

    /// Fragments of the vendor or product name that SCPreferences keeps for a
    /// modem interface. This is the only identifier that survives once the
    /// hardware is detached.
    public static let knownInterfaceNameFragments = [
        "baiwang", "qdc507", "quectel", "ec20", "ec21", "ec25", "eg21", "eg25", "rm520"
    ]

    public static func isSupported(vendorID: Int, productID: Int) -> Bool {
        supportedUSBIdentities.contains(USBIdentity(vendorID: vendorID, productID: productID))
    }

    public static func isKnownInterfaceName(_ value: String?) -> Bool {
        guard let normalized = value?.lowercased() else { return false }
        return knownInterfaceNameFragments.contains { normalized.contains($0) }
    }

    /// How long the helper waits for the ECM carrier after enabling a service.
    ///
    /// A QDC507 rejoining its internal bridge needs about 26 seconds, so it
    /// gets 28. The RM520N-GL has no such bridge: its carrier is either there
    /// within a few seconds or stays down until the module itself is
    /// restarted. Resetting the Mac-side interface (ifconfig down, then up)
    /// was measured on an RM520N-GL whose link had died across a system sleep
    /// and did not bring the carrier back, so waiting longer or flapping the
    /// interface only delays the restart that does.
    public static func linkActivationTimeout(
        vendorID: Int,
        productID: Int
    ) -> TimeInterval {
        vendorID == 0x2C7C && productID == 0x0801 ? 10 : 28
    }

    /// Name for a network service the helper has to create. It used to say
    /// "QDC507" for every module, which mislabelled an RM520N-GL in System
    /// Settings.
    public static func serviceName(
        vendorID: Int,
        productID: Int,
        locationID: UInt32
    ) -> String {
        let model: String
        switch (vendorID, productID) {
        case (0x2C7C, 0x0801): model = "RM520N-GL"
        case (0x2C7C, 0x0121): model = "EC21/EG21"
        default: model = "QDC507"
        }
        return "\(model) 蜂窝网络 \(String(locationID, radix: 16))"
    }
}

public struct CellularNetworkConfigurationRequest: Codable, Equatable, Sendable {
    public let preferredLocationID: UInt32?
    public let standbyLocationIDs: [UInt32]
    public let offLocationIDs: [UInt32]

    public init(
        preferredLocationID: UInt32?,
        standbyLocationIDs: [UInt32],
        offLocationIDs: [UInt32]
    ) {
        self.preferredLocationID = preferredLocationID
        self.standbyLocationIDs = standbyLocationIDs
        self.offLocationIDs = offLocationIDs
    }

    public var enabledLocationIDs: [UInt32] {
        (preferredLocationID.map { [$0] } ?? []) + standbyLocationIDs
    }

    public var isValid: Bool {
        let preferred = Set(preferredLocationID.map { [$0] } ?? [])
        let standby = Set(standbyLocationIDs)
        let off = Set(offLocationIDs)
        return standby.count == standbyLocationIDs.count &&
            off.count == offLocationIDs.count &&
            preferred.isDisjoint(with: standby) &&
            preferred.isDisjoint(with: off) &&
            standby.isDisjoint(with: off)
    }
}

public enum CellularNetworkMode: Int, Codable, CaseIterable, Sendable {
    case off = 0
    case standby = 1
    case preferred = 2

    public var isEnabled: Bool { self != .off }
}

public enum CellularNetworkServiceOrderPolicy {
    public static func appliedOrder(
        mode: CellularNetworkMode,
        targetServiceID: String,
        originalOrder: [String],
        cellularServiceIDs: Set<String>
    ) -> [String] {
        let remaining = originalOrder.filter { $0 != targetServiceID }
        switch mode {
        case .off:
            return originalOrder
        case .preferred:
            return [targetServiceID] + remaining
        case .standby:
            let nonCellular = remaining.filter { !cellularServiceIDs.contains($0) }
            let otherCellular = remaining.filter(cellularServiceIDs.contains)
            return nonCellular + [targetServiceID] + otherCellular
        }
    }

    public static func appliedOrder(
        preferredServiceID: String?,
        standbyServiceIDs: [String],
        originalOrder: [String],
        cellularServiceIDs: Set<String>
    ) -> [String] {
        let preferred = preferredServiceID.map { [$0] } ?? []
        let preferredSet = Set(preferred)
        let standby = standbyServiceIDs.filter { !preferredSet.contains($0) }
        let enabledCellular = preferredSet.union(standby)
        let nonCellular = originalOrder.filter { !cellularServiceIDs.contains($0) }
        let disabledCellular = originalOrder.filter {
            cellularServiceIDs.contains($0) && !enabledCellular.contains($0)
        }
        return preferred + nonCellular + standby + disabledCellular
    }
}

/// Pure decision rules for moving modules between cellular network modes.
///
/// The invariant is that at most one module may be `.preferred` at any time,
/// while `.standby` and `.off` are unbounded. Every mode change funnels through
/// `plan(...)` so conflict handling cannot diverge between call sites.
public enum CellularNetworkModePlanner {
    public enum Outcome<ModuleID: Hashable>: Equatable {
        /// The requested module is not currently attached.
        case unknownModule
        /// Another module already owns `.preferred`; the caller must ask the user
        /// how to demote it before the change can be applied.
        case needsPreferredConflictResolution(previousPreferredID: ModuleID)
        /// The complete set of modes to submit as a single transaction.
        case apply([ModuleID: CellularNetworkMode])
    }

    /// Fills in a mode for every attached module so a plan always describes the
    /// whole configuration rather than a partial delta.
    public static func normalizedModes<ModuleID: Hashable>(
        moduleIDs: [ModuleID],
        currentModes: [ModuleID: CellularNetworkMode],
        fallback: (ModuleID) -> CellularNetworkMode
    ) -> [ModuleID: CellularNetworkMode] {
        var modes = currentModes
        for moduleID in moduleIDs where modes[moduleID] == nil {
            modes[moduleID] = fallback(moduleID)
        }
        return modes
    }

    public static func plan<ModuleID: Hashable>(
        setting mode: CellularNetworkMode,
        for moduleID: ModuleID,
        moduleIDs: [ModuleID],
        currentModes: [ModuleID: CellularNetworkMode],
        replacingPreviousPreferredWith replacementMode: CellularNetworkMode?
    ) -> Outcome<ModuleID> {
        guard moduleIDs.contains(moduleID) else { return .unknownModule }
        var modes = currentModes
        if mode == .preferred,
           let previousPreferredID = moduleIDs.first(where: {
               $0 != moduleID && modes[$0] == .preferred
           }) {
            guard let replacementMode, replacementMode != .preferred else {
                return .needsPreferredConflictResolution(
                    previousPreferredID: previousPreferredID
                )
            }
            modes[previousPreferredID] = replacementMode
        }
        modes[moduleID] = mode
        return .apply(modes)
    }

    /// Turns every attached module off in one transaction.
    public static func turningEverythingOff<ModuleID: Hashable>(
        moduleIDs: [ModuleID],
        currentModes: [ModuleID: CellularNetworkMode]
    ) -> [ModuleID: CellularNetworkMode] {
        var modes = currentModes
        for moduleID in moduleIDs { modes[moduleID] = .off }
        return modes
    }

    /// Repairs a configuration that claims more than one `.preferred` module,
    /// which can happen when restoring persisted preferences across launches.
    /// The retained module wins; the rest fall back to `.standby`.
    public static func collapsingExtraPreferred<ModuleID: Hashable>(
        modes: [ModuleID: CellularNetworkMode],
        moduleIDs: [ModuleID],
        retaining preferredID: ModuleID?
    ) -> [ModuleID: CellularNetworkMode] {
        let preferredIDs = moduleIDs.filter { modes[$0] == .preferred }
        guard preferredIDs.count > 1 else { return modes }
        let retained = preferredID.flatMap { preferredIDs.contains($0) ? $0 : nil }
            ?? preferredIDs.first
        var repaired = modes
        for moduleID in preferredIDs where moduleID != retained {
            repaired[moduleID] = .standby
        }
        return repaired
    }
}

public enum CellDockNetworkResultCode: Int {
    case success = 0
    case failure = 1
    case linkInactive = 2
    case dhcpTimeout = 3
}

/// Checks an ePDG address typed by the person. The app uses it for the input
/// field and the root helper repeats it, because the value reaches a process
/// that runs as root.
public enum VoWiFiEPDGHostPolicy {
    /// The trimmed, lowercased host name or IP address, or nil when it is
    /// neither. Ports, URLs and local addresses are refused.
    public static func normalized(_ value: String) -> String? {
        let host = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let first = UInt32(bigEndian: ipv4.s_addr) >> 24
            return first == 0 || first == 127 || first >= 224 ? nil : host
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            let isLocal = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
            let isMapped = bytes.prefix(10).allSatisfy { $0 == 0 } &&
                bytes[10] == 0xFF && bytes[11] == 0xFF
            return isLocal || isMapped || bytes[0] == 0xFF ? nil : host
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.last?.contains(where: { ("a" ... "z").contains($0) }) == true,
              labels.allSatisfy({ label in
                  (1 ... 63).contains(label.utf8.count) &&
                      label.first != "-" && label.last != "-" &&
                      label.allSatisfy {
                          ("a" ... "z").contains($0) || ("0" ... "9").contains($0) || $0 == "-"
                      }
              }) else { return nil }
        return host
    }
}

public struct VoWiFiHostStartRequest: Codable, Equatable, Sendable {
    public let runtimeKey: String
    public let sessionID: String
    public let simBridgeHost: String
    public let simBridgeToken: String
    public let outerInterface: String
    public let outerGateway: String?
    public let outerLocalIP: String?
    public let proxyURL: String?
    /// ePDG to use instead of the one derived from the SIM's home network.
    public let epdgHost: String?
    public let tunMTU: Int

    public init(
        runtimeKey: String,
        sessionID: String,
        simBridgeHost: String,
        simBridgeToken: String,
        outerInterface: String,
        outerGateway: String?,
        outerLocalIP: String?,
        proxyURL: String?,
        epdgHost: String? = nil,
        tunMTU: Int = 1_280
    ) {
        self.runtimeKey = runtimeKey
        self.sessionID = sessionID
        self.simBridgeHost = simBridgeHost
        self.simBridgeToken = simBridgeToken
        self.outerInterface = outerInterface
        self.outerGateway = outerGateway
        self.outerLocalIP = outerLocalIP
        self.proxyURL = proxyURL
        self.epdgHost = epdgHost
        self.tunMTU = tunMTU
    }
}

public struct VoWiFiHostStatusRequest: Codable, Equatable, Sendable {
    public let runtimeKey: String

    public init(runtimeKey: String) {
        self.runtimeKey = runtimeKey
    }
}

@objc(CellDockNetworkHelperProtocol)
public protocol CellDockNetworkHelperProtocol {
    func ping(reply: @escaping (Int, String) -> Void)

    func applyCellularNetworkConfiguration(
        _ requestData: Data,
        reply: @escaping (Int, String) -> Void
    )

    func startVoWiFiHost(
        _ requestData: Data,
        reply: @escaping (Int, String, Data?) -> Void
    )

    func stopVoWiFiHost(
        _ requestData: Data,
        reply: @escaping (Int, String) -> Void
    )

    func queryVoWiFiHost(
        _ requestData: Data,
        reply: @escaping (Int, String, Data?) -> Void
    )
}
