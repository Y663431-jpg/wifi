import Foundation

let old = "192.168.0.102"
let moved = DiscoveredHost(hostname: "Desktop", ip: "192.168.0.107")
let other = DiscoveredHost(hostname: "Other", ip: old)
let duplicate = DiscoveredHost(hostname: "DESKTOP", ip: old)
func pick(_ hosts: [DiscoveredHost], _ name: String = "desktop") -> DiscoveredHost? {
    ReconnectTarget.choose(hosts, ip: old, name: name)
}
precondition(pick([other, moved]) == moved)
precondition(pick([other]) == nil)
precondition(pick([moved, duplicate]) == nil)
precondition(pick([])?.ip == old)
precondition(pick([moved], "")?.ip == old)
precondition(pick([duplicate]) == duplicate)
precondition(ReconnectTarget.choose([moved], ip: "", name: "") == nil)
print("7 reconnect target checks passed")
