import Foundation

enum TransportMode: String, CaseIterable, Identifiable {
    case wifi
    case bluetooth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .bluetooth: return "蓝牙"
        }
    }

    var systemImage: String {
        switch self {
        case .wifi: return "wifi"
        case .bluetooth: return "dot.radiowaves.left.and.right"
        }
    }
}

struct DiscoveredBluetoothHost: Identifiable, Hashable {
    let id: UUID
    let name: String
    let rssi: Int
}

struct DiscoveredHost: Identifiable, Hashable, Codable {
    var id: String { ip }
    let hostname: String
    let ip: String
    let udpPort: UInt16
    let tcpPort: UInt16

    enum CodingKeys: String, CodingKey {
        case hostname
        case ip
        case udpPort = "udp_port"
        case tcpPort = "tcp_port"
    }

    init(
        hostname: String,
        ip: String,
        udpPort: UInt16 = 50000,
        tcpPort: UInt16 = 50001
    ) {
        self.hostname = hostname
        self.ip = ip
        self.udpPort = udpPort
        self.tcpPort = tcpPort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try container.decodeIfPresent(String.self, forKey: .hostname) ?? "Windows PC"
        ip = try container.decode(String.self, forKey: .ip)
        udpPort = try container.decodeIfPresent(UInt16.self, forKey: .udpPort) ?? 50000
        tcpPort = try container.decodeIfPresent(UInt16.self, forKey: .tcpPort) ?? 50001
    }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting(host: String)
    case connected(host: String, displayName: String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var statusLabel: String {
        switch self {
        case .disconnected:
            return "未连接"
        case .connecting(let host):
            return "正在连接 \(host)..."
        case .connected(let host, let displayName):
            if displayName.isEmpty || displayName == host {
                return "已连接 \(host)"
            }
            return "\(displayName) (\(host))"
        case .failed(let message):
            return message
        }
    }
}
