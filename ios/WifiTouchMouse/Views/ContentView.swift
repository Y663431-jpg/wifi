import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var client = MouseNetworkClient()
    @StateObject private var discovery = LanDiscoveryService()

    @AppStorage("WifiTouchMouse.sensitivity") private var sensitivity: Double = 1.4
    @AppStorage("WifiTouchMouse.invertScroll") private var invertScroll: Bool = false

    @State private var showManualIPSheet: Bool = false
    @State private var manualIPInput: String = ""

    // 深色护眼配色体系
    private let bgColor = Color(red: 0.055, green: 0.067, blue: 0.090)
    private let cardColor = Color(red: 0.094, green: 0.114, blue: 0.153)
    private let trackpadColor = Color(red: 0.078, green: 0.098, blue: 0.133)
    private let borderColor = Color.white.opacity(0.08)
    private let accentBlue = Color(red: 0.231, green: 0.510, blue: 0.965)
    private let dragAmber = Color(red: 0.961, green: 0.620, blue: 0.043)

    var body: some View {
        GeometryReader { geo in
            let totalHeight = geo.size.height
            let shortcutHeight: CGFloat = 44
            let trackpadHeight = max(totalHeight * 0.68, 280) - shortcutHeight - 10

            VStack(spacing: 10) {
                topStatusBar
                trackpadArea(height: trackpadHeight)
                shortcutButtons.frame(height: shortcutHeight)
                bottomPhysicalButtons
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(bgColor.ignoresSafeArea())
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showManualIPSheet) {
            manualConnectionSheet
        }
        .onAppear {
            manualIPInput = client.lastSavedIP
            UIApplication.shared.isIdleTimerDisabled = true
            discovery.startScan()
            client.reconnectIfNeeded()
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                client.reconnectIfNeeded()
                discovery.startScan()
            case .inactive, .background:
                UIApplication.shared.isIdleTimerDisabled = false
                client.handleSceneBackgroundOrInactive()
            @unknown default:
                break
            }
        }
    }

    // MARK: - 顶部紧凑状态栏（状态灯、自动发现列表、手动 IP、灵敏度、滚轮反转）

    private var topStatusBar: some View {
        VStack(spacing: 8) {
            // 第一行：连接状态指示 + 扫描按钮 + 手动 IP 入口
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 9, height: 9)
                        .shadow(color: statusIndicatorColor.opacity(0.6), radius: 4)

                    Text(client.connectionState.statusLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Button {
                    triggerLightHaptic()
                    discovery.startScan()
                } label: {
                    Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(discovery.isScanning ? accentBlue : .white.opacity(0.8))
                        .frame(width: 30, height: 28)
                }
                .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 8))
                .accessibilityLabel("重新扫描局域网电脑")

                Button {
                    triggerLightHaptic()
                    manualIPInput = client.connectedHostIP.isEmpty ? client.lastSavedIP : client.connectedHostIP
                    showManualIPSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "network")
                            .font(.system(size: 12, weight: .semibold))
                        Text("IP连接")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white.opacity(0.92))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                }
                .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 8, tint: accentBlue))
            }

            // 第二行：自动发现到的局域网电脑快捷胶囊列表
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    if discovery.hosts.isEmpty {
                        Button {
                            triggerLightHaptic()
                            discovery.startScan()
                        } label: {
                            HStack(spacing: 5) {
                                if discovery.isScanning {
                                    ProgressView()
                                        .scaleEffect(0.65)
                                        .tint(accentBlue)
                                } else {
                                    Image(systemName: "desktopcomputer")
                                        .font(.system(size: 11))
                                }
                                Text(discovery.isScanning ? "正在搜索同一 Wi-Fi 下的电脑..." : "未发现电脑 · 点此重扫或点右上角手动输入 IP")
                                    .font(.system(size: 11.5))
                            }
                            .foregroundColor(.white.opacity(0.65))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 13))
                    } else {
                        ForEach(discovery.hosts) { host in
                            let isSelected = client.connectionState.isConnected && client.connectedHostIP == host.ip
                            Button {
                                triggerMediumHaptic()
                                client.connect(to: host)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "desktopcomputer")
                                        .font(.system(size: 11))
                                        .foregroundColor(isSelected ? .green : accentBlue)
                                    Text(host.hostname)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(.white.opacity(0.92))
                                    Text(host.ip)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.55))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 13, tint: isSelected ? .green : nil))
                        }
                    }
                }
            }
            .frame(height: 26)

            // 第三行：灵敏度滑块（0.5x ~ 3.0x） + 滚轮反转开关
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "cursorarrow.motionlines")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.65))

                    Slider(value: $sensitivity, in: 0.5...3.0, step: 0.1)
                        .tint(accentBlue)

                    Text(String(format: "%.1fx", sensitivity))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(accentBlue)
                        .frame(width: 34, alignment: .trailing)
                }

                Divider()
                    .frame(height: 16)
                    .background(Color.white.opacity(0.15))

                HStack(spacing: 5) {
                    Text("滚轮反转")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))
                        .fixedSize()

                    Toggle("", isOn: $invertScroll)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle(tint: accentBlue))
                        .scaleEffect(0.78)
                        .frame(width: 40)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(cardColor)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(borderColor, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 中央大面积触控板（占屏幕约 70%）

    private func trackpadArea(height: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(trackpadColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(
                            client.isDragLocked ? dragAmber.opacity(0.85) : borderColor,
                            lineWidth: client.isDragLocked ? 2 : 1
                        )
                )
                .shadow(
                    color: client.isDragLocked ? dragAmber.opacity(0.18) : Color.black.opacity(0.35),
                    radius: 10,
                    x: 0,
                    y: 4
                )

            // 原生多指触控层
            TrackpadRepresentable(
                sensitivity: sensitivity,
                invertScroll: invertScroll,
                isDragLocked: client.isDragLocked,
                onMove: { dx, dy in
                    client.sendMove(dx: dx, dy: dy)
                },
                onScroll: { dy in
                    client.sendScroll(dy: dy)
                },
                onLeftClick: {
                    client.sendLeftClick()
                },
                onRightClick: {
                    client.sendRightClick()
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            // 顶部非拦截提示标签
            VStack {
                HStack {
                    if client.isDragLocked {
                        Label("拖拽锁定中 · 单指滑动即可拖拽/框选", systemImage: "lock.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(dragAmber)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(dragAmber.opacity(0.15))
                            .clipShape(Capsule())
                    } else {
                        Text("单指滑/点 · 双指点右键/双指滚轮")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.28))
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()
            }
            .allowsHitTesting(false)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
    }

    private var shortcutButtons: some View {
        HStack(spacing: 10) {
            shortcutButton("复制", icon: "doc.on.doc", action: client.sendCopy)
            shortcutButton("粘贴", icon: "doc.on.clipboard", action: client.sendPaste)
            deleteButton
                .accessibilityHint("删除光标左侧的字符或当前选中的内容")
        }
        .disabled(!client.connectionState.isConnected)
        .opacity(client.connectionState.isConnected ? 1 : 0.45)
    }

    @ViewBuilder
    private var deleteButton: some View {
        if #available(iOS 17.0, *) {
            shortcutButton("删除", icon: "delete.left", action: client.sendBackspace)
                .buttonRepeatBehavior(.enabled)
        } else {
            shortcutButton("删除", icon: "delete.left", action: client.sendBackspace)
        }
    }

    private func shortcutButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            triggerMediumHaptic()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 14))
    }

    // MARK: - 底部物理风格按键区（左键 · 拖拽锁定 · 右键）

    private var bottomPhysicalButtons: some View {
        HStack(spacing: 10) {
            PhysicalMouseButton(
                title: "左键",
                subtitle: nil,
                isHighlighted: client.isLeftButtonHeld || client.isDragLocked,
                highlightColor: client.isDragLocked ? dragAmber : accentBlue,
                onPressDown: {
                    triggerMediumHaptic()
                    if client.isDragLocked {
                        client.toggleDragLock()
                    } else {
                        client.sendLeftDown()
                    }
                },
                onPressUp: {
                    client.sendLeftUp()
                }
            )
            .frame(maxWidth: .infinity)

            Button {
                triggerMediumHaptic()
                client.toggleDragLock()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: client.isDragLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .semibold))
                    Text(client.isDragLocked ? "释放拖拽" : "拖拽锁定")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(Color.white.opacity(0.92))
                .frame(width: 84)
                .frame(maxHeight: .infinity)
            }
            .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 16, tint: client.isDragLocked ? dragAmber : nil))

            PhysicalMouseButton(
                title: "右键",
                subtitle: nil,
                isHighlighted: client.isRightButtonHeld,
                highlightColor: accentBlue,
                onPressDown: {
                    triggerMediumHaptic()
                    client.sendRightDown()
                },
                onPressUp: {
                    client.sendRightUp()
                }
            )
            .frame(maxWidth: .infinity)
        }
        .frame(maxHeight: .infinity)
        .frame(minHeight: 64)
    }

    // MARK: - 手动输入 IP 连接弹窗

    private var manualConnectionSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("电脑局域网 IP 地址")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))

                    TextField("例如：192.168.1.100", text: $manualIPInput)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                HStack(spacing: 10) {
                    Button {
                        triggerMediumHaptic()
                        client.connect(ip: manualIPInput)
                        showManualIPSheet = false
                    } label: {
                        Text("连接电脑")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(accentBlue)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if client.connectionState.isConnected {
                        Button {
                            triggerLightHaptic()
                            client.disconnect(userInitiated: true)
                            showManualIPSheet = false
                        } label: {
                            Text("断开")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.red.opacity(0.95))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(Color.red.opacity(0.16))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }

                Text("请确保 Windows 电脑端已运行，且手机与电脑处于同一局域网 Wi-Fi（默认端口 UDP 50000 / TCP 50001）。")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()
            }
            .padding(20)
            .background(bgColor.ignoresSafeArea())
            .navigationTitle("手动连接电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") {
                        showManualIPSheet = false
                    }
                }
            }
        }
        .presentationDetents([.height(280)])
        .preferredColorScheme(.dark)
    }

    // MARK: - 辅助方法

    private var statusIndicatorColor: Color {
        switch client.connectionState {
        case .connected:
            return Color(red: 0.133, green: 0.773, blue: 0.369)
        case .connecting:
            return dragAmber
        case .disconnected:
            return Color.gray
        case .failed:
            return Color.red
        }
    }

    private func triggerLightHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    private func triggerMediumHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
    }
}

