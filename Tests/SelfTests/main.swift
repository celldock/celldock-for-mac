import CryptoKit
import Darwin
import Foundation
import Network
import Security

enum SelfTestFailure: Error {
    case failed(String)
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw SelfTestFailure.failed(message) }
}

func expectDecodeFailure(_ pdu: String, _ message: String) throws {
    do {
        _ = try SMSPDUDecoder.decode(pdu)
        throw SelfTestFailure.failed(message)
    } catch is SMSPDUDecoderError {
        return
    } catch {
        throw error
    }
}

// MARK: - Loopback helpers for the SOCKS relay test

/// A blocking TCP socket on 127.0.0.1, used to drive the proxy from outside
/// exactly as a real client and a real destination would.
final class LoopbackSocket {
    let descriptor: Int32

    init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { Darwin.close(descriptor) }

    static func listener() throws -> (socket: LoopbackSocket, port: UInt16) {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try expect(descriptor >= 0, "loopback listener socket could not be created")
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try expect(bound == 0 && Darwin.listen(descriptor, 8) == 0, "loopback listener could not bind")
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        try expect(named == 0, "loopback listener port could not be read")
        return (LoopbackSocket(descriptor: descriptor), UInt16(bigEndian: actual.sin_port))
    }

    static func connect(port: UInt16) throws -> LoopbackSocket {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try expect(descriptor >= 0, "loopback client socket could not be created")
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw SelfTestFailure.failed("loopback client could not connect to port \(port)")
        }
        return LoopbackSocket(descriptor: descriptor)
    }

    func accept() -> LoopbackSocket? {
        let accepted = Darwin.accept(descriptor, nil, nil)
        guard accepted >= 0 else { return nil }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(accepted, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(accepted, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return LoopbackSocket(descriptor: accepted)
    }

    func sendAll(_ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.send(descriptor, $0.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if count > 0 { sent += count; continue }
            if count < 0, errno == EINTR { continue }
            return false
        }
        return true
    }

    func receive(exactly count: Int) -> [UInt8]? {
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while result.count < count {
            let wanted = min(chunk.count, count - result.count)
            let received = chunk.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, wanted, 0) }
            if received > 0 { result.append(contentsOf: chunk.prefix(received)); continue }
            if received < 0, errno == EINTR { continue }
            return nil
        }
        return result
    }

    /// Reads until the peer closes its sending side. Returns nil on a timeout
    /// or an error, so a truncated stream cannot pass as a complete one.
    func receiveUntilEnd() -> [UInt8]? {
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let received = chunk.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
            if received > 0 { result.append(contentsOf: chunk.prefix(received)); continue }
            if received == 0 { return result }
            if errno == EINTR { continue }
            return nil
        }
    }

    func shutdownWrite() { _ = Darwin.shutdown(descriptor, SHUT_WR) }
}

/// A lock-protected value written by one thread and read by another.
final class LockedValue<Value> {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

do {
    try expect(
        AppLanguage.preferredSystemLanguage(from: ["zh-Hans-CN"]) == .simplifiedChinese &&
            AppLanguage.preferredSystemLanguage(from: ["en-US"]) == .english &&
            AppLanguage.preferredSystemLanguage(from: ["ja-JP"]) == .japanese &&
            AppLanguage.preferredSystemLanguage(from: ["fr-FR"]) == .french,
        "supported system language was not selected on first launch"
    )
    try expect(
        AppLanguage.preferredSystemLanguage(from: ["zh-Hant-TW", "en-US"]) == .english &&
            AppLanguage.preferredSystemLanguage(from: ["de-DE"]) == .english,
        "unsupported system language did not fall back to English"
    )

    let privatePresentation = PrivacyPresentation(
        isEnabled: true,
        aliasSalt: "self-test-salt"
    )
    let publicPresentation = PrivacyPresentation(
        isEnabled: false,
        aliasSalt: "self-test-salt"
    )
    let protectedIdentity = privatePresentation.identity(
        contactName: "张三",
        number: "13800138000"
    )
    try expect(
        !protectedIdentity.contains("张三") &&
            !protectedIdentity.contains("13800138000") &&
            protectedIdentity.hasPrefix("联系人 "),
        "privacy presentation exposed a contact identity"
    )
    try expect(
        protectedIdentity == privatePresentation.identity(
            contactName: "张三",
            number: "+86 138-0013-8000"
        ),
        "privacy alias was not stable across equivalent phone formats"
    )
    try expect(
        publicPresentation.identity(
            contactName: "张三",
            number: "13800138000"
        ) == "张三",
        "disabled privacy presentation changed a contact identity"
    )
    try expect(
        privatePresentation.phoneNumber("13800138000") == "号码已隐藏" &&
            privatePresentation.messageText("验证码是 482913") == "短信内容已隐藏" &&
            privatePresentation.verificationCode("482913") == "验证码已隐藏" &&
            privatePresentation.simIdentifier("89860312345678901234") == "标识已隐藏",
        "privacy presentation exposed protected detail values"
    )
    try expect(
        privatePresentation.recordingTitle(
            customTitle: "与张三的通话",
            contactName: "张三",
            number: "13800138000"
        ).hasPrefix("通话录音 "),
        "privacy presentation exposed a recording title"
    )

    let payloadURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".build/self-tests/ModuleVoice.payload")
    let voicePackage = try ModuleVoicePayload.loadPayload(at: payloadURL)
    try expect(
        voicePackage.manifest.modules.map(\.file) == [
            "qdc507_aprv3.ko",
            "qdc507_voice.ko",
        ],
        "ModuleVoice payload changed kernel module order"
    )
    try expect(
        Set(voicePackage.components.keys) == Set([
            "qdc507_aprv3.ko",
            "qdc507_voice.ko",
            "celldock-pcm-bridge.armv7",
        ]),
        "ModuleVoice payload component set"
    )

    var tamperedPayload = try Data(contentsOf: payloadURL)
    tamperedPayload[tamperedPayload.index(before: tamperedPayload.endIndex)] ^= 0x01
    let tamperedPayloadURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("CellDock-ModuleVoice-\(UUID().uuidString).payload")
    try tamperedPayload.write(to: tamperedPayloadURL, options: .atomic)
    defer { try? FileManager.default.removeItem(at: tamperedPayloadURL) }
    var rejectedTamperedPayload = false
    do {
        _ = try ModuleVoicePayload.loadPayload(at: tamperedPayloadURL)
    } catch {
        rejectedTamperedPayload = true
    }
    try expect(rejectedTamperedPayload, "tampered ModuleVoice payload was accepted")

