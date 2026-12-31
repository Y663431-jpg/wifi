import Darwin
import Foundation

/// Wake-on-LAN 配置（支持主界面按钮与 Siri App Intents 共享读写）
struct WakeOnLanConfig: Equatable, Sendable {
    static let defaultIP = "192.168.0.255"
    static let defaultHostIP = "192.168.0.112"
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
    let targets: [String]

    init(
        ip: String,
        mac: String,
        port: UInt16,
        packetsSent: Int,
        byteCount: Int,
        targets: [String] = []
    ) {
        self.ip = ip
        self.mac = mac
        self.port = port
        self.packetsSent = packetsSent
        self.byteCount = byteCount
        self.targets = targets.isEmpty ? [ip] : targets
    }
}

/// Wake-on-LAN 发送目标计划（拆分广播主通道与单播补充通道，便于单测验证）
struct WakeOnLanDispatchPlan: Equatable, Sendable {
    let broadcastTargets: [String]
    let unicastTarget: String?
}

/// Wake-on-LAN 校验与发送错误
enum WakeOnLanError: LocalizedError, Equatable, Sendable {
    case invalidIP(String)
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
                ? "请先在设置中填写有效的局域网广播地址或电脑 IP（例如 192.168.0.255）。"
                : "IP 地址「\(raw)」格式无效，请填写 IPv4 地址（例如 192.168.0.255 或 255.255.255.255）。"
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
    static let limitedBroadcastIP = "255.255.255.255"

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

    /// 校验目标 IPv4 地址（支持子网定向广播、255.255.255.255 受限广播或电脑局域网单播 IP，仅拒绝 0.0.0.0）
    static func validateTargetIP(_ rawIP: String) throws -> String {
        let values = try parseIPv4Octets(rawIP)
        if values == [0, 0, 0, 0] {
            throw WakeOnLanError.invalidIP(rawIP)
        }
        return values.map(String.init).joined(separator: ".")
    }

    /// 判断一个 IPv4 字符串是否为具体单播主机地址（排除 0.0.0.0、255.255.255.255 与常见的 .255 / .0 网段地址）
    static func isUnicastHostIP(_ rawIP: String) -> Bool {
        guard let values = try? parseIPv4Octets(rawIP) else { return false }
        if values == [0, 0, 0, 0] || values == [255, 255, 255, 255] {
            return false
        }
        if values[3] == 0 || values[3] == 255 {
            return false
        }
        return true
    }

    /// 按优先级挑选用于开机在线探测的电脑单播 IP（绝不把 .255 广播地址拿去做主机探活）
    static func resolveProbeHostIP(
        connectedIP: String,
        configuredIP: String,
        lastSavedIP: String,
        discoveredIP: String? = nil,
        fallbackIP: String = WakeOnLanConfig.defaultHostIP
    ) -> String? {
        let candidates: [String] = [
            connectedIP,
            configuredIP,
            lastSavedIP,
            discoveredIP ?? "",
            fallbackIP
        ]
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if isUnicastHostIP(trimmed), let normalized = try? validateTargetIP(trimmed) {
                return normalized
            }
        }
        return nil
    }

    /// 根据配置 IP 与当前活跃 Wi-Fi 网卡广播地址，生成无 ARP 依赖的广播发送计划：
    /// 1. 优先覆盖活跃 Wi-Fi 网卡子网广播（如 192.168.0.255）；
    /// 2. 若用户填写了电脑单播 IP（如 192.168.0.112），自动推导其 /24 广播地址（192.168.0.255）并保留单播作为补充；
    /// 3. 始终附带受限广播 255.255.255.255，彻底规避电脑长时间关机/睡眠后 ARP 缓存过期导致的 EHOSTUNREACH。
    static func makeDispatchPlan(
        configuredIP rawIP: String,
        interfaceBroadcasts: [String]
    ) throws -> WakeOnLanDispatchPlan {
        let validIP = try validateTargetIP(rawIP)
        let octets = try parseIPv4Octets(validIP)

        var broadcasts: [String] = []
        var seen = Set<String>()

        func appendBroadcast(_ ip: String) {
            let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "0.0.0.0", seen.insert(trimmed).inserted else { return }
            broadcasts.append(trimmed)
        }

        // 优先使用本机 Wi-Fi 网卡的子网定向广播地址
        for candidate in interfaceBroadcasts where candidate != limitedBroadcastIP {
            appendBroadcast(candidate)
        }

        let isExplicitBroadcast = (validIP == limitedBroadcastIP) || (octets[3] == 255)
        var unicastTarget: String?

        if isExplicitBroadcast {
            if validIP != limitedBroadcastIP {
                appendBroadcast(validIP)
            }
        } else {
            // 用户仍保留电脑单播 IP（如 192.168.0.112）时，自动推导对应 /24 广播地址
            let derivedSubnetBroadcast = "\(octets[0]).\(octets[1]).\(octets[2]).255"
            appendBroadcast(derivedSubnetBroadcast)
            unicastTarget = validIP
        }

        // 最后补发受限广播 255.255.255.255，兼容非 /24 子网或特殊路由器
        appendBroadcast(limitedBroadcastIP)

        return WakeOnLanDispatchPlan(
            broadcastTargets: broadcasts,
            unicastTarget: unicastTarget
        )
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

    private static func parseIPv4Octets(_ rawIP: String) throws -> [UInt8] {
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
        return values
    }
}

