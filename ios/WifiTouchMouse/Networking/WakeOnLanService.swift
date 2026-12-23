import Foundation
import Network

/// Wake-on-LAN 单播配置（支持主界面按钮与 Siri App Intents 共享读写）
struct WakeOnLanConfig: Equatable, Sendable {
    static let defaultIP = "192.168.0.112"
    static let defaultMAC = "E8-9C-25-DD-55-71"
    static let defaultPort: UInt16 = 9

    static let ipStorageKey = "WifiTouchMouse.wol.ip"
    static let macStorageKey = "WifiTouchMouse.wol.mac"
    static let portStorageKey = "WifiTouchMouse.wol.port"

    var ip: String
    var mac: String
    var port: UInt16

    static let `default` = WakeOnLanConfig(
        ip: defaultIP,
        mac: defaultMAC,
        port: defaultPort
    )

    static func load(from defaults: UserDefaults = .standard) -> WakeOnLanConfig {
        let storedIP = defaults.string(forKey: ipStorageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let storedMAC = defaults.string(forKey: macStorageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let storedPort = defaults.object(forKey: portStorageKey) as? Int

        let ip = (storedIP?.isEmpty == false) ? storedIP! : defaultIP
        let mac = (storedMAC?.isEmpty == false) ? storedMAC! : defaultMAC
        let port: UInt16
        if let storedPort, (1...Int(UInt16.max)).contains(storedPort) {
            port = UInt16(storedPort)
        } else {
            port = defaultPort
        }

        return WakeOnLanConfig(ip: ip, mac: mac, port: port)
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(ip.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.ipStorageKey)
        defaults.set(mac.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.macStorageKey)
        defaults.set(Int(port), forKey: Self.portStorageKey)
    }

    static func resetToDefault(in defaults: UserDefaults = .standard) {
        Self.default.save(to: defaults)
    }
}

/// Wake-on-LAN 发送结果
struct WakeOnLanResult: Equatable, Sendable {
    let ip: String
    let mac: String
    let port: UInt16
    let packetsSent: Int
    let byteCount: Int
}

/// Wake-on-LAN 校验与发送错误
enum WakeOnLanError: LocalizedError, Equatable, Sendable {
    case invalidIP(String)
    case broadcastNotSupported
    case invalidMAC(String)
    case invalidPort
    case localNetworkPermissionDenied
    case networkUnreachable(String)
    case timedOut
    case sendFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidIP(let raw):
            return raw.isEmpty
                ? "请先在设置中填写有效的电脑局域网 IP 地址。"
                : "IP 地址「\(raw)」格式无效，请填写 IPv4 单播地址（例如 192.168.0.112）。"
        case .broadcastNotSupported:
            return "当前采用 UDP 单播唤醒，不支持 255.255.255.255 广播地址，请填写电脑的具体局域网 IP。"
        case .invalidMAC(let raw):
            return raw.isEmpty
                ? "请先在设置中填写电脑网卡 MAC 地址。"
                : "MAC 地址「\(raw)」格式无效，请输入 6 组十六进制数（例如 E8-9C-25-DD-55-71）。"
        case .invalidPort:
            return "UDP 端口无效，请输入 1 到 65535 之间的端口（通常为 9）。"
        case .localNetworkPermissionDenied:
            return "未获得本地网络权限。请在 iPhone「设置 → 隐私与安全性 → 本地网络」中打开「无线触控板」开关后再试。"
        case .networkUnreachable(let detail):
            return "局域网不可达（\(detail)）。请确认 iPhone 已连接同一 Wi-Fi，并已允许「本地网络」权限。"
        case .timedOut:
            return "发送唤醒信号超时。请确认 iPhone 已连接同一 Wi-Fi，并在系统设置中允许「无线触控板」使用「本地网络」权限。"
        case .sendFailed(let detail):
            return "发送唤醒信号失败：\(detail)"
        }
    }
}

/// 标准 102 字节 Wake-on-LAN 魔术包与参数校验工具（纯逻辑，便于独立单元测试）
enum WakeOnLanPacket {
    static let syncStreamLength = 6
    static let macByteLength = 6
    static let macRepeatCount = 16
    static let magicPacketLength = syncStreamLength + macByteLength * macRepeatCount // 102 bytes