    let tombstoneRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CellDock-message-tombstone-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tombstoneRoot) }
    let tombstoneDate = Date(timeIntervalSince1970: 1_700_000_000)
    let tombstoneID = "stable-pdu-sha256"
    let tombstoneURL = tombstoneRoot.appendingPathComponent("deleted-message-ids.json")
    var tombstoneRegistry = DeletedMessageRegistry(fileURL: tombstoneURL)
    try expect(!tombstoneRegistry.contains(tombstoneID), "new deletion registry was not empty")
    tombstoneRegistry.insert(tombstoneID, at: tombstoneDate)
    try expect(tombstoneRegistry.contains(tombstoneID), "deletion registry lost current entry")
    let reloadedTombstoneRegistry = DeletedMessageRegistry(fileURL: tombstoneURL)
    try expect(
        reloadedTombstoneRegistry.contains(tombstoneID),
        "deletion registry lost entry after persistent reload"
    )

    let launchAgentPropertyList = LaunchAtLoginController.propertyList(
        appBundlePath: "/Users/test/Applications/CellDock.app"
    )
    try expect(
        launchAgentPropertyList["Label"] as? String == "app.celldock.mac.launch-at-login",
        "LaunchAgent label"
    )
    try expect(
        launchAgentPropertyList["ProgramArguments"] as? [String] == [
            "/usr/bin/open", "-g", "/Users/test/Applications/CellDock.app",
        ],
        "LaunchAgent app path"
    )
    try expect(
        launchAgentPropertyList["RunAtLoad"] as? Bool == true &&
            launchAgentPropertyList["KeepAlive"] == nil,
        "LaunchAgent must run once per login without relaunching after a manual quit"
    )
    _ = try PropertyListSerialization.data(
        fromPropertyList: launchAgentPropertyList,
        format: .xml,
        options: 0
    )

    let missedCallDate = Date(timeIntervalSince1970: 1_700_000_100)
    let unacknowledgedMissedCall = CallHistoryRecord(
        id: UUID(),
        direction: .incoming,
        number: "10086",
        startedAt: missedCallDate.addingTimeInterval(-20),
        connectedAt: nil,
        endedAt: missedCallDate,
        endReason: .remoteHangup,
        recordingID: nil,
        missedCallAcknowledged: false
    )
    var acknowledgedMissedCall = unacknowledgedMissedCall
    acknowledgedMissedCall.missedCallAcknowledged = true
    let answeredIncomingCall = CallHistoryRecord(
        id: UUID(),
        direction: .incoming,
        number: "10010",
        startedAt: missedCallDate,
        connectedAt: missedCallDate.addingTimeInterval(2),
        endedAt: missedCallDate.addingTimeInterval(12),
        endReason: .remoteHangup,
        recordingID: nil
    )
    try expect(
        unacknowledgedMissedCall.isUnacknowledgedMissed,
        "new missed call did not request attention"
    )
    try expect(
        !acknowledgedMissedCall.isUnacknowledgedMissed &&
            !answeredIncomingCall.isUnacknowledgedMissed,
        "acknowledged or answered call requested missed-call attention"
    )
    var legacyMissedCall = unacknowledgedMissedCall
    legacyMissedCall.missedCallAcknowledged = nil
    let callEncoder = JSONEncoder()
    callEncoder.dateEncodingStrategy = .iso8601
    let callDecoder = JSONDecoder()
    callDecoder.dateDecodingStrategy = .iso8601
    let decodedLegacyCall = try callDecoder.decode(
        CallHistoryRecord.self,
        from: callEncoder.encode(legacyMissedCall)
    )
    try expect(
        !decodedLegacyCall.isUnacknowledgedMissed,
        "legacy missed call was incorrectly surfaced as a new notification"
    )
    var moduleAttributedCall = answeredIncomingCall
    moduleAttributedCall.moduleID = CellularModuleID(rawValue: "usb-location:03100000")
    let decodedModuleAttributedCall = try callDecoder.decode(
        CallHistoryRecord.self,
        from: callEncoder.encode(moduleAttributedCall)
    )
    try expect(
        decodedModuleAttributedCall.moduleID == moduleAttributedCall.moduleID,
        "call history lost its modem route during persistence"
    )

    var outgoingCall = CallSnapshot(
        phase: .dialing,
        direction: .outgoing,
        number: "10086"
    )
    try expect(
        CallTonePolicy.wantsOutgoingRingback(for: outgoingCall),
        "outgoing dialing did not request ringback"
    )
    outgoingCall.phase = .alerting
    try expect(
        CallTonePolicy.wantsOutgoingRingback(for: outgoingCall),
        "outgoing alerting did not keep ringback active"
    )
    outgoingCall.phase = .active
    try expect(
        !CallTonePolicy.wantsOutgoingRingback(for: outgoingCall),
        "connected call kept ringback active"
    )
    try expect(
        CallTonePolicy.wantsHangupTone(for: answeredIncomingCall) &&
            !CallTonePolicy.wantsHangupTone(for: unacknowledgedMissedCall),
        "hangup tone policy did not distinguish established and unanswered calls"
    )

    let ringbackWAV = CallToneSynthesizer.wavData(for: .outgoingRingback)
    let hangupWAV = CallToneSynthesizer.wavData(for: .hangup)
    try expect(
        abs(CallToneCadence.outgoingRingback.duration - 5.5) < 0.000_001,
        "outgoing ringback did not preserve the relaxed 5.5-second repeat interval"
    )
    try expect(
        String(data: ringbackWAV.prefix(4), encoding: .ascii) == "RIFF" &&
            String(data: ringbackWAV.dropFirst(8).prefix(4), encoding: .ascii) == "WAVE",
        "ringback synthesizer did not emit a WAV container"
    )
    try expect(
        ringbackWAV.count == 44 + Int((CallToneCadence.outgoingRingback.duration * 8_000).rounded()) * 2 &&
            hangupWAV.count == 44 + Int((CallToneCadence.hangup.duration * 8_000).rounded()) * 2,
        "telephone tone cadence produced an unexpected PCM duration"
    )

    func conversationMessage(
        id: String,
        address: String,
        body: String,
        timestamp: Date,
        isRead: Bool,
        direction: SMSDirection = .incoming,
        moduleID: CellularModuleID? = nil
    ) -> SMSMessage {
        SMSMessage(
            id: id,
            moduleID: moduleID,
            modemIndices: [],
            sender: address,
            body: body,
            timestamp: timestamp,
            rawPDUs: [],
            isRead: isRead,
            readAt: isRead ? timestamp : nil,
            firstSeenAt: timestamp,
            direction: direction,
            deliveryState: direction == .outgoing ? .sent : nil
        )
    }

    let conversationDate = Date(timeIntervalSince1970: 1_700_001_000)
    let groupedConversations = MessageConversation.grouped(from: [
        conversationMessage(
            id: "mobile-unread",
            address: "+86 138-0013-8000",
            body: "较早的未读短信",
            timestamp: conversationDate,
            isRead: false
        ),
        conversationMessage(
            id: "mobile-read",
            address: "0086 138 0013 8000",
            body: "同一号码的已读短信",
            timestamp: conversationDate.addingTimeInterval(10),
            isRead: true
        ),
        conversationMessage(
            id: "mobile-latest",
            address: "138 0013 8000",
            body: "最新的已发送短信",
            timestamp: conversationDate.addingTimeInterval(30),
            isRead: true,
            direction: .outgoing
        ),
        conversationMessage(
            id: "carrier",
            address: "10086",
            body: "运营商通知",
            timestamp: conversationDate.addingTimeInterval(20),
            isRead: true
        ),
        conversationMessage(
            id: "bank-unread",
            address: "BANK",
            body: "较早的银行通知",
            timestamp: conversationDate.addingTimeInterval(5),
            isRead: false
        ),
        conversationMessage(
            id: "bank-latest",
            address: " bank ",
            body: "最新的银行通知",
            timestamp: conversationDate.addingTimeInterval(25),
            isRead: true
        ),
    ])
    try expect(groupedConversations.count == 3, "message conversations were not grouped by address")
    let mobileConversation = groupedConversations.first {
        $0.id == "13800138000"
    }
    try expect(
        mobileConversation?.messages.count == 3 &&
            mobileConversation?.latestMessage?.id == "mobile-latest" &&
            mobileConversation?.address == "138 0013 8000" &&
            mobileConversation?.unreadCount == 1 &&
            mobileConversation?.hasUnread == true,
        "mobile conversation lost its latest message or unread state"
    )
    try expect(
        groupedConversations.map(\.latestMessage?.id) == [
            "mobile-latest", "bank-latest", "carrier",
        ],
        "message conversations were not sorted by latest message"
    )
    try expect(
        groupedConversations.first(where: { $0.id == "bank" })?.unreadCount == 1,
        "alphanumeric sender variants were not grouped or retained as unread"
    )

    let firstSIM = CellularModuleID(rawValue: "usb-location:00100000")
    let secondSIM = CellularModuleID(rawValue: "usb-location:03100000")
    let perModuleConversations = MessageConversation.grouped(from: [
        conversationMessage(
            id: "same-peer-first-sim",
            address: "10000",
            body: "模组一",
            timestamp: conversationDate,
            isRead: true,
            moduleID: firstSIM
        ),
        conversationMessage(
            id: "same-peer-second-sim",
            address: "10000",
            body: "模组二",
            timestamp: conversationDate.addingTimeInterval(1),
            isRead: true,
            moduleID: secondSIM
        ),
    ])
    try expect(
        perModuleConversations.count == 2 &&
            Set(perModuleConversations.compactMap(\.moduleID)) == [firstSIM, secondSIM],
        "messages from the same peer on different modules were merged together"
    )
    var namespacedMessage = conversationMessage(
        id: "physical-message-id",
        address: "10000",
        body: "测试",
        timestamp: conversationDate,
        isRead: true
    )
    namespacedMessage.assignModule(secondSIM)
    try expect(
        namespacedMessage.moduleID == secondSIM &&
            namespacedMessage.id.hasPrefix("\(secondSIM.rawValue)|"),
        "incoming SMS identity was not namespaced by module"
    )

    // MARK: Conversations merged by peer, and the lines they used

    func lineMessage(
        _ id: String,
        module: CellularModuleID?,
        slot: Int? = nil,
        offset: TimeInterval,
        direction: SMSDirection = .incoming
    ) -> SMSMessage {
        var message = conversationMessage(
            id: id,
            address: "+86 138 0013 8000",
            body: id,
            timestamp: conversationDate.addingTimeInterval(offset),
            isRead: true,
            direction: direction,
            moduleID: module
        )
        message.simSlot = slot
        return message
    }
    let mergedConversations = MessageConversation.groupedByPeer(from: [
        lineMessage("a", module: firstSIM, offset: 0),
        lineMessage("b", module: firstSIM, offset: 1, direction: .outgoing),
        lineMessage("c", module: secondSIM, slot: 1, offset: 2, direction: .outgoing),
        lineMessage("d", module: secondSIM, slot: 1, offset: 3),
        lineMessage("e", module: secondSIM, slot: 2, offset: 4),
        conversationMessage(
            id: "other-peer",
            address: "10086",
            body: "x",
            timestamp: conversationDate,
            isRead: true,
            moduleID: firstSIM
        ),
    ])
    let mergedPeer = mergedConversations.first { $0.id == "13800138000" }
    try expect(
        mergedConversations.count == 2 && mergedPeer?.messages.count == 5,
        "the same peer on different modules was not merged into one conversation"
    )
    try expect(
        mergedPeer?.lines == [
            CommunicationLine(moduleID: firstSIM, simSlot: nil),
            CommunicationLine(moduleID: secondSIM, simSlot: 1),
            CommunicationLine(moduleID: secondSIM, simSlot: 2),
        ] && mergedPeer?.latestLine == CommunicationLine(moduleID: secondSIM, simSlot: 2),
        "a merged conversation lost the order of the lines it used"
    )
    try expect(
        mergedPeer?.lineChanges == [0: true, 2: false, 4: false],
        "line changes inside a merged conversation were not found"
    )
    try expect(
        mergedConversations.first { $0.id == "10086" }?.lineChanges.isEmpty == true,
        "a conversation that used one line reported a line change"
    )
    let legacyThenTagged = MessageConversation.groupedByPeer(from: [
        lineMessage("legacy", module: nil, offset: 0),
        lineMessage("tagged-1", module: firstSIM, offset: 1),
        lineMessage("tagged-2", module: secondSIM, offset: 2),
    ]).first
    try expect(
        legacyThenTagged?.lineChanges == [1: true, 2: false],
        "messages stored without a module broke line-change detection"
    )

    try expect(
        LineBadgeText.text(moduleNumber: 1, simSlot: nil) == "1" &&
            LineBadgeText.text(moduleNumber: 2, simSlot: 1) == "2·1",
        "line badge text is wrong"
    )

    // MARK: Module appearance registry

    var appearanceRegistry = ModuleAppearanceRegistry()
    try expect(
        appearanceRegistry.update(attached: [
            .init(id: firstSIM, number: 1, imei: nil),
            .init(id: secondSIM, number: 2, imei: "860000000000002"),
        ]) &&
            appearanceRegistry.entry(for: firstSIM)?.colorIndex == 0 &&
            appearanceRegistry.entry(for: secondSIM)?.colorIndex == 1,
        "attached modules did not get distinct colours in order"
    )
    try expect(
        !appearanceRegistry.update(attached: [
            .init(id: firstSIM, number: 1, imei: nil),
            .init(id: secondSIM, number: 2, imei: "860000000000002"),
        ]),
        "an unchanged module list reported a registry change"
    )
    // Module 1 is unplugged: module 2 becomes "模组 1" but keeps its colour.
    appearanceRegistry.update(attached: [
        .init(id: secondSIM, number: 1, imei: "860000000000002"),
    ])
    try expect(
        appearanceRegistry.entry(for: secondSIM)?.colorIndex == 1 &&
            appearanceRegistry.entry(for: secondSIM)?.number == 1 &&
            appearanceRegistry.entry(for: firstSIM)?.number == 1,
        "a module's colour followed its position instead of the module"
    )
    // The same module shows up on another USB port; its IMEI is read later.
    let movedPort = CellularModuleID(rawValue: "usb-location:05100000")
    appearanceRegistry.update(attached: [.init(id: movedPort, number: 1, imei: nil)])
    let provisionalColor = appearanceRegistry.entry(for: movedPort)?.colorIndex
    appearanceRegistry.update(attached: [
        .init(id: movedPort, number: 1, imei: "860000000000002"),
    ])
    try expect(
        provisionalColor == 2 && appearanceRegistry.entry(for: movedPort)?.colorIndex == 1,
        "a module moved to another port did not keep its colour"
    )
    let registryData = try JSONEncoder().encode(appearanceRegistry)
    let decodedRegistry = try JSONDecoder().decode(
        ModuleAppearanceRegistry.self,
        from: registryData
    )
    try expect(
        decodedRegistry == appearanceRegistry,
        "module appearance registry did not survive encoding"
    )

    // MARK: Line appearance and the default sending line

    func lineModule(
        _ id: CellularModuleID,
        number: Int,
        carrier: String,
        slot: Int? = nil,
        ready: Bool = true
    ) -> CellularModuleSummary {
        CellularModuleSummary(
            id: id,
            displayName: "模组 \(number)",
            modem: ModemSnapshot(
                state: .connected,
                operatorName: carrier,
                accessTechnology: "LTE",
                simState: ready ? .ready : .absent,
                simSlot: slot,
                simSlotSwitchingSupported: slot != nil
            ),
            network: CellularNetworkStatus(),
            cardKind: .physicalSIM,
            isActiveSession: true,
            isPrimaryData: false
        )
    }
    var lineRegistry = ModuleAppearanceRegistry()
    lineRegistry.update(attached: [
        .init(id: firstSIM, number: 1, imei: "860000000000001"),
        .init(id: secondSIM, number: 2, imei: "860000000000002"),
    ])
    let lineResolver = LineAppearanceResolver(
        modules: [
            lineModule(firstSIM, number: 1, carrier: "中国移动"),
            lineModule(secondSIM, number: 2, carrier: "中国电信", slot: 1),
        ],
        registry: lineRegistry
    )
    let liveSlot = lineResolver.appearance(moduleID: secondSIM, simSlot: 1)
    try expect(
        liveSlot.badgeText == "2·1" && liveSlot.colorIndex == 1 && liveSlot.isLive &&
            liveSlot.title == "模组 2 · 卡 1" && liveSlot.fullTitle == "模组 2 · 卡 1 · 中国电信",
        "a live SIM slot was not described correctly"
    )
    let idleSlot = lineResolver.appearance(moduleID: secondSIM, simSlot: 2)
    try expect(
        idleSlot.badgeText == "2·2" && idleSlot.colorIndex == 1 && idleSlot.isAttached &&
            !idleSlot.isLive && idleSlot.carrier == nil,
        "the inactive SIM slot of an attached module was treated as live"
    )
    try expect(
        lineResolver.appearance(moduleID: nil, simSlot: nil).badgeText == nil &&
            lineResolver.appearance(moduleID: movedPort, simSlot: nil).badgeText == nil,
        "a record without a known module was given a badge"
    )
    let slotNamed = CommunicationLine(moduleID: secondSIM, simSlot: 2)
    let unpluggedResolver = LineAppearanceResolver(
        modules: [lineModule(secondSIM, number: 1, carrier: "中国电信", slot: 1)],
        registry: lineRegistry
    )
    let unplugged = unpluggedResolver.appearance(moduleID: firstSIM, simSlot: nil)
    try expect(
        unplugged.badgeText == "A" && unplugged.colorIndex == nil && !unplugged.isAttached &&
            !unplugged.isLive,
        "history of an unplugged module lost its badge or stayed coloured"
    )

    // MARK: Telling offline lines apart

    var identityRegistry = ModuleAppearanceRegistry()
    identityRegistry.update(
        attached: [
            .init(
                id: firstSIM, number: 1, imei: "860000000000001",
                model: "RM520N-GL", simSlot: 1, carrier: "中国电信", simSuffix: "0937"
            ),
        ],
        history: [firstSIM, secondSIM, movedPort]
    )
    try expect(
        identityRegistry.entry(for: firstSIM)?.offlineLabel == "A" &&
            Set([secondSIM, movedPort].compactMap { identityRegistry.entry(for: $0)?.offlineLabel }) == ["B", "C"] &&
            identityRegistry.entry(for: secondSIM)?.colorIndex == -1,
        "modules known only from history did not get their own stable letters"
    )
    let labelsBefore = [firstSIM, secondSIM, movedPort].map { identityRegistry.entry(for: $0)?.offlineLabel }
    identityRegistry.update(
        attached: [.init(id: secondSIM, number: 1, imei: nil)],
        history: [firstSIM, secondSIM, movedPort]
    )
    try expect(
        [firstSIM, secondSIM, movedPort].map { identityRegistry.entry(for: $0)?.offlineLabel } == labelsBefore &&
            identityRegistry.entry(for: secondSIM)?.colorIndex == 1,
        "a module's letter changed, or a module from history got no colour when attached"
    )
    let identityResolver = LineAppearanceResolver(modules: [], registry: identityRegistry)
    let rememberedSlot = identityResolver.appearance(moduleID: firstSIM, simSlot: 1)
    try expect(
        rememberedSlot.badgeText == "A·1" && rememberedSlot.title == "RM520N-GL" &&
            rememberedSlot.carrier == "中国电信" && rememberedSlot.identityDetail == "尾号 0937" &&
            rememberedSlot.fullTitle == "RM520N-GL · 中国电信",
        "an unplugged module forgot its model, carrier or SIM"
    )
    let neverSeen = identityResolver.appearance(moduleID: movedPort, simSlot: nil)
    try expect(
        neverSeen.badgeText != nil && neverSeen.badgeText != rememberedSlot.badgeText &&
            neverSeen.title == "已移除的模组",
        "two unplugged modules cannot be told apart"
    )
    let renamedLine = CommunicationLine(moduleID: movedPort, simSlot: nil)
    identityRegistry.rename(renamedLine, to: "  旧电信卡 ")
    try expect(
        LineAppearanceResolver(modules: [], registry: identityRegistry)
            .appearance(for: renamedLine).title == "旧电信卡",
        "a renamed offline line did not show its name"
    )
    identityRegistry.rename(renamedLine, to: " ")
    try expect(
        LineAppearanceResolver(modules: [], registry: identityRegistry)
            .appearance(for: renamedLine).title == "已移除的模组",
        "clearing a line name did not restore the default"
    )
    // A name only applies while the line is offline.
    var liveNameRegistry = lineRegistry
    liveNameRegistry.rename(slotNamed, to: "备用卡")
    let liveNameResolver = LineAppearanceResolver(
        modules: [
            lineModule(firstSIM, number: 1, carrier: "中国移动"),
            lineModule(secondSIM, number: 2, carrier: "中国电信", slot: 1),
        ],
        registry: liveNameRegistry
    )
    try expect(
        liveNameResolver.appearance(for: slotNamed).title == "备用卡" &&
            liveNameResolver.appearance(moduleID: secondSIM, simSlot: 1).title == "模组 2 · 卡 1",
        "a line name leaked onto a live line or was lost on an inactive slot"
    )
    try expect(
        unpluggedResolver.appearance(moduleID: secondSIM, simSlot: 1).colorIndex == 1,
        "a module changed colour when another one was unplugged"
    )
    try expect(
        lineResolver.defaultSendModule(
            lastLine: CommunicationLine(moduleID: secondSIM, simSlot: 1),
            current: firstSIM
        ) == SendModuleChoice(moduleID: secondSIM, fellBack: false),
        "a reply did not default to the line last used with the peer"
    )
    try expect(
        lineResolver.defaultSendModule(
            lastLine: CommunicationLine(moduleID: secondSIM, simSlot: 2),
            current: firstSIM
        ) == SendModuleChoice(moduleID: firstSIM, fellBack: true),
        "a reply on an inactive SIM slot did not fall back to the current module"
    )
    try expect(
        lineResolver.defaultSendModule(lastLine: nil, current: secondSIM) ==
            SendModuleChoice(moduleID: secondSIM, fellBack: false),
        "a new conversation did not start on the current module"
    )
    try expect(
        unpluggedResolver.defaultSendModule(
            lastLine: CommunicationLine(moduleID: firstSIM, simSlot: nil),
            current: nil
        ) == SendModuleChoice(moduleID: secondSIM, fellBack: true),
        "a reply for an unplugged module did not fall back to an attached one"
    )
    try expect(
        lineResolver.sendOptions.map(\.appearance.badgeText) == ["1", "2·1"],
        "send options did not list each module at its active SIM slot"
    )

    // MARK: The line shown by the lists

    let slotOne = CommunicationLine(moduleID: secondSIM, simSlot: 1)
    let slotTwo = CommunicationLine(moduleID: secondSIM, simSlot: 2)
    let firstLine = CommunicationLine(moduleID: firstSIM, simSlot: nil)
    try expect(
        lineResolver.onlineLines == [firstLine, slotOne] &&
            lineResolver.isOnline(slotOne) && !lineResolver.isOnline(slotTwo) &&
            !lineResolver.isOnline(CommunicationLine(moduleID: movedPort, simSlot: nil)),
        "online lines are not each module at its active SIM slot"
    )
    let onlineScope = LineScope(resolver: lineResolver, line: slotOne, isOnline: true)
    try expect(
        onlineScope.contains(slotOne) && !onlineScope.contains(slotTwo) &&
            !onlineScope.contains(firstLine) && !onlineScope.contains(nil) &&
            onlineScope.contains(CommunicationLine(moduleID: secondSIM, simSlot: nil)) &&
            onlineScope.moduleID == secondSIM,
        "an online line shows records of another line or hides its own"
    )
    try expect(
        LineScope(resolver: lineResolver, line: firstLine, isOnline: true).contains(nil),
        "records stored without a line disappeared from every list"
    )
    let offlineScope = LineScope(resolver: lineResolver, line: slotTwo, isOnline: false)
    try expect(
        offlineScope.contains(slotTwo) && !offlineScope.contains(slotOne) &&
            offlineScope.moduleID == nil,
        "an offline line is not limited to its own records or can still send"
    )
    let allRecordsScope = LineScope(
        resolver: lineResolver,
        line: slotOne,
        isOnline: true,
        showsAllRecords: true
    )
    try expect(
        allRecordsScope.contains(slotOne) && allRecordsScope.contains(slotTwo) &&
            allRecordsScope.contains(firstLine) && allRecordsScope.contains(nil) &&
            allRecordsScope.contains(CommunicationLine(moduleID: movedPort, simSlot: nil)),
        "showing every line's records still left some out"
    )
    try expect(
        allRecordsScope.moduleID == secondSIM && allRecordsScope.line == slotOne,
        "showing every line's records changed the line that sends and dials"
    )
    try expect(
        allRecordsScope.mixesLines && !onlineScope.mixesLines && !offlineScope.mixesLines &&
            LineScope(resolver: lineResolver, line: nil, isOnline: false).mixesLines,
        "rows are not marked with their line exactly when the lists mix lines"
    )
    try expect(
        lineResolver.offlineLines(among: [slotOne, slotTwo, firstLine, slotTwo]) == [slotTwo] &&
            unpluggedResolver.offlineLines(among: [firstLine, slotOne]) == [firstLine],
        "offline lines were not found among the recorded lines"
    )

    // MARK: Faces

    try expect(
        ContactFace.face(for: "+86 138-0013-8000") == ContactFace.face(for: "138 0013 8000"),
        "the same number written differently got different faces"
    )
    // The values below come from the reference generator in the design
    // prototype; the app has to draw exactly the faces that were approved.
    func faceMatches(
        _ number: String,
        eyes: ContactFace.Eyes,
        mouth: ContactFace.Mouth,
        palette: Int,
        _ values: [Double],
        blush: Bool
    ) -> Bool {
        let face = ContactFace.face(for: number)
        let actual = [
            face.eyeGap, face.eyeY, face.mouthY, face.mouthWidth,
            face.gazeX, face.gazeY, face.tilt,
        ]
        return face.eyes == eyes && face.mouth == mouth && face.paletteIndex == palette &&
            face.hasBlush == blush &&
            zip(actual, values).allSatisfy { abs($0 - $1) < 0.0001 }
    }
    try expect(
        faceMatches(
            "13800138000", eyes: .oval, mouth: .cat, palette: 3,
            [4.1857, 14.6167, 19.7084, 4.8295, -0.6030, -0.3575, -6.6339], blush: false
        ) && faceMatches(
            "+86 139 0013 9000", eyes: .smiling, mouth: .grin, palette: 5,
            [4.6371, 14.7150, 19.8538, 4.9459, -0.9516, 0.0940, -3.7523], blush: false
        ) && faceMatches(
            "15500001111", eyes: .dot, mouth: .grin, palette: 6,
            [4.1429, 14.4934, 19.8226, 5.2420, 2.0084, 0.4012, -7.7815], blush: false
        ) && faceMatches(
            "10086", eyes: .square, mouth: .smile, palette: 6,
            [4.8212, 14.2848, 19.6922, 5.5187, 0, 0, 0], blush: false
        ),
        "faces no longer match the approved reference generator"
    )
    try expect(
        ContactFace.face(for: "13800131003").eyes == .winkRight &&
            ContactFace.face(for: "13800131005").hasBlush &&
            ContactFace.face(for: "13800131005").mouth == .wide,
        "wink or blush is not drawn from the number as in the reference generator"
    )
    let sampleFaces = (0 ..< 400).map { ContactFace.face(for: "1380013\(1000 + $0)") }
    try expect(
        Set(sampleFaces.map(\.eyes)) == [.dot, .oval, .smiling, .winkLeft, .winkRight] &&
            Set(sampleFaces.map(\.mouth)) == [.smile, .wide, .grin, .cat] &&
            Set(sampleFaces.map(\.paletteIndex)) == Set(0 ..< ContactFace.paletteCount),
        "personal numbers do not spread over every eye, mouth and colour"
    )
    try expect(
        sampleFaces.allSatisfy { face in
            (4.0 ... 5.0).contains(face.eyeGap) && (4.8 ... 6.4).contains(face.mouthWidth) &&
                abs(face.gazeX) <= 2.2 && abs(face.gazeY + 0.2) <= 0.7 && abs(face.tilt) <= 8 &&
                face.mouthY - face.eyeY >= 5.0
        },
        "a face trait left its range, so features could collide or leave the disc"
    )
    for automated in ["10086", "95588", "106 9055 0100", "400 800 0100", "BANK", "12306"] {
        let face = ContactFace.face(for: automated)
        try expect(
            face.eyes == .square && face.mouth == .smile && face.tilt == 0 && !face.hasBlush,
            "automated sender \(automated) was not drawn as the smiling robot"
        )
    }
    for personal in ["+86 139 0013 9000", "+1 (415) 555-0132", "021 5555 0123", ""] {
        try expect(
            ContactFace.face(for: personal).eyes != .square,
            "personal number \(personal) was drawn as an automated sender"
        )
    }

    // MARK: In-call waveform

    /// A square wave, whose RMS is its amplitude.
    func squareWave(amplitude: Int16, frames: Int = 800) -> Data {
        var data = Data(capacity: frames * 2)
        for frame in 0 ..< frames {
            var sample = (frame % 2 == 0 ? amplitude : -amplitude).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }
    var levelAccumulator = CallAudioLevelAccumulator()
    try expect(levelAccumulator.take() == 0, "a reading without audio is not silent")
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 0))
    try expect(levelAccumulator.take() == 0, "digital silence did not read as zero")
    // Ordinary telephone speech is around -26 dBFS: 32768 * 10^(-26/20).
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 1_642))
    let speechLevel = levelAccumulator.take()
    try expect(
        abs(speechLevel - 0.7368) < 0.005 && speechLevel > CallVoiceActivity.startLevel,
        "ordinary speech did not land in the upper part of the waveform"
    )
    try expect(levelAccumulator.take() == 0, "a reading kept the audio of the previous one")
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 40))
    let noiseLevel = levelAccumulator.take()
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 32_767))
    let fullLevel = levelAccumulator.take()
    try expect(
        noiseLevel == 0 && fullLevel == 1,
        "line noise is drawn as sound, or loud audio leaves the lane"
    )
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 1_642, frames: 100))
    levelAccumulator.add(pcm16LittleEndian: squareWave(amplitude: 1_642, frames: 300) + Data([0x7F]))
    try expect(
        levelAccumulator.sampleCount == 400 && abs(levelAccumulator.take() - speechLevel) < 0.001,
        "audio delivered in pieces, or with a stray byte, changed the level"
    )

    var voiceActivity = CallVoiceActivity()
    try expect(
        !voiceActivity.update(level: 0.2) && voiceActivity.update(level: 0.3),
        "speech does not start at the start level"
    )
    try expect(
        voiceActivity.update(level: 0.05) && voiceActivity.update(level: 0.05) &&
            voiceActivity.update(level: 0.2) && voiceActivity.update(level: 0.05) &&
            voiceActivity.update(level: 0.05) && voiceActivity.update(level: 0.05),
        "a short gap between words ended the speech"
    )
    try expect(
        !voiceActivity.update(level: 0.05) && !voiceActivity.update(level: 0.2),
        "speech did not end after a long silence, or restarted below the start level"
    )

    var waveform = CallWaveformHistory()
    try expect(
        waveform.remote.count == CallWaveformHistory.capacity && waveform.speaking == .silent,
        "a new waveform is not flat"
    )
    waveform.push(remote: 0.8, local: 0)
    try expect(
        waveform.speaking == .remote && waveform.latestRemote == 0.8 &&
            waveform.remote.count == CallWaveformHistory.capacity &&
            waveform.local.count == CallWaveformHistory.capacity,
        "the other party speaking was not recorded as the newest reading"
    )
    waveform.push(remote: 3, local: 0.9)
    try expect(
        waveform.speaking == .both && waveform.latestRemote == 1,
        "both speaking was not detected, or a level left the 0…1 range"
    )
    for _ in 0 ..< CallVoiceActivity.hangoverReadings {
        waveform.push(remote: -1, local: 0.9)
    }
    try expect(
        waveform.speaking == .local && waveform.latestRemote == 0,
        "the waveform still shows the other party speaking after they stopped"
    )
    try expect(
        CallSpeakingHint.text(speaking: .remote, muted: true, audioActive: true) ==
            L10n.tr("你已静音，对方听不到你") &&
            CallSpeakingHint.text(speaking: .both, muted: false, audioActive: true) ==
            L10n.tr("双方同时在说话") &&
            CallSpeakingHint.text(speaking: .silent, muted: false, audioActive: true).isEmpty &&
            CallSpeakingHint.text(speaking: .local, muted: false, audioActive: false) ==
            L10n.tr("正在接通通话声音…"),
        "the line under the waveform does not say who is speaking"
    )

    // MARK: In-call layout

    let roomyCall = InCallLayout(availableHeight: 900, keypadOpen: false, isConnected: true)
    let roomyKeypad = InCallLayout(availableHeight: 900, keypadOpen: true, isConnected: true)
    try expect(
        roomyCall.cardHeight == 680 && roomyKeypad.cardHeight == 680 &&
            roomyCall.avatar == 100 && roomyCall.laneHeight == 62 && !roomyCall.usesMiniHero &&
            roomyKeypad.usesMiniHero && roomyKeypad.miniAvatar == 44 &&
            roomyKeypad.laneHeight == 24 && roomyKeypad.keySize == 58 &&
            roomyKeypad.keyRowGap == 16 && roomyKeypad.controlDiameter == 58,
        "a tall window does not get the full-size call card"
    )
    try expect(
        InCallLayout.keypadPitch * 2 == InCallLayout.controlPitch * 3 &&
            roomyKeypad.keyColumnGap == 68 && roomyKeypad.controlRowExtent == 310,
        "the outer keypad columns are not above the first and last control"
    )
    for height in stride(from: CGFloat(380), through: 900, by: 4) {
        let closed = InCallLayout(availableHeight: height, keypadOpen: false, isConnected: true)
        let open = InCallLayout(availableHeight: height, keypadOpen: true, isConnected: true)
        try expect(
            closed.controlDiameter == open.controlDiameter &&
                closed.paddingBottom == open.paddingBottom && closed.keySize == open.keySize,
            "opening the keypad moves or resizes the controls at height \(height)"
        )
        // 432 pt is what the smallest window leaves for the card.
        if height >= 432 {
            try expect(
                closed.cardHeight == min(680, height) && open.cardHeight == min(680, height),
                "the call card does not keep one height at \(height)"
            )
        }
        try expect(
            closed.showsWaveform && open.showsWaveform == (height >= 484) &&
                open.keySize >= 44 && closed.avatar >= 64,
            "the waveform or the sizes are wrong at height \(height)"
        )
    }
    // Until the call connects the card is small, whatever was asked of the keypad.
    let ringingCall = InCallLayout(availableHeight: 900, keypadOpen: true, isConnected: false)
    try expect(
        !ringingCall.isConnected && !ringingCall.keypadOpen && !ringingCall.showsWaveform &&
            !ringingCall.usesMiniHero && ringingCall.avatar == 100 &&
            ringingCall.cardWidth == 430 && ringingCall.cardHeight == 398 &&
            roomyCall.cardWidth == 560 && roomyCall.isConnected,
        "a call that is not connected yet does not get the small card"
    )
    for height in stride(from: CGFloat(380), through: 900, by: 4) {
        let ringing = InCallLayout(availableHeight: height, keypadOpen: false, isConnected: false)
        let connected = InCallLayout(availableHeight: height, keypadOpen: false, isConnected: true)
        try expect(
            ringing.cardHeight <= height && ringing.cardHeight < connected.cardHeight &&
                ringing.controlDiameter == connected.controlDiameter,
            "the small card does not fit, or the hang-up button resizes on answer, at \(height)"
        )
    }

    try expect(
        SMSVerificationCodeExtractor.extract(from: "【CellDock】您的验证码为 482913，5 分钟内有效。") == "482913",
        "Chinese verification code extraction"
    )
    try expect(
        SMSVerificationCodeExtractor.extract(from: "7315 是您的登录验证码，请勿告诉他人。") == "7315",
        "verification code before keyword"
    )
    try expect(
        SMSVerificationCodeExtractor.extract(from: "Your verification code is A7K9Q2. Do not share it.") == "A7K9Q2",
        "alphanumeric verification code extraction"
    )
    try expect(
        SMSVerificationCodeExtractor.extract(from: "订单号 482913 已发货，预计明天送达。") == nil,
        "ordinary order number classified as verification code"
    )
    try expect(
        SMSVerificationCodeExtractor.extract(from: "订单 123456 的验证码是 654321。") == "654321",
        "nearby order number took precedence over verification code"
    )
    let verificationReadDate = Date(timeIntervalSince1970: 1_000)
    let readVerificationMessage = SMSMessage(
        id: "verification-read",
        modemIndices: [],
        sender: "CellDock",
        body: "您的验证码为 482913。",
        timestamp: verificationReadDate,
        rawPDUs: [],
        isRead: true,
        readAt: verificationReadDate,
        firstSeenAt: verificationReadDate
    )
    try expect(
        VerificationMessageAutoDeletePolicy.deletionDate(
            for: readVerificationMessage,
            enabled: true
        ) == Date(timeIntervalSince1970: 2_800),
        "verification auto-delete deadline"
    )
    var unreadVerificationMessage = readVerificationMessage
    unreadVerificationMessage.isRead = false
    unreadVerificationMessage.readAt = nil
    try expect(
        VerificationMessageAutoDeletePolicy.deletionDate(
            for: unreadVerificationMessage,
            enabled: true
        ) == nil,
        "unread verification message scheduled for deletion"
    )
    let ordinaryReadMessage = SMSMessage(
        id: "ordinary-read",
        modemIndices: [],
        sender: "Shop",
        body: "订单号 482913 已发货。",
        timestamp: verificationReadDate,
        rawPDUs: [],
        isRead: true,
        readAt: verificationReadDate,
        firstSeenAt: verificationReadDate
    )
    try expect(
        VerificationMessageAutoDeletePolicy.deletionDate(
            for: ordinaryReadMessage,
            enabled: true
        ) == nil,
        "ordinary read message scheduled for verification deletion"
    )
    try expect(
        VerificationMessageAutoDeletePolicy.deletionDate(
            for: readVerificationMessage,
            enabled: false
        ) == nil,
        "disabled verification auto-delete policy scheduled a message"
    )
    var outgoingVerificationMessage = readVerificationMessage
    outgoingVerificationMessage.direction = .outgoing
    try expect(
        VerificationMessageAutoDeletePolicy.deletionDate(
            for: outgoingVerificationMessage,
            enabled: true
        ) == nil,
        "outgoing verification text was scheduled for automatic deletion"
    )
    var refreshedVerificationMessage = readVerificationMessage
    refreshedVerificationMessage.isRead = false
    refreshedVerificationMessage.readAt = nil
    let preservedReadState = SMSMessageMerger.merge(
        existing: [readVerificationMessage],
        incoming: [refreshedVerificationMessage]
    ).messages.first
    try expect(
        preservedReadState?.isRead == true && preservedReadState?.readAt == verificationReadDate,
        "message refresh erased verification read time"
    )

    let adbPayload = Data("host::CellDock\0".utf8)
    let adbHeader = ADBWire.encodeHeader(
        command: ADBWire.cnxn,
        argument0: 0x01000001,
        argument1: 4_096,
        payload: adbPayload
    )
    let adbMessage = try ADBWire.decodeHeader(adbHeader, payload: adbPayload)
    try expect(adbHeader.count == 24, "ADB header size")
    try expect(adbMessage.command == ADBWire.cnxn, "ADB CNXN command encoding")
    try expect(adbMessage.payload == adbPayload, "ADB payload round trip")
    let syncData = ADBWire.syncPacket(identifier: "DATA", payload: Data([1, 2, 3]))
    try expect(
        syncData == Data([0x44, 0x41, 0x54, 0x41, 3, 0, 0, 0, 1, 2, 3]),
        "ADB sync DATA frame"
    )
    let checkedCommand = ADBWire.checkedShellCommand("id", token: "ABC123")
    try expect(
        checkedCommand.hasPrefix("( id; );"),
        "checked shell commands isolate early exit in a subshell"
    )
    try expect(
        checkedCommand.contains("__CELLDOCK_STATUS_ABC123_"),
        "ADB checked shell marker"
    )
    let checkedResult = try ADBWire.parseCheckedShellOutput(
        "uid=0(root)\r\n__CELLDOCK_STATUS_ABC123_0__\r\n",
        token: "ABC123"
    )
    try expect(checkedResult.output == "uid=0(root)", "ADB checked shell output")
    try expect(checkedResult.status == 0, "ADB checked shell status")

    try expect(
        CallATParser.normalizedDialNumber("+86 (138) 0013-8000") == "+8613800138000",
        "formatted dial number normalization"
    )
    try expect(CallATParser.normalizedDialNumber("13800138000;ATH") == nil, "AT dial injection accepted")
    try expect(CallATParser.normalizedDialNumber("13800138000\r") == nil, "dial CR injection accepted")
    try expect(CallATParser.normalizedDialNumber("١٣٨٠٠١٣٨٠٠٠") == nil, "non-ASCII dial digits accepted")
    for tone in ["0", "9", "*", "#"] {
        try expect(CallATParser.normalizedDTMFTone(tone) == tone, "valid DTMF tone rejected: \(tone)")
        try expect(
            CallATParser.dtmfCommand(for: tone) == "AT+VTS=\"\(tone)\"",
            "DTMF command did not use the documented quoted syntax: \(tone)"
        )
    }
    for invalidTone in ["", "12", "A", "１", "1;ATH", "\r", "\n"] {
        try expect(
            CallATParser.normalizedDTMFTone(invalidTone) == nil &&
                CallATParser.dtmfCommand(for: invalidTone) == nil,
            "invalid DTMF tone accepted: \(invalidTone.debugDescription)"
        )
    }

    try expect(
        CallATParser.hangUpRetryCommand(attempt: 0) == "AT+CHUP" &&
            CallATParser.hangUpRetryCommand(attempt: 1) == "ATH" &&
            CallATParser.hangUpRetryCommand(attempt: 2) == "AT+CHUP",
        "a hang-up that ATH did not end must be retried with AT+CHUP, which +CVHU cannot disable"
    )
    try expect(
        CallEndReason.remoteHangup.localizedDescription(direction: .outgoing, wasConnected: false)
            == L10n.tr("未接通"),
        "an outgoing call that never connected was reported as hung up by the other party"
    )
    try expect(
        CallEndReason.remoteHangup.localizedDescription(direction: .outgoing, wasConnected: true)
            == CallEndReason.remoteHangup.localizedDescription &&
            CallEndReason.remoteHangup.localizedDescription(direction: .incoming, wasConnected: false)
            == CallEndReason.remoteHangup.localizedDescription &&
            CallEndReason.busy.localizedDescription(direction: .outgoing, wasConnected: false)
            == CallEndReason.busy.localizedDescription,
        "only an unconnected outgoing remote hang-up may be reworded"
    )
    try expect(
        CallEndReason.dialRefusedDescription(voiceServiceCaution: nil) == L10n.tr("未接通") &&
            CallEndReason.dialRefusedDescription(voiceServiceCaution: "") == L10n.tr("未接通"),
        "a dial the network refused was not reported as not connected"
    )
    try expect(
        CallEndReason.dialRefusedDescription(voiceServiceCaution: "caution")
            == "\(L10n.tr("未接通"))\ncaution",
        "a refused dial did not carry the known voice-service caution"
    )
    try expect(
        ModemBridgeErrorText.localized("AT command timed out before a terminal response")
            == L10n.tr("模块没有在规定时间内响应 AT 命令。") &&
            ModemBridgeErrorText.localized("QDC507/Quectel USB module is not connected") == L10n.tr("模块未连接"),
        "a bridge error that reaches the call screen was shown in the bridge's English"
    )
    try expect(
        ModemBridgeErrorText.localized("AT interface reported an invalid response length")
            == "AT interface reported an invalid response length",
        "a diagnostic bridge error was replaced instead of passed through"
    )
    var endedCall = CallSnapshot(phase: .idle, voiceOverUSBSupported: true)
    try expect(endedCall.lastEndDescription == nil, "an idle line with no ended call showed an end reason")
    endedCall.lastEndReason = .remoteHangup
    endedCall.lastCallDirection = .outgoing
    endedCall.lastCallWasConnected = false
    try expect(
        endedCall.lastEndDescription == L10n.tr("未接通"),
        "call snapshot did not describe an unconnected outgoing call"
    )
    endedCall.lastCallWasConnected = true
    try expect(
        endedCall.lastEndDescription == CallEndReason.remoteHangup.localizedDescription,
        "call snapshot hid a real remote hang-up"
    )

    // A generic release (NO CARRIER, or the call vanishing from CLCC) still
    // reads as the other side hanging up in the app; review of #23.
    var releasedCall = CallSnapshot(phase: .idle, voiceOverUSBSupported: true)
    try expect(
        releasedCall.recordEnd(.remoteHangup, evidence: .modemResult("NO CARRIER")) &&
            releasedCall.lastEndReason == .remoteHangup &&
            releasedCall.lastEndReason?.localizedDescription == L10n.tr("对方已挂断"),
        "an ordinary remote hang-up no longer shows that the other side hung up"
    )
    try expect(
        !releasedCall.recordEnd(.remoteHangup, evidence: CallEndEvidence(source: .callListEmpty)) &&
            releasedCall.lastEndEvidence?.code == "NO CARRIER",
        "an empty CLCC replaced the modem's own NO CARRIER"
    )
    var busyCall = CallSnapshot(phase: .idle, voiceOverUSBSupported: true)
    busyCall.recordEnd(.busy, evidence: .modemResult("BUSY"))
    try expect(
        !busyCall.recordEnd(.remoteHangup, evidence: .modemResult("NO CARRIER")) &&
            busyCall.lastEndReason == .busy,
        "a generic release overwrote an explicit BUSY"
    )
    var hungUpLocally = CallSnapshot(phase: .idle, voiceOverUSBSupported: true)
    hungUpLocally.recordEnd(.localHangup, evidence: CallEndEvidence(source: .localAction))
    try expect(
        !hungUpLocally.recordEnd(.remoteHangup, evidence: .modemResult("NO CARRIER")) &&
            hungUpLocally.lastEndReason == .localHangup,
        "a late NO CARRIER overwrote a local hang-up"
    )
    try expect(
        CallEndEvidence.modemResult("NO CARRIER").isGenericRelease &&
            CallEndEvidence(source: .callListEmpty).isGenericRelease &&
            !CallEndEvidence.modemResult("BUSY").isGenericRelease &&
            !CallEndEvidence(source: .localAction).isGenericRelease,
        "generic call releases were classified incorrectly"
    )

    // A missed incoming call released by the network keeps that reason in the
    // history and is still listed as missed.
    let releasedMissedCall = CallHistoryRecord(
        id: UUID(),
        direction: .incoming,
        number: "13800000000",
        startedAt: Date(timeIntervalSince1970: 1_000),
        connectedAt: nil,
        endedAt: Date(timeIntervalSince1970: 1_010),
        endReason: releasedCall.lastEndReason,
        recordingID: nil,
        missedCallAcknowledged: false
    )
    try expect(
        releasedMissedCall.isMissed && releasedMissedCall.endReason == .remoteHangup,
        "a missed call released by the other side lost its reason or its missed state"
    )

    let verificationSuiteName = "CellDockSelfTests.VoiceVerification.\(UUID().uuidString)"
    guard let verificationDefaults = UserDefaults(suiteName: verificationSuiteName) else {
        throw SelfTestFailure.failed("could not create an isolated defaults suite")
    }
    defer { verificationDefaults.removePersistentDomain(forName: verificationSuiteName) }
    let verificationStore = VoiceCapabilityVerificationStore(defaults: verificationDefaults)
    try expect(
        !verificationStore.isVerified(imei: "860000000000001", backend: .nativeQPCMV),
        "a module with no connected call was already verified"
    )
    verificationStore.markVerified(imei: " 860000000000001 ", backend: .nativeQPCMV)
    verificationStore.markVerified(imei: "860000000000001", backend: .nativeQPCMV)
    try expect(
        verificationStore.isVerified(imei: "860000000000001", backend: .nativeQPCMV),
        "a connected call did not verify the module's voice backend"
    )
    try expect(
        !verificationStore.isVerified(imei: "860000000000001", backend: .injectedQDC507) &&
            !verificationStore.isVerified(imei: "860000000000002", backend: .nativeQPCMV),
        "verification leaked to another backend or another module"
    )
    try expect(
        verificationDefaults.stringArray(forKey: VoiceCapabilityVerificationStore.defaultsKey)?.count == 1,
        "the same module was recorded twice"
    )
    verificationStore.markVerified(imei: nil, backend: .nativeQPCMV)
    verificationStore.markVerified(imei: "  ", backend: .nativeQPCMV)
    try expect(
        !verificationStore.isVerified(imei: nil, backend: .nativeQPCMV) &&
            verificationDefaults.stringArray(forKey: VoiceCapabilityVerificationStore.defaultsKey)?.count == 1,
        "a module without a readable IMEI was persisted as verified"
    )
    try expect(
        ModemVoiceCapability.supported(backend: .nativeQPCMV, verified: false).verifiedByCall
            == .supported(backend: .nativeQPCMV, verified: true) &&
            ModemVoiceCapability.probing.verifiedByCall == .probing &&
            ModemVoiceCapability.unsupported(reason: "x").verifiedByCall == .unsupported(reason: "x"),
        "only a supported backend can become verified by a call"
    )

    let trimmedATCommand = try ATConsoleCommandValidator.validate("  at+csq  ")
    try expect(trimmedATCommand == "at+csq", "AT console trimming")
    for invalidCommand in ["", "CSQ", "AT+CSQ\r\nATD10000;", "AT+中文"] {
        do {
            _ = try ATConsoleCommandValidator.validate(invalidCommand)
            throw SelfTestFailure.failed("AT console accepted invalid input: \(invalidCommand.debugDescription)")
        } catch is ATConsoleCommandError {
            // Expected.
        }
    }
    for managedCommand in ["ATD10000;", "ATA", "ATH", "AT+VTS=1"] {
        do {
            _ = try ATConsoleCommandValidator.validate(managedCommand)
            throw SelfTestFailure.failed("AT console accepted app-managed call command: \(managedCommand)")
        } catch ATConsoleCommandError.managedCallCommand {
            // Expected.
        }
    }
    do {
        _ = try ATConsoleCommandValidator.validate("AT+CMGS=23")
        throw SelfTestFailure.failed("AT console accepted prompt-based CMGS")
    } catch ATConsoleCommandError.interactivePrompt {
        // Expected.
    }
    let cmgsCapabilityQuery = try ATConsoleCommandValidator.validate("AT+CMGS=?")
    try expect(
        cmgsCapabilityQuery == "AT+CMGS=?",
        "AT console rejected non-interactive capability query"
    )

    try expect(
        ATResponseParser.parseSubscriberNumber("\r\n+CNUM: \"\",\"13800138000\",129\r\nOK\r\n") ==
            "13800138000",
        "CNUM national subscriber number"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber("+CNUM: \"Voice\",\"8613800138000\",145") ==
            "+8613800138000",
        "CNUM international subscriber number"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber("+CNUM: \"\",\"\",129\r\nOK") == nil,
        "empty CNUM response produced a number"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber(
            "+CNUM: \"Data\",\"106491234567\",129,,3\r\n" +
                "+CNUM: \"Voice\",\"13800138000\",129,,4\r\nOK"
        ) == "13800138000",
        "CNUM did not prefer the voice MSISDN over a packet-service number"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber(
            "+CNUM: \"Data\",\"106491234567\",129,,3\r\nOK"
        ) == nil,
        "packet-service CNUM was exposed as a voice phone number"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber(
            "+CNUM: \"Voice\",\"008613800138000\",145,,4\r\nOK"
        ) == "+8613800138000",
        "international CNUM with 00 prefix was not normalized"
    )
    try expect(
        ATResponseParser.parseSubscriberNumber(
            "+CNUM: \"\",\"89860312345678901234\",129\r\nOK"
        ) == nil,
        "ICCID-shaped CNUM payload was exposed as a phone number"
    )
    try expect(
        ATResponseParser.parseICCID("\r\n+QCCID: 89860312345678901234\r\nOK\r\n") ==
            "89860312345678901234",
        "Quectel ICCID parsing"
    )
    try expect(
        ATResponseParser.parseICCID("\r\n8986112233445566778\r\nOK\r\n") ==
            "8986112233445566778",
        "standard bare ICCID parsing"
    )
    try expect(
        ATResponseParser.parseIMSI("\r\n460001234567890\r\nOK\r\n") ==
            "460001234567890",
        "IMSI parsing"
    )

    var voiceConditioner = VoiceCaptureConditioner()
    let dcInput = [Float](repeating: 0.5, count: 48_000)
    let dcOutput = voiceConditioner.process(dcInput, sampleRate: 48_000)
    try expect(
        abs(dcOutput.suffix(1_000).reduce(0, +) / 1_000) < 0.001,
        "voice conditioner did not remove microphone DC"
    )
    voiceConditioner.reset()
    let highFrequency = (0 ..< 4_800).map { index in
        Float(sin(2 * Double.pi * 10_000 * Double(index) / 48_000))
    }
    let filteredHighFrequency = voiceConditioner.process(highFrequency, sampleRate: 48_000)
    let filteredPeak = filteredHighFrequency.suffix(2_400).map(abs).max() ?? 1
    try expect(filteredPeak < 0.2, "voice conditioner did not attenuate alias-prone audio")

    let singleSubmit = try SMSPDUEncoder.encode(
        destination: "+1234567890",
        body: "你好",
        concatenationReference: 0xAA
    )
    try expect(singleSubmit.count == 1, "short UCS-2 SMS was segmented")
    try expect(
        singleSubmit[0].pdu == "0001000A9121436587090008044F60597D",
        "short UCS-2 SMS-SUBMIT PDU"
    )
    try expect(singleSubmit[0].tpduLength == 16, "CMGS TPDU length included SMSC octet")
    try expect(SMSPDUEncoder.isValidDestination("+86 138-0013-8000"), "reply number validation")
    try expect(!SMSPDUEncoder.isValidDestination("China Telecom"), "alphanumeric sender reply validation")
    let oddDestinationSubmit = try SMSPDUEncoder.encode(
        destination: "10086",
        body: "A",
        concatenationReference: 0xAA
    )
    try expect(
        oddDestinationSubmit[0].pdu.contains("05810180F60008020041"),
        "odd-length destination semi-octet encoding"
    )
    let multipartSubmit = try SMSPDUEncoder.encode(
        destination: "10086",
        body: String(repeating: "你", count: 71),
        concatenationReference: 0xAA
    )
    try expect(multipartSubmit.count == 2, "long UCS-2 SMS segment count")
    try expect(
        multipartSubmit[0].pdu.contains("050003AA0201") &&
            multipartSubmit[1].pdu.contains("050003AA0202"),
        "multipart SMS UDH sequence"
    )
    try expect(
        multipartSubmit[0].sequence == 1 && multipartSubmit[1].sequence == 2,
        "multipart SMS sequence metadata"
    )
    let surrogateBoundary = try SMSPDUEncoder.encode(
        destination: "10086",
        body: String(repeating: "a", count: 66) + "😀" + String(repeating: "b", count: 4),
        concatenationReference: 0x55
    )
    try expect(surrogateBoundary.count == 2, "surrogate boundary SMS segment count")
    try expect(
        surrogateBoundary[1].pdu.contains("D83DDE00"),
        "multipart SMS split a UTF-16 surrogate pair"
    )
    do {
        _ = try SMSPDUEncoder.encode(
            destination: "10086;AT+CFUN=1",
            body: "blocked",
            concatenationReference: 0
        )
        throw SelfTestFailure.failed("SMS destination accepted AT injection")
    } catch is SMSPDUEncoderError {
        // Expected.
    }
    var readyCall = CallSnapshot(phase: .idle, voiceOverUSBSupported: true)
    try expect(readyCall.canDial, "clean idle call state cannot dial")
    readyCall.lastError = "last recoverable error"
    try expect(readyCall.canDial, "ordinary display error permanently blocked dialing")
    readyCall.mediaCleanupPending = true
    try expect(!readyCall.canDial, "confirmed media cleanup pending did not block a new call")
    var activeCall = CallSnapshot(phase: .active, voiceOverUSBSupported: true, audioActive: false)
    try expect(activeCall.canSendDTMF, "active call could not send network DTMF while audio was recovering")
    activeCall.mediaCleanupPending = true
    try expect(activeCall.canSendDTMF, "owned active media route incorrectly blocked DTMF")
    activeCall = CallSnapshot(phase: .alerting, voiceOverUSBSupported: true, audioActive: true)
    try expect(!activeCall.canSendDTMF, "DTMF was enabled before active CLCC")
    let outgoingCLCC = CallATParser.parseCLCC("+CLCC: 1,0,3,0,0,\"13800138000\",129")
    try expect(outgoingCLCC?.direction == .outgoing, "outgoing CLCC direction")
    try expect(outgoingCLCC?.status == .alerting, "outgoing CLCC status")
    try expect(outgoingCLCC?.number == "13800138000", "outgoing CLCC number")
    let incomingCLCC = CallATParser.parseCLCC("+CLCC: 2,1,4,0,0,\"10000\",129")
    try expect(incomingCLCC?.direction == .incoming, "incoming CLCC direction")
    try expect(incomingCLCC?.status == .incoming, "incoming CLCC status")
    try expect(
        AppNotificationRouter.route(
            actionIdentifier: AppNotificationIdentifier.answerCallAction,
            categoryIdentifier: AppNotificationIdentifier.incomingCallCategory,
            messageID: nil,
            callRecordID: nil,
            defaultActionIdentifier: "default",
            dismissActionIdentifier: "dismiss"
        ) == .answerCall,
        "incoming-call notification answer action"
    )
    try expect(
        AppNotificationRouter.route(
            actionIdentifier: AppNotificationIdentifier.rejectCallAction,
            categoryIdentifier: AppNotificationIdentifier.incomingCallCategory,
            messageID: nil,
            callRecordID: nil,
            defaultActionIdentifier: "default",
            dismissActionIdentifier: "dismiss"
        ) == .rejectCall,
        "incoming-call notification reject action"
    )
    try expect(
        AppNotificationRouter.route(
            actionIdentifier: "default",
            categoryIdentifier: AppNotificationIdentifier.messageCategory,
            messageID: "message-1",
            callRecordID: nil,
            defaultActionIdentifier: "default",
            dismissActionIdentifier: "dismiss"
        ) == .openMessage("message-1"),
        "message notification default action"
    )
    try expect(
        AppNotificationRouter.route(
            actionIdentifier: "default",
            categoryIdentifier: AppNotificationIdentifier.missedCallCategory,
            messageID: nil,
            callRecordID: "call-1",
            defaultActionIdentifier: "default",
            dismissActionIdentifier: "dismiss"
        ) == .openMissedCall("call-1"),
        "missed-call notification default action"
    )
    try expect(
        AppNotificationRouter.route(
            actionIdentifier: AppNotificationIdentifier.openCallWindowAction,
            categoryIdentifier: AppNotificationIdentifier.missedCallCategory,
            messageID: nil,
            callRecordID: "call-1",
            defaultActionIdentifier: "default",
            dismissActionIdentifier: "dismiss"
        ) == .openMissedCall("call-1"),
        "missed-call notification open action"
    )
    try expect(
        CallATParser.testResponseSupportsRawPCM("+QPCMV: (0,1),(0-2)\r\nOK\r\n"),
        "QPCMV option 0 capability"
    )
    try expect(
        CallATParser.testResponseSupportsRawPCM("+QPCMV: (0,1),(0,2)\r\nOK\r\n"),
        "QPCMV enumerated option 0 capability"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .baiwangInjectedVoice,
            supportsRawPCM: true,
            hasUSBLocation: true
        ) == .qdcModuleBridge,
        "Baiwang product identity must select the injected voice backend"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .quectelNativeVoice,
            supportsRawPCM: true,
            hasUSBLocation: true
        ) == .qpcmv,
        "Quectel with QPCMV capability did not select native raw PCM"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .quectelNativeVoice,
            supportsRawPCM: false,
            hasUSBLocation: true
        ) == .none,
        "Quectel without QPCMV capability selected a voice backend"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .baiwangInjectedVoice,
            supportsRawPCM: false,
            hasUSBLocation: true
        ) == .qdcModuleBridge,
        "Baiwang incorrectly depended on native QPCMV capability"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .unknown,
            supportsRawPCM: true,
            hasUSBLocation: true
        ) == .none,
        "unknown USB hardware was allowed to select a voice backend"
    )
    try expect(
        CallATParser.preferredMediaBackend(
            hardwareFamily: .quectelNativeVoice,
            supportsRawPCM: true,
            hasUSBLocation: false
        ) == .none,
        "voice backend was selected without a physical USB location"
    )
    var callFramer = CallURCStreamFramer()
    try expect(callFramer.consume("\r\n+CLI").isEmpty, "partial CLIP emitted")
    try expect(
        callFramer.consume("P: \"10000\",129\r\n") == [.callerID("10000")],
        "split CLIP framing"
    )
    try expect(
        callFramer.consume("+QPCMV: 0,0\r\n+QPCMV: 1\r\n") == [
            .pcmFlowReady(false),
            .pcmFlowReady(true),
        ],
        "QPCMV flow-control formats"
    )
    try expect(
        callFramer.consume("RING\r\nNO CARRIER\r\n") == [
            .ring, .ended(.remoteHangup, evidence: .modemResult("NO CARRIER"))
        ],
        "call terminal URCs"
    )

    let ucs2PDU = "00040A912143658709000862702110203023044F60597D"
    let ucs2 = try SMSPDUDecoder.decode(ucs2PDU)
    try expect(ucs2.sender == "+1234567890", "UCS2 sender")
    try expect(ucs2.body == "你好", "UCS2 body")
    try expect(ucs2.concatenation == nil, "unexpected UDH")

    let gsm7PDU = "00040A91214365870900006270211020302305E8329BFD06"
    let gsm7 = try SMSPDUDecoder.decode(gsm7PDU)
    try expect(gsm7.sender == "+1234567890", "GSM-7 sender")
    try expect(gsm7.body == "hello", "GSM-7 body")

    let alphaSenderPDU = "000407D0C2A0730900006270211020302305E8329BFD06"
    let alphaSender = try SMSPDUDecoder.decode(alphaSenderPDU)
    try expect(alphaSender.sender == "BANK", "alphanumeric sender")
    try expect(alphaSender.body == "hello", "alphanumeric sender body alignment")

    let udhPDU = "00400A9121436587090000627021102030230C050003CC0201D06536FB0D"
    let udh = try SMSPDUDecoder.decode(udhPDU)
    try expect(udh.body == "hello", "GSM-7 UDH fill bits")
    try expect(udh.concatenation?.reference == 204, "8-bit concat reference")
    try expect(udh.concatenation?.referenceBits == 8, "8-bit concat width")
    try expect(udh.concatenation?.total == 2 && udh.concatenation?.sequence == 1, "concat sequence")

    try expectDecodeFailure(
        "00040A91214365870900006270211020302305E832",
        "truncated GSM-7 user data was accepted"
    )
    try expectDecodeFailure(
        "00040A912143658709000862702110203023044F60",
        "truncated UCS2 user data was accepted"
    )
    let paddedUCS2 = try SMSPDUDecoder.decode(
        "00040A912143658709000862702110203023044F60597D574F"
    )
    try expect(paddedUCS2.body == "你好", "TP-UDL did not trim extra UCS2 bytes")
    let invalidDate = try SMSPDUDecoder.decode(
        "00040A912143658709000862201310203023044F60597D"
    )
    try expect(invalidDate.timestamp == nil, "invalid SCTS date was normalized instead of rejected")
    let invalidTimezone = try SMSPDUDecoder.decode(
        "00040A9121436587090008627021102030FF044F60597D"
    )
    try expect(invalidTimezone.timestamp == nil, "invalid SCTS timezone was accepted")

    let response = "+CMGL: 7,0,,22\r\n\(ucs2PDU)FFFF\r\nOK\r\n"
    let entries = ATResponseParser.parseCMGL(response)
    try expect(entries.count == 1, "CMGL entry count")
    try expect(entries[0].index == 7, "CMGL index")
    try expect(entries[0].status == 0, "CMGL status")
    try expect(entries[0].rawPDU == ucs2PDU, "CMGL length trimming")

    let shortCMGL = ATResponseParser.parseCMGL(
        "+CMGL: 7,0,,30\r\n\(ucs2PDU)\r\nOK\r\n"
    )
    try expect(shortCMGL.isEmpty, "CMGL accepted data shorter than declared TPDU length")
    let textStatus = ATResponseParser.parseCMGL(
        "+CMGL: 8,\"REC UNREAD\",,22\r\n\(ucs2PDU)\r\nOK\r\n"
    )
    try expect(textStatus.first?.status == 0, "quoted CMGL status")
    let missingLength = ATResponseParser.parseCMGL(
        "+CMGL: 9,0\r\n\(ucs2PDU)\r\nOK\r\n"
    )
    try expect(missingLength.isEmpty, "CMGL header without TPDU length was accepted")
    try expect(
        ATResponseParser.parseCMGR("+CMGR: 0,,22\r\n\(ucs2PDU)\r\nOK\r\n") == ucs2PDU,
        "CMGR PDU"
    )
    let cmti = ATResponseParser.parseCMTI("\r\n+CMTI: \"SM\",17\r\n")
    try expect(cmti.count == 1 && cmti[0].storage == "SM" && cmti[0].index == 17, "CMTI")
    try expect(
        ATResponseParser.parseDirectCMT("+CMT: ,22\r\n\(ucs2PDU)\r\n").first == ucs2PDU,
        "direct CMT PDU"
    )
    try expect(
        ATResponseParser.parseCPMSStorage("+CPMS: \"ME\",1,255,\"ME\",1,255\r\nOK") == "ME",
        "CPMS storage"
    )
    let namedUsage = ATResponseParser.parseCPMSMem1Usage(
        "+CPMS: \"ME\",23,23,\"ME\",23,23,\"ME\",23,23\r\nOK"
    )
    try expect(
        namedUsage?.storage == "ME" && namedUsage?.used == 23 && namedUsage?.total == 23,
        "named CPMS ME usage"
    )
    let numericUsage = ATResponseParser.parseCPMSMem1Usage("+CPMS: 0,23,0,23,0,23\r\nOK")
    try expect(
        numericUsage?.storage == nil && numericUsage?.used == 0 && numericUsage?.total == 23,
        "numeric CPMS usage"
    )
    try expect(MEStorageAutoClearPolicy.defaultEnabled, "ME auto-clear defaults on")
    let meReference = ModemPDUReference(
        storedPDU: ModemStoredPDU(
            index: 3,
            status: 1,
            declaredLength: nil,
            rawPDU: "00",
            storage: "ME"
        )
    )
    let smReference = ModemPDUReference(
        storedPDU: ModemStoredPDU(
            index: 4,
            status: 1,
            declaredLength: nil,
            rawPDU: "00",
            storage: "SM"
        )
    )
    let mtReference = ModemPDUReference(
        storedPDU: ModemStoredPDU(
            index: 5,
            status: 1,
            declaredLength: nil,
            rawPDU: "00",
            storage: "mt"
        )
    )
    try expect(meReference != nil && smReference != nil && mtReference != nil, "ME auto-clear test references")
    try expect(
        MEStorageAutoClearPolicy.referencesToRelease(
            from: [meReference!, smReference!, mtReference!],
            enabled: false
        ).isEmpty,
        "ME auto-clear disabled keeps modem copies"
    )
    try expect(
        MEStorageAutoClearPolicy.referencesToRelease(
            from: [meReference!, smReference!, mtReference!],
            enabled: true
        ).map(\.storage) == ["ME", "MT"],
        "ME auto-clear releases ME and MT copies only"
    )
    try expect(
        ModemMessageStorageCapabilities.readableStorages(
            from: "+CPMS: (\"SM\",\"ME\",\"MT\"),(\"SM\"),(\"SM\",\"ME\")\r\nOK"
        ) == ["SM", "ME", "MT"],
        "CPMS readable storage capabilities"
    )

    var framer = ModemURCStreamFramer()
    try expect(framer.consume("\r\n+CM").messageLocations.isEmpty, "partial CMTI prefix emitted")
    let splitCMTI = framer.consume("TI: \"SM\",17\r\n")
    try expect(
        splitCMTI.messageLocations == [ModemMessageLocation(storage: "SM", index: 17)],
        "split CMTI framing"
    )

    let directPrefix = "+CMT: ,22\r\n\(ucs2PDU)\r\n+CMT: ,22\r\n"
    let firstAndPartialSecond = framer.consume(directPrefix + String(ucs2PDU.prefix(12)))
    try expect(firstAndPartialSecond.directPDUs == [ucs2PDU], "complete CMT before partial CMT was lost")
    let secondCMT = framer.consume(String(ucs2PDU.dropFirst(12)) + "\r\n")
    try expect(secondCMT.directPDUs == [ucs2PDU], "partial second CMT was not retained")

    try expect(
        framer.consume("+CMT: ,22\r\nOK\r\n+CSQ: 20,99\r\n").directPDUs.isEmpty,
        "interleaved command response emitted a direct CMT"
    )
    try expect(
        framer.consume("\(ucs2PDU)\r\n").directPDUs == [ucs2PDU],
        "interleaved command response discarded a pending direct CMT"
    )

    let commandTail = framer.consume("\r\nOK\r\n+CMTI: \"ME\",")
    try expect(commandTail.messageLocations.isEmpty, "partial command-tail CMTI emitted")
    try expect(
        framer.consume("9\r\n").messageLocations == [ModemMessageLocation(storage: "ME", index: 9)],
        "command-tail CMTI was not retained"
    )

    let udhPart2PDU = udhPDU.replacingOccurrences(of: "050003CC0201", with: "050003CC0202")
    var bufferedAssembler = BufferedSMSAssembler()
    let bufferedPart1 = bufferedAssembler.ingest([
        ModemStoredPDU(
            index: -1,
            status: 0,
            declaredLength: nil,
            rawPDU: udhPDU,
            storage: nil
        )
    ])
    try expect(bufferedPart1.isEmpty, "incomplete direct multipart SMS was emitted")
    let bufferedComplete = bufferedAssembler.ingest([
        ModemStoredPDU(
            index: -1,
            status: 0,
            declaredLength: nil,
            rawPDU: udhPart2PDU,
            storage: nil
        )
    ])
    try expect(bufferedComplete.count == 1, "multipart SMS did not assemble across URC batches")
    try expect(bufferedComplete.first?.body == "hellohello", "cross-batch multipart SMS body")

    var crossStorageAssembler = BufferedSMSAssembler()
    try expect(
        crossStorageAssembler.ingest([
            ModemStoredPDU(index: 1, status: 0, declaredLength: nil, rawPDU: udhPDU, storage: "SM")
        ]).isEmpty,
        "cross-storage multipart emitted before completion"
    )
    let crossStorageComplete = crossStorageAssembler.ingest([
        ModemStoredPDU(index: 2, status: 0, declaredLength: nil, rawPDU: udhPart2PDU, storage: "ME")
    ])
    try expect(crossStorageComplete.count == 1, "cross-storage multipart did not assemble")
    try expect(
        Set(crossStorageComplete[0].effectiveModemReferences.map(\.storage)) == Set(["SM", "ME"]),
        "cross-storage multipart references were lost"
    )

    var duplicateAssembler = BufferedSMSAssembler()
    let duplicateComplete = duplicateAssembler.ingest([
        ModemStoredPDU(index: 1, status: 0, declaredLength: nil, rawPDU: udhPDU, storage: "SM"),
        ModemStoredPDU(index: 3, status: 0, declaredLength: nil, rawPDU: udhPDU, storage: "SM"),
        ModemStoredPDU(index: 2, status: 0, declaredLength: nil, rawPDU: udhPart2PDU, storage: "SM")
    ])
    try expect(
        duplicateComplete.first?.effectiveModemReferences.count == 3,
        "duplicate physical multipart reference was overwritten"
    )

    let deletionOrder = SMSDeletionPlanner.orderedTargets(
        from: duplicateComplete.first?.effectiveModemReferences ?? []
    )
    try expect(
        deletionOrder.map(\.index) == [3, 2, 1],
        "multipart deletion did not order storage indexes from highest to lowest"
    )
    try expect(
        SMSDeletionPlanner.orderedTargets(from: deletionOrder + deletionOrder).count == 3,
        "multipart deletion did not remove duplicate physical references"
    )
    try expect(
        SMSDeletionPlanner.isBareEmptyCMGR(["AT+CMGR=3", "OK"], index: 3),
        "QDC507 bare-OK empty CMGR response was not recognized"
    )
    try expect(
        !SMSDeletionPlanner.isBareEmptyCMGR(["+CMGR: 1,,23", "00AA", "OK"], index: 3),
        "CMGR response containing a PDU was misclassified as empty"
    )

    var expiringAssembler = BufferedSMSAssembler()
    let firstReceipt = Date(timeIntervalSince1970: 1_000)
    _ = expiringAssembler.ingest([
        ModemStoredPDU(index: 8, status: 0, declaredLength: nil, rawPDU: udhPDU, storage: "SM")
    ], now: firstReceipt)
    let afterRetention = firstReceipt.addingTimeInterval(25 * 60 * 60)
    _ = expiringAssembler.ingest([
        ModemStoredPDU(index: 8, status: 0, declaredLength: nil, rawPDU: udhPDU, storage: "SM")
    ], now: afterRetention)
    try expect(
        expiringAssembler.ingest([
            ModemStoredPDU(index: 9, status: 0, declaredLength: nil, rawPDU: udhPart2PDU, storage: "SM")
        ], now: afterRetention).isEmpty,
        "expired fragment was revived by a periodic CMGL poll"
    )

    let threePart1 = udhPDU.replacingOccurrences(of: "050003CC0201", with: "050003CC0301")
    let threePart2 = udhPDU.replacingOccurrences(of: "050003CC0201", with: "050003CC0302")
    let threePart3 = udhPDU.replacingOccurrences(of: "050003CC0201", with: "050003CC0303")
    var rollingExpiryAssembler = BufferedSMSAssembler()
    _ = rollingExpiryAssembler.ingest([
        ModemStoredPDU(index: 20, status: 0, declaredLength: nil, rawPDU: threePart1, storage: "SM")
    ], now: firstReceipt)
    _ = rollingExpiryAssembler.ingest([
        ModemStoredPDU(index: 21, status: 0, declaredLength: nil, rawPDU: threePart2, storage: "SM")
    ], now: firstReceipt.addingTimeInterval(23 * 60 * 60))
    try expect(
        rollingExpiryAssembler.ingest([
            ModemStoredPDU(index: 22, status: 0, declaredLength: nil, rawPDU: threePart3, storage: "SM")
        ], now: afterRetention).isEmpty,
        "a newer fragment kept an expired older fragment alive"
    )

    let duplicateSingles = SMSPDUDecoder.assemble([
        ModemStoredPDU(index: 11, status: 0, declaredLength: nil, rawPDU: ucs2PDU, storage: "SM"),
        ModemStoredPDU(index: 12, status: 0, declaredLength: nil, rawPDU: ucs2PDU, storage: "SM")
    ])
    let mergedDuplicateSingles = SMSMessageMerger.merge(existing: [], incoming: duplicateSingles)
    try expect(mergedDuplicateSingles.messages.count == 1, "duplicate physical single SMS was shown twice")
    try expect(
        mergedDuplicateSingles.messages[0].effectiveModemReferences.count == 2,
        "duplicate physical single SMS reference was lost"
    )

    let storedMessage = SMSMessage(
        id: "stored",
        modemIndices: [7],
        modemStorage: "SM",
        sender: "+123",
        body: "kept",
        timestamp: Date(timeIntervalSince1970: 100),
        rawPDUs: [ucs2PDU],
        isRead: false,
        firstSeenAt: Date(timeIntervalSince1970: 100)
    )
    var deletionConfirmation = SMSDeletionConfirmationState()
    deletionConfirmation.request(storedMessage)
    try expect(
        deletionConfirmation.pendingMessageID == storedMessage.id,
        "delete request lost message identity"
    )
    var refreshedStoredMessage = storedMessage
    refreshedStoredMessage.replaceModemReferences(with: [
        ModemPDUReference(
            storedPDU: ModemStoredPDU(
                index: 19,
                status: 1,
                declaredLength: nil,
                rawPDU: ucs2PDU,
                storage: "MT"
            )
        )!,
    ])
    try expect(
        deletionConfirmation.resolve(in: [refreshedStoredMessage])?
            .effectiveModemReferences.first?.index == 19,
        "delete confirmation retained a stale message snapshot"
    )
    deletionConfirmation.cancel()
    try expect(!deletionConfirmation.isPresented, "delete cancel left confirmation presented")
    try expect(
        deletionConfirmation.takeConfirmedMessageID(id: storedMessage.id) == nil,
        "delete cancel still returned an identity"
    )
    deletionConfirmation.request(storedMessage)
    try expect(
        deletionConfirmation.takeConfirmedMessageID(id: storedMessage.id) == storedMessage.id,
        "delete confirm did not return the requested identity"
    )
    try expect(
        deletionConfirmation.takeConfirmedMessageID(id: storedMessage.id) == nil,
        "delete confirmation could be submitted twice"
    )
    deletionConfirmation.request(storedMessage)
    deletionConfirmation.reconcile(with: [])
    try expect(
        !deletionConfirmation.isPresented,
        "delete confirmation survived removal of its message"
    )
    let unrelatedMessage = SMSMessage(
        id: "new",
        modemIndices: [3],
        modemStorage: "ME",
        sender: "+456",
        body: "new",
        timestamp: Date(timeIntervalSince1970: 200),
        rawPDUs: [gsm7PDU],
        isRead: false,
        firstSeenAt: Date(timeIntervalSince1970: 200)
    )
    let merged = SMSMessageMerger.merge(existing: [storedMessage], incoming: [unrelatedMessage])
    try expect(
        merged.messages.first(where: { $0.id == "stored" })?.modemIndices == [7],
        "incremental merge erased another storage's modem reference"
    )
    let emptyReferenceRefresh = SMSMessage(
        id: "stored",
        modemIndices: [],
        modemStorage: nil,
        sender: storedMessage.sender,
        body: storedMessage.body,
        timestamp: storedMessage.timestamp,
        rawPDUs: storedMessage.rawPDUs,
        isRead: true,
        firstSeenAt: Date(timeIntervalSince1970: 300)
    )
    let refreshed = SMSMessageMerger.merge(existing: [storedMessage], incoming: [emptyReferenceRefresh])
    try expect(refreshed.messages.first?.modemIndices == [7], "empty incremental reference erased stored index")
    try expect(refreshed.messages.first?.modemStorage == "SM", "empty incremental reference erased storage")

    let legacyMessageJSON = """
    {
      "id": "legacy",
      "modemIndices": [7],
      "modemStorage": "SM",
      "sender": "+123",
      "body": "legacy",
      "timestamp": 0,
      "rawPDUs": ["\(ucs2PDU)"],
      "isRead": false,
      "firstSeenAt": 0
    }
    """
    let legacyMessage = try JSONDecoder().decode(
        SMSMessage.self,
        from: Data(legacyMessageJSON.utf8)
    )
    try expect(legacyMessage.modemReferences == nil, "legacy JSON synthesized missing references")
    try expect(legacyMessage.readAt == nil, "legacy JSON synthesized a read timestamp")
    try expect(legacyMessage.direction == nil, "legacy JSON synthesized a message direction")
    try expect(legacyMessage.deliveryState == nil, "legacy JSON synthesized a delivery state")
    try expect(legacyMessage.effectiveModemReferences.count == 1, "legacy JSON reference fallback")
    try expect(legacyMessage.simSlot == nil, "legacy JSON synthesized a SIM slot")

    // A message kept in module storage survives a SIM slot switch and must
    // keep the slot recorded when it was first seen, including nil.
    var slotOneMessage = storedMessage
    slotOneMessage.simSlot = 1
    var reseenOnSlotTwo = storedMessage
    reseenOnSlotTwo.simSlot = 2
    let slotMerge = SMSMessageMerger.merge(existing: [slotOneMessage], incoming: [reseenOnSlotTwo])
    try expect(
        slotMerge.messages.first(where: { $0.id == storedMessage.id })?.simSlot == 1,
        "merge relabelled a known message with the new SIM slot"
    )
    var untaggedMessage = storedMessage
    untaggedMessage.simSlot = nil
    let untaggedMerge = SMSMessageMerger.merge(existing: [untaggedMessage], incoming: [reseenOnSlotTwo])
    try expect(
        untaggedMerge.messages.first(where: { $0.id == storedMessage.id })?.simSlot == nil,
        "merge assigned a SIM slot to a message first seen without one"
    )
    var newOnSlotTwo = unrelatedMessage
    newOnSlotTwo.simSlot = 2
    let newSlotMerge = SMSMessageMerger.merge(existing: [slotOneMessage], incoming: [newOnSlotTwo])
    try expect(
        newSlotMerge.messages.first(where: { $0.id == unrelatedMessage.id })?.simSlot == 2,
        "merge dropped the SIM slot of a newly discovered message"
    )

    var storageSync = MessageStorageSyncTracker()
    try expect(storageSync.markSuccessfulPoll(of: "SM"), "first SM poll was not initial")
    try expect(!storageSync.markSuccessfulPoll(of: "sm"), "second SM poll was treated as initial")
    try expect(storageSync.markSuccessfulPoll(of: "ME"), "first delayed ME poll was not initial")
    storageSync.reset()
    try expect(storageSync.markSuccessfulPoll(of: "SM"), "storage sync reset did not restore initial state")

    let qcsq = ATResponseParser.parseQCSQ("\r\n+QCSQ: \"LTE\",-65,-96,140,-11\r\nOK\r\n")
    try expect(qcsq?.dbm == -96, "QCSQ RSRP")
    try expect(qcsq?.technology == "LTE", "QCSQ RAT")
    try expect(
        ModemHardwareFamily.classify(vendorName: " Quectel ", productName: "EG25-G") ==
            .quectelNativeVoice,
        "Quectel USB vendor string was not classified as native voice"
    )
    try expect(
        ModemHardwareFamily.classify(vendorName: "Quectel", productName: "Baiwang") ==
            .baiwangInjectedVoice,
        "Baiwang product string did not take priority over a Quectel vendor string"
    )
    try expect(
        ModemHardwareFamily.classify(vendorName: "BAIWANG", productName: "EG25G_QDC507") ==
            .baiwangInjectedVoice,
        "Baiwang EG25G_QDC507 did not select injected voice"
    )
    try expect(
        ModemHardwareFamily.classify(vendorName: "BAIWANG", productName: "unknown") == .unknown,
        "Baiwang vendor alone should not select injected voice"
    )
    try expect(
        ModemHardwareFamily.classify(vendorName: nil, productName: "EG25G_QDC507") == .unknown,
        "EG25G_QDC507 alone should not select injected voice"
    )
    try expect(
        ModemHardwareFamily.classify(vendorName: nil, productName: "unknown") == .unknown,
        "unknown USB strings were classified as a supported hardware family"
    )
    try expect(
        ATResponseParser.parseServiceCenter("+CSCA: \"+8613344181200\",145\r\nOK") == "+8613344181200",
        "CSCA response was not parsed"
    )
    try expect(
        SMSServiceCenterAdvisor.recommendation(imsi: "460110123456789", serviceCenter: "+8613344181200")?
            .recommended == "+316540942001",
        "China Telecom CDMA-era SMSC was not flagged"
    )
    try expect(
        SMSServiceCenterAdvisor.recommendation(imsi: "460030123456789", serviceCenter: "8613334262200")?
            .recommended == "+316540942000",
        "SMSC without + was not normalised"
    )
    try expect(
        SMSServiceCenterAdvisor.recommendation(imsi: "460110123456789", serviceCenter: "+316540942001") == nil,
        "a working SMSC was flagged"
    )
    try expect(
        SMSServiceCenterAdvisor.recommendation(imsi: "460010123456789", serviceCenter: "+8613344181200") == nil,
        "a non-China-Telecom SIM was flagged"
    )
    try expect(
        SMSServiceCenterAdvisor.writeCommand(for: "+316540942001") == "AT+CSCA=\"+316540942001\",145",
        "CSCA write command is wrong"
    )
    try expect(ModemSnapshot().initialSetupState == .insertModule, "setup did not request module")
    let djiUSBConfiguration = ATResponseParser.parseUSBConfiguration(
        "+QCFG: \"usbcfg\",0x2CA3,0x4006,1,1,1,1,1,0,0\r\nOK"
    )
    try expect(djiUSBConfiguration?.isSafeDJISource == true, "recorded DJI USBCFG parsing")
    try expect(djiUSBConfiguration?.audioEnabled == false, "DJI source audio flag")
    let transitionalUSBConfiguration = ATResponseParser.parseUSBConfiguration(
        "+QCFG: \"usbcfg\",0x2C7C,0x125,1,1,1,1,1,0,1\r\nOK"
    )
    try expect(
        transitionalUSBConfiguration?.isSafeIdentityConversionSource == true,
        "CellDock ADB-disabled transition tuple was not accepted as a safe conversion source"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2CA3:4006",
            usbNetMode: 1,
            usbConfiguration: transitionalUSBConfiguration
        ).initialSetupState == .needsIdentityConversion,
        "physical DJI identity with the exact transition tuple could not resume conversion"
    )
    let maVoUSBConfiguration = ATResponseParser.parseUSBConfiguration(
        "+QCFG: \"usbcfg\",0x2C7C,0x125,1,1,1,1,1,1,1\r\nOK"
    )
    try expect(maVoUSBConfiguration?.isCellDockTarget == true, "CellDock target USBCFG parsing")
    try expect(maVoUSBConfiguration?.adbEnabled == true, "CellDock target ADB flag")
    try expect(
        ModemUSBConfiguration.maVoTarget.usbcfgWriteCommand ==
            "AT+QCFG=\"USBCFG\",0x2C7C,0x0125,1,1,1,1,1,1,1",
        "CellDock target USBCFG write command"
    )
    let nativeQuectelUSBConfiguration = ATResponseParser.parseUSBConfiguration(
        "+QCFG: \"usbcfg\",0x2C7C,0x125,1,1,1,1,1,0,1\r\nOK"
    )
    try expect(
        nativeQuectelUSBConfiguration?.supportsNativeQuectelRuntime == true &&
            nativeQuectelUSBConfiguration?.adbEnabled == false &&
            nativeQuectelUSBConfiguration?.audioEnabled == true,
        "native Quectel USBCFG with only ADB disabled was not accepted for runtime use"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            hardwareFamily: .quectelNativeVoice,
            usbNetMode: 0,
            usbConfiguration: nativeQuectelUSBConfiguration
        ).initialSetupState == .needsECM,
        "native Quectel source configuration did not request initialization"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            hardwareFamily: .quectelNativeVoice,
            usbNetMode: 1,
            usbConfiguration: nativeQuectelUSBConfiguration
        ).initialSetupState == .ready,
        "native Quectel with usbnet=1 incorrectly required ADB/KO initialization"
    )
    let nativeQuectelWithoutAudio = ModemUSBConfiguration(
        vendorID: 0x2C7C,
        productID: 0x0125,
        diagnosticEnabled: true,
        nmeaEnabled: true,
        atPortEnabled: true,
        modemEnabled: true,
        networkEnabled: true,
        adbEnabled: false,
        audioEnabled: false
    )
    try expect(
        !nativeQuectelWithoutAudio.supportsNativeQuectelRuntime,
        "disabling audio was incorrectly treated like the native Quectel ADB exception"
    )
    let nativeQuectelWithoutNetwork = ModemUSBConfiguration(
        vendorID: 0x2C7C,
        productID: 0x0125,
        diagnosticEnabled: true,
        nmeaEnabled: true,
        atPortEnabled: true,
        modemEnabled: true,
        networkEnabled: false,
        adbEnabled: false,
        audioEnabled: true
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            hardwareFamily: .quectelNativeVoice,
            usbNetMode: 1,
            usbConfiguration: nativeQuectelWithoutNetwork
        ).operationalState == .configurationRequired,
        "native Quectel without a USB network function was incorrectly marked ready"
    )
    try expect(
        ATResponseParser.parseQADBKeyChallenge("\r\n+QADBKEY: 10827907\r\n\r\nOK\r\n") == "10827907",
        "QADBKEY challenge parsing"
    )
    try expect(
        ATResponseParser.parseQADBKeyChallenge("+QADBKEY: 1082790X\r\nOK") == nil,
        "QADBKEY parser accepted a malformed challenge"
    )
    let qadbKeyVectors = [
        "42790187": "cQfD.paNjDkltja",
        "17115309": "uWwxCQMVOz9IcTW",
        "33000465": "dhbXHZ/9doGNS4T"
    ]
    for (challenge, expected) in qadbKeyVectors {
        try expect(
            QADBKeyDeriver.response(for: challenge) == expected,
            "QADBKEY MD5-crypt vector \(challenge)"
        )
    }
    try expect(QADBKeyDeriver.response(for: "1234") == nil, "short QADBKEY challenge was accepted")
    try expect(ATResponseParser.parseSIMState("+CPIN: READY\r\nOK") == .ready, "SIM ready parsing")
    try expect(ATResponseParser.parseSIMState("+CPIN: SIM PIN\r\nOK") == .pinRequired, "SIM PIN parsing")
    try expect(ATResponseParser.parseSIMState("+CPIN: SIM PUK\r\nOK") == .pukRequired, "SIM PUK parsing")
    try expect(ATResponseParser.parseSIMState("+CME ERROR: 10") == .absent, "numeric SIM absent parsing")
    try expect(
        ATResponseParser.parseSIMState("+CME ERROR: SIM not inserted") == .absent,
        "text SIM absent parsing"
    )
    try expect(ATResponseParser.parseSIMState("ERROR") == nil, "generic SIM error was classified as a card state")
    try expect(
        ATResponseParser.parseRegistrationState("+CEREG: 2,1,\"1234\",\"5678\",7\r\nOK") == .registered,
        "CEREG registered parsing"
    )
    try expect(
        ATResponseParser.parseRegistrationState("+CEREG: 5\r\nOK") == .roaming,
        "CEREG roaming short-form parsing"
    )
    try expect(
        ATResponseParser.parseRegistrationState("+CEREG: 2,3\r\nOK") == .denied,
        "CEREG denied parsing"
    )
    try expect(
        ATResponseParser.parseRegistrationState("+CREG: 2,5\r\nOK", prefix: "+CREG") == .roaming,
        "CREG roaming parsing"
    )
    try expect(ModemSnapshot().operationalState == .absent, "empty modem was not absent")
    try expect(
        ModemSnapshot(state: .connecting).operationalState == .enumerating,
        "connecting modem without USB identity was not enumerating"
    )
    try expect(
        ModemSnapshot(state: .connecting, usbIdentity: "2C7C:0125").operationalState == .initializing,
        "connecting modem with USB identity was not initializing"
    )
    try expect(
        ModemSnapshot(
            state: .connecting,
            lifecyclePhase: .restarting,
            usbIdentity: "2C7C:0125"
        ).operationalState == .restarting,
        "planned restart did not override the low-level connection state"
    )
    try expect(
        ModemSnapshot(
            state: .connecting,
            lifecyclePhase: .reconnecting,
            usbIdentity: "2C7C:0125"
        ).operationalState == .reconnecting,
        "planned reconnect did not override the low-level connection state"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            usbNetMode: 0,
            usbConfiguration: .maVoTarget
        ).initialSetupState == .needsECM,
        "QDC507 usbnet=0 was not classified as needing initialization"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            usbNetMode: 1,
            usbConfiguration: .maVoTarget
        ).initialSetupState == .ready,
        "QDC507 usbnet=1 was not classified as ready"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0125",
            usbNetMode: 1,
            usbConfiguration: .maVoTargetWithoutADB
        ).operationalState == .configurationRequired,
        "ADB-disabled target identity was incorrectly marked ready"
    )
    let registeredModem = ModemSnapshot(
        state: .connected,
        usbIdentity: "2C7C:0125",
        simState: .ready,
        registrationState: .registered,
        usbNetMode: 1,
        usbConfiguration: .maVoTarget
    )
    var likelyDataOnlyModem = registeredModem
    likelyDataOnlyModem.voiceRegistrationState = .notRegistered
    likelyDataOnlyModem.volteSessionAvailable = false
    try expect(
        likelyDataOnlyModem.voiceServiceAvailability == .likelyDataOnly,
        "packet-only registration was not classified as likely data-only"
    )
    likelyDataOnlyModem.voiceRegistrationState = .roaming
    try expect(
        likelyDataOnlyModem.voiceServiceAvailability == .likelyDataOnly,
        "CREG roaming incorrectly proved that a data-registered SIM supports voice"
    )
    var volteModem = likelyDataOnlyModem
    volteModem.volteSessionAvailable = true
    try expect(
        volteModem.voiceServiceAvailability == .available,
        "available VoLTE session was not classified as voice-capable"
    )
    try expect(registeredModem.dialBlockedBySIMText == nil, "a ready SIM was reported as blocking dialing")
    for blockedState in [SIMState.absent, .pinRequired, .pukRequired, .queryFailed, .initializing, .unavailable] {
        var blockedModem = registeredModem
        blockedModem.simState = blockedState
        try expect(
            blockedModem.dialBlockedBySIMText?.isEmpty == false,
            "a SIM that cannot place calls gave the dialer no reason: \(blockedState)"
        )
    }
    var numberlessUnknownModem = registeredModem
    numberlessUnknownModem.simPhoneNumber = nil
    try expect(
        numberlessUnknownModem.voiceServiceAvailability == .unknown,
        "missing phone number incorrectly proved that the SIM was data-only"
    )
    // What an RM520N-GL on a VoLTE carrier configuration reports while idle:
    // IMS left to the MBN, VoLTE_cap 0, the IMS bearer up, CS denied.
    var carrierIMSModem = registeredModem
    carrierIMSModem.voiceRegistrationState = .denied
    carrierIMSModem.imsMode = 0
    carrierIMSModem.volteSessionAvailable = false
    carrierIMSModem.imsBearerActive = true
    try expect(
        carrierIMSModem.voiceServiceAvailability == .volteNotReady,
        "a running IMS bearer without VoLTE readiness was blamed on the SIM"
    )
    try expect(
        carrierIMSModem.voiceServiceCautionText == L10n.tr("模组未报告 VoLTE 就绪，通话可能无法接通。"),
        "the dialer did not caution about an unready VoLTE session"
    )
    try expect(
        carrierIMSModem.incomingCallsForcedOn == false && !carrierIMSModem.incomingCallsEffective,
        "IMS left to the carrier configuration was shown as switched on without voice evidence"
    )
    carrierIMSModem.volteSessionAvailable = true
    try expect(
        carrierIMSModem.voiceServiceAvailability == .available &&
            carrierIMSModem.voiceServiceCautionText == nil &&
            carrierIMSModem.incomingCallsEffective,
        "a reported VoLTE session on carrier-configured IMS was not shown as able to take calls"
    )

    // A data-only RM520N-GL: everything about the line looks healthy and the
    // firmware still refuses every call.
    var firmwareVoiceOffModem = registeredModem
    firmwareVoiceOffModem.voiceRegistrationState = .denied
    firmwareVoiceOffModem.imsMode = 0
    firmwareVoiceOffModem.imsBearerActive = true
    firmwareVoiceOffModem.voiceDisableSetting = 1
    try expect(
        firmwareVoiceOffModem.voiceServiceAvailability == .disabledByFirmware &&
            firmwareVoiceOffModem.voiceServiceCautionText == L10n.tr("该模组的固件已关闭语音通话，目前仅支持数据。") &&
            !firmwareVoiceOffModem.incomingCallsEffective,
        "voice switched off in firmware was not reported before the VoLTE report settled"
    )
    firmwareVoiceOffModem.volteSessionAvailable = false
    try expect(
        firmwareVoiceOffModem.voiceServiceAvailability == .disabledByFirmware,
        "voice switched off in firmware was overruled by IMS evidence"
    )
    firmwareVoiceOffModem.voiceDisableSetting = 2
    try expect(
        firmwareVoiceOffModem.voiceServiceAvailability == .volteNotReady,
        "voice enabled in firmware was still reported as switched off"
    )
    firmwareVoiceOffModem.voiceDisableSetting = 1
    firmwareVoiceOffModem.volteSessionAvailable = true
    try expect(
        firmwareVoiceOffModem.voiceServiceAvailability == .available,
        "a reported VoLTE session was hidden by the firmware voice setting"
    )
    try expect(
        ATResponseParser.parseVoiceDisableSetting("\r\n+QCALLCFG: \"voice_disable\",1\r\n\r\nOK\r\n") == 1 &&
            ATResponseParser.parseVoiceDisableSetting("+QCALLCFG: \"voice_disable\",2\r\nOK") == 2,
        "voice_disable setting parsing"
    )
    try expect(
        ATResponseParser.parseVoiceDisableSetting("ERROR") == nil &&
            ATResponseParser.parseVoiceDisableSetting("+QCALLCFG: \"voice_disable\",(0-3)\r\nOK") == nil &&
            ATResponseParser.parseVoiceDisableSetting("+QCALLCFG: \"other\",1\r\nOK") == nil &&
            ATResponseParser.parseVoiceDisableSetting("+QCALLCFG: \"voice_disable\",7\r\nOK") == nil,
        "an unsupported or unrelated QCALLCFG answer was read as a voice setting"
    )

    var imsOffModem = registeredModem
    imsOffModem.volteSessionAvailable = false
    imsOffModem.imsMode = 0
    try expect(
        imsOffModem.voiceServiceAvailability == .imsDisabled,
        "IMS that the carrier configuration never brought up was blamed on the SIM"
    )
    imsOffModem.imsBearerActive = false
    try expect(
        imsOffModem.voiceServiceAvailability == .imsDisabled &&
            imsOffModem.voiceServiceCautionText == L10n.tr("模组未开启 IMS，请在 SIM 页开启“接收来电”。"),
        "the dialer did not point at the incoming-call switch while IMS is off"
    )
    imsOffModem.imsMode = 2
    imsOffModem.imsBearerActive = true
    try expect(
        imsOffModem.voiceServiceAvailability == .imsDisabled &&
            imsOffModem.incomingCallsForcedOn == false &&
            !imsOffModem.incomingCallsEffective,
        "IMS forced off was shown as able to receive calls"
    )

    var forcedIMSModem = registeredModem
    forcedIMSModem.volteSessionAvailable = false
    forcedIMSModem.imsMode = 1
    try expect(
        forcedIMSModem.incomingCallsForcedOn == true && forcedIMSModem.incomingCallsEffective,
        "IMS forced on was not shown as switched on"
    )
    try expect(
        forcedIMSModem.voiceServiceAvailability == .likelyDataOnly,
        "forced IMS with no bearer and no VoLTE was not classified as likely data-only"
    )
    forcedIMSModem.imsBearerActive = false
    try expect(
        forcedIMSModem.voiceServiceAvailability == .likelyDataOnly,
        "forced IMS whose bearer the network refused was not classified as likely data-only"
    )
    forcedIMSModem.imsBearerActive = true
    try expect(
        forcedIMSModem.voiceServiceAvailability == .volteNotReady,
        "forced IMS with a bearer but no VoLTE readiness was blamed on the SIM"
    )
    forcedIMSModem.volteSessionAvailable = nil
    try expect(
        forcedIMSModem.voiceServiceAvailability == .unknown && forcedIMSModem.voiceServiceCautionText == nil,
        "an unread or still-settling VoLTE report raised a warning"
    )
    var unregisteredModem = forcedIMSModem
    unregisteredModem.registrationState = .searching
    unregisteredModem.volteSessionAvailable = false
    try expect(
        unregisteredModem.voiceServiceAvailability == .unknown,
        "a module that is not registered was judged on its voice service"
    )

    let liveContexts = """
    +CGDCONT: 1,"IPV4V6","ctnet","0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0",0,0,0,0,,,,,,,,,,"",,,,0\r
    +CGDCONT: 2,"IPV4V6","IMS","0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0",0,0,0,0,,,,,,,,,,"",,,,0\r
    +CGDCONT: 3,"IPV4V6","ctwap","0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0",0,0,0,0,,,,,,,,,,"",,,,0\r
    +CGDCONT: 4,"IPV4V6","sos","0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0",0,0,0,1,,,,,,,,,,"",,,,0\r
    \r
    OK\r
    """
    try expect(
        ATResponseParser.parseIMSBearerActive(
            contexts: liveContexts,
            activation: "+CGACT: 1,1\r\n+CGACT: 2,1\r\n+CGACT: 3,0\r\n+CGACT: 4,0\r\n\r\nOK\r\n"
        ) == true,
        "an active IMS context was not recognized"
    )
    try expect(
        ATResponseParser.parseIMSBearerActive(
            contexts: liveContexts,
            activation: "+CGACT: 1,1\r\n+CGACT: 2,0\r\n+CGACT: 3,0\r\n+CGACT: 4,0\r\nOK\r\n"
        ) == false,
        "an inactive IMS context was reported as an IMS bearer"
    )
    try expect(
        ATResponseParser.parseIMSBearerActive(
            contexts: "+CGDCONT: 1,\"IP\",\"internet\",\"0.0.0.0\",0,0\r\nOK",
            activation: "+CGACT: 1,1\r\nOK"
        ) == false,
        "a data context was mistaken for an IMS bearer"
    )
    try expect(
        ATResponseParser.parseIMSBearerActive(contexts: "ERROR", activation: "+CGACT: 1,1\r\nOK") == nil &&
            ATResponseParser.parseIMSBearerActive(contexts: liveContexts, activation: "+CME ERROR: 100") == nil,
        "a failed context query was read as no IMS bearer"
    )
    for imsName in ["ims", "IMS", "ims.mnc011.mcc460.gprs", "VZWIMS", " ims "] {
        try expect(ATResponseParser.isIMSAccessPointName(imsName), "IMS APN not recognized: \(imsName)")
    }
    for dataName in ["ctnet", "internet", "sos", "", "imsless.example", "3gnet"] {
        try expect(!ATResponseParser.isIMSAccessPointName(dataName), "data APN treated as IMS: \(dataName)")
    }

    var volteDebouncer = VoLTEReportDebouncer()
    let debounceStart = Date(timeIntervalSince1970: 1_000_000)
    try expect(
        volteDebouncer.publishable(false, now: debounceStart) == nil &&
            volteDebouncer.publishable(false, now: debounceStart.addingTimeInterval(10)) == nil,
        "VoLTE was reported unavailable before IMS had time to register"
    )
    try expect(
        volteDebouncer.publishable(false, now: debounceStart.addingTimeInterval(20)) == false,
        "a VoLTE report that stayed negative was never published"
    )
    try expect(
        volteDebouncer.publishable(true, now: debounceStart.addingTimeInterval(21)) == true &&
            volteDebouncer.publishable(false, now: debounceStart.addingTimeInterval(22)) == nil,
        "a positive VoLTE report did not restart the settle window"
    )
    try expect(
        volteDebouncer.publishable(nil, now: debounceStart.addingTimeInterval(23)) == nil &&
            volteDebouncer.publishable(false, now: debounceStart.addingTimeInterval(60)) == nil,
        "an unreadable VoLTE report did not restart the settle window"
    )
    volteDebouncer.reset()
    try expect(
        volteDebouncer.publishable(false, now: debounceStart.addingTimeInterval(100)) == nil,
        "a reset debouncer kept its earlier negative reading"
    )

    let activeECMNetwork = CellularNetworkStatus(
        isEnabled: true,
        isActive: true,
        isLinkActive: true,
        isHardwarePresent: true,
        ipv4Address: "192.168.225.2",
        ipv4Router: "192.168.225.1"
    )
    try expect(
        CellularDataConnectionPolicy.state(
            modem: registeredModem,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .available,
        "registered SIM with an active ECM route was not data-available"
    )
    var configurationRequiredModem = registeredModem
    configurationRequiredModem.usbConfiguration = .maVoTargetWithoutADB
    try expect(
        configurationRequiredModem.operationalState == .configurationRequired &&
            CellularDataConnectionPolicy.state(
                modem: configurationRequiredModem,
                network: activeECMNetwork,
                isPresentedEnabled: true,
                isChangingNetwork: false,
                isRecovering: false
            ) == .available,
        "an active ECM route was hidden by an unrelated module configuration requirement"
    )
    var noSIMModem = registeredModem
    noSIMModem.simState = .absent
    noSIMModem.registrationState = .unavailable
    try expect(
        CellularDataConnectionPolicy.state(
            modem: noSIMModem,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .interfaceReady,
        "active ECM interface without a ready SIM was incorrectly marked data-available"
    )
    var configurationRequiredWithoutSIM = configurationRequiredModem
    configurationRequiredWithoutSIM.simState = .absent
    configurationRequiredWithoutSIM.registrationState = .unavailable
    try expect(
        CellularDataConnectionPolicy.state(
            modem: configurationRequiredWithoutSIM,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .interfaceReady,
        "a configuration requirement hid an active ECM interface awaiting SIM service"
    )
    var absentModemWithStaleNetwork = registeredModem
    absentModemWithStaleNetwork.state = .disconnected
    try expect(
        CellularDataConnectionPolicy.state(
            modem: absentModemWithStaleNetwork,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .waitingForModem,
        "a disconnected modem trusted stale SystemConfiguration network state"
    )
    var reconnectingModemWithStaleNetwork = registeredModem
    reconnectingModemWithStaleNetwork.lifecyclePhase = .reconnecting
    try expect(
        CellularDataConnectionPolicy.state(
            modem: reconnectingModemWithStaleNetwork,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .waitingForModem,
        "a reconnecting modem trusted stale SystemConfiguration network state"
    )
    var failedModemWithStaleNetwork = registeredModem
    failedModemWithStaleNetwork.state = .error
    try expect(
        CellularDataConnectionPolicy.state(
            modem: failedModemWithStaleNetwork,
            network: activeECMNetwork,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .failed,
        "a failed modem trusted stale SystemConfiguration network state"
    )
    try expect(
        CellularDataConnectionPolicy.state(
            modem: registeredModem,
            network: activeECMNetwork,
            isPresentedEnabled: false,
            isChangingNetwork: false,
            isRecovering: false
        ) == .disabled,
        "disabled cellular service did not override active interface state"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2CA3:4006",
            usbNetMode: 0,
            usbConfiguration: djiUSBConfiguration
        ).initialSetupState == .needsIdentityConversion,
        "exact DJI identity was not offered one-click conversion"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2CA3:4006",
            usbNetMode: 0,
            usbConfiguration: ModemUSBConfiguration(
                vendorID: 0x2CA3,
                productID: 0x4006,
                diagnosticEnabled: true,
                nmeaEnabled: true,
                atPortEnabled: true,
                modemEnabled: true,
                networkEnabled: true,
                adbEnabled: true,
                audioEnabled: false
            )
        ).initialSetupState != .needsIdentityConversion,
        "unknown DJI interface tuple was offered conversion"
    )
    try expect(ATResponseParser.parseCSQ("+CSQ: 20,99\r\nOK") == -73, "CSQ conversion")
    try expect(ATResponseParser.parseSIMSlot("\r\n+QUIMSLOT: 1\r\n\r\nOK\r\n") == 1, "QUIMSLOT slot 1")
    try expect(
        ATResponseParser.parseSIMSlot("AT+QUIMSLOT?\r\n+QUIMSLOT: 2\r\nOK") == 2,
        "QUIMSLOT slot 2 with echo"
    )
    try expect(ATResponseParser.parseSIMSlot("\r\nERROR\r\n") == nil, "QUIMSLOT ERROR parsed as a slot")
    try expect(
        ATResponseParser.parseSIMSlot("\r\n+CME ERROR: operation not supported\r\n") == nil,
        "QUIMSLOT CME ERROR parsed as a slot"
    )
    try expect(ATResponseParser.parseSIMSlot("+QUIMSLOT: abc\r\nOK") == nil, "QUIMSLOT garbage parsed")
    try expect(ATResponseParser.parseSIMSlot("garbage") == nil, "unrelated response parsed as a slot")
    try expect(ATResponseParser.parseSIMSlot("+QUIMSLOT: 0\r\nOK") == nil, "QUIMSLOT slot 0 accepted")
    try expect(ATResponseParser.parseSIMSlot("+QUIMSLOT: 3\r\nOK") == nil, "QUIMSLOT slot 3 accepted")

    try expect(
        SIMSlotSwitchingPolicy.firmwareMayHaveDualSlots("RM520NGLAAR03A03M4G") &&
            SIMSlotSwitchingPolicy.firmwareMayHaveDualSlots(" rm520nglaar01a08m4g\n"),
        "RM520N firmware was not recognised as dual-slot"
    )
    try expect(
        !SIMSlotSwitchingPolicy.firmwareMayHaveDualSlots("EG25GGBR07A08M2G"),
        "EG25 firmware was treated as dual-slot"
    )
    try expect(!SIMSlotSwitchingPolicy.firmwareMayHaveDualSlots(nil), "nil firmware was treated as dual-slot")
    try expect(!SIMSlotSwitchingPolicy.firmwareMayHaveDualSlots("  "), "blank firmware was treated as dual-slot")
    try expect(
        SIMSlotSwitchingPolicy.isSupported(firmwareVersion: "RM520NGLAAR03A03M4G", reportedSlot: 2),
        "RM520N with a reported slot was not supported"
    )
    try expect(
        !SIMSlotSwitchingPolicy.isSupported(firmwareVersion: "EG25GGBR07A08M2G", reportedSlot: 1),
        "EG25 answering QUIMSLOT was treated as dual-slot"
    )
    try expect(
        !SIMSlotSwitchingPolicy.isSupported(firmwareVersion: nil, reportedSlot: 1) &&
            !SIMSlotSwitchingPolicy.isSupported(firmwareVersion: "RM520NGLAAR03A03M4G", reportedSlot: nil),
        "SIM slot switching was supported without firmware or a reported slot"
    )
    try expect(ModemSnapshot().simSlotSwitchingSupported == false, "snapshot defaulted to slot switching")

    // Quectel RM520N-GL (2C7C:0801). Response shapes below are verbatim from
    // a read-only probe of firmware RM520NGLAAR03A04M4G_01.204.01.204.
    let probedRM520Firmware = ATResponseParser.normalizedLines(
        "\r\nRM520NGLAAR03A04M4G_01.204.01.204\r\n\r\nOK\r\n"
    ).filter { $0.uppercased() != "OK" }.joined(separator: " ")
    try expect(
        SIMSlotSwitchingPolicy.isSupported(
            firmwareVersion: probedRM520Firmware,
            reportedSlot: ATResponseParser.parseSIMSlot("\r\n+QUIMSLOT: 1\r\n\r\nOK\r\n")
        ),
        "probed RM520N-GL firmware and QUIMSLOT answer did not enable slot switching"
    )
    let rm520USBConfiguration = ATResponseParser.parseUSBConfiguration(
        "\r\n+QCFG: \"usbcfg\",0x2C7C,0x0801,1,1,1,1,1,0,0\r\n\r\nOK\r\n"
    )
    try expect(
        rm520USBConfiguration?.vendorID == 0x2C7C && rm520USBConfiguration?.productID == 0x0801,
        "probed RM520N-GL USBCFG was not parsed"
    )
    try expect(
        rm520USBConfiguration?.isSafeIdentityConversionSource == false &&
            rm520USBConfiguration?.isCellDockTarget == false,
        "RM520N-GL USBCFG was accepted as a CellDock conversion source or target"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0801",
            hardwareFamily: .quectelNativeVoice,
            usbNetMode: 1,
            usbConfiguration: rm520USBConfiguration
        ).initialSetupState == .ready,
        "RM520N-GL in ECM mode was not ready"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2c7c:0801",
            usbNetMode: 1
        ).initialSetupState == .ready,
        "RM520N-GL readiness depended on reading USBCFG"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0801",
            usbConfiguration: rm520USBConfiguration
        ).initialSetupState == .inspecting,
        "RM520N-GL with an unknown usbnet mode was not still inspecting"
    )
    for mode in [0, 2, 3, 5] {
        try expect(
            ModemSnapshot(
                state: .connected,
                usbIdentity: "2C7C:0801",
                usbNetMode: mode,
                usbConfiguration: rm520USBConfiguration
            ).initialSetupState == .needsECMSwitch(mode),
            "RM520N-GL usbnet=\(mode) was not offered the switch to ECM"
        )
    }
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0801",
            usbNetMode: 0,
            usbConfiguration: rm520USBConfiguration
        ).operationalState == .configurationRequired,
        "an RM520N-GL that still needs ECM was reported as ready"
    )
    try expect(
        VoiceCallSwitchPolicy.isEnabled(setting: 1) == false &&
            VoiceCallSwitchPolicy.isEnabled(setting: 2) == true &&
            VoiceCallSwitchPolicy.isEnabled(setting: 0) == nil &&
            VoiceCallSwitchPolicy.isEnabled(setting: 3) == nil &&
            VoiceCallSwitchPolicy.isEnabled(setting: nil) == nil,
        "a voice_disable value of unknown meaning was offered as a switch"
    )
    try expect(
        VoiceCallSwitchPolicy.setting(enabled: true) == 2 && VoiceCallSwitchPolicy.setting(enabled: false) == 1,
        "the firmware voice switch would write a value other than the two that are understood"
    )
    try expect(
        SIMPhoneNumberPresentation.masked("+8613800138000") == "861 •••• 8000" &&
            SIMPhoneNumberPresentation.masked("13800138000") == "138 •••• 8000",
        "the SIM's own number was not masked to its first three and last four digits"
    )
    try expect(
        SIMPhoneNumberPresentation.masked("10086") == "10086" &&
            SIMPhoneNumberPresentation.masked("+1 (555) 01") == "+1 (555) 01",
        "a number too short to mask was altered"
    )
    try expect(
        SIMPhoneNumberPresentation.revealKey(moduleID: "usb-location:00200000", number: "+8613800138000")
            == "usb-location:00200000|+8613800138000",
        "a revealed number was not tied to its module and number"
    )
    try expect(
        SIMPhoneNumberPresentation.revealKey(moduleID: "a", number: "+8613800138000")
            != SIMPhoneNumberPresentation.revealKey(moduleID: "b", number: "+8613800138000") &&
            SIMPhoneNumberPresentation.revealKey(moduleID: "a", number: "+8613800138000")
            != SIMPhoneNumberPresentation.revealKey(moduleID: "a", number: "+8613800138001"),
        "revealing one number would also reveal another module's or another SIM's number"
    )
    try expect(
        SIMPhoneNumberPresentation.revealKey(moduleID: "a", number: nil) == nil &&
            SIMPhoneNumberPresentation.revealKey(moduleID: "a", number: "") == nil,
        "a SIM without a readable number had something to reveal"
    )
    var voiceSwitchModem = ModemSnapshot(state: .connected, simState: .ready)
    try expect(voiceSwitchModem.firmwareVoiceCallsEnabled == nil, "a module without the switch offered it")
    voiceSwitchModem.voiceDisableSetting = 1
    try expect(voiceSwitchModem.firmwareVoiceCallsEnabled == false, "voice_disable=1 was not shown as off")
    voiceSwitchModem.voiceDisableSetting = 2
    try expect(voiceSwitchModem.firmwareVoiceCallsEnabled == true, "voice_disable=2 was not shown as on")
    try expect(
        ModemSnapshot(state: .connected, usbIdentity: "2c7c:0121", usbNetMode: 1)
            .initialSetupState == .ready &&
            ModemSnapshot(state: .connected, usbIdentity: "2C7C:0121", usbNetMode: 0)
            .initialSetupState == .needsECMSwitch(0) &&
            ModemSnapshot(state: .connected, usbIdentity: "2C7C:0121")
            .initialSetupState == .inspecting,
        "an EC21/EG21 was not accepted, or was offered more than the ECM switch"
    )
    // Traffic usage
    do {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        func counters(_ received: UInt32, _ sent: UInt32) -> NetworkInterfaceByteCounters {
            NetworkInterfaceByteCounters(received: received, sent: sent, uptime: 0)
        }
        try expect(
            TrafficCounterDelta.amount(previous: counters(100, 50), current: counters(350, 60)) ==
                TrafficAmount(received: 250, sent: 10),
            "traffic between two samples is wrong"
        )
        try expect(
            TrafficCounterDelta.amount(previous: counters(.max - 9, 50), current: counters(20, 60)) ==
                TrafficAmount(received: 30, sent: 10),
            "a wrapped 32-bit counter was not continued"
        )
        try expect(
            TrafficCounterDelta.amount(previous: counters(90_000, 50), current: counters(700, 80)) ==
                TrafficAmount(received: 700, sent: 80),
            "a replugged module was not counted from zero"
        )
        let cycle = { (now: Date, day: Int) in
            TrafficBillingCycle.interval(containing: now, billingDay: day, calendar: calendar)
        }
        try expect(cycle(date(4, 10), 15) == DateInterval(start: date(3, 15), end: date(4, 15)), "cycle before the billing day")
        try expect(cycle(date(4, 15), 15) == DateInterval(start: date(4, 15), end: date(5, 15)), "cycle on the billing day")
        try expect(cycle(date(4, 30, 12), 31) == DateInterval(start: date(4, 30), end: date(5, 31)), "cycle on day 31 in a short month")
        try expect(cycle(date(3, 1), 31) == DateInterval(start: date(2, 28), end: date(3, 31)), "cycle on day 31 after February")

        let line = TrafficUsageLine(moduleIMEI: "111", iccid: "8986000000000000001")
        let otherSIM = TrafficUsageLine(moduleIMEI: "111", iccid: "8986000000000000002")
        let now = date(12, 25, 16, 30)
        var ledger = TrafficUsageLedger()
        let one = TrafficAmount(received: 1, sent: 1)
        for moment in [date(3, 3, 1), date(3, 3, 9), date(12, 1, 8), date(12, 20, 8), date(12, 24, 15), date(12, 24, 20), date(12, 25, 16, 1), date(12, 25, 16, 20)] {
            ledger.record(one, for: line, at: moment, calendar: calendar)
        }
        ledger.record(TrafficAmount(received: 500), for: otherSIM, at: now, calendar: calendar)
        ledger.record(TrafficAmount(), for: line, at: date(12, 25, 3), calendar: calendar)
        try expect(ledger.entries.count == 8, "samples within one hour were not merged, or an empty one was kept")
        func total(_ window: TrafficUsageWindow) -> UInt64 {
            ledger.total(for: line, window: window, now: now, billingDay: 20, calendar: calendar).total
        }
        let expected: [TrafficUsageWindow: UInt64] = [
            .today: 4, .last24Hours: 6, .last7Days: 10, .last30Days: 12, .billingCycle: 10, .all: 16,
        ]
        for window in TrafficUsageWindow.allCases {
            try expect(total(window) == expected[window], "traffic window \(window) returned \(total(window))")
        }
        ledger.compact(now: now, calendar: calendar)
        try expect(ledger.entries.count == 7, "old hours were not folded into a day")
        for window in TrafficUsageWindow.allCases {
            try expect(total(window) == expected[window], "compaction changed the window \(window)")
        }
        let decoded = try JSONDecoder().decode(TrafficUsageLedger.self, from: JSONEncoder().encode(ledger))
        try expect(decoded == ledger, "the traffic ledger did not survive a save")
        try expect(
            TrafficUsageLedger.csv(
                ledger.entries(for: line, window: .today, now: now, billingDay: 1, calendar: calendar),
                timeZone: calendar.timeZone
            ) == "period_start,module_imei,iccid,received_bytes,sent_bytes,total_bytes\r\n" +
                "2026-12-25T16:00:00+08:00,111,8986000000000000001,2,2,4\r\n",
            "the traffic CSV is wrong"
        )
        try expect(
            TrafficPlan(billingDay: 1, allowanceGB: 2).usedFraction(TrafficAmount(received: 1_000_000_000)) == 0.5 &&
                TrafficPlan().usedFraction(one) == nil,
            "the share of the allowance is wrong"
        )

        var tracker = TrafficCounterTracker()
        try expect(
            tracker.sample(line: line, bsdName: "en10", counters: counters(1_000, 500)) == TrafficAmount(),
            "the first sample should only establish a baseline"
        )
        try expect(
            tracker.sample(line: line, bsdName: "en10", counters: counters(3_000, 900)) ==
                TrafficAmount(received: 2_000, sent: 400),
            "subsequent samples on the same SIM should report deltas"
        )
        try expect(
            tracker.sample(line: line, bsdName: "en10", counters: counters(600, 200)) ==
                TrafficAmount(received: 600, sent: 200),
            "replugging the same SIM on the same interface should keep post-reset bytes"
        )
        try expect(
            tracker.sample(line: otherSIM, bsdName: "en10", counters: counters(5_000, 1_500)) == TrafficAmount(),
            "switching SIMs on the same module and interface must not attribute previous bytes to the new SIM"
        )
        try expect(
            tracker.sample(line: otherSIM, bsdName: "en10", counters: counters(5_800, 1_700)) ==
                TrafficAmount(received: 800, sent: 200),
            "traffic after the SIM switch baseline should belong to the new SIM"
        )
        try expect(
            tracker.sample(line: otherSIM, bsdName: "en12", counters: counters(9_000, 3_000)) == TrafficAmount(),
            "changing the interface name should re-anchor the baseline"
        )
    }

    try expect(
        ModemUSBConfiguration.djiOriginal.isSafeDJISource &&
            ModemUSBConfiguration.djiOriginal.usbcfgWriteCommand ==
            "AT+QCFG=\"USBCFG\",0x2CA3,0x4006,1,1,1,1,1,0,0",
        "the restored DJI identity could not be converted again"
    )
    for (value, expected) in [
        (" ePDG.example.COM ", "epdg.example.com"), ("203.0.113.7", "203.0.113.7"),
        ("2001:db8::7", "2001:db8::7"),
    ] {
        try expect(VoWiFiEPDGHostPolicy.normalized(value) == expected, "ePDG host \(value) was refused")
    }
    for value in [
        "", "epdg", "127.0.0.1", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1", "224.0.0.1",
        "https://epdg.example.com", "epdg.example.com:500", "epdg..example.com",
        "-a.example.com", "a b.example.com", "1.2.3", "epdg.example.com;id",
    ] {
        try expect(VoWiFiEPDGHostPolicy.normalized(value) == nil, "ePDG host \(value) was accepted")
    }
    try expect(
        VoWiFiRuntimeStatus(lastErrorClass: "epdg_unpublished", lastReason: "raw text")
            .localizedFailureReason != "raw text",
        "an unpublished ePDG was not explained"
    )
    try expect(
        ModemSnapshot(
            state: .connected,
            usbIdentity: "2C7C:0802",
            usbNetMode: 1
        ).initialSetupState == .unsupportedIdentity("2C7C:0802"),
        "an unverified Quectel product ID was accepted"
    )
    try expect(
        CellDockModemNetworkIdentity.isSupported(vendorID: 0x2C7C, productID: 0x0125) &&
            CellDockModemNetworkIdentity.isSupported(vendorID: 0x2C7C, productID: 0x0121) &&
            CellDockModemNetworkIdentity.isSupported(vendorID: 0x2C7C, productID: 0x0801) &&
            !CellDockModemNetworkIdentity.isSupported(vendorID: 0x2C7C, productID: 0x0800) &&
            !CellDockModemNetworkIdentity.isSupported(vendorID: 0x2CA3, productID: 0x0801),
        "network helper identity list is wrong"
    )
    try expect(
        CellDockModemNetworkIdentity.isKnownInterfaceName("RM520N-GL") &&
            CellDockModemNetworkIdentity.isKnownInterfaceName("QDC507 蜂窝网络 200000") &&
            !CellDockModemNetworkIdentity.isKnownInterfaceName("Thunderbolt Bridge") &&
            !CellDockModemNetworkIdentity.isKnownInterfaceName(nil),
        "known modem interface names are wrong"
    )

    // Automatic link repair and restart stay on the QDC507 only.
    let rm520RecoverableModem = ModemSnapshot(
        state: .connected,
        usbIdentity: "2C7C:0801",
        usbNetMode: 1
    )
    try expect(
        CellularLinkRecoveryPolicy.supportsModuleRepair(
            ModemSnapshot(state: .connected, usbIdentity: "2c7c:0125", usbNetMode: 1)
        ) &&
            !CellularLinkRecoveryPolicy.supportsModuleRepair(rm520RecoverableModem) &&
            !CellularLinkRecoveryPolicy.supportsModuleRepair(ModemSnapshot()),
        "module repair support is not limited to the QDC507"
    )

    // 5G registration: only RM520N firmware without EPS service asks C5GREG.
    try expect(
        NR5GRegistrationPolicy.shouldQueryC5GREG(
            firmwareVersion: probedRM520Firmware,
            epsRegistration: .notRegistered
        ) &&
            NR5GRegistrationPolicy.shouldQueryC5GREG(
                firmwareVersion: probedRM520Firmware,
                epsRegistration: .queryFailed
            ),
        "RM520N without LTE service did not ask for 5G registration"
    )
    try expect(
        !NR5GRegistrationPolicy.shouldQueryC5GREG(
            firmwareVersion: probedRM520Firmware,
            epsRegistration: .registered
        ) &&
            !NR5GRegistrationPolicy.shouldQueryC5GREG(
                firmwareVersion: probedRM520Firmware,
                epsRegistration: .roaming
            ),
        "RM520N with LTE service still asked for 5G registration"
    )
    try expect(
        !NR5GRegistrationPolicy.shouldQueryC5GREG(
            firmwareVersion: "EG25GGBR07A08M2G",
            epsRegistration: .notRegistered
        ) &&
            !NR5GRegistrationPolicy.shouldQueryC5GREG(
                firmwareVersion: nil,
                epsRegistration: .notRegistered
            ),
        "non-RM520N firmware was sent AT+C5GREG?"
    )
    let probedC5GREG = ATResponseParser.parseRegistrationState(
        "\r\n+C5GREG: 0,0\r\n\r\nOK\r\n",
        prefix: "+C5GREG"
    )
    try expect(probedC5GREG == .notRegistered, "probed C5GREG answer was not parsed")
    try expect(
        ATResponseParser.parseRegistrationState("+C5GREG: 2,1,\"5A\",\"1B2C3D\",11\r\nOK", prefix: "+C5GREG") ==
            .registered &&
            ATResponseParser.parseRegistrationState("+C5GREG: 0,5\r\nOK", prefix: "+C5GREG") == .roaming,
        "C5GREG registered/roaming states were not parsed"
    )
    try expect(
        ATResponseParser.parseRegistrationState("\r\n+CEREG: 0,1\r\n\r\nOK\r\n", prefix: "+C5GREG") == nil,
        "a CEREG line was read as C5GREG"
    )
    try expect(
        NR5GRegistrationPolicy.effectiveRegistration(eps: .notRegistered, nr: .registered) == .registered &&
            NR5GRegistrationPolicy.effectiveRegistration(eps: .queryFailed, nr: nil) == .queryFailed,
        "5G registration did not replace the EPS state only when it parsed"
    )

    // QCSQ: probed LTE answer keeps the existing behaviour; NR5G is labelled
    // as RSRP/SINR/RSRQ instead of RSSI.
    let probedLTEQCSQ = ATResponseParser.parseQCSQ("\r\n+QCSQ: \"LTE\",-64,-92,9,-7\r\n\r\nOK\r\n")
    try expect(
        probedLTEQCSQ?.dbm == -92 &&
            probedLTEQCSQ?.technology == "LTE" &&
            probedLTEQCSQ?.detail == "RSSI -64 · RSRP -92 · RSRQ -7",
        "probed RM520N LTE QCSQ changed"
    )
    let nrQCSQ = ATResponseParser.parseQCSQ("\r\n+QCSQ: \"NR5G\",-85,15,-11\r\n\r\nOK\r\n")
    try expect(
        nrQCSQ?.dbm == -85 &&
            nrQCSQ?.technology == "NR5G" &&
            nrQCSQ?.detail == "RSRP -85 · SINR 15 · RSRQ -11",
        "NR5G QCSQ was not parsed as RSRP/SINR/RSRQ"
    )
    try expect(
        nrQCSQ?.detail.contains("RSSI") == false,
        "NR5G RSRP was labelled as RSSI"
    )
    try expect(
        ATResponseParser.parseQCSQ("+QCSQ: \"NR5G\",-32768,-32768,-32768\r\nOK") == nil &&
            ATResponseParser.parseQCSQ("+QCSQ: \"NR5G\",-85\r\nOK") == nil,
        "invalid or truncated NR5G QCSQ was accepted"
    )
    try expect(
        ATResponseParser.parseQCSQ(
            "+QCSQ: \"LTE\",-64,-92,9,-7\r\n+QCSQ: \"NR5G\",-85,15,-11\r\nOK"
        )?.technology == "LTE",
        "NSA QCSQ no longer reports the LTE anchor first"
    )
    try expect(ATResponseParser.parseQCSQ("+QCSQ: \"NOSERVICE\"\r\nOK") == nil, "NOSERVICE QCSQ parsed")
    try expect(
        ATResponseParser.parseIMSMode("+QCFG: \"ims\",0,1\r\nOK") == 0,
        "IMS mode zero parsing"
    )
    try expect(
        ATResponseParser.parseIMSMode("AT+QCFG=\"ims\"\r\n+QCFG: \"ims\",1,1\r\nOK") == 1,
        "IMS mode one parsing"
    )
    try expect(
        ATResponseParser.parseIMSMode("+QCFG: \"usbnet\",1\r\nOK") == nil,
        "unrelated QCFG parsed as IMS"
    )
    try expect(
        ATResponseParser.parseVoLTESessionAvailable("+QCFG: \"ims\",0,1\r\nOK") == true,
        "VoLTE available parsing"
    )
    try expect(
        ATResponseParser.parseVoLTESessionAvailable("+QCFG: \"ims\",1,0\r\nOK") == false,
        "VoLTE unavailable parsing"
    )
    try expect(
        ATResponseParser.parseVoLTESessionAvailable("+QCFG: \"ims\",1\r\nOK") == nil,
        "missing VoLTE capability was treated as unavailable"
    )
    try expect(
        ATResponseParser.parseVoLTEDisabled("+QCFG: \"volte/disable\",0\r\nOK") == false,
        "VoLTE enabled state parsing"
    )
    try expect(
        ATResponseParser.parseVoLTEDisabled("+QCFG: \"volte_disable\",1\r\nOK") == true,
        "VoLTE disabled state parsing"
    )
    try expect(
        ATResponseParser.parseOperator("+COPS: 0,0,\"CHN-CT\",7\r\nOK").name == "中国电信",
        "CHN-CT carrier localization"
    )
    try expect(CarrierNameFormatter.localized("CMCC") == "中国移动", "CMCC localization")
    try expect(CarrierNameFormatter.localized("China Unicom") == "中国联通", "Unicom localization")
    try expect(CarrierNameFormatter.localized("46015") == "中国广电", "Broadnet PLMN localization")
    try expect(
        CarrierNameFormatter.localized("Vodafone UK") == "Vodafone UK",
        "unknown carrier name should be preserved"
    )
    let recoverableNetwork = CellularNetworkStatus(
        isEnabled: true,
        isActive: false,
        isLinkActive: false,
        isHardwarePresent: true
    )
    let recoverableModem = ModemSnapshot(
        state: .connected,
        usbIdentity: "2C7C:0125",
        usbNetMode: 1
    )
    var nonPrioritizedNetwork = recoverableNetwork
    nonPrioritizedNetwork.serviceID = "cellular-service"
    nonPrioritizedNetwork.isPrioritized = false
    try expect(
        CellularNetworkPriorityPolicy.shouldAutoPromote(
            network: nonPrioritizedNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            attemptedServiceID: nil
        ),
        "enabled ECM service did not request automatic priority"
    )
    try expect(
        !CellularNetworkPriorityPolicy.shouldAutoPromote(
            network: nonPrioritizedNetwork,
            modem: recoverableModem,
            desiredMode: .standby,
            isChangingNetwork: false,
            attemptedServiceID: nil
        ),
        "standby ECM service incorrectly requested automatic priority"
    )
    try expect(
        !CellularNetworkPriorityPolicy.shouldAutoPromote(
            network: nonPrioritizedNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            attemptedServiceID: "cellular-service"
        ),
        "automatic priority retried the same service without a state change"
    )
    var prioritizedNetwork = nonPrioritizedNetwork
    prioritizedNetwork.isPrioritized = true
    try expect(
        !CellularNetworkPriorityPolicy.shouldAutoPromote(
            network: prioritizedNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            attemptedServiceID: nil
        ),
        "already prioritized ECM service requested another promotion"
    )
    var disabledStartupNetwork = recoverableNetwork
    disabledStartupNetwork.isEnabled = false
    try expect(
        CellularNetworkPresentationPolicy.effectiveEnabled(
            actualEnabled: false,
            pendingEnabled: true
        ),
        "pending cellular enable did not expand the network details"
    )
    try expect(
        !CellularNetworkPresentationPolicy.effectiveEnabled(
            actualEnabled: true,
            pendingEnabled: false
        ),
        "pending cellular disable did not collapse the network details"
    )
    try expect(
        CellularNetworkPresentationPolicy.effectiveEnabled(
            actualEnabled: true,
            pendingEnabled: nil
        ),
        "settled enabled cellular state did not keep its details expanded"
    )
    try expect(
        !CellularNetworkPresentationPolicy.effectiveEnabled(
            actualEnabled: false,
            pendingEnabled: nil
        ),
        "settled disabled cellular state did not keep its details collapsed"
    )
    try expect(
        CellularNetworkStartupPolicy.shouldRestore(
            network: disabledStartupNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            restorePending: true,
            restoreInFlight: false
        ),
        "disabled ECM service was not restored on a fresh app launch"
    )
    try expect(
        !CellularNetworkStartupPolicy.shouldRestore(
            network: disabledStartupNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            restorePending: false,
            restoreInFlight: false
        ),
        "explicitly dismissed startup restore was retried"
    )
    try expect(
        !CellularNetworkStartupPolicy.shouldRestore(
            network: disabledStartupNetwork,
            modem: recoverableModem,
            isChangingNetwork: true,
            restorePending: true,
            restoreInFlight: false
        ),
        "startup restore raced an in-flight user operation"
    )
    try expect(
        CellularNetworkStartupPolicy.shouldRestore(
            network: recoverableNetwork,
            modem: recoverableModem,
            isChangingNetwork: false,
            restorePending: true,
            restoreInFlight: false,
            desiredMode: .off
        ),
        "persisted disabled state was not restored for the same module"
    )
    var standbyNetwork = recoverableNetwork
    standbyNetwork.isDemoted = true
    try expect(
        CellularNetworkStartupPolicy.isApplied(.standby, to: standbyNetwork) &&
            !CellularNetworkStartupPolicy.isApplied(.preferred, to: standbyNetwork),
        "standby cellular mode was confused with preferred mode"
    )
    let originalServiceOrder = ["wifi", "cellular-1", "ethernet", "cellular-2"]
    let cellularServiceIDs: Set<String> = ["cellular-1", "cellular-2"]
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            mode: .preferred,
            targetServiceID: "cellular-1",
            originalOrder: originalServiceOrder,
            cellularServiceIDs: cellularServiceIDs
        ) == ["cellular-1", "wifi", "ethernet", "cellular-2"] &&
            CellularNetworkServiceOrderPolicy.appliedOrder(
                mode: .standby,
                targetServiceID: "cellular-1",
                originalOrder: originalServiceOrder,
                cellularServiceIDs: cellularServiceIDs
            ) == ["wifi", "ethernet", "cellular-1", "cellular-2"] &&
            CellularNetworkServiceOrderPolicy.appliedOrder(
                mode: .off,
                targetServiceID: "cellular-1",
                originalOrder: originalServiceOrder,
                cellularServiceIDs: cellularServiceIDs
            ) == originalServiceOrder,
        "cellular service order policy did not preserve the three network modes"
    )
    let multiModuleOrder = ["wifi", "cellular-1", "ethernet", "cellular-2", "cellular-3"]
    let multiModuleCellularIDs: Set<String> = ["cellular-1", "cellular-2", "cellular-3"]
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            preferredServiceID: "cellular-2",
            standbyServiceIDs: ["cellular-1", "cellular-3"],
            originalOrder: multiModuleOrder,
            cellularServiceIDs: multiModuleCellularIDs
        ) == ["cellular-2", "wifi", "ethernet", "cellular-1", "cellular-3"],
        "multi-module policy did not keep exactly one preferred service before non-cellular services"
    )
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            preferredServiceID: nil,
            standbyServiceIDs: ["cellular-1", "cellular-3"],
            originalOrder: multiModuleOrder,
            cellularServiceIDs: multiModuleCellularIDs
        ) == ["wifi", "ethernet", "cellular-1", "cellular-3", "cellular-2"],
        "multi-module policy did not keep standby services behind non-cellular services"
    )
    let validNetworkConfiguration = CellularNetworkConfigurationRequest(
        preferredLocationID: 1,
        standbyLocationIDs: [2, 3],
        offLocationIDs: [4, 5]
    )
    let overlappingNetworkConfiguration = CellularNetworkConfigurationRequest(
        preferredLocationID: 1,
        standbyLocationIDs: [1, 2],
        offLocationIDs: [3]
    )
    let duplicateNetworkConfiguration = CellularNetworkConfigurationRequest(
        preferredLocationID: nil,
        standbyLocationIDs: [2, 2],
        offLocationIDs: []
    )
    try expect(
        validNetworkConfiguration.isValid &&
            validNetworkConfiguration.enabledLocationIDs == [1, 2, 3] &&
            !overlappingNetworkConfiguration.isValid &&
            !duplicateNetworkConfiguration.isValid,
        "multi-module network request validation accepted overlapping or duplicate locations"
    )
    try expect(
        ATResponseParser.parseIMEI("\r\n+CGSN: 867075070123456\r\nOK\r\n") ==
            "867075070123456",
        "IMEI parsing"
    )
    let activationCode = try ESIMActivationCode(
        rawValue: "  LPA:1$smdp.example.com$MATCHING-ID$1.2.840.113549$1  "
    )
    try expect(
        activationCode.smdpAddress == "smdp.example.com" &&
            activationCode.matchingID == "MATCHING-ID" &&
            activationCode.oid == "1.2.840.113549" &&
            activationCode.confirmationCodeRequired,
        "eSIM activation code parsing"
    )
    try expect(
        (try? ESIMActivationCode(rawValue: "https://example.com/activation")) == nil &&
            (try? ESIMActivationCode(rawValue: "LPA:1$http://example.com$MATCHING")) == nil &&
            (try? ESIMActivationCode(rawValue: "LPA:1$smdp.example.com$bad value")) == nil,
        "unsafe eSIM activation code was accepted"
    )
    let tlsFailure = EUICCHTTPFailure(error: URLError(.secureConnectionFailed))
    try expect(
        tlsFailure.kind == .tlsTrust &&
            tlsFailure.diagnosticCode == "tls_trust:NSURLErrorDomain:-1200" &&
            tlsFailure.userMessage.contains("HTTPS 代理"),
        "eSIM TLS trust failure was not classified safely"
    )
    let gsmaRoots = EUICCServerTrust.gsmaRootCertificates
    let gsmaRootFingerprint = gsmaRoots.first.map {
        SHA256.hash(data: SecCertificateCopyData($0) as Data)
            .map { String(format: "%02X", $0) }
            .joined()
    }
    try expect(
        gsmaRoots.count == 1 &&
            gsmaRootFingerprint == "5E3E91FD454327C3AF5D32A7A73BBC59FE43AA7D85FD32D5DB44423F80A56BB3",
        "bundled GSMA RSP2 Root CI1 does not match its published fingerprint"
    )
    // Eastcompeace SM-DP+ TLS leaf issued directly by GSMA RSP2 Root CI1 (issue #14).
    let smdpLeafBase64 = """
        MIIDrTCCA1SgAwIBAgIQFgFDcHZ1IrBVyBDFfRlrqTAKBggqhkjOPQQDAjBEMRgwFgYDVQQKEw9H
        U00gQXNzb2NpYXRpb24xKDAmBgNVBAMTH0dTTSBBc3NvY2lhdGlvbiAtIFJTUDIgUm9vdCBDSTEw
        HhcNMjUxMDIyMDAwMDAwWhcNMjYxMTIxMjM1OTU5WjCBpzELMAkGA1UEBhMCQ04xEjAQBgNVBAgM
        CUdVQU5HRE9ORzEPMA0GA1UEBwwGWkhVSEFJMSowKAYDVQQKDCFFYXN0Y29tcGVhY2UgVGVjaG5v
        bG9neSBDby4sIEx0ZC4xKjAoBgNVBAsMIUVhc3Rjb21wZWFjZSBUZWNobm9sb2d5IENvLiwgTHRk
        LjEbMBkGA1UEAwwSKi5lYXN0Y29tcGVhY2UuY29tMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE
        UqvK1I6o2vTCSHIeJHB1NyGzXGd365eYOz9kCZ7DiH0dGScz/EkOW2TONMilcWnNbdxQ4NEjv579
        /oySBMUXgaOCAcIwggG+ME0GA1UdHwRGMEQwQqBAoD6GPGh0dHA6Ly9nc21hLWNybC5zeW1hdXRo
        LmNvbS9vZmZsaW5lY2EvZ3NtYS1yc3AyLXJvb3QtY2kxLmNybDAOBgNVHQ8BAf8EBAMCB4AwFAYD
        VR0gBA0wCzAJBgdngRIBAgEDMCAGA1UdJQEB/wQWMBQGCCsGAQUFBwMBBggrBgEFBQcDAjCB5AYD
        VR0RBIHcMIHZghIqLmVhc3Rjb21wZWFjZS5jb22CDCoudG9wcnNwLmNvbYIWcnNwLmJpbGxpb25j
        b25uZWN0LmNvbYIMKi5jbWxpbmsuY29tgg0qLmhvbGFmbHkuY29tgg8qLmVzaW1pbmZyYS5uZXSC
        ECouZmlib3NpbWh1Yi5jb22CEHJzcC5vcGVucm9hbS5jb22CEHJzcC5lc2ltbmV4dC5jb22CDiou
        Z2xvY2FsbWUuY29tggwqLnNpbXJzcC5jb22CEHJzcC5yb2FtZXNpbS5uZXSICSsGAQQBg4odATAd
        BgNVHQ4EFgQUY54t5YAdtSJFa6I96lrhY4nSH7gwHwYDVR0jBBgwFoAUgTcPUSXQsdQI1MOyMubS
        Xnlb6/swCgYIKoZIzj0EAwIDRwAwRAIgGRH8ockvzjiB5BdkGNexHFTObxmQ/IcHHywVOuHBmPcC
        IHo9Bq8oG3YMuTnSZAPNluMwyG4lY1WqEJ2RCo0aFn3T
        """
    guard let smdpLeafData = Data(base64Encoded: smdpLeafBase64, options: .ignoreUnknownCharacters),
          let smdpLeaf = SecCertificateCreateWithData(nil, smdpLeafData as CFData) else {
        throw SelfTestFailure.failed("SM-DP+ TLS leaf fixture could not be decoded")
    }
    let smdpCheckDate = Date(timeIntervalSince1970: 1_789_000_000) // 2026-09-10
    try expect(
        EUICCServerTrust.gsmaTrust(
            for: [smdpLeaf], host: "ecprsp.eastcompeace.com", verifyDate: smdpCheckDate
        ) != nil &&
            EUICCServerTrust.gsmaTrust(
                for: [smdpLeaf] + gsmaRoots, host: "ecprsp.eastcompeace.com", verifyDate: smdpCheckDate
            ) != nil,
        "GSMA-issued SM-DP+ TLS certificate was rejected"
    )
    try expect(
        EUICCServerTrust.gsmaTrust(
            for: [smdpLeaf], host: "smdp.example.com", verifyDate: smdpCheckDate
        ) == nil,
        "GSMA trust accepted an SM-DP+ certificate for the wrong host"
    )
    try expect(
        EUICCServerTrust.gsmaTrust(
            for: [smdpLeaf],
            host: "ecprsp.eastcompeace.com",
            verifyDate: Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15
        ) == nil,
        "GSMA trust accepted an expired SM-DP+ certificate"
    )
    let es9Request = EUICCHTTPSClient.makeRequest(
        url: URL(string: "https://smdp.example.com/gsma/rsp2/es9plus/initiateAuthentication")!,
        headers: [
            (name: "Content-Type", value: "application/json"),
            (name: "Host", value: "attacker.example.com"),
            (name: "Content-Length", value: "999")
        ],
        body: Data("{}".utf8)
    ).flatMap { String(data: $0, encoding: .utf8) }
    try expect(
        es9Request == "POST /gsma/rsp2/es9plus/initiateAuthentication HTTP/1.1\r\n" +
            "Host: smdp.example.com\r\nContent-Length: 2\r\nConnection: close\r\n" +
            "Content-Type: application/json\r\n\r\n{}",
        "ES9+ HTTP request was not framed safely"
    )
    try expect(
        EUICCHTTPSClient.makeRequest(
            url: URL(string: "https://smdp.example.com/")!,
            headers: [(name: "X-Test", value: "a\r\nInjected: 1")],
            body: Data()
        ) == nil &&
            EUICCHTTPSClient.makeRequest(
                url: URL(string: "http://smdp.example.com/")!, headers: [], body: Data()
            ) == nil,
        "ES9+ HTTP request accepted header injection or plain HTTP"
    )
    func parsedES9(_ raw: String, closed: Bool = false) -> EUICCHTTPSClient.ParseResult {
        EUICCHTTPSClient.parseResponse(Data(raw.utf8), isComplete: closed)
    }
    func es9Response(_ status: Int, _ body: String) -> EUICCHTTPSClient.ParseResult {
        .complete(EUICCHTTPSClient.Response(status: status, body: Data(body.utf8)))
    }
    try expect(
        parsedES9("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"a\":1}") == es9Response(200, "{\"a\":1}") &&
            parsedES9("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"a\"") == .incomplete &&
            parsedES9("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"a\"", closed: true) == .invalid &&
            parsedES9("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n") == es9Response(204, "") &&
            parsedES9("HTTP/1.1 302 Found\r\nLocation: /x\r\nContent-Length: 0\r\n\r\n") == es9Response(302, ""),
        "ES9+ HTTP response with Content-Length was not parsed"
    )
    try expect(
        parsedES9("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4;ext=1\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n") ==
            es9Response(200, "Wikipedia") &&
            parsedES9("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n") == .incomplete &&
            parsedES9("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWikiX\r\n0\r\n\r\n") == .invalid,
        "ES9+ chunked HTTP response was not parsed"
    )
    try expect(
        parsedES9("HTTP/1.1 200 OK\r\n\r\nuntil-close") == .incomplete &&
            parsedES9("HTTP/1.1 200 OK\r\n\r\nuntil-close", closed: true) == es9Response(200, "until-close") &&
            parsedES9("SSH-2.0-OpenSSH\r\n\r\n") == .invalid,
        "ES9+ HTTP response framing was not validated"
    )
    let tlsHandshakeFailure = EUICCHTTPSClient.failure(for: .tls(errSSLBadCert))
    try expect(
        tlsHandshakeFailure.kind == .tlsTrust &&
            EUICCHTTPSClient.failure(for: .posix(.ETIMEDOUT)).kind == .timedOut &&
            EUICCHTTPSClient.failure(for: .posix(.ECONNREFUSED)).kind == .transport,
        "ES9+ Network.framework errors were not classified"
    )
    let timeoutFailure = EUICCHTTPFailure(error: URLError(.timedOut))
    try expect(
        timeoutFailure.kind == .timedOut && timeoutFailure.userMessage.contains("超时"),
        "eSIM HTTP timeout was not classified"
    )
    try expect(
        EUICCHTTPFailure(error: NSError(domain: "PrivateTransport", code: 7))
            .diagnosticCode == "transport:network:7",
        "eSIM HTTP diagnostics exposed an arbitrary error domain"
    )
    let downloadStageMessage =
        "eSIM download failed stage=initiate_authentication: HTTP transport failed"
    try expect(
        ESIMDownloadStage.extract(from: downloadStageMessage) == .initiateAuthentication &&
            ESIMDownloadStage.extract(from: "server message stage=private_value") == nil,
        "eSIM download failure stage parsing"
    )
    let cellularDefaultsName = "CellDockSelfTests.CellularPreferences.\(UUID().uuidString)"
    guard let cellularDefaults = UserDefaults(suiteName: cellularDefaultsName) else {
        throw SelfTestFailure.failed("unable to create isolated cellular preferences")
    }
    defer { cellularDefaults.removePersistentDomain(forName: cellularDefaultsName) }
    let cellularPreferences = CellularNetworkingPreferenceStore(
        defaults: cellularDefaults,
        key: "test.preferences",
        legacyKey: "test.legacy-preferences"
    )
    try expect(
        cellularPreferences.preferredMode(forModule: "867075070123456") == nil,
        "unknown module unexpectedly had a cellular preference"
    )
    try expect(
        CellularNetworkMode.defaultConnectionMode == .standby,
        "a new cellular module no longer defaults to keeping its connection"
    )
    cellularPreferences.setPreferredMode(.standby, forModule: "867075070123456")
    cellularPreferences.setPreferredMode(.preferred, forModule: "867075070654321")
    try expect(
        cellularPreferences.preferredMode(forModule: "867075070123456") == .standby &&
            cellularPreferences.preferredMode(forModule: "867075070654321") == .preferred,
        "per-module cellular preferences were not stored independently"
    )
    cellularDefaults.set(
        ["867075070999999": false, "867075070888888": true],
        forKey: "test.legacy-preferences"
    )
    // Migrating the v1 flag restores connectivity but never cellular priority:
    // that is an exclusive state and must stay an explicit user choice.
    try expect(
        cellularPreferences.preferredMode(forModule: "867075070999999") == .off &&
            cellularPreferences.preferredMode(forModule: "867075070888888") == .standby,
        "legacy Boolean cellular preferences were not migrated on read"
    )

    let moduleOneID = CellularModuleID(rawValue: "usb-location-1")
    let moduleTwoID = CellularModuleID(rawValue: "usb-location-2")
    let encodedModuleID = try JSONEncoder().encode(moduleOneID)
    let decodedModuleID = try JSONDecoder().decode(
        CellularModuleID.self,
        from: encodedModuleID
    )
    try expect(
        decodedModuleID == moduleOneID,
        "cellular module ID did not survive persistence"
    )

    // MARK: Multi-module cellular network mode regression matrix

    let moduleThreeID = CellularModuleID(rawValue: "usb-location-3")
    let allModuleIDs = [moduleOneID, moduleTwoID, moduleThreeID]

    func planMode(
        _ mode: CellularNetworkMode,
        for moduleID: CellularModuleID,
        from currentModes: [CellularModuleID: CellularNetworkMode],
        replacing replacementMode: CellularNetworkMode? = nil,
        moduleIDs: [CellularModuleID]? = nil
    ) -> CellularNetworkModePlanner.Outcome<CellularModuleID> {
        CellularNetworkModePlanner.plan(
            setting: mode,
            for: moduleID,
            moduleIDs: moduleIDs ?? allModuleIDs,
            currentModes: currentModes,
            replacingPreviousPreferredWith: replacementMode
        )
    }

    // Matrix 1: A preferred -> B preferred, A demoted to standby.
    let onePreferred: [CellularModuleID: CellularNetworkMode] = [
        moduleOneID: .preferred,
        moduleTwoID: .off,
        moduleThreeID: .off,
    ]
    try expect(
        planMode(.preferred, for: moduleTwoID, from: onePreferred) ==
            .needsPreferredConflictResolution(previousPreferredID: moduleOneID),
        "promoting a second module to cellular priority skipped the confirmation prompt"
    )
    try expect(
        planMode(.preferred, for: moduleTwoID, from: onePreferred, replacing: .standby) ==
            .apply([
                moduleOneID: .standby,
                moduleTwoID: .preferred,
                moduleThreeID: .off,
            ]),
        "resolving the priority conflict with 'keep connected' did not demote the old module"
    )

    // Matrix 2: A preferred -> B preferred, A fully off.
    try expect(
        planMode(.preferred, for: moduleTwoID, from: onePreferred, replacing: .off) ==
            .apply([
                moduleOneID: .off,
                moduleTwoID: .preferred,
                moduleThreeID: .off,
            ]),
        "resolving the priority conflict with 'turn off' did not disable the old module"
    )
    try expect(
        planMode(.preferred, for: moduleTwoID, from: onePreferred, replacing: .preferred) ==
            .needsPreferredConflictResolution(previousPreferredID: moduleOneID),
        "a second cellular priority module was accepted, breaking the single-preferred invariant"
    )

    // No confirmation is required for standby, off, self-demotion, or re-picking
    // the module that already owns cellular priority.
    try expect(
        planMode(.standby, for: moduleTwoID, from: onePreferred) ==
            .apply([
                moduleOneID: .preferred,
                moduleTwoID: .standby,
                moduleThreeID: .off,
            ]) &&
            planMode(.off, for: moduleTwoID, from: onePreferred) == .apply(onePreferred) &&
            planMode(.standby, for: moduleOneID, from: onePreferred) ==
            .apply([
                moduleOneID: .standby,
                moduleTwoID: .off,
                moduleThreeID: .off,
            ]) &&
            planMode(.preferred, for: moduleOneID, from: onePreferred) == .apply(onePreferred),
        "a cellular mode change that cannot conflict still demanded confirmation"
    )

    // Matrix 3: one preferred module plus several standby modules.
    let preferredPlusStandby: [CellularModuleID: CellularNetworkMode] = [
        moduleOneID: .preferred,
        moduleTwoID: .standby,
        moduleThreeID: .off,
    ]
    try expect(
        planMode(.standby, for: moduleThreeID, from: preferredPlusStandby) ==
            .apply([
                moduleOneID: .preferred,
                moduleTwoID: .standby,
                moduleThreeID: .standby,
            ]),
        "a third module could not join the standby set alongside a preferred module"
    )

    // Matrix 4: two standby modules, then a third becomes preferred without a prompt.
    let twoStandby: [CellularModuleID: CellularNetworkMode] = [
        moduleOneID: .standby,
        moduleTwoID: .standby,
        moduleThreeID: .off,
    ]
    try expect(
        planMode(.preferred, for: moduleThreeID, from: twoStandby) ==
            .apply([
                moduleOneID: .standby,
                moduleTwoID: .standby,
                moduleThreeID: .preferred,
            ]),
        "claiming cellular priority while no module owns it required confirmation"
    )

    // Matrix 5: turning one module off leaves the other two untouched.
    let preferredPlusTwoStandby: [CellularModuleID: CellularNetworkMode] = [
        moduleOneID: .preferred,
        moduleTwoID: .standby,
        moduleThreeID: .standby,
    ]
    try expect(
        planMode(.off, for: moduleTwoID, from: preferredPlusTwoStandby) ==
            .apply([
                moduleOneID: .preferred,
                moduleTwoID: .off,
                moduleThreeID: .standby,
            ]),
        "turning one cellular module off disturbed the other modules"
    )

    // Matrix 6: closing every module is a single transaction.
    try expect(
        CellularNetworkModePlanner.turningEverythingOff(
            moduleIDs: allModuleIDs,
            currentModes: preferredPlusTwoStandby
        ) == [
            moduleOneID: .off,
            moduleTwoID: .off,
            moduleThreeID: .off,
        ],
        "closing all cellular modules did not turn every module off at once"
    )

    // Matrix 9: a detached module can neither be retargeted nor promote its peers.
    try expect(
        planMode(
            .preferred,
            for: moduleOneID,
            from: preferredPlusTwoStandby,
            moduleIDs: [moduleTwoID, moduleThreeID]
        ) == .unknownModule,
        "a detached cellular module was still accepted as a mode change target"
    )
    try expect(
        CellularNetworkModePlanner.collapsingExtraPreferred(
            modes: [moduleTwoID: .standby, moduleThreeID: .standby],
            moduleIDs: [moduleTwoID, moduleThreeID],
            retaining: moduleOneID
        ) == [moduleTwoID: .standby, moduleThreeID: .standby],
        "removing the preferred module auto-promoted a standby module"
    )

    // Matrix 10: a restored configuration claiming two preferred modules is
    // repaired in favour of the previously selected primary module.
    let corruptedRestore: [CellularModuleID: CellularNetworkMode] = [
        moduleOneID: .preferred,
        moduleTwoID: .preferred,
        moduleThreeID: .standby,
    ]
    try expect(
        CellularNetworkModePlanner.collapsingExtraPreferred(
            modes: corruptedRestore,
            moduleIDs: allModuleIDs,
            retaining: moduleTwoID
        ) == [
            moduleOneID: .standby,
            moduleTwoID: .preferred,
            moduleThreeID: .standby,
        ],
        "restoring two preferred modules did not retain the previous primary module"
    )
    try expect(
        CellularNetworkModePlanner.collapsingExtraPreferred(
            modes: corruptedRestore,
            moduleIDs: allModuleIDs,
            retaining: nil
        ) == [
            moduleOneID: .preferred,
            moduleTwoID: .standby,
            moduleThreeID: .standby,
        ],
        "restoring two preferred modules without a hint did not fall back to the first module"
    )
    try expect(
        CellularNetworkModePlanner.normalizedModes(
            moduleIDs: allModuleIDs,
            currentModes: [moduleTwoID: .preferred],
            fallback: { _ in .defaultConnectionMode }
        ) == [
            moduleOneID: .standby,
            moduleTwoID: .preferred,
            moduleThreeID: .standby,
        ],
        "unknown cellular modules were not normalized to the default connection mode"
    )

    // Matrix 13: both entry points share one planner, so the SIM management page
    // and the menu bar card cannot diverge, and replaying a plan is idempotent.
    let planFromSIMPage = planMode(
        .preferred,
        for: moduleThreeID,
        from: preferredPlusTwoStandby,
        replacing: .standby
    )
    let planFromMenuBar = planMode(
        .preferred,
        for: moduleThreeID,
        from: preferredPlusTwoStandby,
        replacing: .standby
    )
    guard case let .apply(settledModes) = planFromSIMPage else {
        throw SelfTestFailure.failed("promoting a standby module to preferred did not produce a plan")
    }
    try expect(
        planFromSIMPage == planFromMenuBar &&
            settledModes == [
                moduleOneID: .standby,
                moduleTwoID: .standby,
                moduleThreeID: .preferred,
            ] &&
            planMode(.preferred, for: moduleThreeID, from: settledModes) ==
            .apply(settledModes),
        "the two cellular mode entry points disagreed or the plan was not idempotent"
    )

    // Every planned configuration must survive request validation and keep the
    // documented service order: preferred, then non-cellular, then standby.
    let locationIDsByModule: [CellularModuleID: UInt32] = [
        moduleOneID: 0x100,
        moduleTwoID: 0x200,
        moduleThreeID: 0x300,
    ]
    func request(
        for modes: [CellularModuleID: CellularNetworkMode]
    ) -> CellularNetworkConfigurationRequest {
        var preferred: UInt32?
        var standby: [UInt32] = []
        var off: [UInt32] = []
        for moduleID in allModuleIDs {
            guard let locationID = locationIDsByModule[moduleID] else { continue }
            switch modes[moduleID] ?? .off {
            case .preferred: preferred = locationID
            case .standby: standby.append(locationID)
            case .off: off.append(locationID)
            }
        }
        return CellularNetworkConfigurationRequest(
            preferredLocationID: preferred,
            standbyLocationIDs: standby,
            offLocationIDs: off
        )
    }
    let plannedConfigurations: [[CellularModuleID: CellularNetworkMode]] = [
        onePreferred,
        preferredPlusStandby,
        twoStandby,
        preferredPlusTwoStandby,
        settledModes,
        CellularNetworkModePlanner.turningEverythingOff(
            moduleIDs: allModuleIDs,
            currentModes: preferredPlusTwoStandby
        ),
    ]
    try expect(
        plannedConfigurations.allSatisfy { request(for: $0).isValid },
        "a planned multi-module configuration was rejected by request validation"
    )
    let allOffRequest = request(
        for: CellularNetworkModePlanner.turningEverythingOff(
            moduleIDs: allModuleIDs,
            currentModes: preferredPlusTwoStandby
        )
    )
    try expect(
        allOffRequest.preferredLocationID == nil &&
            allOffRequest.standbyLocationIDs.isEmpty &&
            allOffRequest.offLocationIDs == [0x100, 0x200, 0x300],
        "closing all cellular modules did not disable every module in one request"
    )

    let liveOrder = ["wifi", "ecm-1", "ethernet", "ecm-2", "ecm-3"]
    let liveCellularIDs: Set<String> = ["ecm-1", "ecm-2", "ecm-3"]
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            preferredServiceID: "ecm-3",
            standbyServiceIDs: ["ecm-1", "ecm-2"],
            originalOrder: liveOrder,
            cellularServiceIDs: liveCellularIDs
        ) == ["ecm-3", "wifi", "ethernet", "ecm-1", "ecm-2"],
        "promoting a standby module did not move it ahead of the non-cellular services"
    )
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            preferredServiceID: nil,
            standbyServiceIDs: [],
            originalOrder: liveOrder,
            cellularServiceIDs: liveCellularIDs
        ) == ["wifi", "ethernet", "ecm-1", "ecm-2", "ecm-3"],
        "closing all cellular modules did not restore the non-cellular services first"
    )
    try expect(
        CellularNetworkServiceOrderPolicy.appliedOrder(
            preferredServiceID: "ecm-1",
            standbyServiceIDs: ["ecm-3"],
            originalOrder: liveOrder,
            cellularServiceIDs: liveCellularIDs
        ) == ["ecm-1", "wifi", "ethernet", "ecm-3", "ecm-2"],
        "turning one module off did not keep it behind the remaining standby module"
    )

    // Desired-versus-actual reporting must distinguish all three modes so a
    // failed system hand-off is visible instead of silently accepted.
    let preferredStatus = CellularNetworkStatus(
        isEnabled: true,
        isPrioritized: true,
        isDemoted: false,
        isSystemPrimary: true
    )
    let demotedStatus = CellularNetworkStatus(
        isEnabled: true,
        isPrioritized: false,
        isDemoted: true
    )
    let disabledStatus = CellularNetworkStatus(isEnabled: false)
    try expect(
        CellularNetworkStartupPolicy.isApplied(.preferred, to: preferredStatus) &&
            !CellularNetworkStartupPolicy.isApplied(.standby, to: preferredStatus) &&
            !CellularNetworkStartupPolicy.isApplied(.off, to: preferredStatus) &&
            CellularNetworkStartupPolicy.isApplied(.standby, to: demotedStatus) &&
            !CellularNetworkStartupPolicy.isApplied(.preferred, to: demotedStatus) &&
            CellularNetworkStartupPolicy.isApplied(.off, to: disabledStatus) &&
            !CellularNetworkStartupPolicy.isApplied(.standby, to: disabledStatus),
        "cellular mode reporting confused preferred, standby, and off states"
    )
    let preferredButNotPrimary = CellularNetworkStatus(
        isEnabled: true,
        isPrioritized: false,
        isDemoted: false,
        isSystemPrimary: false
    )
    try expect(
        !CellularNetworkStartupPolicy.isApplied(.preferred, to: preferredButNotPrimary),
        "a module that failed to take over the default route was reported as preferred"
    )

    // Matrix 11: a DHCP-stage failure means the helper already committed the
    // configuration, so the app must still persist the requested modes.
    try expect(
        CellularNetworkFailureReason.dhcpTimeout.configurationWasApplied &&
            CellularNetworkFailureReason.linkInactive.configurationWasApplied &&
            !CellularNetworkFailureReason.other.configurationWasApplied,
        "a committed cellular configuration was treated as if nothing had been applied"
    )

    // Matrix 12: multiple ECM interfaces handing out the same private address.
    func conflictStatus(_ address: String?, router: String?) -> CellularNetworkStatus {
        CellularNetworkStatus(
            isEnabled: true,
            isHardwarePresent: true,
            ipv4Address: address,
            ipv4Router: router
        )
    }
    let duplicateAddressStatuses: [UInt32: CellularNetworkStatus] = [
        0x100: conflictStatus("192.168.225.2", router: "192.168.225.1"),
        0x200: conflictStatus("192.168.225.2", router: "192.168.225.1"),
        0x300: conflictStatus("10.24.16.8", router: "10.24.16.1"),
    ]
    let detectedConflicts = CellularNetworkConflictPolicy.issues(
        forStatusesByLocationID: duplicateAddressStatuses
    )
    try expect(
        detectedConflicts == [
            0x100: .duplicateAddress("192.168.225.2"),
            0x200: .duplicateAddress("192.168.225.2"),
        ],
        "identical ECM addresses across modules were not reported as an address conflict"
    )
    try expect(
        CellularNetworkConflictPolicy.issues(forStatusesByLocationID: [
            0x100: conflictStatus("192.168.225.24", router: "192.168.225.1"),
            0x200: conflictStatus("192.168.225.22", router: "192.168.225.1"),
        ]) == [
            0x100: .sharedSubnet("192.168.225.1"),
            0x200: .sharedSubnet("192.168.225.1"),
        ],
        "modules behind one gateway were not reported as sharing a subnet"
    )
    // QDC507 firmware pins its ECM gateway, so every multi-module setup shares a
    // subnet. Treating that as a fault would keep the warning indicator on
    // permanently, so only an identical address may count as a warning.
    try expect(
        CellularNetworkIssue.duplicateAddress("192.168.225.2").isWarning &&
            !CellularNetworkIssue.sharedSubnet("192.168.225.1").isWarning,
        "a shared cellular subnet was escalated to a configuration warning"
    )
    try expect(
        CellularNetworkConflictPolicy.issues(forStatusesByLocationID: [
            0x100: conflictStatus("192.168.225.2", router: "192.168.225.1"),
            0x200: conflictStatus("10.24.16.8", router: "10.24.16.1"),
        ]).isEmpty &&
            CellularNetworkConflictPolicy.issues(
                forStatusesByLocationID: duplicateAddressStatuses.filter { $0.key == 0x100 }
            ).isEmpty,
        "distinct cellular addresses were incorrectly flagged as conflicting"
    )
    var disabledDuplicate = conflictStatus("192.168.225.2", router: "192.168.225.1")
    disabledDuplicate.isEnabled = false
    var pendingDuplicate = conflictStatus(nil, router: nil)
    pendingDuplicate.isLinkActive = true
    try expect(
        CellularNetworkConflictPolicy.issues(forStatusesByLocationID: [
            0x100: conflictStatus("192.168.225.2", router: "192.168.225.1"),
            0x200: disabledDuplicate,
            0x300: pendingDuplicate,
        ]).isEmpty,
        "a disabled or lease-less module was counted as an address conflict"
    )

    let readyModule = CellularModuleSummary(
        id: moduleOneID,
        displayName: "模组 1",
        modem: ModemSnapshot(
            state: .connected,
            operatorName: "中国移动",
            accessTechnology: "5G",
            signalDBm: -72,
            simState: .ready,
            simICCID: "89860012345678901234"
        ),
        network: CellularNetworkStatus(isEnabled: true, isActive: true),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    try expect(
        readyModule.isCommunicationEligible &&
            !readyModule.isDataEligible &&
            readyModule.simSuffix == "1234" &&
            readyModule.selectorTitle == "模组 1 · 中国移动 · 5G",
        "ready cellular module presentation changed unexpectedly"
    )
    // A selector that is short of room puts the title on two lines, the
    // line's name over its carrier and network, instead of cutting it off.
    let dualSlotModule = CellularModuleSummary(
        id: moduleOneID,
        displayName: "模组 1",
        modem: ModemSnapshot(
            state: .connected,
            operatorName: "中国电信",
            accessTechnology: "LTE",
            simState: .ready,
            simSlot: 1,
            simSlotSwitchingSupported: true
        ),
        network: CellularNetworkStatus(isEnabled: true, isActive: true),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    let cardlessModule = CellularModuleSummary(
        id: moduleOneID,
        displayName: "模组 1",
        modem: ModemSnapshot(state: .connected),
        network: CellularNetworkStatus(isEnabled: true, isActive: true),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    try expect(
        readyModule.selectorLineTitle == "模组 1" && readyModule.selectorDetail == "中国移动 · 5G" &&
            dualSlotModule.selectorLineTitle == "模组 1 · 卡槽 1" &&
            dualSlotModule.selectorDetail == "中国电信 · LTE" &&
            dualSlotModule.selectorTitle == "模组 1 · 卡槽 1 · 中国电信 · LTE" &&
            cardlessModule.selectorLineTitle == "模组 1" && cardlessModule.selectorDetail == nil &&
            cardlessModule.selectorTitle == "模组 1",
        "the selector title does not split into the line's name and its carrier and network"
    )

    let dataReadyModule = CellularModuleSummary(
        id: moduleOneID,
        displayName: "模组 1",
        modem: ModemSnapshot(
            state: .connected,
            simState: .ready,
            usbNetMode: 1
        ),
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: true
    )
    try expect(
        dataReadyModule.isDataEligible,
        "SIM and ECM ready module was rejected as an internet route"
    )

    let noSIMModule = CellularModuleSummary(
        id: moduleTwoID,
        displayName: "模组 2",
        modem: ModemSnapshot(state: .connected, simState: .absent),
        network: CellularNetworkStatus(),
        cardKind: .unknown,
        isActiveSession: true,
        isPrimaryData: false
    )
    try expect(
        !noSIMModule.isCommunicationEligible && noSIMModule.statusText == "未插入 SIM",
        "module without SIM was allowed as a communication route"
    )

    let monitoredSIMModule = CellularModuleSummary(
        id: moduleTwoID,
        displayName: "模组 2",
        modem: ModemSnapshot(
            state: .connected,
            operatorName: "中国联通",
            simState: .ready,
            simICCID: "89860123456789005678"
        ),
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: false,
        isPrimaryData: false
    )
    try expect(
        monitoredSIMModule.statusText == "SIM 已就绪" &&
            monitoredSIMModule.simSuffix == "5678" &&
            !monitoredSIMModule.isCommunicationEligible,
        "auxiliary modem SIM monitoring was confused with communication ownership"
    )

    let disconnectedModule = CellularModuleSummary(
        id: CellularModuleID(rawValue: "usb-location-3"),
        displayName: "模组 3",
        modem: ModemSnapshot(),
        network: CellularNetworkStatus(),
        cardKind: .unknown,
        isActiveSession: false,
        isPrimaryData: true
    )
    try expect(
        !disconnectedModule.isCommunicationEligible &&
            disconnectedModule.statusText == "已断开" &&
            disconnectedModule.accessibilitySummary.contains("主上网"),
        "disconnected module role or status presentation regressed"
    )

    let retainedManagementSelection =
        CellularModuleSelectionPolicy.reconciledManagementSelection(
            current: moduleTwoID,
            available: [moduleOneID, moduleTwoID]
        )
    let fallbackManagementSelection =
        CellularModuleSelectionPolicy.reconciledManagementSelection(
            current: CellularModuleID(rawValue: "removed-module"),
            available: [moduleOneID, moduleTwoID]
        )
    try expect(
        retainedManagementSelection == moduleTwoID &&
            fallbackManagementSelection == moduleOneID &&
            CellularModuleSelectionPolicy.reconciledManagementSelection(
                current: moduleOneID,
                available: []
            ) == nil,
        "management selection did not remain stable or fall back safely"
    )
    let fallbackCommunicationID = CellularModuleID(rawValue: "usb-location-fallback")
    try expect(
        CommunicationModuleRoutingPolicy.resolvedModuleID(
            requested: moduleTwoID,
            current: moduleOneID,
            fallback: fallbackCommunicationID
        ) == moduleTwoID &&
            CommunicationModuleRoutingPolicy.resolvedModuleID(
                requested: nil,
                current: moduleOneID,
                fallback: fallbackCommunicationID
            ) == moduleOneID &&
            CommunicationModuleRoutingPolicy.resolvedModuleID(
                requested: nil,
                current: nil,
                fallback: fallbackCommunicationID
            ) == fallbackCommunicationID,
        "current communication module routing precedence regressed"
    )

    let callableModuleTwo = CellularModuleSummary(
        id: moduleTwoID,
        displayName: "模组 2",
        modem: ModemSnapshot(state: .connected, simState: .ready),
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    try expect(
        MenuBarStatusModuleSelectionPolicy.resolvedModuleID(
            isCellularNetworkingEnabled: true,
            primaryDataModuleID: moduleTwoID,
            currentCommunicationModuleID: moduleOneID,
            modules: [readyModule, callableModuleTwo]
        ) == moduleTwoID,
        "menu bar did not prefer the enabled cellular data module"
    )
    try expect(
        MenuBarStatusModuleSelectionPolicy.resolvedModuleID(
            isCellularNetworkingEnabled: false,
            primaryDataModuleID: moduleOneID,
            currentCommunicationModuleID: moduleTwoID,
            modules: [readyModule, callableModuleTwo]
        ) == moduleTwoID,
        "menu bar did not prefer the selected callable module when data was off"
    )
    try expect(
        MenuBarStatusModuleSelectionPolicy.resolvedModuleID(
            isCellularNetworkingEnabled: false,
            primaryDataModuleID: nil,
            currentCommunicationModuleID: moduleTwoID,
            modules: [readyModule, noSIMModule]
        ) == moduleOneID,
        "menu bar did not fall back to the first callable module"
    )
    try expect(
        MenuBarStatusModuleSelectionPolicy.resolvedModuleID(
            isCellularNetworkingEnabled: false,
            primaryDataModuleID: nil,
            currentCommunicationModuleID: nil,
            modules: [noSIMModule, disconnectedModule]
        ) == moduleTwoID,
        "menu bar did not fall back to the first physical module"
    )

    guard let throughput = NetworkThroughputCalculator.rates(
        previous: NetworkInterfaceByteCounters(
            received: UInt32.max - 49,
            sent: 1_000,
            uptime: 10
        ),
        current: NetworkInterfaceByteCounters(
            received: 50,
            sent: 3_000,
            uptime: 12
        )
    ) else {
        throw SelfTestFailure.failed(
            "network throughput calculator rejected a valid sample"
        )
    }
    try expect(
        throughput.downloadBytesPerSecond == 50 &&
            throughput.uploadBytesPerSecond == 1_000 &&
            NetworkSpeedFormatter.menuBarText(throughput).contains("↓") &&
            NetworkSpeedFormatter.menuBarText(throughput).contains("↑"),
        "network throughput calculation, rollover handling, or formatting regressed"
    )
    try expect(
        NetworkThroughputCalculator.rates(
            previous: NetworkInterfaceByteCounters(
                received: 2_000_000,
                sent: 3_000_000,
                uptime: 20
            ),
            current: NetworkInterfaceByteCounters(
                received: 100,
                sent: 200,
                uptime: 21
            )
        ) == nil,
        "an ECM counter reset was misreported as a multi-gigabyte throughput spike"
    )
    // Live speed history keeps the latest 60 samples, oldest first.
    var speedHistory = NetworkThroughputHistory()
    for second in 0..<75 {
        speedHistory.append(NetworkThroughput(
            downloadBytesPerSecond: Double(second),
            uploadBytesPerSecond: Double(second) / 2
        ))
    }
    try expect(
        speedHistory.samples.count == 60 &&
            speedHistory.samples.first?.downloadBytesPerSecond == 15 &&
            speedHistory.latest?.downloadBytesPerSecond == 74 &&
            speedHistory.peakBytesPerSecond == 74,
        "the 60-second speed history did not keep exactly the newest samples"
    )
    speedHistory.removeAll()
    try expect(speedHistory.samples.isEmpty && speedHistory.latest == nil, "the speed history did not reset")
    try expect(
        NetworkSpeedFormatter.byteCount(0) == "—" &&
            NetworkSpeedFormatter.byteCount(512) == "512 B" &&
            NetworkSpeedFormatter.byteCount(48_200_000).hasSuffix("MB") &&
            NetworkSpeedFormatter.compactPair(NetworkThroughput(
                downloadBytesPerSecond: 2_400_000,
                uploadBytesPerSecond: 320_000
            )).hasPrefix("↓"),
        "traffic amounts or compact speed pairs were formatted incorrectly"
    )

    // Per-proxy request history is a ring buffer, newest first.
    func requestRecord(_ target: String, _ outcome: SOCKSProxyRequestOutcome = .completed) -> SOCKSProxyRequestRecord {
        var record = SOCKSProxyRequestRecord(client: "192.168.1.31:50000")
        record.command = .tcpConnect
        record.target = target
        record.outcome = outcome
        record.endedAt = Date()
        return record
    }
    var requestHistory = SOCKSProxyRequestHistory(capacity: 3)
    for index in 1...5 { requestHistory.append(requestRecord("host\(index):443")) }
    try expect(
        requestHistory.count == 3 &&
            requestHistory.records.map(\.target) == ["host5:443", "host4:443", "host3:443"],
        "the request history ring buffer did not keep the newest entries in order"
    )
    requestHistory.removeAll()
    requestHistory.append(requestRecord("again:80"))
    try expect(
        requestHistory.records.map(\.target) == ["again:80"],
        "the request history did not restart cleanly after being cleared"
    )
    try expect(
        SOCKSProxyRequestHistory().capacity == 1_000,
        "a proxy must keep at most 1,000 requests"
    )

    // Connection errors map onto the outcome shown in the list.
    try expect(
        SOCKSProxyRequestOutcome.upstreamFailure(SOCKSDNSError.noAddresses) == .resolutionFailed &&
            SOCKSProxyRequestOutcome.upstreamFailure(SOCKSDNSError.timedOut) == .resolutionFailed &&
            SOCKSProxyRequestOutcome.upstreamFailure(
                BoundSocketError.systemCall(operation: "connect", code: ECONNREFUSED)
            ) == .connectionRefused &&
            SOCKSProxyRequestOutcome.upstreamFailure(
                BoundSocketError.systemCall(operation: "connect", code: ETIMEDOUT)
            ) == .timedOut &&
            SOCKSProxyRequestOutcome.upstreamFailure(
                BoundSocketError.systemCall(operation: "connect", code: ENETUNREACH)
            ) == .networkUnreachable &&
            SOCKSProxyRequestOutcome.upstreamFailure(
                BoundSocketError.systemCall(operation: "connect", code: EHOSTUNREACH)
            ) == .hostUnreachable &&
            SOCKSProxyRequestOutcome.upstreamFailure(
                BoundSocketError.interfaceNotFound("en9")
            ) == .hostUnreachable,
        "upstream connection errors were mapped to the wrong request outcome"
    )
    try expect(
        !SOCKSProxyRequestOutcome.completed.isFailure &&
            !SOCKSProxyRequestOutcome.disconnected.isFailure &&
            !SOCKSProxyRequestOutcome.inProgress.isFailure &&
            SOCKSProxyRequestOutcome.authenticationFailed.isFailure &&
            SOCKSProxyRequestOutcome.sessionLimitReached.isFailure &&
            SOCKSProxyRequestOutcome.handshakeTimedOut.isFailure,
        "the failure filter classifies request outcomes incorrectly"
    )
    try expect(
        SOCKSProxyRequestFormatting.endpoint(.ipv4([10, 0, 0, 5]), port: 8080) == "10.0.0.5:8080" &&
            SOCKSProxyRequestFormatting.endpoint(.domain("github.com"), port: 443) == "github.com:443" &&
            SOCKSProxyRequestFormatting.endpoint(
                .ipv6([0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [1]),
                port: 53
            ) == "[2001:db8::1]:53",
        "request destinations were formatted incorrectly"
    )

    // Byte counts accumulate per session; the first outcome wins.
    let requestTracker = SOCKSProxyRequestTracker(record: SOCKSProxyRequestRecord(client: "127.0.0.1:1"))
    requestTracker.setRequest(command: .udpAssociate, target: nil)
    requestTracker.noteUDPDestination(target: "8.8.8.8:53", resolvedAddress: "8.8.8.8")
    requestTracker.noteUDPDestination(target: "1.1.1.1:53", resolvedAddress: "1.1.1.1")
    requestTracker.noteUDPDestination(target: "8.8.8.8:53", resolvedAddress: "8.8.8.8")
    requestTracker.addDownloaded(1_000)
    requestTracker.addUploaded(250)
    requestTracker.addDownloaded(24)
    let liveRequest = requestTracker.current
    try expect(
        liveRequest.isActive && liveRequest.downloadedBytes == 1_024 &&
            liveRequest.uploadedBytes == 250 && liveRequest.destinationCount == 2 &&
            liveRequest.target == "8.8.8.8:53",
        "a running request did not accumulate its traffic and destinations"
    )
    requestTracker.finish(.disconnected)
    let finishedRequest = requestTracker.finish(.completed)
    try expect(
        finishedRequest.outcome == .disconnected && finishedRequest.endedAt != nil,
        "a later teardown overwrote the reason a request ended"
    )
    var probeRecord = SOCKSProxyRequestRecord(client: "x")
    probeRecord.outcome = .completed
    var failedLogin = SOCKSProxyRequestRecord(client: "x")
    failedLogin.outcome = .authenticationFailed
    try expect(
        !probeRecord.isWorthKeeping && failedLogin.isWorthKeeping,
        "a connection that never asked for anything was kept, or a failed login was dropped"
    )

    // Totals keep counting when history recording is off or cleared, so the
    // per-proxy speed stays correct.
    let requestLog = SOCKSProxyRequestLog(capacity: 10, recordsHistory: false)
    var archived = requestRecord("a:1")
    archived.downloadedBytes = 700
    archived.uploadedBytes = 300
    requestLog.archive(archived)
    try expect(
        requestLog.snapshot(active: []).history.isEmpty &&
            requestLog.snapshot(active: []).totalDownloadedBytes == 700,
        "a request was kept although history recording was off, or its bytes were lost"
    )
    requestLog.isRecordingHistory = true
    requestLog.archive(archived)
    requestLog.archive(requestRecord("b:2", .connectionRefused))
    let withActive = requestLog.snapshot(active: [requestTracker])
    try expect(
        withActive.history.map(\.target) == ["b:2", "a:1"] &&
            withActive.active.count == 1 &&
            withActive.totalDownloadedBytes == 1_400 + 1_024 &&
            withActive.totalUploadedBytes == 600 + 250,
        "the request snapshot did not combine history, running requests and totals"
    )
    requestLog.clearHistory()
    try expect(
        requestLog.snapshot(active: []).history.isEmpty &&
            requestLog.snapshot(active: []).totalDownloadedBytes == 1_400,
        "clearing the history must not reset the traffic totals"
    )

    var proxyRate = SOCKSProxyTrafficRateTracker()
    try expect(
        proxyRate.rate(downloaded: 1_000, uploaded: 100, uptime: 10) == nil,
        "the first per-proxy sample must only set the baseline"
    )
    let secondRate = proxyRate.rate(downloaded: 5_000, uploaded: 300, uptime: 12)
    try expect(
        secondRate?.downloadBytesPerSecond == 2_000 && secondRate?.uploadBytesPerSecond == 100,
        "the per-proxy speed was not derived from the byte totals"
    )
    try expect(
        proxyRate.rate(downloaded: 10, uploaded: 10, uptime: 13) == .zero,
        "shrinking totals produced a negative per-proxy speed"
    )

    try expect(
        ModuleVoiceInitializationRetryPolicy.delay(forCompletedAttempts: 0) == 2 &&
            ModuleVoiceInitializationRetryPolicy.delay(forCompletedAttempts: 1) == 5 &&
            ModuleVoiceInitializationRetryPolicy.delay(forCompletedAttempts: 4) == 60 &&
            ModuleVoiceInitializationRetryPolicy.delay(forCompletedAttempts: 5) == nil,
        "module voice initialization retry schedule changed unexpectedly"
    )
    let appErrorText = L10n.error(
        "QDC507 通话组件尚不可用：%@",
        underlying: ADBWire.ProtocolError.invalidHeader
    )
    try expect(
        appErrorText.contains("ADB 消息头无效。") && !appErrorText.contains("错误代码"),
        "L10n.error dropped AppLocalizedError description: \(appErrorText)"
    )
    let externalErrorText = L10n.error(
        "QDC507 通话组件尚不可用：%@",
        underlying: NSError(domain: "ExternalTestDomain", code: 42)
    )
    try expect(
        externalErrorText.contains("ExternalTestDomain") && externalErrorText.contains("42"),
        "L10n.error did not keep domain/code reference for external error: \(externalErrorText)"
    )
    let busyWithOwnerRetry = ModuleVoiceInitializationRetryPolicy.busyMessage(
        ownerName: "adb",
        processID: 3587,
        retryAttempt: 2
    )
    let busyWithoutOwnerRetry = ModuleVoiceInitializationRetryPolicy.busyMessage(
        ownerName: nil,
        processID: nil,
        retryAttempt: 3
    )
    let busyWithOwnerFinal = ModuleVoiceInitializationRetryPolicy.busyMessage(
        ownerName: "adb",
        processID: 3587,
        retryAttempt: nil
    )
    let busyWithoutOwnerFinal = ModuleVoiceInitializationRetryPolicy.busyMessage(
        ownerName: nil,
        processID: nil,
        retryAttempt: nil
    )
    try expect(
        busyWithOwnerRetry?.contains("adb") == true &&
            busyWithOwnerRetry?.contains("3587") == true &&
            busyWithOwnerRetry?.contains("2/5") == true &&
            busyWithoutOwnerRetry?.contains("3/5") == true &&
            busyWithOwnerFinal?.contains("adb") == true &&
            busyWithOwnerFinal?.contains("3587") == true &&
            busyWithOwnerFinal?.contains("结束占用并重试") == true &&
            busyWithoutOwnerFinal == nil,
        "ADB interface busy messages did not format owner and retry state as expected"
    )
    try expect(
        !NetworkAddressClassifier.isUsableIPv4("169.254.10.30"),
        "self-assigned IPv4 address was treated as usable cellular data"
    )
    try expect(
        NetworkAddressClassifier.isUsableIPv4("192.168.225.25"),
        "valid ECM DHCP address was rejected"
    )
    try expect(
        !NetworkAddressClassifier.isUsableIPv4("127.0.0.1") &&
            !NetworkAddressClassifier.isUsableIPv4("not-an-address") &&
            !NetworkAddressClassifier.isUsableIPv4("300.1.1.1"),
        "invalid or local-only IPv4 address was accepted"
    )
    let inactiveLinkResult = CellularNetworkActionResult.failure(
        "ECM link inactive",
        reason: .linkInactive
    )
    try expect(
        inactiveLinkResult.failureReason == .linkInactive &&
            inactiveLinkResult.displayResult == .failure("ECM link inactive"),
        "link-inactive network failure lost its recovery reason"
    )
    try expect(
        CellularNetworkActionResult.success("ready").failureReason == nil &&
            CellularNetworkActionResult.success("ready").displayResult == .success("ready"),
        "successful network action was mapped to a failure"
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ),
        "inactive ECM link did not request recovery"
    )

    // A module kept on standby is just as much the user's connection as the
    // preferred one, so a dead link there must still be repaired. Only a module
    // that is meant to be off is skipped.
    try expect(
        CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            desiredMode: .standby,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ),
        "a standby module with a dead ECM link was excluded from recovery"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            desiredMode: .off,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ),
        "a module the user turned off was still scheduled for link recovery"
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldRestartModule(
            network: recoverableNetwork,
            modem: recoverableModem,
            desiredMode: .standby,
            hasCall: false,
            completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
            alreadyRestarted: false
        ) &&
            !CellularLinkRecoveryPolicy.shouldRestartModule(
                network: recoverableNetwork,
                modem: recoverableModem,
                desiredMode: .off,
                hasCall: false,
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
                alreadyRestarted: false
            ),
        "module restart ignored the module's desired cellular mode"
    )

    // A faulty module often blips active for a few seconds after a power cycle.
    // Clearing the restart guard on that blip would re-arm the restart path and
    // leave a chronically broken module re-enumerating USB forever.
    let restartMoment = Date(timeIntervalSince1970: 1_800_000_000)
    try expect(
        CellularLinkRecoveryPolicy.canClearRestartGuard(
            lastRestart: nil,
            now: restartMoment
        ) &&
            !CellularLinkRecoveryPolicy.canClearRestartGuard(
                lastRestart: restartMoment,
                now: restartMoment.addingTimeInterval(30)
            ) &&
            CellularLinkRecoveryPolicy.canClearRestartGuard(
                lastRestart: restartMoment,
                now: restartMoment.addingTimeInterval(
                    CellularLinkRecoveryPolicy.restartCooldown
                )
            ),
        "a brief post-restart blip re-armed the module restart path"
    )

    // An inactive link must ride the backoff ladder before a power cycle, or a
    // module that is merely slow to rejoin its internal bridge gets restarted on
    // the very first failure and the three-attempt budget never applies.
    try expect(
        !CellularLinkRecoveryPolicy.shouldEscalateToRestart(
            reason: .linkInactive,
            completedAttempts: 0
        ) &&
            !CellularLinkRecoveryPolicy.shouldEscalateToRestart(
                reason: .linkInactive,
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts - 1
            ) &&
            CellularLinkRecoveryPolicy.shouldEscalateToRestart(
                reason: .linkInactive,
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts
            ),
        "an inactive ECM link skipped the soft-recovery ladder and restarted the module"
    )
    // A DHCP timeout means the link already carries traffic, so more link repair
    // cannot help and the restart stays immediate.
    try expect(
        CellularLinkRecoveryPolicy.shouldEscalateToRestart(
            reason: .dhcpTimeout,
            completedAttempts: 0
        ) &&
            !CellularLinkRecoveryPolicy.shouldEscalateToRestart(
                reason: .other,
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts
            ),
        "restart escalation ignored the failure reason"
    )

    // An enabled service without carrier used to fall through to `.starting`,
    // so a module that could never connect claimed to be "connecting" forever.
    // Nothing populates the per-module `lastError`, so `.failed` was unreachable
    // and this fallback was the only outcome.
    let readyModemForLink = registeredModem
    let carrierlessService = CellularNetworkStatus(
        isEnabled: true,
        isActive: false,
        isLinkActive: false,
        isHardwarePresent: true
    )
    try expect(
        CellularDataConnectionPolicy.state(
            modem: readyModemForLink,
            network: carrierlessService,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false,
            isRetryingLink: true
        ) == .linkDown(isRetrying: true),
        "a module with no ECM carrier was still reported as connecting"
    )
    try expect(
        CellularDataConnectionPolicy.state(
            modem: configurationRequiredModem,
            network: carrierlessService,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false,
            isRetryingLink: true
        ) == .linkDown(isRetrying: true),
        "a configuration requirement hid an enabled ECM service with no carrier"
    )
    try expect(
        CellularDataConnectionPolicy.state(
            modem: readyModemForLink,
            network: carrierlessService,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false,
            isRetryingLink: false
        ) == .linkDown(isRetrying: false),
        "a module that stopped retrying was not distinguished from one still trying"
    )
    // A carrier that is up but has no lease yet is genuinely connecting.
    var carryingWithoutLease = carrierlessService
    carryingWithoutLease.isLinkActive = true
    try expect(
        CellularDataConnectionPolicy.state(
            modem: readyModemForLink,
            network: carryingWithoutLease,
            isPresentedEnabled: true,
            isChangingNetwork: false,
            isRecovering: false
        ) == .starting,
        "a live ECM carrier waiting for DHCP was misreported as a dead link"
    )
    // In-flight work and an explicit error still win over the new branch.
    try expect(
        CellularDataConnectionPolicy.state(
            modem: readyModemForLink,
            network: carrierlessService,
            isPresentedEnabled: true,
            isChangingNetwork: true,
            isRecovering: false
        ) == .starting &&
            CellularDataConnectionPolicy.state(
                modem: readyModemForLink,
                network: carrierlessService,
                isPresentedEnabled: false,
                isChangingNetwork: false,
                isRecovering: false
            ) == .disabled,
        "the dead-link branch overrode an in-flight change or a disabled module"
    )
    try expect(
        CellularLinkRecoveryPolicy.isRetrying(completedAttempts: 0, hasRestarted: false) &&
            CellularLinkRecoveryPolicy.isRetrying(
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
                hasRestarted: false
            ) &&
            !CellularLinkRecoveryPolicy.isRetrying(
                completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
                hasRestarted: true
            ),
        "retry reporting did not account for the remaining restart budget"
    )

    // The helper's restore data must never be read by a build that predates its
    // format. Adding optional fields is already tolerated by Codable, so the
    // version guards the downgrade direction: an older helper reading a newer
    // file could otherwise restore the user's service order with the wrong
    // semantics. Files written before versioning read as 0 and stay usable.
    try expect(
        NetworkHelperStateCompatibility.canInterpret(version: nil) &&
            NetworkHelperStateCompatibility.canInterpret(version: 0) &&
            NetworkHelperStateCompatibility.canInterpret(
                version: NetworkHelperStateCompatibility.currentVersion
            ) &&
            !NetworkHelperStateCompatibility.canInterpret(
                version: NetworkHelperStateCompatibility.currentVersion + 1
            ),
        "helper state compatibility accepted a file it cannot interpret"
    )

    // Only a real address conflict may be reported as a port conflict. Mapping
    // every listener failure to that state hid a listener that could not be
    // created at all and sent the diagnosis in the wrong direction.
    try expect(
        SOCKSProxyListenerFailure.state(
            posixCode: EADDRINUSE, description: "EADDRINUSE", port: 1080
        ) == .failedPortInUse(1080) &&
            SOCKSProxyListenerFailure.state(
                posixCode: EADDRNOTAVAIL, description: "EADDRNOTAVAIL", port: 1080
            ) == .failedPortInUse(1080) &&
            SOCKSProxyListenerFailure.state(
                posixCode: EINVAL, description: "EINVAL", port: 1080
            ) == .failedToStart("EINVAL") &&
            SOCKSProxyListenerFailure.state(
                posixCode: nil, description: "boom", port: 1080
            ) == .failedToStart("boom"),
        "a listener failure that was not an address conflict was reported as a port conflict"
    )

    // An idle relay socket must report "nothing yet" as a state. Folding it into
    // an error tore down every connection that stayed quiet for ten seconds,
    // which broke SSH, WebSocket and HTTP keep-alive.
    try expect(
        BoundSocketReadResult.wouldBlock != .endOfStream &&
            BoundSocketReadResult.data(Data([1, 2])) != .wouldBlock &&
            BoundSocketReadResult.data(Data([1, 2])) == .data(Data([1, 2])),
        "non-blocking read states were not distinguishable"
    )

    // A handshake buffer is a Data slice by the time the second and third phases
    // decode: Data.removeFirst only advances startIndex instead of reindexing,
    // so decoders that assumed zero-based subscripts read past the end and
    // trapped. Every decoder must therefore work from an offset slice, which is
    // exactly how it is fed in production.
    func slicedTail(_ prefix: [UInt8], _ payload: [UInt8]) -> Data {
        var buffer = Data(prefix + payload)
        buffer.removeFirst(prefix.count)
        return buffer
    }
    let methodsPrefix: [UInt8] = [0x05, 0x01, 0x02]

    let slicedMethods = slicedTail(methodsPrefix, [0x05, 0x02, 0x00, 0x02])
    try expect(slicedMethods.startIndex != 0, "the sliced fixture was not actually offset")
    let decodedSlicedMethods = try SOCKSProtocol.decodeMethodSelection(slicedMethods)
    try expect(
        decodedSlicedMethods.methods == [0x00, 0x02] &&
            decodedSlicedMethods.consumedByteCount == 4,
        "method selection could not be decoded from an offset buffer"
    )

    // 0x01 VER, 4-byte username "user", 4-byte password "pass"
    let credentialBytes: [UInt8] = [0x01, 0x04] + Array("user".utf8)
        + [0x04] + Array("pass".utf8)
    let decodedSlicedCredentials = try SOCKSProtocol.decodeUsernamePassword(
        slicedTail(methodsPrefix, credentialBytes)
    )
    try expect(
        decodedSlicedCredentials.username == "user" &&
            decodedSlicedCredentials.password == "pass" &&
            decodedSlicedCredentials.consumedByteCount == credentialBytes.count,
        "username and password could not be decoded from an offset buffer"
    )

    let ipv4RequestBytes: [UInt8] = [0x05, 0x01, 0x00, 0x01, 93, 184, 216, 34, 0x01, 0xBB]
    let decodedSlicedRequest = try SOCKSProtocol.decodeRequest(
        slicedTail(methodsPrefix, ipv4RequestBytes)
    )
    try expect(
        decodedSlicedRequest.command == SOCKSCommand.connect.rawValue &&
            decodedSlicedRequest.address == .ipv4([93, 184, 216, 34]) &&
            decodedSlicedRequest.port == 443 &&
            decodedSlicedRequest.consumedByteCount == ipv4RequestBytes.count,
        "a CONNECT request could not be decoded from an offset buffer"
    )

    let domainRequestBytes: [UInt8] = [0x05, 0x01, 0x00, 0x03, 0x0B]
        + Array("example.com".utf8) + [0x00, 0x50]
    let decodedSlicedDomain = try SOCKSProtocol.decodeRequest(
        slicedTail(methodsPrefix, domainRequestBytes)
    )
    try expect(
        decodedSlicedDomain.address == .domain("example.com") &&
            decodedSlicedDomain.port == 80,
        "a domain CONNECT request could not be decoded from an offset buffer"
    )

    // Truncation must still be reported rather than read out of bounds.
    for truncated in 1 ..< credentialBytes.count {
        do {
            _ = try SOCKSProtocol.decodeUsernamePassword(
                slicedTail(methodsPrefix, Array(credentialBytes.prefix(truncated)))
            )
            throw SelfTestFailure.failed(
                "a truncated credential buffer of \(truncated) bytes was accepted"
            )
        } catch is SOCKSProtocolError {
            continue
        }
    }
    for truncated in 1 ..< domainRequestBytes.count {
        do {
            _ = try SOCKSProtocol.decodeRequest(
                slicedTail(methodsPrefix, Array(domainRequestBytes.prefix(truncated)))
            )
            throw SelfTestFailure.failed(
                "a truncated request buffer of \(truncated) bytes was accepted"
            )
        } catch is SOCKSProtocolError {
            continue
        }
    }
    // A pre-versioning file must still decode, so every field stays optional.
    let legacyHelperState = try JSONDecoder().decode(
        NetworkHelperState.self,
        from: Data(#"{"serviceRecordsByLocation":{}}"#.utf8)
    )
    try expect(
        legacyHelperState.version == nil &&
            NetworkHelperStateCompatibility.canInterpret(version: legacyHelperState.version),
        "a helper state file written before versioning was rejected"
    )
    let roundTrippedHelperState = try JSONDecoder().decode(
        NetworkHelperState.self,
        from: try JSONEncoder().encode(NetworkHelperState.empty)
    )
    try expect(
        roundTrippedHelperState == NetworkHelperState.empty,
        "empty helper state did not survive a round trip"
    )

    // The helper cannot see the module's internal bridge, so a service that is
    // enabled but not carrying traffic still needs its link prepared. Gating
    // preparation on "service disabled" alone left exactly that case stranded.
    let enabledButDeadLink = CellularNetworkStatus(
        isEnabled: true,
        isLinkActive: false,
        isHardwarePresent: true
    )
    var enabledAndCarrying = enabledButDeadLink
    enabledAndCarrying.isLinkActive = true
    let disabledService = CellularNetworkStatus(isEnabled: false, isLinkActive: false)
    try expect(
        CellularLinkRecoveryPolicy.needsLinkPreparation(enabledButDeadLink) &&
            CellularLinkRecoveryPolicy.needsLinkPreparation(disabledService) &&
            !CellularLinkRecoveryPolicy.needsLinkPreparation(enabledAndCarrying),
        "an enabled module with an inactive ECM link was not prepared before use"
    )
    var activeNetwork = recoverableNetwork
    activeNetwork.isActive = true
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: activeNetwork,
            modem: recoverableModem,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ),
        "active cellular network requested recovery"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: true,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ),
        "active call allowed ECM recovery"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: false,
            isChangingNetwork: true,
            isInFlight: false,
            completedAttempts: 0
        ),
        "ECM recovery raced an in-flight network change"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts
        ),
        "ECM recovery ignored its attempt limit"
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldRestartModule(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: false,
            completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
            alreadyRestarted: false
        ),
        "exhausted soft recovery did not request one controlled module restart"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldRestartModule(
            network: recoverableNetwork,
            modem: recoverableModem,
            hasCall: false,
            completedAttempts: CellularLinkRecoveryPolicy.maximumAttempts,
            alreadyRestarted: true
        ),
        "cellular recovery requested a second automatic module restart"
    )
    try expect(
        CellularLinkRecoveryPolicy.delayNanoseconds(completedAttempts: 0) == 3_000_000_000 &&
            CellularLinkRecoveryPolicy.delayNanoseconds(completedAttempts: 1) == 15_000_000_000 &&
            CellularLinkRecoveryPolicy.delayNanoseconds(completedAttempts: 2) == 30_000_000_000,
        "ECM recovery backoff changed unexpectedly"
    )

    // SOCKS5 method negotiation must consume exactly one frame and preserve
    // pipelined bytes for the authentication or request phase.
    let methodFrame = Data([0x05, 0x02, 0x00, 0x02, 0xAA])
    let methods = try SOCKSProtocol.decodeMethodSelection(methodFrame)
    try expect(
        methods.methods == [0x00, 0x02] && methods.consumedByteCount == 4,
        "SOCKS5 method negotiation did not preserve a pipelined frame"
    )
    try expect(
        SOCKSProtocol.encodeMethodSelectionResponse(.usernamePassword) == Data([0x05, 0x02]) &&
            SOCKSProtocol.encodeMethodSelectionResponse(.noAcceptableMethods) == Data([0x05, 0xFF]),
        "SOCKS5 method selection response was encoded incorrectly"
    )

    let authFrame = Data([0x01, 0x04]) + Data("user".utf8) +
        Data([0x06]) + Data("secret".utf8) + Data([0xBB])
    let credentials = try SOCKSProtocol.decodeUsernamePassword(authFrame)
    try expect(
        credentials.username == "user" && credentials.password == "secret" &&
            credentials.consumedByteCount == authFrame.count - 1,
        "SOCKS5 username/password frame was decoded incorrectly"
    )
    try expect(
        SOCKSProtocol.encodeUsernamePasswordResponse(succeeded: true) == Data([0x01, 0x00]) &&
            SOCKSProtocol.encodeUsernamePasswordResponse(succeeded: false) == Data([0x01, 0x01]),
        "SOCKS5 authentication response was encoded incorrectly"
    )

    let ipv4Request = try SOCKSProtocol.decodeRequest(Data([
        0x05, 0x01, 0x00, 0x01, 192, 0, 2, 1, 0x01, 0xBB,
    ]))
    try expect(
        ipv4Request.command == SOCKSCommand.connect.rawValue &&
            ipv4Request.address == .ipv4([192, 0, 2, 1]) &&
            ipv4Request.port == 443 && ipv4Request.consumedByteCount == 10,
        "SOCKS5 IPv4 CONNECT request was decoded incorrectly"
    )

    let domainBytes = Array("example.com".utf8)
    let domainRequest = try SOCKSProtocol.decodeRequest(
        Data([0x05, 0x01, 0x00, 0x03, UInt8(domainBytes.count)] + domainBytes + [0x00, 0x50])
    )
    try expect(
        domainRequest.address == .domain("example.com") && domainRequest.port == 80,
        "SOCKS5 domain CONNECT request was decoded incorrectly"
    )

    let ipv6Address = Array(0..<16).map(UInt8.init)
    let ipv6Request = try SOCKSProtocol.decodeRequest(
        Data([0x05, 0x01, 0x00, 0x04] + ipv6Address + [0x14, 0xE9])
    )
    try expect(
        ipv6Request.address == .ipv6(ipv6Address) && ipv6Request.port == 5353,
        "SOCKS5 IPv6 CONNECT request was decoded incorrectly"
    )

    let reply = try SOCKSProtocol.encodeReply(
        .succeeded,
        boundAddress: .ipv4([10, 12, 34, 34]),
        boundPort: 1080
    )
    try expect(
        reply == Data([0x05, 0x00, 0x00, 0x01, 10, 12, 34, 34, 0x04, 0x38]),
        "SOCKS5 CONNECT response was encoded incorrectly"
    )

    let udpPayload = Data([
        0x00, 0x00, 0x00, 0x01, 203, 0, 113, 7, 0x11, 0x94, 0xde, 0xad,
    ])
    let udpDatagram = try SOCKSProtocol.decodeUDPDatagram(udpPayload)
    try expect(
        udpDatagram.address == .ipv4([203, 0, 113, 7]) &&
            udpDatagram.port == 4500 && udpDatagram.payload == Data([0xde, 0xad]),
        "SOCKS5 UDP datagram was decoded incorrectly"
    )
    let encodedUDPDatagram = try SOCKSProtocol.encodeUDPDatagram(udpDatagram)
    try expect(
        encodedUDPDatagram == udpPayload,
        "SOCKS5 UDP datagram encoding did not round-trip"
    )
    do {
        _ = try SOCKSProtocol.decodeUDPDatagram(
            Data([0x00, 0x00, 0x01, 0x01, 127, 0, 0, 1, 0x00, 0x35])
        )
        throw SelfTestFailure.failed("fragmented SOCKS5 UDP datagram was accepted")
    } catch SOCKSProtocolError.fragmentedUDPDatagram(1) {
        // Expected: RFC 1928 fragmentation is deliberately unsupported.
    }

    let truncatedSOCKSFrames: [Data] = [
        Data(),
        Data([0x05]),
        Data([0x05, 0x02, 0x00]),
    ]
    for frame in truncatedSOCKSFrames {
        do {
            _ = try SOCKSProtocol.decodeMethodSelection(frame)
            throw SelfTestFailure.failed("truncated SOCKS5 method frame was accepted")
        } catch SOCKSProtocolError.incomplete {
            // Expected.
        }
    }
    do {
        _ = try SOCKSProtocol.decodeRequest(Data([0x04, 0x01, 0x00, 0x01]))
        throw SelfTestFailure.failed("SOCKS4 request was accepted")
    } catch SOCKSProtocolError.invalidVersion(0x04) {
        // Expected.
    }
    do {
        _ = try SOCKSProtocol.decodeRequest(Data([0x05, 0x01, 0x01, 0x01]))
        throw SelfTestFailure.failed("SOCKS5 request with nonzero RSV was accepted")
    } catch SOCKSProtocolError.invalidReservedByte(0x01) {
        // Expected.
    }
    do {
        _ = try SOCKSProtocol.decodeRequest(Data([0x05, 0x01, 0x00, 0x09]))
        throw SelfTestFailure.failed("SOCKS5 request with unknown ATYP was accepted")
    } catch SOCKSProtocolError.invalidAddressType(0x09) {
        // Expected.
    }
    do {
        _ = try SOCKSProtocol.decodeUsernamePassword(Data([0x01, 0x00]))
        throw SelfTestFailure.failed("SOCKS5 authentication accepted an empty username")
    } catch SOCKSProtocolError.invalidLength {
        // Expected.
    }

    let primaryProxyID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    let backupProxyID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    let otherProxyID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!
    let newProxyDraft = SOCKSProxyConfiguration.newDraft(
        moduleIMEI: "860000000000000",
        port: 1080
    )
    try expect(
        newProxyDraft.name.isEmpty &&
            !newProxyDraft.isEnabled &&
            newProxyDraft.listenScope == .loopback &&
            newProxyDraft.authentication == .none,
        "a new SOCKS proxy was given a default name or enabled automatically"
    )
    let primaryProxy = SOCKSProxyConfiguration(
        id: primaryProxyID,
        name: "移动主力",
        moduleIMEI: "860000000000001",
        listenScope: .loopback,
        port: 1080,
        isEnabled: true,
        authentication: .usernamePassword(username: "user")
    )
    let encodedProxy = try JSONEncoder().encode(primaryProxy)
    let decodedProxy = try JSONDecoder().decode(
        SOCKSProxyConfiguration.self,
        from: encodedProxy
    )
    try expect(
        decodedProxy == primaryProxy,
        "SOCKS proxy configuration did not survive persistence round trip"
    )

    try expect(
        SOCKSProxyPortAllocator.nextAvailable(used: []) == 1080 &&
            SOCKSProxyPortAllocator.nextAvailable(used: [1080, 1081, 1083]) == 1082,
        "SOCKS proxy port allocator did not select the first free port"
    )
    let exhaustedProxyPorts = Set(SOCKSProxyPortAllocator.base...UInt16.max)
    try expect(
        SOCKSProxyPortAllocator.nextAvailable(used: exhaustedProxyPorts) == nil,
        "SOCKS proxy port allocator did not report exhaustion"
    )
    let backupProxy = SOCKSProxyConfiguration(
        id: backupProxyID,
        name: "移动备用",
        moduleIMEI: primaryProxy.moduleIMEI,
        listenScope: .loopback,
        port: 1080,
        isEnabled: false,
        authentication: .none
    )
    let otherProxy = SOCKSProxyConfiguration(
        id: otherProxyID,
        name: "联通备用",
        moduleIMEI: "860000000000002",
        listenScope: .loopback,
        port: 1081,
        isEnabled: true,
        authentication: .none
    )
    try expect(
        SOCKSProxyPortAllocator.conflicts(in: [primaryProxy, backupProxy, otherProxy]) == [
            primaryProxyID, backupProxyID,
        ],
        "SOCKS proxy port conflict detection missed a disabled reservation or included a free port"
    )

    var readyProxyNetwork = CellularNetworkStatus(
        isEnabled: true,
        isLinkActive: true,
        isHardwarePresent: true
    )
    try expect(
        SOCKSProxyRunPolicy.shouldListen(
            isEnabled: true,
            mode: .standby,
            network: readyProxyNetwork
        ) && SOCKSProxyRunPolicy.shouldListen(
            isEnabled: true,
            mode: .preferred,
            network: readyProxyNetwork
        ),
        "SOCKS proxy did not run for both enabled cellular modes"
    )
    try expect(
        !SOCKSProxyRunPolicy.shouldListen(
            isEnabled: true,
            mode: .off,
            network: readyProxyNetwork
        ) && SOCKSProxyRunPolicy.stoppedState(
            isEnabled: true,
            mode: .off,
            network: readyProxyNetwork
        ) == .stoppedCellularDisabled,
        "SOCKS proxy remained available while cellular networking was off"
    )
    readyProxyNetwork.isLinkActive = false
    try expect(
        !SOCKSProxyRunPolicy.shouldListen(
            isEnabled: true,
            mode: .standby,
            network: readyProxyNetwork
        ) && SOCKSProxyRunPolicy.stoppedState(
            isEnabled: true,
            mode: .standby,
            network: readyProxyNetwork
        ) == .stoppedLinkDown,
        "SOCKS proxy did not fail closed when the ECM link dropped"
    )
    readyProxyNetwork.isLinkActive = true
    readyProxyNetwork.isEnabled = false
    try expect(
        !SOCKSProxyRunPolicy.shouldListen(
            isEnabled: true,
            mode: .standby,
            network: readyProxyNetwork
        ) && SOCKSProxyRunPolicy.stoppedState(
            isEnabled: true,
            mode: .standby,
            network: readyProxyNetwork
        ) == .stoppedCellularDisabled,
        "SOCKS proxy remained available while its network service was disabled"
    )
    try expect(
        SOCKSProxyRunPolicy.stoppedState(
            isEnabled: false,
            mode: .off,
            network: nil
        ) == .disabled && SOCKSProxyRunPolicy.stoppedState(
            isEnabled: true,
            mode: .standby,
            network: nil
        ) == .stoppedModuleOffline,
        "SOCKS proxy stopped-state precedence changed"
    )

    let dnsServers = CellularDNSStateParser.serverAddresses(from: [
        "ServerAddresses": [
            "192.168.225.1",
            " 2001:db8::53 ",
            "192.168.225.1",
            "",
        ],
    ])
    try expect(
        dnsServers == ["192.168.225.1", "2001:db8::53"] &&
            CellularDNSStateParser.serverAddresses(from: nil).isEmpty &&
            CellularDNSStateParser.serverAddresses(from: ["ServerAddresses": "invalid"]).isEmpty,
        "cellular DNS state was not normalized and deduplicated"
    )
    try expect(
        SOCKSDNSResolver.serverCandidates(advertised: ["192.168.225.1", "8.8.8.8"]) ==
            ["192.168.225.1", "8.8.8.8", "8.8.4.4"] &&
            SOCKSDNSResolver.serverCandidates(advertised: []).starts(with: ["8.8.8.8"]),
        "SOCKS DNS fallback ordering or deduplication changed"
    )

    let bindingSnapshot = SOCKSModuleNetworkBindingSnapshot(
        moduleID: CellularModuleID(rawValue: "usb-location:00100000"),
        moduleIMEI: primaryProxy.moduleIMEI,
        serviceID: "service-1",
        bsdName: "en11",
        ipv4Address: "192.168.225.20",
        ipv6Address: nil,
        dnsServers: dnsServers
    )
    try expect(
        bindingSnapshot.moduleIMEI == primaryProxy.moduleIMEI &&
            bindingSnapshot.bsdName == "en11" &&
            bindingSnapshot.dnsServers == dnsServers,
        "SOCKS module network binding snapshot lost runtime identity"
    )

    let loopbackIndex = if_nametoindex("lo0")
    // A client can close between readiness and a write. This must become an
    // ordinary EPIPE path instead of terminating CellDock with SIGPIPE.
    SOCKSSignalSafety.install()
    try expect(raise(SIGPIPE) == 0, "SIGPIPE safety handler was not installed")
    try expect(loopbackIndex != 0, "test host has no loopback interface")
    let localVoWiFiProxy = VoWiFiUpstreamProxySnapshot(
        id: UUID(),
        name: "local",
        host: "127.0.0.1",
        port: 6153,
        username: nil,
        password: nil
    )
    let remoteVoWiFiProxy = VoWiFiUpstreamProxySnapshot(
        id: UUID(),
        name: "remote",
        host: "192.0.2.10",
        port: 1080,
        username: nil,
        password: nil
    )
    try expect(
        localVoWiFiProxy.usesLoopbackEndpoint &&
            !remoteVoWiFiProxy.usesLoopbackEndpoint,
        "VoWiFi proxy probe did not distinguish loopback from outer endpoints"
    )
    let boundIPv4TCP = try BoundSocket(family: .ipv4, kind: .tcp, bsdName: "lo0")
    let actualIPv4BoundIndex = try boundIPv4TCP.currentBoundInterfaceIndex()
    try expect(
        boundIPv4TCP.interfaceIndex == loopbackIndex &&
            actualIPv4BoundIndex == loopbackIndex,
        "IPv4 TCP socket was not bound to the requested interface"
    )
    do {
        try boundIPv4TCP.connect(to: .domain("example.com"), port: 443)
        throw SelfTestFailure.failed("bound socket accepted a domain through the system resolver")
    } catch BoundSocketError.domainRequiresResolution {
        // Expected.
    }
    boundIPv4TCP.close()
    do {
        _ = try boundIPv4TCP.currentBoundInterfaceIndex()
        throw SelfTestFailure.failed("closed bound socket remained usable")
    } catch BoundSocketError.systemCall(operation: "getsockopt", code: EBADF) {
        // Expected.
    }

    let boundIPv6UDP = try BoundSocket(family: .ipv6, kind: .udp, bsdName: "lo0")
    let actualIPv6BoundIndex = try boundIPv6UDP.currentBoundInterfaceIndex()
    try expect(
        actualIPv6BoundIndex == loopbackIndex,
        "IPv6 UDP socket was not bound to the requested interface"
    )
    do {
        _ = try BoundSocket(
            family: .ipv4,
            kind: .tcp,
            bsdName: "celldock-interface-does-not-exist"
        )
        throw SelfTestFailure.failed("unknown interface produced an unbound fallback socket")
    } catch BoundSocketError.interfaceNotFound("celldock-interface-does-not-exist") {
        // Expected.
    }

    let dnsQuery = try SOCKSDNSCodec.encodeQuery(name: "example.com", type: .a, id: 0x1234)
    try expect(
        dnsQuery == Data([
            0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x07, 0x65, 0x78, 0x61,
            0x6d, 0x70, 0x6c, 0x65, 0x03, 0x63, 0x6f, 0x6d,
            0x00, 0x00, 0x01, 0x00, 0x01,
        ]),
        "DNS A query encoding changed"
    )
    var dnsAResponse = Array(dnsQuery)
    dnsAResponse[2] = 0x81
    dnsAResponse[3] = 0x80
    dnsAResponse[6] = 0x00
    dnsAResponse[7] = 0x01
    dnsAResponse += [
        0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
        0x00, 0x3c, 0x00, 0x04, 93, 184, 216, 34,
    ]
    let decodedDNSA = try SOCKSDNSCodec.decodeResponse(
        Data(dnsAResponse), expectedID: 0x1234, type: .a
    )
    let decodedDNSAWithTTL = try SOCKSDNSCodec.decodeResponseWithTTL(
        Data(dnsAResponse), expectedID: 0x1234, type: .a
    )
    try expect(
        decodedDNSA == [.ipv4([93, 184, 216, 34])] &&
            decodedDNSAWithTTL.minimumTTL == 60,
        "DNS compressed A response was decoded incorrectly"
    )
    let dnsCache = SOCKSDNSCache()
    let cacheNow = Date(timeIntervalSince1970: 1_800_000_000)
    dnsCache.insert(
        decodedDNSA,
        domain: "Example.COM.",
        type: .a,
        bsdName: "en11",
        ttl: 60,
        now: cacheNow
    )
    try expect(
        dnsCache.addresses(
            domain: "example.com", type: .a, bsdName: "en11",
            now: cacheNow.addingTimeInterval(59)
        ) == decodedDNSA &&
            dnsCache.addresses(
                domain: "example.com", type: .a, bsdName: "en12",
                now: cacheNow.addingTimeInterval(1)
            ) == nil &&
            dnsCache.addresses(
                domain: "example.com", type: .a, bsdName: "en11",
                now: cacheNow.addingTimeInterval(60)
            ) == nil,
        "SOCKS DNS cache ignored expiry or module-interface isolation"
    )
    var dnsAAAAResponse = Array(try SOCKSDNSCodec.encodeQuery(
        name: "example.com", type: .aaaa, id: 0x4321
    ))
    dnsAAAAResponse[2] = 0x81
    dnsAAAAResponse[3] = 0x80
    dnsAAAAResponse[7] = 0x01
    let exampleIPv6: [UInt8] = [
        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
    ]
    dnsAAAAResponse += [
        0xc0, 0x0c, 0x00, 0x1c, 0x00, 0x01, 0, 0, 0, 60, 0, 16,
    ] + exampleIPv6
    let decodedDNSAAAA = try SOCKSDNSCodec.decodeResponse(
        Data(dnsAAAAResponse), expectedID: 0x4321, type: .aaaa
    )
    try expect(
        decodedDNSAAAA == [.ipv6(exampleIPv6)],
        "DNS AAAA response was decoded incorrectly"
    )
    var nxdomainResponse = Array(dnsQuery)
    nxdomainResponse[2] = 0x81
    nxdomainResponse[3] = 0x83
    do {
        _ = try SOCKSDNSCodec.decodeResponse(
            Data(nxdomainResponse), expectedID: 0x1234, type: .a
        )
        throw SelfTestFailure.failed("DNS NXDOMAIN response was accepted")
    } catch SOCKSDNSError.nameError {
        // Expected.
    }
    do {
        _ = try SOCKSDNSCodec.decodeResponse(
            Data(dnsAResponse.dropLast()), expectedID: 0x1234, type: .a
        )
        throw SelfTestFailure.failed("truncated DNS response was accepted")
    } catch SOCKSDNSError.truncated {
        // Expected.
    }

    let voWiFiSession = "1f4b9c2ad0e34f6f9b1c7d2e5a8f0b31"

    let voWiFiMissingHost = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=0
    running=0
    reason=control-host-missing
    """)
    guard case .unsupported = VoWiFiSessionState(
        status: voWiFiMissingHost, expectedSessionID: nil
    ) else {
        throw SelfTestFailure.failed("a module without a vowifi-go control host was accepted")
    }
    try expect(
        VoWiFiSessionState(status: voWiFiMissingHost, expectedSessionID: nil).pollInterval == nil,
        "an unsupported module kept polling the shared ADB control channel"
    )

    let voWiFiOldProtocol = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=2
    supported=1
    running=1
    phase=ready
    ims_ready=1
    """)
    try expect(
        !voWiFiOldProtocol.isSupported,
        "an incompatible vowifi-go control protocol was accepted"
    )

    let voWiFiStopped = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=0
    phase=stopped
    """)
    try expect(
        VoWiFiSessionState(status: voWiFiStopped, expectedSessionID: nil) == .stopped,
        "a stopped vowifi-go runtime was not reported as stopped"
    )

    // A module with no WLAN radio is the normal case for the SOCKS transport;
    // readiness must never depend on a module-side Wi-Fi link.
    let voWiFiRegistered = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=1
    session=\(voWiFiSession)
    phase=ready
    dataplane_mode=userspace
    sim_ready=true
    access_ready=true
    tunnel_ready=true
    ims_ready=true
    reg_status=200
    last_reason=registered
    """)
    try expect(
        voWiFiRegistered.isSupported &&
            voWiFiRegistered.registrationStatus == 200 &&
            VoWiFiSessionState(
                status: voWiFiRegistered, expectedSessionID: voWiFiSession
            ) == .registered(voWiFiRegistered),
        "a fully registered vowifi-go session was not reported as registered"
    )

    // The same reply, but started by a previous CellDock launch: its SOCKS5
    // relay no longer exists, so it must never render as healthy.
    try expect(
        VoWiFiSessionState(
            status: voWiFiRegistered, expectedSessionID: "other-session"
        ) == .desynchronized(voWiFiRegistered),
        "a foreign vowifi-go session was accepted as our own"
    )

    let voWiFiTunnelPending = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=1
    session=\(voWiFiSession)
    phase=sim_ready
    dataplane_mode=userspace
    sim_ready=1
    access_ready=1
    tunnel_ready=0
    ims_ready=0
    """)
    try expect(
        VoWiFiSessionState(
            status: voWiFiTunnelPending, expectedSessionID: voWiFiSession
        ) == .establishingTunnel(voWiFiTunnelPending),
        "vowifi-go SWu establishment was not reported"
    )

    let voWiFiRegisteringIMS = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=1
    session=\(voWiFiSession)
    phase=sim_ready
    dataplane_mode=userspace
    sim_ready=1
    access_ready=1
    tunnel_ready=1
    ims_ready=0
    """)
    try expect(
        VoWiFiSessionState(
            status: voWiFiRegisteringIMS, expectedSessionID: voWiFiSession
        ) == .registeringIMS(voWiFiRegisteringIMS),
        "vowifi-go IMS registration was not reported"
    )

    // engine/swu rejects SOCKSNATTTransport unless the dataplane is userspace,
    // so a kernel-XFRM host can never carry this transport.
    let voWiFiKernelDataplane = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=1
    session=\(voWiFiSession)
    phase=ready
    dataplane_mode=kernel
    sim_ready=1
    access_ready=1
    tunnel_ready=1
    ims_ready=1
    """)
    guard case .failed = VoWiFiSessionState(
        status: voWiFiKernelDataplane, expectedSessionID: voWiFiSession
    ) else {
        throw SelfTestFailure.failed("a kernel dataplane was accepted for the SOCKS5 transport")
    }

    let voWiFiFaulted = VoWiFiRuntimeStatus.parse(keyValueOutput: """
    protocol=4
    supported=1
    running=1
    session=\(voWiFiSession)
    phase=error
    dataplane_mode=userspace
    sim_ready=1
    access_ready=0
    last_error_class=swu_proxy
    last_reason=socks-udp-associate-rejected
    """)
    try expect(
        VoWiFiSessionState(
            status: voWiFiFaulted, expectedSessionID: voWiFiSession
        ) == .failed("socks-udp-associate-rejected"),
        "a faulted vowifi-go runtime was not surfaced with its redacted reason"
    )

    let voWiFiStartCommand = try VoWiFiRuntimeControl.startCommand(VoWiFiSessionRequest(
        sessionID: voWiFiSession,
        proxyURL: "socks5://vowifi:s3cret@192.168.225.34:52001"
    ))
    try expect(
        !voWiFiStartCommand.contains("--proxy") &&
            voWiFiStartCommand.contains("\"$tool\" start <<'") &&
            voWiFiStartCommand.contains("proxy=socks5://vowifi:s3cret@192.168.225.34:52001"),
        "the vowifi-go session credential was not delivered on stdin"
    )
    try expect(
        VoWiFiRuntimeControl.statusCommand.contains("celldock-vowifi-go") &&
            !VoWiFiRuntimeControl.statusCommand.contains("wfc_ims_enabled") &&
            !VoWiFiRuntimeControl.statusCommand.contains("wlan"),
        "the VoWiFi probe still reaches for a module-side WLAN backend"
    )

    do {
        _ = try VoWiFiRuntimeControl.startCommand(VoWiFiSessionRequest(
            sessionID: voWiFiSession,
            proxyURL: "socks5://vowifi:pass@host:1080\nCELLDOCK_VOWIFI_\(voWiFiSession.uppercased().prefix(24))"
        ))
        throw SelfTestFailure.failed("a session payload was allowed to close its own heredoc")
    } catch VoWiFiControlError.unsafeConfiguration {
        // Expected.
    }

    // Issue #15: the network helper install prompt must not repeat.
    var installPolicy = NetworkHelperInstallPolicy(
        helperBuildVersion: 15,
        declinedHelperBuildVersion: nil
    )
    try expect(
        installPolicy.decision(for: .automatic) == .prompt &&
            installPolicy.decision(for: .userInitiated) == .prompt,
        "first helper request did not prompt"
    )
    try expect(
        installPolicy.decision(for: .passive) == .suppressed(.passiveRequest),
        "a passive helper request may prompt"
    )
    installPolicy.record(.cancelled, for: .automatic)
    try expect(
        installPolicy.decision(for: .automatic) == .suppressed(.declined),
        "automatic request prompted again after a cancel"
    )
    try expect(
        installPolicy.decision(for: .userInitiated) == .prompt,
        "user-initiated request could not retry after a cancel"
    )
    try expect(
        installPolicy.isDeclined && installPolicy.declinedHelperBuildVersion == 15,
        "cancel was not recorded as a decline of this helper build"
    )
    try expect(
        installPolicy.decision(for: .passive) == .suppressed(.passiveRequest),
        "a passive helper request may prompt after a cancel"
    )

    var failedPolicy = NetworkHelperInstallPolicy(helperBuildVersion: 15, declinedHelperBuildVersion: nil)
    failedPolicy.record(.failed("boom"), for: .automatic)
    try expect(
        failedPolicy.decision(for: .automatic) == .suppressed(.failed("boom")),
        "automatic request prompted again after a failed install"
    )
    try expect(
        failedPolicy.decision(for: .userInitiated) == .prompt,
        "user-initiated request could not retry after a failed install"
    )
    try expect(!failedPolicy.isDeclined, "a failed install was treated as a decline")

    var unusablePolicy = NetworkHelperInstallPolicy(helperBuildVersion: 15, declinedHelperBuildVersion: nil)
    unusablePolicy.record(.installedButUnusable("rejected"), for: .userInitiated)
    try expect(
        unusablePolicy.decision(for: .automatic) == .suppressed(.installedButUnusable("rejected")) &&
            unusablePolicy.decision(for: .userInitiated) == .suppressed(.installedButUnusable("rejected")) &&
            unusablePolicy.decision(for: .passive) == .suppressed(.passiveRequest),
        "someone was prompted again after an installed-but-unusable helper"
    )

    var readyPolicy = NetworkHelperInstallPolicy(helperBuildVersion: 15, declinedHelperBuildVersion: nil)
    readyPolicy.record(.installedAndReady, for: .automatic)
    try expect(
        readyPolicy.decision(for: .automatic) == .suppressed(.alreadyAttempted) &&
            readyPolicy.decision(for: .userInitiated) == .prompt,
        "a second automatic install was allowed in the same session"
    )

    // A persisted decline survives a fresh policy (a new launch)...
    var relaunchedPolicy = NetworkHelperInstallPolicy(
        helperBuildVersion: 15,
        declinedHelperBuildVersion: installPolicy.declinedHelperBuildVersion
    )
    try expect(
        relaunchedPolicy.decision(for: .automatic) == .suppressed(.declined) &&
            relaunchedPolicy.decision(for: .userInitiated) == .prompt,
        "a persisted decline did not suppress automatic prompts after relaunch"
    )
    // ...an automatic success does not clear it, a user-initiated one does.
    var automaticSuccess = relaunchedPolicy
    automaticSuccess.record(.installedAndReady, for: .automatic)
    try expect(automaticSuccess.isDeclined, "an automatic install cleared the user's decline")
    relaunchedPolicy.record(.installedAndReady, for: .userInitiated)
    try expect(
        relaunchedPolicy.declinedHelperBuildVersion == nil && !relaunchedPolicy.isDeclined,
        "a successful user-initiated install did not clear the decline"
    )
    let afterClear = NetworkHelperInstallPolicy(
        helperBuildVersion: 15,
        declinedHelperBuildVersion: relaunchedPolicy.declinedHelperBuildVersion
    )
    try expect(afterClear.decision(for: .automatic) == .prompt, "a cleared decline still suppressed prompts")

    // A decline of an older helper build does not block a newer helper.
    let upgradedPolicy = NetworkHelperInstallPolicy(helperBuildVersion: 16, declinedHelperBuildVersion: 15)
    try expect(
        !upgradedPolicy.isDeclined && upgradedPolicy.decision(for: .automatic) == .prompt,
        "a decline for an older helper build suppressed the new helper"
    )

    // A status query that finds no helper must not show a session nobody
    // started as a runtime failure, and must not report a session that should
    // be running as stopped.
    try expect(
        VoWiFiSessionState.whenHelperNotReady(runningRequested: false, message: "no helper") == .stopped,
        "a missing helper was shown as a VoWiFi runtime failure"
    )
    try expect(
        VoWiFiSessionState.whenHelperNotReady(runningRequested: true, message: "no helper") ==
            .failed("no helper"),
        "a missing helper reported a requested VoWiFi session as stopped"
    )

    // SOCKS proxy client snippets (Surge / Clash / URL).
    var lanClientProxy = SOCKSProxyConfiguration.newDraft(moduleIMEI: "861234567890123", port: 1080)
    lanClientProxy.name = "Office"
    lanClientProxy.listenScope = .lan
    lanClientProxy.authentication = .usernamePassword(username: "alice")
    let lanClient = SOCKSProxyClientConfig(
        configuration: lanClientProxy,
        host: SOCKSProxyClientConfig.host(for: .lan, lanAddress: "192.168.1.20"),
        password: "s3cret"
    )
    try expect(
        lanClient.url == "socks5://alice@192.168.1.20:1080" && !lanClient.url.contains("s3cret"),
        "SOCKS proxy URL included the password or the wrong host"
    )
    try expect(
        lanClient.surgeLine() == "Office = socks5, 192.168.1.20, 1080, alice, s3cret, udp-relay=true",
        "Surge line for an authenticated LAN proxy was wrong: \(lanClient.surgeLine())"
    )
    try expect(
        lanClient.surgeLine(revealPassword: false) ==
            "Office = socks5, 192.168.1.20, 1080, alice, ••••••••, udp-relay=true",
        "Surge preview did not mask the password"
    )
    try expect(
        lanClient.clashYAML() == """
        - name: Office
          type: socks5
          server: 192.168.1.20
          port: 1080
          username: alice
          password: s3cret
          udp: true
        """,
        "Clash YAML for an authenticated LAN proxy was wrong: \(lanClient.clashYAML())"
    )
    try expect(
        lanClient.clashYAML(revealPassword: false).contains("password: ••••••••") &&
            !lanClient.clashYAML(revealPassword: false).contains("s3cret"),
        "Clash preview did not mask the password"
    )
    try expect(
        lanClient.snippet(.address, revealPassword: true) == lanClient.url &&
            lanClient.snippet(.surge) == lanClient.surgeLine() &&
            lanClient.snippet(.clash) == lanClient.clashYAML(),
        "SOCKS proxy snippet dispatch returned the wrong format"
    )

    var loopbackClientProxy = SOCKSProxyConfiguration.newDraft(moduleIMEI: "861234567890123", port: 1081)
    loopbackClientProxy.name = "Local"
    let loopbackClient = SOCKSProxyClientConfig(
        configuration: loopbackClientProxy,
        host: SOCKSProxyClientConfig.host(for: .loopback, lanAddress: "192.168.1.20"),
        password: "ignored"
    )
    try expect(
        loopbackClient.url == "socks5://127.0.0.1:1081" &&
            loopbackClient.surgeLine() == "Local = socks5, 127.0.0.1, 1081, udp-relay=true" &&
            loopbackClient.clashYAML() == """
            - name: Local
              type: socks5
              server: 127.0.0.1
              port: 1081
              udp: true
            """,
        "unauthenticated loopback proxy snippets were wrong"
    )
    try expect(
        SOCKSProxyClientConfig.host(for: .lan, lanAddress: nil) == "0.0.0.0",
        "LAN proxy without a known address did not fall back to 0.0.0.0"
    )

    let awkwardClient = SOCKSProxyClientConfig(
        name: "#HK, 5G = fast\n\"x\"",
        host: "10.0.0.2",
        port: 1082,
        credentials: .init(username: "bob smith", password: "p,a\"ss")
    )
    try expect(
        awkwardClient.surgeLine() ==
            "＃HK， 5G ＝ fast \"x\" = socks5, 10.0.0.2, 1082, \"bob smith\", \"p,a\"ss\", udp-relay=true",
        "Surge proxy name or credentials were not neutralised: \(awkwardClient.surgeLine())"
    )
    try expect(
        awkwardClient.clashYAML().hasPrefix("- name: \"#HK, 5G = fast \\\"x\\\"\"\n") &&
            awkwardClient.clashYAML().contains("  username: \"bob smith\"\n") &&
            awkwardClient.clashYAML().contains("  password: \"p,a\\\"ss\"\n"),
        "Clash YAML did not quote special characters: \(awkwardClient.clashYAML())"
    )
    try expect(
        SOCKSProxyClientConfig.yamlScalar("123456") == "\"123456\"" &&
            SOCKSProxyClientConfig.yamlScalar("true") == "\"true\"" &&
            SOCKSProxyClientConfig.yamlScalar("1e10") == "\"1e10\"" &&
            SOCKSProxyClientConfig.yamlScalar("香港-01") == "香港-01" &&
            SOCKSProxyClientConfig.yamlScalar("a\\b") == "\"a\\\\b\"",
        "YAML scalars that YAML would misread were not quoted"
    )
    try expect(
        SOCKSProxyClientConfig(name: "  ", host: "127.0.0.1", port: 1080, credentials: nil)
            .surgeLine().hasPrefix("CellDock = ") &&
            SOCKSProxyClientConfig(
                name: "x", host: "127.0.0.1", port: 1080,
                credentials: .init(username: "a@b:c", password: "p")
            ).url == "socks5://a%40b%3Ac@127.0.0.1:1080",
        "blank proxy name fallback or URL username encoding was wrong"
    )

    try expect(
        LocalNetworkAddress.isPrivateIPv4("10.1.2.3") &&
            LocalNetworkAddress.isPrivateIPv4("172.16.0.1") &&
            LocalNetworkAddress.isPrivateIPv4("172.31.255.255") &&
            LocalNetworkAddress.isPrivateIPv4("192.168.0.9") &&
            !LocalNetworkAddress.isPrivateIPv4("172.32.0.1") &&
            !LocalNetworkAddress.isPrivateIPv4("8.8.8.8") &&
            !LocalNetworkAddress.isPrivateIPv4("169.254.1.1") &&
            !LocalNetworkAddress.isPrivateIPv4("192.168.1"),
        "private IPv4 classification was wrong"
    )
    try expect(
        LocalNetworkAddress.preferredLANAddress(from: [
            (interface: "en5", address: "192.168.2.4"),
            (interface: "utun3", address: "10.8.0.2"),
            (interface: "en0", address: "192.168.1.20"),
        ]) == "192.168.1.20" &&
            LocalNetworkAddress.preferredLANAddress(from: [
                (interface: "en10", address: "10.0.0.10"),
                (interface: "en2", address: "10.0.0.2"),
                (interface: "en0", address: "100.64.0.1"),
            ]) == "10.0.0.2" &&
            LocalNetworkAddress.preferredLANAddress(from: [
                (interface: "bridge0", address: "192.168.64.1"),
            ]) == nil,
        "LAN address preference was wrong"
    )

    let generatedProxyPassword = SOCKSProxyPasswordGenerator.generate()
    try expect(
        generatedProxyPassword.count == 16 &&
            generatedProxyPassword.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } &&
            generatedProxyPassword != SOCKSProxyPasswordGenerator.generate(),
        "generated proxy password was not 16 random alphanumeric characters"
    )


    // MARK: Module link recovery strategies

    // The RM520N-GL has no ADB bridge to repair, but it is no longer left
    // without any recovery: the configuration is re-applied once and then the
    // module is restarted. A module nobody verified still gets nothing.
    let recoveryQDC = ModemSnapshot(state: .connected, usbIdentity: "2c7c:0125", usbNetMode: 1)
    let recoveryRM520 = ModemSnapshot(state: .connected, usbIdentity: "2C7C:0801", usbNetMode: 1)
    let recoveryUnknown = ModemSnapshot(state: .connected, usbIdentity: "2C7C:0802", usbNetMode: 1)
    try expect(
        CellularLinkRecoveryPolicy.repairStrategy(for: recoveryQDC) == .moduleBridge &&
            CellularLinkRecoveryPolicy.repairStrategy(for: recoveryRM520) == .moduleRestart &&
            CellularLinkRecoveryPolicy.repairStrategy(for: recoveryUnknown) == nil &&
            CellularLinkRecoveryPolicy.repairStrategy(for: ModemSnapshot()) == nil,
        "link repair strategy did not follow the USB identity"
    )
    try expect(
        CellularLinkRecoveryPolicy.supportsAutomaticRecovery(recoveryQDC) &&
            CellularLinkRecoveryPolicy.supportsAutomaticRecovery(recoveryRM520) &&
            !CellularLinkRecoveryPolicy.supportsAutomaticRecovery(recoveryUnknown) &&
            !CellularLinkRecoveryPolicy.supportsModuleRepair(recoveryRM520),
        "automatic recovery support was wrong, or the ADB bridge repair leaked to the RM520N-GL"
    )
    let deadLinkNetwork = CellularNetworkStatus(
        serviceID: "service",
        bsdName: "en19",
        isEnabled: true,
        isActive: false,
        isLinkActive: false,
        isHardwarePresent: true
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldAttempt(
            network: deadLinkNetwork,
            modem: recoveryRM520,
            desiredMode: .standby,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0
        ) &&
            !CellularLinkRecoveryPolicy.shouldAttempt(
                network: deadLinkNetwork,
                modem: recoveryUnknown,
                desiredMode: .standby,
                hasCall: false,
                isChangingNetwork: false,
                isInFlight: false,
                completedAttempts: 0
            ),
        "a dead RM520N-GL link was not scheduled for recovery, or an unverified module was"
    )
    try expect(
        !CellularLinkRecoveryPolicy.shouldAttempt(
            network: deadLinkNetwork,
            modem: recoveryRM520,
            desiredMode: .standby,
            hasCall: false,
            isChangingNetwork: false,
            isInFlight: false,
            completedAttempts: 0,
            isSystemAsleep: true
        ) &&
            !CellularLinkRecoveryPolicy.shouldAttempt(
                network: deadLinkNetwork,
                modem: recoveryRM520,
                desiredMode: .standby,
                hasCall: false,
                isChangingNetwork: false,
                isInFlight: false,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts
            ),
        "link recovery ran while the Mac was asleep or beyond the restart strategy's budget"
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldRestartModule(
            network: deadLinkNetwork,
            modem: recoveryRM520,
            desiredMode: .standby,
            hasCall: false,
            completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
            alreadyRestarted: false
        ) &&
            !CellularLinkRecoveryPolicy.shouldRestartModule(
                network: deadLinkNetwork,
                modem: recoveryRM520,
                desiredMode: .standby,
                hasCall: false,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts - 1,
                alreadyRestarted: false
            ) &&
            !CellularLinkRecoveryPolicy.shouldRestartModule(
                network: deadLinkNetwork,
                modem: recoveryRM520,
                desiredMode: .standby,
                hasCall: true,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
                alreadyRestarted: false
            ) &&
            !CellularLinkRecoveryPolicy.shouldRestartModule(
                network: deadLinkNetwork,
                modem: recoveryRM520,
                desiredMode: .standby,
                hasCall: false,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
                alreadyRestarted: true
            ),
        "the RM520N-GL restart fallback ignored its budget, an active call, or the once-only guard"
    )
    try expect(
        CellularLinkRecoveryPolicy.shouldEscalateToRestart(
            reason: .linkInactive,
            completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
            maximumAttempts: CellularLinkRecoveryPolicy.maximumAttempts(for: recoveryRM520)
        ) &&
            !CellularLinkRecoveryPolicy.shouldEscalateToRestart(
                reason: .linkInactive,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
                maximumAttempts: CellularLinkRecoveryPolicy.maximumAttempts(for: recoveryQDC)
            ),
        "restart escalation did not use each module's own attempt budget"
    )
    // "正在自动重试" must only be shown when something can actually retry.
    try expect(
        CellularLinkRecoveryPolicy.isRetrying(
            modem: recoveryRM520,
            completedAttempts: 0,
            hasRestarted: false
        ) &&
            CellularLinkRecoveryPolicy.isRetrying(
                modem: recoveryRM520,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
                hasRestarted: false
            ) &&
            !CellularLinkRecoveryPolicy.isRetrying(
                modem: recoveryRM520,
                completedAttempts: CellularLinkRecoveryPolicy.moduleRestartMaximumAttempts,
                hasRestarted: true
            ) &&
            !CellularLinkRecoveryPolicy.isRetrying(
                modem: recoveryUnknown,
                completedAttempts: 0,
                hasRestarted: false
            ),
        "retry reporting claimed a retry for a module without any recovery"
    )
    // A module that was restarted for recovery may only be restarted again
    // once the cooldown has passed and the restart is known to have helped.
    // A SIM without data service never gets its link back, and restarting it
    // after every wake would take calls and SMS offline each time.
    let wakeMoment = Date(timeIntervalSince1970: 1_800_000_000)
    let longAgo = wakeMoment.addingTimeInterval(-CellularLinkRecoveryPolicy.restartCooldown)
    try expect(
        CellularLinkRecoveryPolicy.canLiftRestartGuard(
            lastRestart: longAgo,
            now: wakeMoment,
            linkRecoveredSinceRestart: true
        ) &&
            !CellularLinkRecoveryPolicy.canLiftRestartGuard(
                lastRestart: longAgo,
                now: wakeMoment,
                linkRecoveredSinceRestart: false
            ) &&
            !CellularLinkRecoveryPolicy.canLiftRestartGuard(
                lastRestart: wakeMoment.addingTimeInterval(-60),
                now: wakeMoment,
                linkRecoveredSinceRestart: true
            ),
        "the restart guard was lifted inside its cooldown or for a module the restart never helped"
    )
    // Every sleep kills the RM520N-GL link, so a wake may restart the module
    // again inside the cooldown, but still only when the last restart helped.
    try expect(
        CellularLinkRecoveryPolicy.canLiftRestartGuard(
            lastRestart: wakeMoment.addingTimeInterval(-60),
            now: wakeMoment,
            linkRecoveredSinceRestart: true,
            afterSystemWake: true
        ) &&
            !CellularLinkRecoveryPolicy.canLiftRestartGuard(
                lastRestart: wakeMoment.addingTimeInterval(-60),
                now: wakeMoment,
                linkRecoveredSinceRestart: false,
                afterSystemWake: true
            ),
        "a wake inside the cooldown could not restart a module, or restarted one the restart never helped"
    )

    try expect(
        CellularLinkRecoveryPolicy.hasSettledAfterWake(lastWake: nil, now: wakeMoment) &&
            !CellularLinkRecoveryPolicy.hasSettledAfterWake(
                lastWake: wakeMoment.addingTimeInterval(-5),
                now: wakeMoment
            ) &&
            CellularLinkRecoveryPolicy.hasSettledAfterWake(
                lastWake: wakeMoment.addingTimeInterval(
                    -CellularLinkRecoveryPolicy.wakeSettleInterval
                ),
                now: wakeMoment
            ),
        "link recovery did not wait for the links to settle after a wake"
    )

    // Recovery waits for a full wake: 15 is fully awake, 9 and 1 are the
    // values a dark wake reports (no graphics capability).
    try expect(
        SystemPowerState.isFullWake(capabilities: 15) &&
            SystemPowerState.isFullWake(capabilities: 0x02) &&
            !SystemPowerState.isFullWake(capabilities: 9) &&
            !SystemPowerState.isFullWake(capabilities: 1) &&
            SystemPowerState.isFullWake(capabilities: nil) &&
            SystemPowerState.isFullyAwake(),
        "full wake detection was wrong, or this running Mac was reported as not awake"
    )

    // The QDC507 keeps its long carrier wait; the RM520N-GL fails fast so the
    // restart is not delayed by a wait that cannot succeed.
    try expect(
        CellDockModemNetworkIdentity.linkActivationTimeout(
            vendorID: 0x2C7C,
            productID: 0x0125
        ) == 28 &&
            CellDockModemNetworkIdentity.linkActivationTimeout(
                vendorID: 0x2C7C,
                productID: 0x0801
            ) == 10,
        "the helper's carrier wait changed for the QDC507 or is too long for the RM520N-GL"
    )
    try expect(
        CellDockModemNetworkIdentity.serviceName(
            vendorID: 0x2C7C,
            productID: 0x0801,
            locationID: 0x0020_0000
        ) == "RM520N-GL 蜂窝网络 200000" &&
            CellDockModemNetworkIdentity.serviceName(
                vendorID: 0x2C7C,
                productID: 0x0125,
                locationID: 0x0110_0000
            ) == "QDC507 蜂窝网络 1100000" &&
            CellDockModemNetworkIdentity.isKnownInterfaceName(
                CellDockModemNetworkIdentity.serviceName(
                    vendorID: 0x2C7C,
                    productID: 0x0801,
                    locationID: 0x0020_0000
                )
            ),
        "created network services were mislabelled"
    )

    // A restarted 5G module needs longer than the QDC507 to come back.
    try expect(
        ModuleRestartPolicy.reconnectWindow(usbIdentity: "2C7C:0125") == 45 &&
            ModuleRestartPolicy.reconnectWindow(usbIdentity: nil) == 45 &&
            ModuleRestartPolicy.reconnectWindow(usbIdentity: "2c7c:0801") == 90 &&
            ModuleRestartPolicy.networkRecoveryWindow(usbIdentity: "2C7C:0125") == 60 &&
            ModuleRestartPolicy.networkRecoveryWindow(usbIdentity: "2C7C:0801") == 105,
        "module restart windows were wrong"
    )

    // An RM520N-GL stays on the bus for more than 5 seconds after
    // AT+CFUN=1,1. Reconnecting to it inside that time read a failing CLCC,
    // entered call recovery on the dying instance and then refused the
    // rebooted module for good.
    try expect(
        ModuleRestartPolicy.shutdownGrace(usbIdentity: "2C7C:0125") == 5 &&
            ModuleRestartPolicy.shutdownGrace(usbIdentity: nil) == 5 &&
            ModuleRestartPolicy.shutdownGrace(usbIdentity: "2c7c:0801") >= 15 &&
            ModuleRestartPolicy.shutdownGrace(usbIdentity: "2C7C:0801") <
            ModuleRestartPolicy.reconnectWindow(usbIdentity: "2C7C:0801"),
        "the post-restart shutdown grace is wrong for the QDC507 or too short for the RM520N-GL"
    )
    try expect(
        CallRecoveryPolicy.unreadableCallStateMeansRestart(isExpectingModuleRestart: true) &&
            !CallRecoveryPolicy.unreadableCallStateMeansRestart(isExpectingModuleRestart: false),
        "an unreadable call state during an expected restart was treated as a possible call"
    )
    try expect(
        CallRecoveryPolicy.reopenedModule(wasHoldingCall: false, isSameInstance: true) == .fresh &&
            CallRecoveryPolicy.reopenedModule(wasHoldingCall: false, isSameInstance: false) == .fresh,
        "a module opened without a held call was not treated as freshly attached"
    )
    try expect(
        CallRecoveryPolicy.reopenedModule(wasHoldingCall: true, isSameInstance: true) == .sameInstance,
        "a held call was given up although its own module instance answered again"
    )
    try expect(
        CallRecoveryPolicy.reopenedModule(wasHoldingCall: true, isSameInstance: false) == .replacedInstance,
        "a call was kept open on a module instance that has left the bus"
    )

    // MARK: SMS submission

    try expect(
        SMSSubmissionPolicy.confirmationTimeoutMilliseconds >= 120_000,
        "the SMS confirmation wait is shorter than the module's documented maximum"
    )
    try expect(
        SMSSubmissionPolicy.canSubmit(packet: .registered, voice: .notRegistered) &&
            SMSSubmissionPolicy.canSubmit(packet: .notRegistered, voice: .roaming) &&
            SMSSubmissionPolicy.canSubmit(packet: .queryFailed, voice: .notRegistered) &&
            SMSSubmissionPolicy.canSubmit(packet: .searching, voice: .unknown) &&
            SMSSubmissionPolicy.canSubmit(packet: .unavailable, voice: .unavailable),
        "an SMS was blocked although service exists or the registration is unknown"
    )
    try expect(
        !SMSSubmissionPolicy.canSubmit(packet: .notRegistered, voice: .notRegistered) &&
            !SMSSubmissionPolicy.canSubmit(packet: .searching, voice: .denied) &&
            !SMSSubmissionPolicy.canSubmit(packet: .denied, voice: .searching),
        "an SMS was submitted to a module that reported no service in every domain"
    )

    // MARK: AT console timeouts

    try expect(
        ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+CSQ") == 15_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "at+cops=?") == 180_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+COPS = 0") == 180_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+COPS?") == 15_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+CGATT=1") == 140_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+CGATT=?") == 15_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+CGACT=1,1") == 150_000 &&
            ATConsoleCommandTimeoutPolicy.timeoutMilliseconds(for: "AT+CGACT?") == 15_000,
        "AT console timeouts did not follow the network-bound commands"
    )

    // MARK: 5G access technology

    try expect(
        ATResponseParser.parseOperator("+COPS: 0,0,\"CHINA MOBILE\",13\r\nOK").technology == "NR 5G NSA" &&
            ATResponseParser.parseOperator("+COPS: 0,0,\"CHINA MOBILE\",12\r\nOK").technology == "NR 5G" &&
            ATResponseParser.parseOperator("+COPS: 0,0,\"CHINA MOBILE\",11\r\nOK").technology == "NR 5G" &&
            ATResponseParser.parseOperator("+COPS: 0,0,\"CHINA MOBILE\",10\r\nOK").technology == "LTE" &&
            ATResponseParser.parseOperator("+COPS: 0,0,\"CHINA MOBILE\",7\r\nOK").technology == "LTE",
        "5G +COPS access technologies were mislabelled"
    )
    // MARK: Module identity across AT reconnects

    var identityCache = ModuleIdentityCache()
    let cachedDevice = ModuleIdentityCache.Device(locationID: 0x0020_0000, registryID: 0x1_0000_1111)
    identityCache.record(imei: nil, device: cachedDevice)
    identityCache.record(imei: "", device: cachedDevice)
    identityCache.record(imei: "864865061434263", device: nil)
    try expect(
        identityCache.locationID(forIMEI: "864865061434263") == nil &&
            identityCache.imei(forLocationID: 0x0020_0000) == nil,
        "the identity cache remembered an IMEI without an attached device"
    )
    identityCache.record(imei: "864865061434263", device: cachedDevice)
    try expect(
        identityCache.locationID(forIMEI: "864865061434263") == 0x0020_0000 &&
            identityCache.imei(forLocationID: 0x0020_0000) == "864865061434263",
        "the identity cache did not remember an attached module"
    )
    // The AT session dropping does not touch the inventory, so the entry stays.
    identityCache.retain(devices: [cachedDevice])
    try expect(
        identityCache.locationID(forIMEI: "864865061434263") == 0x0020_0000,
        "the identity cache forgot a module that is still attached"
    )
    // A restart or a different module on the same port is a new enumeration.
    identityCache.retain(devices: [
        ModuleIdentityCache.Device(locationID: 0x0020_0000, registryID: 0x1_0000_2222),
    ])
    try expect(
        identityCache.locationID(forIMEI: "864865061434263") == nil,
        "a re-enumerated device inherited the previous module's IMEI"
    )
    identityCache.record(imei: "864865061434263", device: cachedDevice)
    identityCache.retain(devices: [])
    try expect(
        identityCache.locationID(forIMEI: "864865061434263") == nil,
        "the identity cache kept a module after it was unplugged"
    )

    // MARK: Bounded upstream connect

    let connectListener = try LoopbackSocket.listener()
    let timedSocket = try BoundSocket(family: .ipv4, kind: .tcp, bsdName: "lo0")
    try timedSocket.connect(
        to: .ipv4([127, 0, 0, 1]),
        port: connectListener.port,
        timeoutSeconds: 5
    )
    // The descriptor comes back in blocking mode, as an untimed connect leaves it.
    try expect(
        fcntl(timedSocket.fileDescriptor, F_GETFL, 0) & O_NONBLOCK == 0,
        "a timed connect left the socket in non-blocking mode"
    )
    try expect(connectListener.socket.accept() != nil, "the timed connect never reached the listener")
    timedSocket.close()

    // A port nobody listens on must fail with the real reason, at once.
    let closedPort: UInt16 = try {
        let temporary = try LoopbackSocket.listener()
        return temporary.port
    }()
    let refusedSocket = try BoundSocket(family: .ipv4, kind: .tcp, bsdName: "lo0")
    let refusedStarted = Date()
    do {
        try refusedSocket.connect(to: .ipv4([127, 0, 0, 1]), port: closedPort, timeoutSeconds: 5)
        throw SelfTestFailure.failed("a timed connect to a closed port succeeded")
    } catch let BoundSocketError.systemCall(operation, code) {
        try expect(
            operation == "connect" && code == ECONNREFUSED &&
                Date().timeIntervalSince(refusedStarted) < 2,
            "a refused timed connect reported \(operation) \(code) or waited for the timeout"
        )
    }
    refusedSocket.close()

    // MARK: SOCKS relay keeps a half-closed connection alive

    // The client sends its whole request, closes its sending side, and only
    // then reads. The proxy used to treat the client's end-of-stream as the
    // end of the session: unsent request bytes were dropped and the response
    // never arrived.
    let upstreamListener = try LoopbackSocket.listener()
    let upstreamReceivedCount = LockedValue(-1)
    let upstreamDone = DispatchSemaphore(value: 0)
    let relayRequestSize = 3 * 1_024 * 1_024
    Thread.detachNewThread {
        defer { upstreamDone.signal() }
        guard let peer = upstreamListener.socket.accept(),
              let request = peer.receiveUntilEnd() else {
            return
        }
        upstreamReceivedCount.value = request.count
        // Only answer after the request has ended, as an HTTP/1.0 style
        // server does; then close.
        _ = peer.sendAll(Array("RECEIVED \(request.count)".utf8))
    }

    let relayProxyPort: UInt16 = try {
        let temporary = try LoopbackSocket.listener()
        return temporary.port
    }()
    let relayServer = SOCKSProxyServer(
        configuration: SOCKSProxyConfiguration(
            id: UUID(),
            name: "self-test",
            moduleIMEI: "864865061434263",
            listenScope: .loopback,
            port: relayProxyPort,
            isEnabled: true,
            authentication: .none
        ),
        password: nil
    )
    relayServer.updateBinding(SOCKSModuleNetworkBindingSnapshot(
        moduleID: CellularModuleID(rawValue: "usb-location:00200000"),
        moduleIMEI: "864865061434263",
        serviceID: "self-test",
        bsdName: "lo0",
        ipv4Address: "127.0.0.1",
        ipv6Address: nil,
        dnsServers: []
    ))
    let relayReady = DispatchSemaphore(value: 0)
    relayServer.onReady = { _ in relayReady.signal() }
    let relaySessionCount = LockedValue(0)
    relayServer.onConnectionCountChanged = { relaySessionCount.value = $0 }
    try relayServer.start()
    try expect(
        relayReady.wait(timeout: .now() + 5) == .success,
        "the self-test SOCKS listener never became ready"
    )

    let relayClient = try LoopbackSocket.connect(port: relayProxyPort)
    try expect(relayClient.sendAll([0x05, 0x01, 0x00]), "SOCKS greeting could not be sent")
    try expect(relayClient.receive(exactly: 2) == [0x05, 0x00], "SOCKS method selection was not accepted")
    try expect(
        relayClient.sendAll([
            0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1,
            UInt8(upstreamListener.port >> 8), UInt8(upstreamListener.port & 0xFF),
        ]),
        "SOCKS CONNECT could not be sent"
    )
    let relayReply = relayClient.receive(exactly: 10)
    try expect(
        relayReply?.prefix(2) == [0x05, 0x00],
        "SOCKS CONNECT through the loopback binding failed: \(String(describing: relayReply))"
    )
    try expect(
        relayClient.sendAll([UInt8](repeating: 0x5A, count: relayRequestSize)),
        "the relayed request could not be sent"
    )
    relayClient.shutdownWrite()
    let relayResponse = relayClient.receiveUntilEnd()
    try expect(
        upstreamDone.wait(timeout: .now() + 15) == .success,
        "the upstream never saw the end of the half-closed request"
    )
    try expect(
        upstreamReceivedCount.value == relayRequestSize,
        "the proxy dropped request bytes after the client half-closed: \(upstreamReceivedCount.value) of \(relayRequestSize)"
    )
    try expect(
        relayResponse.map { String(decoding: $0, as: UTF8.self) } == "RECEIVED \(relayRequestSize)",
        "the response to a half-closed request did not reach the client"
    )
    func relaySessionsDrained() -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while relaySessionCount.value != 0, Date() < deadline { usleep(20_000) }
        return relaySessionCount.value == 0
    }
    try expect(relaySessionsDrained(), "a session stayed open after both directions had ended")
    // The finished request is in the proxy's history with its byte counts.
    let relaySnapshot = relayServer.snapshot()
    guard let relayedRequest = relaySnapshot.history.first else {
        throw SelfTestFailure.failed("the relayed request was not recorded in the history")
    }
    try expect(
        relaySnapshot.active.isEmpty &&
            relayedRequest.command == .tcpConnect &&
            relayedRequest.target == "127.0.0.1:\(upstreamListener.port)" &&
            relayedRequest.resolvedAddress == "127.0.0.1" &&
            relayedRequest.client.hasPrefix("127.0.0.1:") &&
            relayedRequest.outcome == .completed &&
            relayedRequest.uploadedBytes == UInt64(relayRequestSize) &&
            relayedRequest.downloadedBytes == UInt64("RECEIVED \(relayRequestSize)".utf8.count) &&
            relaySnapshot.totalUploadedBytes == UInt64(relayRequestSize),
        "the relayed request was recorded with the wrong details: \(relayedRequest)"
    )

    // A refused upstream is recorded as such.
    let refusedPort: UInt16 = try {
        let temporary = try LoopbackSocket.listener()
        return temporary.port
    }()
    let refusedClient = try LoopbackSocket.connect(port: relayProxyPort)
    try expect(
        refusedClient.sendAll([0x05, 0x01, 0x00]) &&
            refusedClient.receive(exactly: 2) == [0x05, 0x00] &&
            refusedClient.sendAll([
                0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1,
                UInt8(refusedPort >> 8), UInt8(refusedPort & 0xFF),
            ]),
        "the refused CONNECT could not be sent"
    )
    let refusedReply = refusedClient.receive(exactly: 10)
    try expect(refusedReply?.prefix(2) == [0x05, 0x05], "a refused upstream was not reported to the client")
    try expect(relaySessionsDrained(), "the refused session stayed open")
    try expect(
        relayServer.snapshot().history.first?.outcome == .connectionRefused,
        "a refused upstream was not recorded as connection refused"
    )

    // Disconnecting a running request from the list ends it and records why.
    let heldClient = try LoopbackSocket.connect(port: relayProxyPort)
    try expect(
        heldClient.sendAll([0x05, 0x01, 0x00]) &&
            heldClient.receive(exactly: 2) == [0x05, 0x00] &&
            heldClient.sendAll([
                0x05, 0x03, 0x00, 0x03, UInt8("localhost".utf8.count),
            ] + Array("localhost".utf8) + [0x00, 0x35]) &&
            heldClient.receive(exactly: 10)?.prefix(2) == [0x05, 0x00],
        "the UDP association could not be opened"
    )
    let runningAssociation = relayServer.snapshot().active.first
    try expect(
        runningAssociation?.command == .udpAssociate && runningAssociation?.isActive == true,
        "a running UDP association was not listed as active"
    )
    relayServer.cancel(requestID: runningAssociation!.id)
    try expect(relaySessionsDrained(), "disconnecting a request did not end its session")
    try expect(
        relayServer.snapshot().history.first?.outcome == .disconnected &&
            relayServer.snapshot().history.first?.id == runningAssociation?.id,
        "a request ended from the list was not recorded as disconnected"
    )
    relayServer.clearHistory()
    try expect(
        relayServer.snapshot().history.isEmpty &&
            relayServer.snapshot().totalUploadedBytes >= UInt64(relayRequestSize),
        "clearing a proxy's history failed or reset its totals"
    )
    _ = heldClient

    // The usual order: the upstream answers and closes first, and the client
    // closes once it has read everything. The client must see the upstream's
    // end-of-stream, and the session must not linger afterwards.
    let closingListener = try LoopbackSocket.listener()
    Thread.detachNewThread {
        guard let peer = closingListener.socket.accept() else { return }
        _ = peer.receive(exactly: 4)
        _ = peer.sendAll(Array("PONG".utf8))
    }
    let closingClient = try LoopbackSocket.connect(port: relayProxyPort)
    try expect(
        closingClient.sendAll([0x05, 0x01, 0x00]) &&
            closingClient.receive(exactly: 2) == [0x05, 0x00] &&
            closingClient.sendAll([
                0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1,
                UInt8(closingListener.port >> 8), UInt8(closingListener.port & 0xFF),
            ]) &&
            closingClient.receive(exactly: 10)?.prefix(2) == [0x05, 0x00] &&
            closingClient.sendAll(Array("PING".utf8)),
        "the second relayed connection could not be set up"
    )
    try expect(
        closingClient.receiveUntilEnd().map { String(decoding: $0, as: UTF8.self) } == "PONG",
        "the client did not see the upstream's response followed by its end-of-stream"
    )
    closingClient.shutdownWrite()
    try expect(relaySessionsDrained(), "a session lingered after the upstream and the client closed")
    relayServer.stop()

    print("CellDock self-tests passed (calls, PDU/UDH, SOCKS5 relay, VoWiFi, link recovery, buffering, storage, merge).")
} catch {
    fputs("Self-test failed: \(error)\n", stderr)
    exit(1)
}
