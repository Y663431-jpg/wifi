import Foundation

enum ReconnectTarget {
    static func choose(_ hosts: [DiscoveredHost], ip: String, name: String) -> DiscoveredHost? {
        guard !ip.isEmpty else { return nil }
        let previous = hosts.first { $0.ip == ip }
        if !name.isEmpty {
            let matches = hosts.filter { $0.hostname.caseInsensitiveCompare(name) == .orderedSame }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 || previous != nil { return nil }
        }
        return previous ?? DiscoveredHost(hostname: name, ip: ip)
    }
}