    /// 解析 MAC 地址，支持 `-`、`:`、空格分隔或连续 12 位十六进制字符
    static func parseMAC(_ raw: String) throws -> [UInt8] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WakeOnLanError.invalidMAC(raw)
        }

        let hexPairs: [String]
        let separatorSet = CharacterSet(charactersIn: "-: ")
        if trimmed.rangeOfCharacter(from: separatorSet) != nil {
            let parts = trimmed.components(separatedBy: separatorSet).filter { !$0.isEmpty }
            guard parts.count == macByteLength, parts.allSatisfy({ $0.count == 2 }) else {
                throw WakeOnLanError.invalidMAC(raw)
            }
            hexPairs = parts
        } else {
            guard trimmed.count == macByteLength * 2 else {
                throw WakeOnLanError.invalidMAC(raw)
            }
            var pairs: [String] = []
            pairs.reserveCapacity(macByteLength)
            var index = trimmed.startIndex
            for _ in 0..<macByteLength {
                let next = trimmed.index(index, offsetBy: 2)
                pairs.append(String(trimmed[index..<next]))
                index = next
            }
            hexPairs = pairs
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(macByteLength)
        for pair in hexPairs {
            guard pair.unicodeScalars.allSatisfy({
                ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
            }), let value = UInt8(pair, radix: 16) else {
                throw WakeOnLanError.invalidMAC(raw)
            }
            bytes.append(value)
        }
        return bytes
    }

    static func formatMAC(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: "-")
    }

    /// 构造标准 102 字节 Wake-on-LAN 魔术包（6 个 0xFF + 16 次重复 6 字节 MAC）
    static func buildMagicPacket(mac rawMAC: String) throws -> Data {
        let macBytes = try parseMAC(rawMAC)
        var packet = Data(capacity: magicPacketLength)
        packet.append(contentsOf: repeatElement(UInt8(0xFF), count: syncStreamLength))
        for _ in 0..<macRepeatCount {
            packet.append(contentsOf: macBytes)
        }
        return packet
    }

    /// 校验单播 IPv4 地址（拒绝受限广播 255.255.255.255 与 0.0.0.0）
    static func validateUnicastIP(_ rawIP: String) throws -> String {
        let trimmed = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WakeOnLanError.invalidIP(rawIP)
        }

        let octets = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else {
            throw WakeOnLanError.invalidIP(rawIP)
        }

        var values: [UInt8] = []
        values.reserveCapacity(4)
        for part in octets {
            guard !part.isEmpty,
                  part.count <= 3,
                  part.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
                  let number = UInt8(part) else {
                throw WakeOnLanError.invalidIP(rawIP)
            }
            // 拒绝含多余前导零的歧义写法（如 01）
            if part.count > 1 && part.first == "0" {
                throw WakeOnLanError.invalidIP(rawIP)
            }
            values.append(number)
        }

        if values == [255, 255, 255, 255] {
            throw WakeOnLanError.broadcastNotSupported
        }
        if values == [0, 0, 0, 0] {
            throw WakeOnLanError.invalidIP(rawIP)
        }

        return values.map(String.init).joined(separator: ".")
    }

    static func validatePort(_ rawPort: Int) throws -> UInt16 {
        guard (1...Int(UInt16.max)).contains(rawPort) else {
            throw WakeOnLanError.invalidPort
        }
        return UInt16(rawPort)
    }

    static func validatePort(string rawPort: String) throws -> UInt16 {
        let trimmed = rawPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else {
            throw WakeOnLanError.invalidPort
        }
        return try validatePort(value)
    }
}

/// 标准 UDP 单播 Wake-on-LAN 发送器（使用 Network.framework，不申请 multicast/broadcast 特殊权限）
enum WakeOnLanSender {
    private static let sendQueue = DispatchQueue(
        label: "com.wifitouchmouse.wol.sender",
        qos: .userInitiated
    )

    static func sendMagicPacket(
        config: WakeOnLanConfig? = nil,
        repeatCount: Int = 3,
        timeoutSeconds: TimeInterval = 5.0
    ) async throws -> WakeOnLanResult {
        let effectiveConfig = config ?? WakeOnLanConfig.load()
        let validIP = try WakeOnLanPacket.validateUnicastIP(effectiveConfig.ip)
        let macBytes = try WakeOnLanPacket.parseMAC(effectiveConfig.mac)
        let formattedMAC = WakeOnLanPacket.formatMAC(macBytes)
        let validPort = try WakeOnLanPacket.validatePort(Int(effectiveConfig.port))
        let packet = try WakeOnLanPacket.buildMagicPacket(mac: formattedMAC)

        guard let nwPort = NWEndpoint.Port(rawValue: validPort),
              let ipv4Address = IPv4Address(validIP) else {
            throw WakeOnLanError.invalidIP(validIP)
        }

        let targetCount = max(1, min(repeatCount, 5))
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true

        let connection = NWConnection(
            host: .ipv4(ipv4Address),
            port: nwPort,
            using: parameters
        )

        return try await withCheckedThrowingContinuation { continuation in
            let session = UnicastSendSession(
                connection: connection,
                packet: packet,
                ip: validIP,
                mac: formattedMAC,
                port: validPort,
                repeatCount: targetCount,
                timeoutSeconds: timeoutSeconds,
                queue: sendQueue,
                continuation: continuation
            )
            session.start()
        }
    }
}

