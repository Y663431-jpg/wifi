import Foundation

enum ImagePasteResult: Equatable {
    case pasted
    case failed(String)
    case unconfirmed
}

/// One NWConnection.send per header + body. Text, button and heartbeat commands
/// may be queued between frames, never inside the binary payload.
enum ImagePasteWire {
    static let maximumBytes = 20 * 1024 * 1024
    static let chunkBytes = 64 * 1024

    private struct Header: Encodable {
        let cmd = "image_paste"
        let id: String
        let size: Int
        let offset: Int
        let length: Int
    }

    static func frame(_ data: Data, id: String, offset: Int) throws -> Data {
        let length = min(chunkBytes, data.count - offset)
        let header = Header(id: id, size: data.count, offset: offset, length: length)
        var packet = try JSONEncoder().encode(header)
        packet.append(0x0A)
        let start = data.startIndex + offset
        packet.append(contentsOf: data[start..<(start + length)])
        return packet
    }
}

@MainActor
final class ImagePasteTransfer {
    typealias Transmit = (Data, @escaping @MainActor (Bool) -> Void) -> Void
    private var pending: (id: String, reply: CheckedContinuation<ImagePasteResult, Never>)?
    private var timeout: Task<Void, Never>?

    func send(_ image: Data, transmit: @escaping Transmit) async -> ImagePasteResult {
        guard pending == nil else { return .failed("busy") }
        guard !image.isEmpty, image.count <= ImagePasteWire.maximumBytes else { return .failed("size") }
        let id = UUID().uuidString
        return await withCheckedContinuation { reply in
            pending = (id, reply)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                self?.finish(id, .unconfirmed)
            }
            sendNext(image, id: id, offset: 0, transmit: transmit)
        }
    }

    private func sendNext(_ image: Data, id: String, offset: Int, transmit: @escaping Transmit) {
        guard pending?.id == id, offset < image.count else { return }
        guard let frame = try? ImagePasteWire.frame(image, id: id, offset: offset) else {
            finish(id, .failed("invalid"))
            return
        }
        transmit(frame) { [weak self] sent in
            guard sent else {
                self?.finish(id, .unconfirmed)
                return
            }
            self?.sendNext(image, id: id, offset: offset + ImagePasteWire.chunkBytes, transmit: transmit)
        }
    }

    func receive(_ message: [String: Any]) {
        guard let id = message["id"] as? String, id == pending?.id else { return }
        let reason = message["reason"] as? String ?? "failed"
        finish(id, message["ok"] as? Bool == true ? .pasted : .failed(reason))
    }

    func disconnected() {
        if let id = pending?.id { finish(id, .unconfirmed) }
    }

    private func finish(_ id: String, _ result: ImagePasteResult) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        timeout?.cancel()
        timeout = nil
        request.reply.resume(returning: result)
    }
}
