import SwiftUI
import CryptoKit
import Photos

@MainActor
final class ScreenTransfer: ObservableObject {
    @Published var image: UIImage?
    @Published var message = ""
    @Published var working = false
    var available = false

    private var request = ""
    private var privateKey: Curve25519.KeyAgreement.PrivateKey?
    private var key: SymmetricKey?
    private var bytes = Data()
    private var timer: Task<Void, Never>?

    func disconnected() {
        available = false
        if working { fail("电脑连接已断开") }
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        request = ""
        privateKey = nil
        key = nil
        bytes = Data()
        working = false
        image = nil
        message = ""
    }

    func fail(_ text: String) {
        cancel()
        message = text
        HapticManager.shared.notifyFailed()
    }

    private func timeout(_ seconds: UInt64) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            self?.fail("截图请求超时，请重试")
        }
    }

    func begin(_ client: MouseNetworkClient) {
        cancel()
        guard available, client.connectionState.isConnected else {
            message = "请通过 Wi-Fi 连接 1.7.0 或更高版本的电脑接收端"
            return
        }
        request = UUID().uuidString
        working = true
        let pair = Curve25519.KeyAgreement.PrivateKey()
        privateKey = pair
        timeout(20)
        client.screenCommand(
            "screen_grab",
            ["id": request, "key": pair.publicKey.rawRepresentation.base64EncodedString()]
        )
    }

    func receive(_ cmd: String, _ obj: [String: Any]) {
        guard working, obj["id"] as? String == request else { return }
        do {
            switch cmd {
            case "screen_key":
                guard let privateKey, let raw = Data(base64Encoded: obj["key"] as? String ?? "") else {
                    fail("无法建立加密截图通道")
                    return
                }
                let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
                let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
                let material = shared.withUnsafeBytes { Data($0) } + Data(request.utf8)
                key = SymmetricKey(data: SHA256.hash(data: material))
                self.privateKey = nil
            case "screen_data":
                guard key != nil,
                      let chunk = Data(base64Encoded: obj["data"] as? String ?? ""),
                      chunk.count <= 24576,
                      bytes.count + chunk.count <= 12 * 1024 * 1024 + 28 else {
                    fail("截图数据无效或过大")
                    return
                }
                bytes.append(chunk)
            case "screen_done":
                guard let key else {
                    fail("截图校验失败，请重试")
                    return
                }
                let box = try AES.GCM.SealedBox(combined: bytes)
                let plain = try AES.GCM.open(box, using: key, authenticating: Data(request.utf8))
                guard let result = UIImage(data: plain) else {
                    fail("截图解码失败")
                    return
                }
                cancel()
                image = result
                HapticManager.shared.actionTap()
            case "screen_error":
                switch obj["reason"] as? String {
                case "busy":
                    fail("操作太快了，请稍候再试")
                case "unavailable":
                    fail("电脑端未启用截图组件，请更新电脑接收端")
                case "upgrade":
                    fail("请更新手机与电脑接收端至最新版本")
                default:
                    fail("无法截取主屏幕，请检查电脑是否已解锁")
                }
            default:
                break
            }
        } catch {
            fail("截图解密失败，请重试")
        }
    }
}