/// 本地活跃局域网接口快照（用于绑定物理 Wi-Fi 接口发广播，避免被蜂窝网或 VPN 隧道劫持）
fileprivate struct LocalLanInterface: Sendable {
    let name: String
    let index: UInt32
    let broadcastIP: String
}

/// 标准局域网 UDP 广播 Wake-on-LAN 发送器（BSD Socket + SO_BROADCAST，无需 ARP 且无需特殊 Multicast 权限）
enum WakeOnLanSender {
    static func sendMagicPacket(
        config: WakeOnLanConfig? = nil,
        repeatCount: Int = 3
    ) async throws -> WakeOnLanResult {
        let effectiveConfig = config ?? WakeOnLanConfig.load()
        let validIP = try WakeOnLanPacket.validateTargetIP(effectiveConfig.ip)
        let macBytes = try WakeOnLanPacket.parseMAC(effectiveConfig.mac)
        let formattedMAC = WakeOnLanPacket.formatMAC(macBytes)
        let validPort = try WakeOnLanPacket.validatePort(Int(effectiveConfig.port))
        let packet = try WakeOnLanPacket.buildMagicPacket(mac: formattedMAC)
        let targetRounds = max(1, min(repeatCount, 5))

        return try await Task.detached(priority: .userInitiated) {
            try Self.performBroadcastSend(
                configuredIP: validIP,
                formattedMAC: formattedMAC,
                port: validPort,
                packet: packet,
                rounds: targetRounds
            )
        }.value
    }

    private static func performBroadcastSend(
        configuredIP: String,
        formattedMAC: String,
        port: UInt16,
        packet: Data,
        rounds: Int
    ) throws -> WakeOnLanResult {
        let interfaces = activeLanInterfaces()
        let plan = try WakeOnLanPacket.makeDispatchPlan(
            configuredIP: configuredIP,
            interfaceBroadcasts: interfaces.map(\.broadcastIP)
        )

        let payload = [UInt8](packet)
        var totalPacketsSent = 0
        var succeededTargets: [String] = []
        var seenSucceeded = Set<String>()
        var broadcastErrors: [Int32] = []

        func recordSuccess(targetIP: String) {
            totalPacketsSent += 1
            if seenSucceeded.insert(targetIP).inserted {
                succeededTargets.append(targetIP)
            }
        }

        // 为每个活跃局域网接口（优先 Wi-Fi en0）建立显式绑定接口的广播 Socket，避免 VPN/蜂窝干扰
        var boundSockets: [(fd: Int32, interface: LocalLanInterface)] = []
        for iface in interfaces {
            if let fd = makeBroadcastSocket(boundInterfaceIndex: iface.index) {
                boundSockets.append((fd, iface))
            }
        }
        let fallbackSocket = makeBroadcastSocket(boundInterfaceIndex: nil)

        defer {
            for entry in boundSockets {
                close(entry.fd)
            }
            if let fallbackSocket {
                close(fallbackSocket)
            }
        }

        guard !boundSockets.isEmpty || fallbackSocket != nil else {
            throw WakeOnLanError.sendFailed("无法创建本地 UDP 套接字")
        }

        for round in 0..<rounds {
            // 1. 优先经由绑定的物理局域网接口发送广播魔术包（目标 MAC 为 FF:FF:FF:FF:FF:FF，零 ARP 依赖）
            if !boundSockets.isEmpty {
                for entry in boundSockets {
                    var perInterfaceTargets: [String] = [entry.interface.broadcastIP]
                    for target in plan.broadcastTargets where !perInterfaceTargets.contains(target) {
                        perInterfaceTargets.append(target)
                    }

                    for targetIP in perInterfaceTargets {
                        switch sendUDP(fd: entry.fd, payload: payload, ip: targetIP, port: port) {
                        case .success:
                            recordSuccess(targetIP: targetIP)
                        case .failure(let errCode):
                            broadcastErrors.append(errCode)
                        }
                    }

                    if let unicastIP = plan.unicastTarget {
                        if case .success = sendUDP(fd: entry.fd, payload: payload, ip: unicastIP, port: port) {
                            recordSuccess(targetIP: unicastIP)
                        }
                    }
                }
            } else if let fd = fallbackSocket {
                // 未枚举到具体物理接口时，回退使用默认路由广播 Socket
                for targetIP in plan.broadcastTargets {
                    switch sendUDP(fd: fd, payload: payload, ip: targetIP, port: port) {
                    case .success:
                        recordSuccess(targetIP: targetIP)
                    case .failure(let errCode):
                        broadcastErrors.append(errCode)
                    }
                }

                if let unicastIP = plan.unicastTarget {
                    if case .success = sendUDP(fd: fd, payload: payload, ip: unicastIP, port: port) {
                        recordSuccess(targetIP: unicastIP)
                    }
                }
            }

            if round + 1 < rounds {
                usleep(60_000) // 60ms 间隔连发，抵御 Wi-Fi 偶发丢包
            }
        }

        if totalPacketsSent > 0 {
            let primaryDisplayTarget = succeededTargets.first(where: { $0 != WakeOnLanPacket.limitedBroadcastIP })
                ?? succeededTargets.first
                ?? plan.broadcastTargets.first
                ?? configuredIP

            return WakeOnLanResult(
                ip: primaryDisplayTarget,
                mac: formattedMAC,
                port: port,
                packetsSent: totalPacketsSent,
                byteCount: packet.count,
                targets: succeededTargets
            )
        }

        throw mapSendFailure(
            broadcastErrors: broadcastErrors,
            hasActiveLanInterface: !interfaces.isEmpty
        )
    }

