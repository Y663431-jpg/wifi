import Foundation

// 1. 验证默认配置与要求一致
let defaultConfig = WakeOnLanConfig.default
precondition(defaultConfig.ip == "192.168.0.112")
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

// 4. 验证单播 IPv4 校验与广播地址拦截
let validatedIP = try WakeOnLanPacket.validateUnicastIP(" 192.168.0.112 ")
precondition(validatedIP == "192.168.0.112")

var broadcastRejected = false
do {
    _ = try WakeOnLanPacket.validateUnicastIP("255.255.255.255")
} catch WakeOnLanError.broadcastNotSupported {
    broadcastRejected = true
}
precondition(broadcastRejected, "255.255.255.255 must be rejected in unicast mode")

for invalidIP in ["", "0.0.0.0", "192.168.0.256", "192.168.0", "192.168.01.112", "example.com"] {
    var threw = false
    do {
        _ = try WakeOnLanPacket.validateUnicastIP(invalidIP)
    } catch {
        threw = true
    }
    precondition(threw, "Expected invalid IP to throw: \(invalidIP)")
}

// 5. 验证端口范围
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

// 6. 验证 UserDefaults 读写与恢复默认
let suiteName = "com.wifitouchmouse.tests.wol.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suiteName)!
defer { defaults.removePersistentDomain(forName: suiteName) }

precondition(WakeOnLanConfig.load(from: defaults) == WakeOnLanConfig.default)
let custom = WakeOnLanConfig(ip: "192.168.1.50", mac: "AA-BB-CC-DD-EE-FF", port: 7)
custom.save(to: defaults)
precondition(WakeOnLanConfig.load(from: defaults) == custom)
WakeOnLanConfig.resetToDefault(in: defaults)
precondition(WakeOnLanConfig.load(from: defaults) == WakeOnLanConfig.default)

print("All Wake-on-LAN packet, validation, and config checks passed")