struct ComputerScreenSheet: View {
    @ObservedObject var transfer: ScreenTransfer
    let client: MouseNetworkClient
    @Environment(\.dismiss) private var dismiss
    @State private var sharing = false
    @State private var saving = false
    @State private var saved = false
    @State private var saveError = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var cropping = false
    @State private var selection: CGRect = .zero

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let image = transfer.image {
                    preview(image)
                    Text("\(Int(image.size.width)) × \(Int(image.size.height))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.primary)
                    Text(cropping ? "拖动选择保留的区域" : "双指缩放 · 双击还原")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    actionBar(for: image)
                        .disabled(cropping)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                        .sheet(isPresented: $sharing) {
                            ScreenShare(image: image)
                        }
                } else if transfer.working {
                    Spacer()
                    ProgressView("正在截取电脑主屏幕…")
                        .controlSize(.large)
                    Spacer()
                } else if !transfer.message.isEmpty {
                    Spacer()
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(transfer.message)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 24)
                    Button("重试") {
                        HapticManager.shared.actionTap()
                        retake()
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
            }
            .navigationTitle("电脑截图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cropping ? "取消" : "关闭") {
                        HapticManager.shared.actionTap()
                        if cropping {
                            cropping = false
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let image = transfer.image {
                        Button(cropping ? "完成" : "裁剪") {
                            HapticManager.shared.actionTap()
                            if cropping {
                                crop(image)
                            } else {
                                selection = .zero
                                zoom = 1
                                cropping = true
                            }
                        }
                        .disabled(saving || (cropping && selection.isEmpty))
                    }
                }
            }
            .alert("未能保存，请检查相册写入权限", isPresented: $saveError) {
                Button("好", role: .cancel) {}
            }
        }
        .onAppear {
            if !transfer.working && transfer.image == nil && transfer.message.isEmpty {
                transfer.begin(client)
            }
        }
    }

    @ViewBuilder
    private func actionBar(for image: UIImage) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        HapticManager.shared.actionTap()
                        retake()
                    } label: {
                        Label("重截", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.glass)

                    Button {
                        HapticManager.shared.actionTap()
                        save(image)
                    } label: {
                        Label(saved ? "已保存" : "保存相册", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(saving || saved)

                    Button {
                        HapticManager.shared.actionTap()
                        sharing = true
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        } else {
            HStack(spacing: 12) {
                Button {
                    HapticManager.shared.actionTap()
                    retake()
                } label: {
                    Label("重截", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                Button {
                    HapticManager.shared.actionTap()
                    save(image)
                } label: {
                    Label(saved ? "已保存" : "保存相册", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving || saved)

                Button {
                    HapticManager.shared.actionTap()
                    sharing = true
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
    }

    private func retake() {
        saved = false
        saving = false
        cropping = false
        selection = .zero
        zoom = 1
        transfer.begin(client)
    }

    private func preview(_ image: UIImage) -> some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / max(1, image.size.width), geo.size.height / max(1, image.size.height))
            let w = image.size.width * scale
            let h = image.size.height * scale
            let z = min(6, max(1, zoom * pinch))
            if cropping {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: w, height: h)
                    .overlay(alignment: .topLeading) {
                        Rectangle()
                            .stroke(.blue, lineWidth: 2)
                            .frame(width: w * selection.width, height: h * selection.height)
                            .offset(x: w * selection.minX, y: h * selection.minY)
                    }
                    .gesture(
                        DragGesture(minimumDistance: 2).onChanged { g in
                            let box = CGRect(
                                x: g.startLocation.x / max(1, w),
                                y: g.startLocation.y / max(1, h),
                                width: g.translation.width / max(1, w),
                                height: g.translation.height / max(1, h)
                            ).standardized
                            let clipped = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                            selection = clipped.isNull ? .zero : clipped
                        }
                    )
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .frame(width: w * z, height: h * z)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                        .onTapGesture(count: 2) { zoom = 1 }
                }
                .simultaneousGesture(
                    MagnificationGesture()
                        .updating($pinch) { value, state, _ in state = value }
                        .onEnded { zoom = min(6, max(1, zoom * $0)) }
                )
            }
        }
    }

    private func crop(_ image: UIImage) {
        guard let cg = image.cgImage else { return }
        let rect = selection.applying(CGAffineTransform(scaleX: CGFloat(cg.width), y: CGFloat(cg.height))).integral
        if let part = cg.cropping(to: rect) {
            transfer.image = UIImage(cgImage: part)
            saved = false
            cropping = false
        }
    }

    private func save(_ image: UIImage) {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard permission == .authorized || permission == .limited else {
                saveError = true
                HapticManager.shared.notifyFailed()
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    _ = PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
                saved = true
                HapticManager.shared.notifyConnected()
            } catch {
                saveError = true
                HapticManager.shared.notifyFailed()
            }
        }
    }
}

private struct ScreenShare: UIViewControllerRepresentable {
    let image: UIImage
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
