import Combine
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit

/// Prepare photos off the UI thread. Downsample the original before decoding a
/// full-resolution HEIC and bake EXIF orientation into the transmitted pixels.
private enum PasteImageEncoder {
    static let longEdge = 2048

    static func photo(_ data: Data) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return encode(UIImage(cgImage: thumbnail))
    }

    static func encode(_ image: UIImage) -> Data? {
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = min(1, CGFloat(longEdge) / max(width, height))
        let size = CGSize(width: max(1, (width * ratio).rounded()),
                          height: max(1, (height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let alpha = image.cgImage?.alphaInfo ?? .none
        let hasAlpha = alpha != .none && alpha != .noneSkipFirst && alpha != .noneSkipLast
        format.opaque = !hasAlpha
        let output = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        if hasAlpha { return output.pngData() }
        return output.jpegData(compressionQuality: 0.92)
    }
}

@MainActor
final class ImagePasteModel: ObservableObject {
    @Published var showingPicker = false
    @Published var selection: PhotosPickerItem?
    @Published private(set) var busy = false
    @Published private(set) var notice: String?

    private var pickerSession: UUID?
    private var hideNotice: Task<Void, Never>?
    private var preparation: Task<Void, Never>?

    func begin(client: MouseNetworkClient, wifi: Bool, fromAlbum: Bool) {
        guard !busy, !showingPicker else { return }
        guard wifi else { show("发图需要 Wi-Fi 连接"); return }
        guard let session = client.imagePasteSession, client.connectionState.isConnected else {
            show("请连接支持发图的 Windows 接收端（1.8.0 以上）")
            return
        }
        HapticManager.shared.actionTap()
        // The long press must not read the pasteboard or trigger its permission prompt.
        if !fromAlbum, UIPasteboard.general.hasImages, let image = UIPasteboard.general.image {
            prepare(client: client, session: session) {
                autoreleasepool { PasteImageEncoder.encode(image) }
            }
        } else {
            pickerSession = session
            selection = nil
            showingPicker = true
        }
    }

    func picked(_ item: PhotosPickerItem, client: MouseNetworkClient) {
        selection = nil  // allow choosing the very same photo again
        guard let session = pickerSession, session == client.imagePasteSession else {
            show("连接已更改，请重新选图")
            return
        }
        pickerSession = nil
        HapticManager.shared.selection()
        prepare(client: client, session: session) {
            guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
            return autoreleasepool { PasteImageEncoder.photo(data) }
        }
    }

    private func prepare(client: MouseNetworkClient, session: UUID,
                         encode: @escaping @Sendable () async -> Data?) {
        guard !busy else { return }
        busy = true
        hideNotice?.cancel()
        notice = "正在处理图片…"
        preparation = Task {
            defer {
                busy = false
                preparation = nil
            }
            let worker = Task.detached(priority: .userInitiated) { await encode() }
            let bytes = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            guard let bytes else {
                show("无法读取图片，请换一张重试")
                return
            }
            preparation = nil
            notice = "正在发送图片…"
            let result = await client.sendImage(bytes, session: session)
            guard !Task.isCancelled else { return }
            switch result {
            case .pasted:
                show("已在电脑执行粘贴")
            case .unconfirmed:
                show("未收到回执，请先检查电脑输入框")
            case .failed(let reason):
                switch reason {
                case "size": show("图片超过 20 MB")
                case "clipboard": show("电脑剪贴板正忙，请重试")
                case "changed": show("剪贴板已变化，已取消粘贴")
                case "focus": show("请重新聚焦电脑输入框后再试")
                case "input": show("按键受阻，图片已复制到电脑")
                case "disconnected": show("连接已更改，请重新发图")
                case "timeout": show("发图超时，请检查 Wi-Fi")
                default: show("发图失败，请检查电脑接收端")
                }
            }
        }
    }

    func didEnterBackground() {
        if let preparation {
            preparation.cancel()
            show("已取消发图")
        }
    }

    private func show(_ message: String) {
        HapticManager.shared.actionTap()
        notice = message
        hideNotice?.cancel()
        hideNotice = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            self?.notice = nil
        }
    }
}