    private static func makeBroadcastSocket(boundInterfaceIndex: UInt32?) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var broadcastEnable: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_BROADCAST,
            &broadcastEnable,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var reuseEnable: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuseEnable,
            socklen_t(MemoryLayout<Int32>.size)
        )

        if let boundInterfaceIndex, boundInterfaceIndex > 0 {
            var ifIndex = boundInterfaceIndex
            _ = setsockopt(
                fd,
                IPPROTO_IP,
                IP_BOUND_IF,
                &ifIndex,
                socklen_t(MemoryLayout<UInt32>.size)
            )
        }

        return fd
    }

    private enum SendOutcome {
        case success
        case failure(Int32)
    }

    private static func sendUDP(fd: Int32, payload: [UInt8], ip: String, port: UInt16) -> SendOutcome {
        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &destAddr.sin_addr) == 1 else {
            return .failure(EINVAL)
        }

        let sentBytes = payload.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &destAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    sendto(
                        fd,
                        rawBuf.baseAddress,
                        payload.count,
                        0,
                        sockPtr,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }

        if sentBytes == payload.count {
            return .success
        }
        return .failure(errno)
    }

    private static func mapSendFailure(
        broadcastErrors: [Int32],
        hasActiveLanInterface: Bool
    ) -> WakeOnLanError {
        if !hasActiveLanInterface {
            return .networkUnreachable("当前未连接局域网 Wi-Fi")
        }

        if broadcastErrors.contains(EPERM) || broadcastErrors.contains(EACCES) {
            return .localNetworkPermissionDenied
        }

        if broadcastErrors.contains(ENETUNREACH) || broadcastErrors.contains(ENETDOWN) {
            return .networkUnreachable("当前未连接局域网 Wi-Fi")
        }

        if broadcastErrors.contains(EHOSTUNREACH) || broadcastErrors.contains(EHOSTDOWN) {
            // 已连接局域网 Wi-Fi，但广播包仍被系统内核拒绝，通常是 iOS 本地网络权限未开启
            return .localNetworkPermissionDenied
        }

        if let code = broadcastErrors.first, let cStr = strerror(code) {
            return .sendFailed("\(String(cString: cStr)) (\(code))")
        }

        return .networkUnreachable("未能向局域网发出广播唤醒包")
    }

    /// 枚举当前活跃的物理局域网 IPv4 接口及其子网广播地址（优先 Wi-Fi en0，排除蜂窝/VPN 隧道）
    fileprivate static func activeLanInterfaces() -> [LocalLanInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(firstAddr) }

        var results: [LocalLanInterface] = []
        var seenKeys = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0

            if isUp && !isLoopback && !isPointToPoint,
               let namePtr = interface.ifa_name,
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: namePtr)
                let ignoredPrefixes = ["lo", "pdp_ip", "utun", "ipsec", "awdl", "llw", "anpi"]
                if !ignoredPrefixes.contains(where: { name.hasPrefix($0) }) {
                    let ifIndex = if_nametoindex(name)
                    if ifIndex > 0, let broadcastIP = extractBroadcastIP(for: interface, addr: addr) {
                        let key = "\(name)|\(broadcastIP)"
                        if seenKeys.insert(key).inserted {
                            results.append(
                                LocalLanInterface(
                                    name: name,
                                    index: ifIndex,
                                    broadcastIP: broadcastIP
                                )
                            )
                        }
                    }
                }
            }

            ptr = interface.ifa_next
        }

        // 将 en0（iPhone Wi-Fi 主网卡）排在最前面
        return results.sorted { lhs, rhs in
            if lhs.name == "en0" && rhs.name != "en0" { return true }
            if rhs.name == "en0" && lhs.name != "en0" { return false }
            return lhs.name < rhs.name
        }
    }

    private static func extractBroadcastIP(
        for interface: ifaddrs,
        addr: UnsafeMutablePointer<sockaddr>
    ) -> String? {
        if let mask = interface.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) {
            let ipVal = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let maskVal = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            var calcAddr = in_addr(s_addr: ipVal | ~maskVal)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &calcAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buf)
                if !ip.isEmpty && ip != "0.0.0.0" {
                    return ip
                }
            }
        }

        let flags = Int32(interface.ifa_flags)
        if (flags & IFF_BROADCAST) != 0,
           let broad = interface.ifa_dstaddr,
           broad.pointee.sa_family == UInt8(AF_INET) {
            var broadIn = broad.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &broadIn, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buf)
                if !ip.isEmpty && ip != "0.0.0.0" {
                    return ip
                }
            }
        }

        return nil
    }
}

