import Foundation

// 1. 验证默认配置与要求一致（默认使用子网定向广播地址，不依赖 ARP 缓存）
let defaultConfig = WakeOnLanConfig.default
precondition(defaultConfig.ip == "192.168.0.255")
precondition(defaultConfig.mac == "E8-9C-25-DD-55-71")
precondition(defaultConfig.port == 9)

// 2. 验证 102 字节标准 Wake-on-LAN 魔术包结构（6 x 0xFF + 16 x MAC）
let expectedMAC: [UInt8] = [0xE8, 0x9C, 0x25, 0xDD, 0x55, 0x71]
let packet = try WakeOnLanPacket.buildMagicPacket(mac: defaultConfig.mac)
precondition(packet.count == 102, "Magic packet must be exactly 102 bytes")

let bytes = [UInt8](packet)
precondition(Array(bytes[0..<6]) == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
for i in 0..<16 {
    let start = 6 + i * 6
    let slice = Array(bytes[start..<(start + 6)])
    precondition(slice == expectedMAC, "MAC repeat #\(i) mismatch")
}

// 3. 验证 MAC 地址多种分隔符与大小写解析
for variant in ["E8-9C-25-DD-55-71", "e8:9c:25:dd:55:71", "e8 9c 25 dd 55 71", "e89c25dd5571"] {
    let parsed = try WakeOnLanPacket.parseMAC(variant)
    precondition(parsed == expectedMAC)
    precondition(WakeOnLanPacket.formatMAC(parsed) == "E8-9C-25-DD-55-71")
}

for invalidMAC in ["", "E8-9C-25-DD-55", "E8-9C-25-DD-55-GG", "E8-9C-25-DD-55-71-00"] {
    var threw = false
    do {
        _ = try WakeOnLanPacket.parseMAC(invalidMAC)
    } catch {
        threw = true
    }
    precondition(threw, "Expected invalid MAC to throw: \(invalidMAC)")
}

// 4. 验证目标 IPv4 校验（允许子网广播、受限广播 255.255.255.255 及单播地址）
let validatedUnicast = try WakeOnLanPacket.validateTargetIP(" 192.168.0.112 ")
precondition(validatedUnicast == "192.168.0.112")
let validatedSubnetBroadcast = try WakeOnLanPacket.validateTargetIP("192.168.0.255")
precondition(validatedSubnetBroadcast == "192.168.0.255")
let validatedLimitedBroadcast = try WakeOnLanPacket.validateTargetIP("255.255.255.255")
precondition(validatedLimitedBroadcast == "255.255.255.255")

for invalidIP in ["", "0.0.0.0", "192.168.0.256", "192.168.0", "192.168.01.112", "example.com"] {
    var threw = false
    do {
        _ = try WakeOnLanPacket.validateTargetIP(invalidIP)
    } catch {
        threw = true
    }
    precondition(threw, "Expected invalid IP to throw: \(invalidIP)")
}

// 5. 验证广播发送计划：旧单播 IP 自动推导 /24 子网广播并附带受限广播，零 ARP 依赖
let planFromLegacyUnicast = try WakeOnLanPacket.makeDispatchPlan(
    configuredIP: "192.168.0.112",
    interfaceBroadcasts: ["192.168.0.255"]
)
precondition(planFromLegacyUnicast.broadcastTargets == ["192.168.0.255", "255.255.255.255"])
precondition(planFromLegacyUnicast.unicastTarget == "192.168.0.112")

let planFromUnicastWithoutInterface = try WakeOnLanPacket.makeDispatchPlan(
    configuredIP: "192.168.31.88",
    interfaceBroadcasts: []
)
precondition(planFromUnicastWithoutInterface.broadcastTargets == ["192.168.31.255", "255.255.255.255"])
precondition(planFromUnicastWithoutInterface.unicastTarget == "192.168.31.88")

let planFromSubnetBroadcast = try WakeOnLanPacket.makeDispatchPlan(
    configuredIP: "192.168.0.255",
    interfaceBroadcasts: ["192.168.0.255"]
)
precondition(planFromSubnetBroadcast.broadcastTargets == ["192.168.0.255", "255.255.255.255"])
precondition(planFromSubnetBroadcast.unicastTarget == nil)

let planFromLimitedBroadcast = try WakeOnLanPacket.makeDispatchPlan(
    configuredIP: "255.255.255.255",
    interfaceBroadcasts: ["192.168.0.255"]
)
precondition(planFromLimitedBroadcast.broadcastTargets == ["192.168.0.255", "255.255.255.255"])
precondition(planFromLimitedBroadcast.unicastTarget == nil)

// 6. 验证端口范围
let validatedPort9 = try WakeOnLanPacket.validatePort(string: "9")
let validatedPortMax = try WakeOnLanPacket.validatePort(string: "65535")
precondition(validatedPort9 == 9)
precondition(validatedPortMax == 65535)
for invalidPort in ["", "0", "-1", "65536", "abc"] {
    var threw = false
    do {
        _ = try WakeOnLanPacket.validatePort(string: invalidPort)
    } catch {
        threw = true
    }
    precondition(threw, "Expected invalid port to throw: \(invalidPort)")
}

// 7. 验证单播探活 IP 解析（绝不把 .255 广播地址拿去做主机开机检测）
precondition(WakeOnLanPacket.isUnicastHostIP("192.168.0.112"))
precondition(!WakeOnLanPacket.isUnicastHostIP("192.168.0.255"))
precondition(!WakeOnLanPacket.isUnicastHostIP("255.255.255.255"))
precondition(!WakeOnLanPacket.isUnicastHostIP("192.168.0.0"))
precondition(!WakeOnLanPacket.isUnicastHostIP("0.0.0.0"))

precondition(
    WakeOnLanPacket.resolveProbeHostIP(
        connectedIP: "",
        configuredIP: "192.168.0.255",
        lastSavedIP: "192.168.0.112",
        discoveredIP: nil
    ) == "192.168.0.112"
)
precondition(
    WakeOnLanPacket.resolveProbeHostIP(
        connectedIP: "192.168.0.120",
        configuredIP: "192.168.0.255",
        lastSavedIP: "192.168.0.112",
        discoveredIP: nil
    ) == "192.168.0.120"
)
precondition(
    WakeOnLanPacket.resolveProbeHostIP(
        connectedIP: "",
        configuredIP: "192.168.0.255",
        lastSavedIP: "",
        discoveredIP: nil
    ) == WakeOnLanConfig.defaultHostIP
)

// 8. 验证 UserDefaults 读写与恢复默认
let suiteName = "com.wifitouchmouse.tests.wol.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suiteName)!
defer { defaults.removePersistentDomain(forName: suiteName) }

precondition(WakeOnLanConfig.load(from: defaults) == WakeOnLanConfig.default)
let custom = WakeOnLanConfig(ip: "192.168.1.255", mac: "AA-BB-CC-DD-EE-FF", port: 7)
custom.save(to: defaults)
precondition(WakeOnLanConfig.load(from: defaults) == custom)
WakeOnLanConfig.resetToDefault(in: defaults)
precondition(WakeOnLanConfig.load(from: defaults) == WakeOnLanConfig.default)

print("All Wake-on-LAN broadcast packet, dispatch plan, validation, and config checks passed")