private struct TouchpadGlassButtonStyle: ButtonStyle {
    let cornerRadius: CGFloat
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(TouchpadGlassSurface(
            cornerRadius: cornerRadius, tint: tint, isPressed: configuration.isPressed
        ))
    }
}

private struct TouchpadGlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let cornerRadius: CGFloat
    let tint: Color?
    let isPressed: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        glass(content, in: shape)
            .overlay(shape.strokeBorder(isPressed ? Color.white.opacity(0.55) : Color.clear))
            .scaleEffect(isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isPressed)
            .contentShape(shape)
    }

    @ViewBuilder
    private func glass(_ content: Content, in shape: RoundedRectangle) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            frosted(content, in: shape)
        }
        #else
        frosted(content, in: shape)
        #endif
    }

    private func frosted(_ content: Content, in shape: RoundedRectangle) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .background(shape.fill((tint ?? .white).opacity(0.2)))
            .overlay(shape.strokeBorder((tint ?? .white).opacity(0.32)))
    }
}

/// 鼠标按键：按下即发送 down，松手即发送 up。
private struct PhysicalMouseButton: View {
    let title: String
    let subtitle: String?
    let isHighlighted: Bool
    let highlightColor: Color
    let onPressDown: () -> Void
    let onPressUp: () -> Void

    @State private var isPressed = false

    var body: some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.92))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.55))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(TouchpadGlassSurface(
            cornerRadius: 16, tint: isHighlighted || isPressed ? highlightColor : nil, isPressed: isPressed
        ))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                        onPressDown()
                    }
                }
                .onEnded { _ in
                    if isPressed {
                        isPressed = false
                        onPressUp()
                    }
                }
        )
    }
}