/// 局域网主机开机在线探测器：
/// 无需等待无线触控板服务端连接，通过并发非阻塞 TCP 系统端口探活（含 Windows Public 防火墙默认放行的 7680 / 2869，
/// 以及 50001 / 445 / 135 / 5357 / 3389，收到握手成功或 TCP RST 即确认系统网络栈已启动）+ 非特权 ICMPv4 Echo，
/// 在毫秒级判断电脑是否已开机启动。
enum HostPowerProbe {
    static let defaultProbePorts: [UInt16] = [7680, 2869, 50001, 445, 135, 5357, 3389]

    static func isHostAwake(
        ip rawIP: String,
        ports: [UInt16] = defaultProbePorts,
        timeoutMilliseconds: Int32 = 900
    ) async -> Bool {
        guard WakeOnLanPacket.isUnicastHostIP(rawIP),
              let validIP = try? WakeOnLanPacket.validateTargetIP(rawIP) else {
            return false
        }
        let clampedTimeout = max(250, min(timeoutMilliseconds, 3000))
        return await Task.detached(priority: .utility) {
            Self.probeSynchronously(ip: validIP, ports: ports, timeoutMs: clampedTimeout)
        }.value
    }

    private static func probeSynchronously(
        ip: String,
        ports: [UInt16],
        timeoutMs: Int32
    ) -> Bool {
        var targetInAddr = in_addr()
        guard inet_pton(AF_INET, ip, &targetInAddr) == 1 else {
            return false
        }

        let boundInterfaceIndex = WakeOnLanSender.activeLanInterfaces().first?.index

        var tcpSockets: [Int32] = []
        var icmpSocket: Int32 = -1
        var pollFds: [pollfd] = []
        var isIcmpEntry: [Bool] = []

        defer {
            for fd in tcpSockets {
                close(fd)
            }
            if icmpSocket >= 0 {
                close(icmpSocket)
            }
        }

        // 1. 发起并发非阻塞 TCP 探针
        for port in ports {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }

            setNonBlocking(fd)
            bindToInterfaceIfAvailable(fd, index: boundInterfaceIndex)

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = targetInAddr

            let result = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }

            if result == 0 {
                close(fd)
                return true
            }

            let err = errno
            if err == ECONNREFUSED {
                // 对端内核明确回复 TCP RST，说明电脑操作系统网络栈已启动
                close(fd)
                return true
            }

