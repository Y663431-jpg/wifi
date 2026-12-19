import Foundation

@main
struct ImagePasteChecks {
    @MainActor
    static func main() async throws {
        let transfer = ImagePasteTransfer()
        let payload = Data((0..<(2 * 65536 + 17)).map { UInt8(truncatingIfNeeded: $0) })
        var wire = Data()
        var sent = 0
        var request = ""
        let result = await transfer.send(payload) { packet, processed in
            let end = packet.firstIndex(of: 10)!
            let header = try! JSONSerialization.jsonObject(with: packet[..<end]) as! [String: Any]
            let id = header["id"] as! String
            if sent == 0 { request = id }
            precondition(request == id && UUID(uuidString: id) != nil)
            precondition(header["cmd"] as? String == "image_paste")
            precondition(header["size"] as? Int == payload.count)
            precondition(header["offset"] as? Int == sent)
            let length = header["length"] as! Int
            precondition(length == min(65536, payload.count - sent))
            precondition(packet[(end + 1)...] == payload[sent..<(sent + length)])
            sent += length
            wire.append(packet)
            transfer.receive(["id": "stale", "ok": true])
            let last = sent == payload.count
            processed(true)
            if last { transfer.receive(["id": id, "ok": true, "reason": ""]) }
        }
        precondition(result == .pasted && sent == payload.count)
        if CommandLine.arguments.count == 2 {
            try wire.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        let failed = await transfer.send(payload) { _, processed in processed(false) }
        precondition(failed == .unconfirmed)
        let lost = await transfer.send(payload) { _, _ in transfer.disconnected() }
        precondition(lost == .unconfirmed)
        for bytes in [Data(), Data(count: 20 * 1024 * 1024 + 1)] {
            let rejected = await transfer.send(bytes) { _, _ in fatalError("unexpected transmission") }
            precondition(rejected == .failed("size"))
        }
        print("Image framing, stale replies, failures, disconnection and size checks passed")
    }
}
