import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modeGlassNamespace

    @StateObject private var client = MouseNetworkClient()
    @StateObject private var bleClient = BluetoothMouseClient()
    @StateObject private var discovery = LanDiscoveryService()

    @AppStorage("WifiTouchMouse.transportMode") private var transportModeRaw: String = TransportMode.wifi.rawValue
    @AppStorage("WifiTouchMouse.sensitivity") private var sensitivity: Double = 1.4
    @AppStorage("WifiTouchMouse.invertScroll") private var invertScroll: Bool = false

    @State private var showManualIPSheet: Bool = false
    @State private var manualIPInput: String = ""
    @State private var touchGlowNormalized: CGPoint? = nil

    private var transportMode: TransportMode {
        TransportMode(rawValue: transportModeRaw) ?? .wifi
    }

    private var activeConnectionState: ConnectionState {
        transportMode == .wifi ? client.connectionState : bleClient.connectionState
    }

    private var activeIsConnected: Bool {
        activeConnectionState.isConnected
    }

    private var activeIsDragLocked: Bool {
        transportMode == .wifi ? client.isDragLocked : bleClient.isDragLocked
    }

    private var activeIsLeftButtonHeld: Bool {
        transportMode == .wifi ? client.isLeftButtonHeld : bleClient.isLeftButtonHeld
    }

    private var activeIsRightButtonHeld: Bool {
        transportMode == .wifi ? client.isRightButtonHeld : bleClient.isRightButtonHeld
    }

    // 深海蓝/靛紫配色基调
    private let bgDeep = Color(red: 0.032, green: 0.048, blue: 0.115)
    private let trackpadWellTop = Color(red: 0.038, green: 0.056, blue: 0.125)
    private let trackpadWellBottom = Color(red: 0.058, green: 0.068, blue: 0.165)
    private let accentCyan = Color(red: 0.45, green: 0.88, blue: 1.0)
    private let accentIndigo = Color(red: 0.48, green: 0.52, blue: 1.0)
    private let accentViolet = Color(red: 0.72, green: 0.58, blue: 1.0)

    var body: some View {
        VStack(spacing: 10) {
            brandHeader
            topStatusBar
            trackpadArea
                .frame(minHeight: 110, maxHeight: .infinity)
                .layoutPriority(1)
            bottomControlDeck
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LiquidBackdropView(
                reduceMotion: reduceMotion,
                touchGlow: touchGlowNormalized,
                isDragLocked: activeIsDragLocked
            )
            .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showManualIPSheet) {
            manualConnectionSheet
        }
        .onAppear {
            manualIPInput = client.lastSavedIP
            UIApplication.shared.isIdleTimerDisabled = true
            activateCurrentTransport()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                activateCurrentTransport()
            case .inactive, .background:
                UIApplication.shared.isIdleTimerDisabled = false
                touchGlowNormalized = nil
                client.handleSceneBackgroundOrInactive()
                bleClient.handleSceneBackgroundOrInactive()
            @unknown default:
                break
            }
        }
    }

    // MARK: - 顶部品牌栏与 Wi-Fi / 蓝牙液态玻璃模式切换

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(bgDeep)
                .frame(width: 38, height: 38)
                .background(
                    LinearGradient(
                        colors: [accentCyan, accentViolet],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .accessibilityHidden(true)

            Text("无线触控板")
                .font(.system(size: 23, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            transportModeSwitcher
        }
        .padding(.horizontal, 3)
    }

    private var transportModeSwitcher: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(TransportMode.allCases) { mode in
                    let selected = transportMode == mode
                    Button {
                        guard transportMode != mode else { return }
                        triggerMediumHaptic()
                        withAnimation(.snappy(duration: 0.25)) {
                            switchTransportMode(to: mode)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode.systemImage)
                                .font(.system(size: 11, weight: .semibold))
                            Text(mode.title)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(selected ? .white : .white.opacity(0.74))
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .contentShape(Capsule())
                        .glassEffect(
                            selected
                                ? .regular.tint(accentCyan.opacity(0.45)).interactive()
                                : .regular.interactive(),
                            in: .capsule
                        )
                        .glassEffectID(mode.id, in: modeGlassNamespace)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 顶部连接与参数卡片（原生液态玻璃容器 + 系统原生控件）

    private var topStatusBar: some View {
        VStack(spacing: 10) {
            // 第一行：连接状态指示 + 圆形交互玻璃刷新按钮 + 高光染色玻璃 IP 连接按钮
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 9, height: 9)
                        .shadow(color: statusIndicatorColor.opacity(0.75), radius: 5)

                    Text(activeConnectionState.statusLabel)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if transportMode == .wifi {
                            Button {
                                triggerLightHaptic()
                                discovery.startScan()
                            } label: {
                                Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.small)
                            .tint(discovery.isScanning ? accentCyan : nil)
                            .accessibilityLabel("重新扫描局域网电脑")

                            Button {
                                triggerLightHaptic()
                                manualIPInput = client.connectedHostIP.isEmpty ? client.lastSavedIP : client.connectedHostIP
                                showManualIPSheet = true
                            } label: {
                                Label("IP 连接", systemImage: "network")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .tint(Color(red: 0.08, green: 0.60, blue: 0.88))
                        } else {
                            Button {
                                triggerLightHaptic()
                                if bleClient.isScanning {
                                    bleClient.stopScan()
                                } else {
                                    bleClient.startScan()
                                }
                            } label: {
                                Image(systemName: bleClient.isScanning ? "dot.radiowaves.left.and.right" : "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.small)
                            .tint(bleClient.isScanning ? accentCyan : nil)
                            .accessibilityLabel("扫描蓝牙电脑")

                            if bleClient.connectionState.isConnected {
                                Button {
                                    triggerLightHaptic()
                                    bleClient.disconnect(userInitiated: true)
                                } label: {
                                    Text("断开")
                                        .font(.system(size: 12.5, weight: .semibold))
                                }
                                .buttonStyle(.glassProminent)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .tint(Color.red.opacity(0.75))
                            }
                        }
                    }
                }
            }

            // 第二行：自动发现到的电脑快捷胶囊列表（原生液态玻璃胶囊按钮）
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if transportMode == .wifi {
                            if discovery.hosts.isEmpty {
                                Button {
                                    triggerLightHaptic()
                                    discovery.startScan()
                                } label: {
                                    HStack(spacing: 6) {
                                        if discovery.isScanning {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(accentCyan)
                                        } else {
                                            Image(systemName: "desktopcomputer")
                                                .font(.system(size: 11))
                                        }
                                        Text(discovery.isScanning ? "正在搜索同一 Wi-Fi 下的电脑..." : "未发现电脑 · 点此重扫或点右上角手动输入 IP")
                                            .font(.system(size: 11.5))
                                    }
                                    .foregroundStyle(.white.opacity(0.78))
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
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
                                                .foregroundStyle(isSelected ? .green : accentCyan)
                                            Text(host.hostname)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.95))
                                            Text(host.ip)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                    }
                                    .buttonStyle(.glass)
                                    .buttonBorderShape(.capsule)
                                    .controlSize(.small)
                                    .tint(isSelected ? .green : nil)
                                }
                            }
                        } else {
                            if bleClient.discoveredHosts.isEmpty {
                                Button {
                                    triggerLightHaptic()
                                    bleClient.startScan()
                                } label: {
                                    HStack(spacing: 6) {
                                        if bleClient.isScanning {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(accentCyan)
                                        } else {
                                            Image(systemName: "dot.radiowaves.left.and.right")
                                                .font(.system(size: 11))
                                        }
                                        Text(bleClient.bluetoothStatusHint.isEmpty ? "点此扫描附近蓝牙电脑" : bleClient.bluetoothStatusHint)
                                            .font(.system(size: 11.5))
                                    }
                                    .foregroundStyle(.white.opacity(0.78))
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                            } else {
                                ForEach(bleClient.discoveredHosts) { host in
                                    let isSelected = bleClient.connectionState.isConnected && bleClient.connectedPeripheralID == host.id
                                    Button {
                                        triggerMediumHaptic()
                                        bleClient.connect(to: host)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right")
                                                .font(.system(size: 11))
                                                .foregroundStyle(isSelected ? .green : accentCyan)
                                            Text(host.name)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.95))
                                            Text("\(host.rssi)dB")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                    }
                                    .buttonStyle(.glass)
                                    .buttonBorderShape(.capsule)
                                    .controlSize(.small)
                                    .tint(isSelected ? .green : nil)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 第三行：系统原生灵敏度滑块与原生滚轮反转开关（直接生效 iOS 26/27 原生液态玻璃外观）
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "cursorarrow.motionlines")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.72))

                    Slider(value: $sensitivity, in: 0.5...3.0, step: 0.1)
                        .tint(.cyan)

                    Text(String(format: "%.1fx", sensitivity))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accentCyan)
                        .frame(width: 34, alignment: .trailing)
                }

                Divider()
                    .frame(height: 18)

                HStack(spacing: 6) {
                    Text("滚轮反转")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .fixedSize()

                    Toggle("滚轮反转", isOn: $invertScroll)
                        .labelsHidden()
                        .tint(.cyan)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    // MARK: - 中央大面积沉降式触控区（保持低延迟与清晰度，仅边缘保留极轻 .clear 玻璃层次）

    private var trackpadArea: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let active = activeIsLeftButtonHeld || activeIsRightButtonHeld || activeIsDragLocked
        let highlight = activeIsDragLocked ? accentIndigo : activeIsRightButtonHeld ? accentViolet : accentCyan

        return ZStack {
            // 深色沉降底面，与上下悬浮液态玻璃形成立体反差
            shape
                .fill(
                    LinearGradient(
                        colors: [trackpadWellTop.opacity(0.84), trackpadWellBottom.opacity(0.76)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: .black.opacity(0.45), radius: 12, x: 0, y: 6)

            // 极轻 .clear 原生透明玻璃折射边界（不厚重、不发糊）
            shape
                .fill(.clear)
                .glassEffect(
                    active ? .clear.tint(highlight.opacity(0.22)) : .clear,
                    in: .rect(cornerRadius: 28)
                )
                .allowsHitTesting(false)

            // 原生 UIKit 多指低延迟触控层
            TrackpadRepresentable(
                sensitivity: sensitivity,
                invertScroll: invertScroll,
                isDragLocked: activeIsDragLocked,
                onMove: { dx, dy in
                    sendMove(dx: dx, dy: dy)
                },
                onScroll: { dy in
                    sendScroll(dy: dy)
                },
                onLeftClick: {
                    sendLeftClick()
                },
                onRightClick: {
                    sendRightClick()
                },
                onTouchGlowChanged: { normalizedPoint in
                    touchGlowNormalized = normalizedPoint
                }
            )
            .clipShape(shape)

            VStack(spacing: 5) {
                Image(systemName: activeIsDragLocked ? "lock.fill" : "computermouse")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(highlight.opacity(active ? 1 : 0.78))
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                Text(activeIsDragLocked ? "拖拽锁定中" : "触控区")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                Text(activeIsDragLocked ? "单指滑动拖拽或框选" : "单指轻点左键 · 双指轻点右键\n双指滑动滚动")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
            }
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 底部 8 颗操作按键（统一包裹在同一 GlassEffectContainer 内，原生流体融合 + 交互光影）

    private var bottomControlDeck: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 10) {
                shortcutButtons.frame(height: 46)
                bottomPhysicalButtons.frame(height: 58)
                scrollButtons.frame(height: 46)
            }
        }
    }

    private var shortcutButtons: some View {
        HStack(spacing: 10) {
            liquidActionButton("复制", icon: "doc.on.doc", action: sendCopy)
            liquidActionButton("粘贴", icon: "doc.on.clipboard", action: sendPaste)
            liquidActionButton(
                "删除",
                icon: "delete.left",
                tint: Color.red.opacity(0.45),
                repeatable: true,
                action: sendBackspace
            )
            .accessibilityHint("删除光标左侧的字符或当前选中的内容")
        }
        .disabled(!activeIsConnected)
    }

    private var scrollButtons: some View {
        HStack(spacing: 10) {
            liquidActionButton("向上滚动", icon: "arrow.up", repeatable: true) {
                sendScroll(dy: 120)
            }
            liquidActionButton("向下滚动", icon: "arrow.down", repeatable: true) {
                sendScroll(dy: -120)
            }
        }
        .disabled(!activeIsConnected)
    }

    @ViewBuilder
    private func liquidActionButton(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        repeatable: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let btn = Button {
            triggerMediumHaptic()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(activeIsConnected ? .white.opacity(0.95) : .white.opacity(0.38))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
                .glassEffect(
                    tint != nil ? .regular.tint(tint!).interactive() : .regular.interactive(),
                    in: .capsule
                )
        }
        .buttonStyle(.plain)

        if repeatable {
            btn.buttonRepeatBehavior(.enabled)
        } else {
            btn
        }
    }

    private var bottomPhysicalButtons: some View {
        HStack(spacing: 10) {
            PhysicalMouseButton(
                title: "左键",
                subtitle: nil,
                isHighlighted: activeIsLeftButtonHeld || activeIsDragLocked,
                highlightColor: activeIsDragLocked ? accentIndigo : accentCyan,
                onPressDown: {
                    triggerMediumHaptic()
                    if activeIsDragLocked {
                        toggleDragLock()
                    } else {
                        sendLeftDown()
                    }
                },
                onPressUp: {
                    sendLeftUp()
                }
            )
            .frame(maxWidth: .infinity)

            Button {
                triggerMediumHaptic()
                toggleDragLock()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: activeIsDragLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .semibold))
                    Text(activeIsDragLocked ? "释放拖拽" : "拖拽锁定")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.95))
                .frame(width: 88)
                .frame(maxHeight: .infinity)
                .contentShape(Capsule())
                .glassEffect(
                    activeIsDragLocked
                        ? .regular.tint(Color.indigo.opacity(0.75)).interactive()
                        : .regular.interactive(),
                    in: .capsule
                )
            }
            .buttonStyle(.plain)

            PhysicalMouseButton(
                title: "右键",
                subtitle: nil,
                isHighlighted: activeIsRightButtonHeld,
                highlightColor: accentViolet,
                onPressDown: {
                    triggerMediumHaptic()
                    sendRightDown()
                },
                onPressUp: {
                    sendRightUp()
                }
            )
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - 手动输入 IP 连接弹窗（原生液态玻璃风格）

    private var manualConnectionSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("电脑局域网 IP 地址")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))

                    TextField("例如：192.168.1.100", text: $manualIPInput)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .glassEffect(.regular, in: .rect(cornerRadius: 14))
                }

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            triggerMediumHaptic()
                            client.connect(ip: manualIPInput)
                            showManualIPSheet = false
                        } label: {
                            Text("连接电脑")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .tint(Color(red: 0.08, green: 0.60, blue: 0.88))

                        if client.connectionState.isConnected {
                            Button {
                                triggerLightHaptic()
                                client.disconnect(userInitiated: true)
                                showManualIPSheet = false
                            } label: {
                                Text("断开")
                                    .font(.system(size: 15, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .tint(.red)
                        }
                    }
                }

                Text("请确保 Windows 电脑端已运行，且手机与电脑处于同一局域网 Wi-Fi（默认端口 UDP 50000 / TCP 50001）。")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.60))
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()
            }
            .padding(20)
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

    // MARK: - 辅助方法与双模指令路由

    private func activateCurrentTransport() {
        switch transportMode {
        case .wifi:
            discovery.startScan()
            client.reconnectIfNeeded()
        case .bluetooth:
            discovery.stopScan()
            bleClient.activateAndScan(autoReconnect: true)
        }
    }

    private func switchTransportMode(to mode: TransportMode) {
        if mode == .wifi {
            bleClient.disconnect(userInitiated: false)
            transportModeRaw = mode.rawValue
            discovery.startScan()
            client.reconnectIfNeeded()
        } else {
            discovery.stopScan()
            client.disconnect(userInitiated: false)
            transportModeRaw = mode.rawValue
            bleClient.activateAndScan(autoReconnect: true)
        }
    }

    private func sendMove(dx: Int, dy: Int) {
        if transportMode == .wifi { client.sendMove(dx: dx, dy: dy) } else { bleClient.sendMove(dx: dx, dy: dy) }
    }

    private func sendScroll(dy: Int) {
        if transportMode == .wifi { client.sendScroll(dy: dy) } else { bleClient.sendScroll(dy: dy) }
    }

    private func sendLeftClick() {
        if transportMode == .wifi { client.sendLeftClick() } else { bleClient.sendLeftClick() }
    }

    private func sendLeftDown() {
        if transportMode == .wifi { client.sendLeftDown() } else { bleClient.sendLeftDown() }
    }

    private func sendLeftUp() {
        if transportMode == .wifi { client.sendLeftUp() } else { bleClient.sendLeftUp() }
    }

    private func sendRightClick() {
        if transportMode == .wifi { client.sendRightClick() } else { bleClient.sendRightClick() }
    }

    private func sendRightDown() {
        if transportMode == .wifi { client.sendRightDown() } else { bleClient.sendRightDown() }
    }

    private func sendRightUp() {
        if transportMode == .wifi { client.sendRightUp() } else { bleClient.sendRightUp() }
    }

    private func sendCopy() {
        if transportMode == .wifi { client.sendCopy() } else { bleClient.sendCopy() }
    }

    private func sendPaste() {
        if transportMode == .wifi { client.sendPaste() } else { bleClient.sendPaste() }
    }

    private func sendBackspace() {
        if transportMode == .wifi { client.sendBackspace() } else { bleClient.sendBackspace() }
    }

    private func toggleDragLock() {
        if transportMode == .wifi { client.toggleDragLock() } else { bleClient.toggleDragLock() }
    }

    private var statusIndicatorColor: Color {
        switch activeConnectionState {
        case .connected:
            return Color(red: 0.133, green: 0.773, blue: 0.369)
        case .connecting:
            return Color(red: 1.0, green: 0.78, blue: 0.38)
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

/// 底层流动深蓝/靛紫 MeshGradient + 触控跟手环境光晕，为上层液态玻璃提供丰富的实时折射色彩层次
private struct LiquidBackdropView: View {
    let reduceMotion: Bool
    let touchGlow: CGPoint?
    let isDragLocked: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate * 0.28
            let driftX = Float(0.5 + 0.14 * sin(t))
            let driftY = Float(0.48 + 0.12 * cos(t * 0.83))
            let topMidX = Float(0.52 + 0.10 * cos(t * 0.65))
            let botMidX = Float(0.48 + 0.11 * sin(t * 0.72))

            ZStack {
                MeshGradient(
                    width: 3,
                    height: 3,
                    points: [
                        SIMD2<Float>(0.0, 0.0),   SIMD2<Float>(topMidX, 0.0), SIMD2<Float>(1.0, 0.0),
                        SIMD2<Float>(0.0, 0.45),  SIMD2<Float>(driftX, driftY), SIMD2<Float>(1.0, 0.52),
                        SIMD2<Float>(0.0, 1.0),   SIMD2<Float>(botMidX, 1.0), SIMD2<Float>(1.0, 1.0)
                    ],
                    colors: [
                        Color(red: 0.035, green: 0.068, blue: 0.165),
                        Color(red: 0.065, green: 0.150, blue: 0.305),
                        Color(red: 0.055, green: 0.075, blue: 0.215),

                        Color(red: 0.045, green: 0.120, blue: 0.245),
                        Color(red: 0.115, green: 0.110, blue: 0.310),
                        Color(red: 0.135, green: 0.085, blue: 0.275),

                        Color(red: 0.030, green: 0.055, blue: 0.140),
                        Color(red: 0.120, green: 0.080, blue: 0.285),
                        Color(red: 0.050, green: 0.115, blue: 0.265)
                    ]
                )

                // 触控区滑动时在底层投射一团低饱和度柔和跟手光晕，供周边液态玻璃边缘实时折射
                if let glow = touchGlow {
                    let glowColor = isDragLocked
                        ? Color(red: 0.38, green: 0.46, blue: 0.98)
                        : Color(red: 0.24, green: 0.72, blue: 0.96)
                    RadialGradient(
                        colors: [
                            glowColor.opacity(0.28),
                            Color(red: 0.46, green: 0.30, blue: 0.84).opacity(0.14),
                            .clear
                        ],
                        center: UnitPoint(
                            x: 0.12 + glow.x * 0.76,
                            y: 0.26 + glow.y * 0.46
                        ),
                        startRadius: 16,
                        endRadius: 270
                    )
                    .blendMode(.screen)
                    .animation(.easeOut(duration: 0.20), value: touchGlow)
                }
            }
        }
    }
}

/// 物理按压风格鼠标按键：按下即发送 down，松手即发送 up，表面采用真·原生交互液态玻璃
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
                .foregroundStyle(.white.opacity(0.95))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.62))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Capsule())
        .glassEffect(
            (isHighlighted || isPressed)
                ? .regular.tint(highlightColor.opacity(0.52)).interactive()
                : .regular.interactive(),
            in: .capsule
        )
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