            if err == EINPROGRESS {
                tcpSockets.append(fd)
                pollFds.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
                isIcmpEntry.append(false)
            } else {
                close(fd)
            }
        }

        // 2. 附加非特权 ICMPv4 Echo Request（Darwin SOCK_DGRAM + IPPROTO_ICMP，兼容放行 Ping 的主机）
        let icmpIdentifier = UInt16.random(in: 1...UInt16.max)
        let icmpSequence: UInt16 = 1
        if let fd = startNonBlockingICMPProbe(
            targetAddr: targetInAddr,
            identifier: icmpIdentifier,
            sequence: icmpSequence,
            boundInterfaceIndex: boundInterfaceIndex
        ) {
            icmpSocket = fd
            pollFds.append(pollfd(fd: fd, events: Int16(POLLIN), revents: 0))
            isIcmpEntry.append(true)
        }

        guard !pollFds.isEmpty else {
            return false
        }

        // 3. 在超时窗口内统一 poll，任意探针确认在线立即返回 true
        let deadline = Date().timeIntervalSinceReferenceDate + Double(timeoutMs) / 1000.0
        var activeCount = pollFds.count

        while activeCount > 0 {
            let remainingSec = deadline - Date().timeIntervalSinceReferenceDate
            if remainingSec <= 0 {
                break
            }
            let waitMs = max(1, Int32(remainingSec * 1000.0))

            let ready = pollFds.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return poll(base, nfds_t(buf.count), waitMs)
            }

            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                break
            }

            for index in pollFds.indices {
                let fd = pollFds[index].fd
                let revents = pollFds[index].revents
                guard fd >= 0, revents != 0 else { continue }
                pollFds[index].revents = 0

                if isIcmpEntry[index] {
                    if (revents & Int16(POLLIN)) != 0,
                       receiveValidICMPEchoReply(
                           fd: fd,
                           expectedSource: targetInAddr,
                           expectedSequence: icmpSequence
                       ) {
                        return true
                    }
                    if (revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        pollFds[index].fd = -1
                        activeCount -= 1
                    }
                } else {
                    var soError: Int32 = 0
                    var errLen = socklen_t(MemoryLayout<Int32>.size)
                    let optResult = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &errLen)
                    if optResult == 0 && (soError == 0 || soError == ECONNREFUSED) {
                        return true
                    }
                    // 该端口已明确失败（如 EHOSTUNREACH / EHOSTDOWN），从后续 poll 中移除避免空转
                    pollFds[index].fd = -1
                    activeCount -= 1
                }
            }
        }

        return false
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func bindToInterfaceIfAvailable(_ fd: Int32, index: UInt32?) {
        guard let index, index > 0 else { return }
        var ifIndex = index
        _ = setsockopt(
            fd,
            IPPROTO_IP,
            IP_BOUND_IF,
            &ifIndex,
            socklen_t(MemoryLayout<UInt32>.size)
        )
    }

    private static func startNonBlockingICMPProbe(
        targetAddr: in_addr,
        identifier: UInt16,
        sequence: UInt16,
        boundInterfaceIndex: UInt32?
    ) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return nil }

        setNonBlocking(fd)
        bindToInterfaceIfAvailable(fd, index: boundInterfaceIndex)

        var packet: [UInt8] = [
            8, 0, // ICMP Type=8 (Echo Request), Code=0
            0, 0, // Checksum 占位
            UInt8((identifier >> 8) & 0xFF), UInt8(identifier & 0xFF),
            UInt8((sequence >> 8) & 0xFF), UInt8(sequence & 0xFF),
            0x57, 0x4F, 0x4C, 0x50, 0x52, 0x4F, 0x42, 0x45 // "WOLPROBE"
        ]
        let checksum = internetChecksum(packet)
        packet[2] = UInt8((checksum >> 8) & 0xFF)
        packet[3] = UInt8(checksum & 0xFF)

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = 0
        destAddr.sin_addr = targetAddr

        let sent = packet.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &destAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    sendto(
                        fd,
                        rawBuf.baseAddress,
                        packet.count,
                        0,
                        sockPtr,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }

        guard sent == packet.count else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func receiveValidICMPEchoReply(
        fd: Int32,
        expectedSource: in_addr,
        expectedSequence: UInt16
    ) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 256)
        var senderAddr = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLen)
            }
        }

        guard bytesRead >= 8,
              senderAddr.sin_addr.s_addr == expectedSource.s_addr else {
            return false
        }

        let offset: Int
        if bytesRead >= 28 && (buffer[0] >> 4) == 4 {
            let ipHeaderLen = Int(buffer[0] & 0x0F) * 4
            offset = (ipHeaderLen >= 20 && bytesRead >= ipHeaderLen + 8) ? ipHeaderLen : 0
        } else {
            offset = 0
        }

        let icmpType = buffer[offset]
        let icmpCode = buffer[offset + 1]
        let replySeq = (UInt16(buffer[offset + 6]) << 8) | UInt16(buffer[offset + 7])
        return icmpType == 0 && icmpCode == 0 && replySeq == expectedSequence
    }

    private static func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count {
            sum += UInt32(bytes[i]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }
}