/// 串行队列内管理单次 UDP 单播会话状态机，确保 CheckedContinuation 严格只恢复一次
private final class UnicastSendSession: @unchecked Sendable {
    private let connection: NWConnection
    private let packet: Data
    private let ip: String
    private let mac: String
    private let port: UInt16
    private let repeatCount: Int
    private let timeoutSeconds: TimeInterval
    private let queue: DispatchQueue

    private var continuation: CheckedContinuation<WakeOnLanResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var selfRetain: UnicastSendSession?
    private var isSending = false
    private var lastWaitingError: NWError?

    init(
        connection: NWConnection,
        packet: Data,
        ip: String,
        mac: String,
        port: UInt16,
        repeatCount: Int,
        timeoutSeconds: TimeInterval,
        queue: DispatchQueue,
        continuation: CheckedContinuation<WakeOnLanResult, Error>
    ) {
        self.connection = connection
        self.packet = packet
        self.ip = ip
        self.mac = mac
        self.port = port
        self.repeatCount = repeatCount
        self.timeoutSeconds = timeoutSeconds
        self.queue = queue
        self.continuation = continuation
    }

    func start() {
        selfRetain = self

        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.handleTimeout()
        }
        timeoutWorkItem = timeoutItem
        queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

        connection.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }

        connection.stateUpdateHandler = { [weak self] state in
            self?.handleStateChange(state)
        }

        connection.start(queue: queue)
    }

    private func handlePathUpdate(_ path: NWPath) {
        guard continuation != nil else { return }
        if path.status == .unsatisfied {
            #if os(iOS)
            if path.unsatisfiedReason == .localNetworkDenied {
                finish(with: .failure(WakeOnLanError.localNetworkPermissionDenied))
            }
            #endif
        }
    }

    private func handleStateChange(_ state: NWConnection.State) {
        guard continuation != nil else { return }
        switch state {
        case .ready:
            guard !isSending else { return }
            isSending = true
            sendNext(remaining: repeatCount, sentSoFar: 0)
        case .waiting(let error):
            lastWaitingError = error
            #if os(iOS)
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                finish(with: .failure(WakeOnLanError.localNetworkPermissionDenied))
            }
            #endif
        case .failed(let error):
            finish(with: .failure(mapNetworkError(error)))
        case .cancelled:
            finish(with: .failure(WakeOnLanError.sendFailed("连接已取消")))
        default:
            break
        }
    }

    private func sendNext(remaining: Int, sentSoFar: Int) {
        guard continuation != nil else { return }
        guard remaining > 0 else {
            let result = WakeOnLanResult(
                ip: ip,
                mac: mac,
                port: port,
                packetsSent: sentSoFar,
                byteCount: packet.count
            )
            finish(with: .success(result))
            return
        }

        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self, self.continuation != nil else { return }
            if let error {
                self.finish(with: .failure(self.mapNetworkError(error)))
                return
            }

            let nextSent = sentSoFar + 1
            let nextRemaining = remaining - 1
            if nextRemaining > 0 {
                self.queue.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    self?.sendNext(remaining: nextRemaining, sentSoFar: nextSent)
                }
            } else {
                self.sendNext(remaining: 0, sentSoFar: nextSent)
            }
        })
    }

    private func handleTimeout() {
        guard continuation != nil else { return }
        if let lastWaitingError {
            finish(with: .failure(mapNetworkError(lastWaitingError)))
        } else {
            finish(with: .failure(WakeOnLanError.timedOut))
        }
    }

    private func isLocalNetworkDenied(_ error: NWError) -> Bool {
        #if os(iOS)
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return true
        }
        #endif
        if case .posix(let code) = error, code == .EPERM {
            return true
        }
        return false
    }

    private func mapNetworkError(_ error: NWError) -> WakeOnLanError {
        if isLocalNetworkDenied(error) {
            return .localNetworkPermissionDenied
        }
        switch error {
        case .posix(let code):
            switch code {
            case .ENETUNREACH, .ENETDOWN:
                return .networkUnreachable("当前未连接局域网 Wi-Fi")
            case .EHOSTUNREACH, .EHOSTDOWN:
                return .networkUnreachable("目标主机路由不可达")
            default:
                return .sendFailed(error.localizedDescription)
            }
        default:
            return .sendFailed(error.localizedDescription)
        }
    }

    private func finish(with result: Result<WakeOnLanResult, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        selfRetain = nil

        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
