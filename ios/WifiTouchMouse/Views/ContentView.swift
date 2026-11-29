import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var client = MouseNetworkClient()
    @StateObject private var bleClient = BluetoothMouseClient()
    @StateObject private var discovery = LanDiscoveryService()

    @AppStorage("WifiTouchMouse.transportMode") private var transportModeRaw: String = TransportMode.wifi.rawValue
    @AppStorage("WifiTouchMouse.sensitivity") private var sensitivity: Double = 1.4
    @AppStorage("WifiTouchMouse.invertScroll") private var invertScroll: Bool = false

    @State private var showManualIPSheet: Bool = false
    @State private var manualIPInput: String = ""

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

    private let bgColor = Color(red: 0.043, green: 0.063, blue: 0.129)
    private let cardColor = Color(red: 0.094, green: 0.153, blue: 0.278)
    private let trackpadColor = Color(red: 0.063, green: 0.102, blue: 0.196)
    private let borderColor = Color(red: 0.68, green: 0.80, blue: 1).opacity(0.30)
    private let accentBlue = Color(red: 0.65, green: 0.92, blue: 1)
    private let accentViolet = Color(red: 0.80, green: 0.72, blue: 1)
    private let dragAmber = Color(red: 1, green: 0.83, blue: 0.61)

    var body: some View {
        VStack(spacing: 9) {
            brandHeader
            topStatusBar
            trackpadArea
                .frame(minHeight: 110, maxHeight: .infinity)
                .layoutPriority(1)
            shortcutButtons.frame(height: 44)
            bottomPhysicalButtons.frame(height: 58)
            scrollButtons.frame(height: 44)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { backdrop.ignoresSafeArea() }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showManualIPSheet) {
            manualConnectionSheet
        }
        .onAppear {
            manualIPInput = client.lastSavedIP
            UIApplication.shared.isIdleTimerDisabled = true
            activateCurrentTransport()
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                activateCurrentTransport()
            case .inactive, .background:
                UIApplication.shared.isIdleTimerDisabled = false
                client.handleSceneBackgroundOrInactive()
                bleClient.handleSceneBackgroundOrInactive()
            @unknown default:
                break
            }
        }
    }

    private var backdrop: some View {
        ZStack {
            bgColor
            RadialGradient(
                colors: [Color(red: 0.14, green: 0.28, blue: 0.47), .clear],
                center: .topLeading, startRadius: 12, endRadius: 460
            )
            RadialGradient(
                colors: [Color(red: 0.21, green: 0.15, blue: 0.37), .clear],
                center: .bottomTrailing, startRadius: 20, endRadius: 390
            )
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(bgColor)
                .frame(width: 40, height: 40)
                .background(
                    LinearGradient(colors: [accentBlue, accentViolet], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 13)
                )
                .accessibilityHidden(true)

            Text("无线触控板")
                .font(.system(size: 24, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            transportModeSwitcher
        }
        .padding(.horizontal, 3)
    }

    private var transportModeSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(TransportMode.allCases) { mode in
                let selected = transportMode == mode
                Button {
                    guard transportMode != mode else { return }
                    triggerMediumHaptic()
                    switchTransportMode(to: mode)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode.systemImage)
                            .font(.system(size: 11, weight: .semibold))
                        Text(mode.title)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(selected ? bgColor : .white.opacity(0.75))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        Capsule()
                            .fill(selected ? accentBlue : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(cardColor.opacity(0.85))
                .overlay(Capsule().stroke(borderColor, lineWidth: 1))
        )
    }

    // MARK: - 顶部紧凑状态栏（状态灯、自动发现列表、手动 IP / 蓝牙切换、灵敏度、滚轮反转）

    private var topStatusBar: some View {
        VStack(spacing: 8) {
            // 第一行：连接状态指示 + 扫描按钮 + 模式操作入口
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 9, height: 9)
                        .shadow(color: statusIndicatorColor.opacity(0.6), radius: 4)

                    Text(activeConnectionState.statusLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                if transportMode == .wifi {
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
                            .foregroundColor(bleClient.isScanning ? accentBlue : .white.opacity(0.8))
                            .frame(width: 30, height: 28)
                    }
                    .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 8))
                    .accessibilityLabel("扫描蓝牙电脑")

                    if bleClient.connectionState.isConnected {
                        Button {
                            triggerLightHaptic()
                            bleClient.disconnect(userInitiated: true)
                        } label: {
                            Text("断开")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(red: 1, green: 0.72, blue: 0.74))
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                        }
                        .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 8, tint: Color.red))
                    }
                }
            }

            // 第二行：自动发现到的电脑快捷胶囊列表（Wi-Fi 或 蓝牙）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    if transportMode == .wifi {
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
                    } else {
                        if bleClient.discoveredHosts.isEmpty {
                            Button {
                                triggerLightHaptic()
                                bleClient.startScan()
                            } label: {
                                HStack(spacing: 5) {
                                    if bleClient.isScanning {
                                        ProgressView()
                                            .scaleEffect(0.65)
                                            .tint(accentBlue)
                                    } else {
                                        Image(systemName: "dot.radiowaves.left.and.right")
                                            .font(.system(size: 11))
                                    }
                                    Text(bleClient.bluetoothStatusHint.isEmpty ? "点此扫描附近蓝牙电脑" : bleClient.bluetoothStatusHint)
                                        .font(.system(size: 11.5))
                                }
                                .foregroundColor(.white.opacity(0.65))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 13))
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
                                            .foregroundColor(isSelected ? .green : accentBlue)
                                        Text(host.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(.white.opacity(0.92))
                                        Text("\(host.rssi)dB")
                                            .font(.system(size: 10, design: .monospaced))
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
        .background(
            LinearGradient(colors: [cardColor.opacity(0.92), trackpadColor.opacity(0.84)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(borderColor, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    // MARK: - 中央大面积触控板（占屏幕约 70%）

    private var trackpadArea: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let active = activeIsLeftButtonHeld || activeIsRightButtonHeld || activeIsDragLocked
        let highlight = activeIsDragLocked ? dragAmber : activeIsRightButtonHeld ? accentViolet : accentBlue

        return ZStack {
            shape
                .fill(LinearGradient(
                    colors: [cardColor, trackpadColor, Color(red: 0.14, green: 0.13, blue: 0.28)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .overlay(
                    shape.strokeBorder(active ? highlight : borderColor, lineWidth: active ? 1.5 : 1)
                )
                .shadow(
                    color: active ? highlight.opacity(0.24) : Color.black.opacity(0.28),
                    radius: 10,
                    x: 0,
                    y: 4
                )

            // 原生多指触控层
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
                }
            )
            .clipShape(shape)

            VStack(spacing: 5) {
                Image(systemName: activeIsDragLocked ? "lock.fill" : "computermouse")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(highlight.opacity(active ? 1 : 0.76))
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                Text(activeIsDragLocked ? "拖拽锁定中" : "触控区")
                    .font(.system(size: 21, weight: .semibold))
                Text(activeIsDragLocked ? "单指滑动拖拽或框选" : "单指轻点左键 · 双指轻点右键\n双指滑动滚动")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
            }
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
    }

    private var shortcutButtons: some View {
        HStack(spacing: 10) {
            shortcutButton("复制", icon: "doc.on.doc", action: sendCopy)
            shortcutButton("粘贴", icon: "doc.on.clipboard", action: sendPaste)
            deleteButton
                .accessibilityHint("删除光标左侧的字符或当前选中的内容")
        }
        .disabled(!activeIsConnected)
        .opacity(activeIsConnected ? 1 : 0.45)
    }

    @ViewBuilder
    private var deleteButton: some View {
        if #available(iOS 17.0, *) {
            shortcutButton("删除", icon: "delete.left", tint: Color(red: 1, green: 0.63, blue: 0.66), action: sendBackspace)
                .buttonRepeatBehavior(.enabled)
        } else {
            shortcutButton("删除", icon: "delete.left", tint: Color(red: 1, green: 0.63, blue: 0.66), action: sendBackspace)
        }
    }

    private func shortcutButton(_ title: String, icon: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button {
            triggerMediumHaptic()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 24, tint: tint))
    }

    private var scrollButtons: some View {
        HStack(spacing: 10) {
            repeatableShortcutButton("向上滚动", icon: "arrow.up") { sendScroll(dy: 120) }
            repeatableShortcutButton("向下滚动", icon: "arrow.down") { sendScroll(dy: -120) }
        }
        .disabled(!activeIsConnected)
        .opacity(activeIsConnected ? 1 : 0.45)
    }

    @ViewBuilder
    private func repeatableShortcutButton(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        if #available(iOS 17.0, *) {
            shortcutButton(title, icon: icon, tint: tint, action: action)
                .buttonRepeatBehavior(.enabled)
        } else {
            shortcutButton(title, icon: icon, tint: tint, action: action)
        }
    }

    // MARK: - 底部物理风格按键区（左键 · 拖拽锁定 · 右键）

    private var bottomPhysicalButtons: some View {
        HStack(spacing: 10) {
            PhysicalMouseButton(
                title: "左键",
                subtitle: nil,
                isHighlighted: activeIsLeftButtonHeld || activeIsDragLocked,
                highlightColor: activeIsDragLocked ? dragAmber : accentBlue,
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
                VStack(spacing: 4) {
                    Image(systemName: activeIsDragLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .semibold))
                    Text(activeIsDragLocked ? "释放拖拽" : "拖拽锁定")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(Color.white.opacity(0.92))
                .frame(width: 84)
                .frame(maxHeight: .infinity)
            }
            .buttonStyle(TouchpadGlassButtonStyle(cornerRadius: 29, tint: activeIsDragLocked ? dragAmber : nil))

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
                            .foregroundColor(bgColor)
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
            cornerRadius: 29, tint: isHighlighted || isPressed ? highlightColor : nil, isPressed: isPressed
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
