import Darwin
import Foundation

@MainActor
final class LanDiscoveryService: ObservableObject {
    @Published private(set) var hosts: [DiscoveredHost] = []
    @Published private(set) var isScanning: Bool = false

    private let discoveryPort: UInt16 = 50002
    private let discoverMagic = "DISCOVER_WIFI_MOUSE"
    private var scanTask: Task<Void, Never>?

    func startScan() {
        scanTask?.cancel()
        isScanning = true

        let port = discoveryPort
        let magic = discoverMagic

        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let found = Self.performBroadcastDiscovery(port: port, magic: magic)
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self else { return }
                var merged = Dictionary(uniqueKeysWithValues: self.hosts.map { ($0.ip, $0) })
                for host in found {
                    merged[host.ip] = host
                }
                // 若本次扫描找到了新结果则以新结果为主，否则保留已有列表避免闪烁
                if !found.isEmpty {
                    self.hosts = found.sorted { $0.hostname.localizedCaseInsensitiveCompare($1.hostname) == .orderedAscending }
                } else {
                    self.hosts = merged.values.sorted { $0.hostname.localizedCaseInsensitiveCompare($1.hostname) == .orderedAscending }
                }
                self.isScanning = false
            }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    private nonisolated static func performBroadcastDiscovery(port: UInt16, magic: String) -> [DiscoveredHost] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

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

        // 单次 recvfrom 超时 220ms，便于分轮重发并及时响应取消
        var timeout = timeval(tv_sec: 0, tv_usec: 220_000)
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        // 绑定本地临时端口以接收电脑回复
        var localAddr = sockaddr_in()
        localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        localAddr.sin_family = sa_family_t(AF_INET)
        localAddr.sin_port = 0
        localAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &localAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return [] }

        let targets = broadcastTargets()
        let payload = Array(magic.utf8)
        var discovered: [String: DiscoveredHost] = [:]
        var recvBuffer = [UInt8](repeating: 0, count: 2048)

        // 连续 4 轮广播探测，覆盖总计约 1.2 秒窗口
        for _ in 0..<4 {
            if Task.isCancelled { break }

            for targetIP in targets {
                sendUDP(fd: fd, payload: payload, ip: targetIP, port: port)
            }

            let roundDeadline = Date().addingTimeInterval(0.30)
            while Date() < roundDeadline && !Task.isCancelled {
                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

                let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        recvfrom(fd, &recvBuffer, recvBuffer.count, 0, sockPtr, &senderLen)
                    }
                }

                if bytesRead <= 0 {
                    break
                }

                let data = Data(recvBuffer.prefix(Int(bytesRead)))
                if let host = parseDiscoveryReply(data: data, senderAddr: senderAddr) {
                    discovered[host.ip] = host
                }
            }
        }

        return Array(discovered.values)
    }

    private nonisolated static func sendUDP(fd: Int32, payload: [UInt8], ip: String, port: UInt16) {
        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &destAddr.sin_addr) == 1 else { return }

        _ = payload.withUnsafeBytes { rawBuf in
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
    }

    private nonisolated static func parseDiscoveryReply(data: Data, senderAddr: sockaddr_in) -> DiscoveredHost? {
        if let decoded = try? JSONDecoder().decode(DiscoveredHost.self, from: data), !decoded.ip.isEmpty {
            return decoded
        }

        // 若回复 JSON 缺少 ip 字段，则回退使用实际来源 IP
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (json["service"] as? String) == "WIFI_TOUCH_MOUSE" || json["hostname"] != nil
        else {
            return nil
        }

        var addrCopy = senderAddr.sin_addr
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }

        let fallbackIP = String(cString: ipBuf)
        let hostname = (json["hostname"] as? String) ?? "Windows PC"
        let udpPort = UInt16((json["udp_port"] as? Int) ?? 50000)
        let tcpPort = UInt16((json["tcp_port"] as? Int) ?? 50001)
        return DiscoveredHost(hostname: hostname, ip: fallbackIP, udpPort: udpPort, tcpPort: tcpPort)
    }

    /// 收集 255.255.255.255 以及本机 Wi-Fi 子网的定向广播地址，提升不同路由器兼容性。
    private nonisolated static func broadcastTargets() -> [String] {
        var targets: Set<String> = ["255.255.255.255"]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return Array(targets)
        }
        defer { freeifaddrs(firstAddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback,
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                if let broad = interface.ifa_dstaddr, broad.pointee.sa_family == UInt8(AF_INET) {
                    var broadIn = broad.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &broadIn, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buf)
                        if !ip.isEmpty && ip != "0.0.0.0" {
                            targets.insert(ip)
                        }
                    }
                } else if let mask = interface.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) {
                    let ipVal = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let maskVal = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    var calcAddr = in_addr(s_addr: ipVal | ~maskVal)
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &calcAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buf)
                        if !ip.isEmpty && ip != "0.0.0.0" {
                            targets.insert(ip)
                        }
                    }
                }
            }
            ptr = interface.ifa_next
        }

        return Array(targets)
    }
}
