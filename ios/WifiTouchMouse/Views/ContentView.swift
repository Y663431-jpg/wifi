import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var client = MouseNetworkClient()
    @StateObject private var bleClient = BluetoothMouseClient()
    @StateObject private var discovery = LanDiscoveryService()
    @ObservedObject private var hapticManager = HapticManager.shared

    @AppStorage("WifiTouchMouse.transportMode") private var transportModeRaw: String = TransportMode.wifi.rawValue
    @AppStorage("WifiTouchMouse.sensitivity") private var sensitivity: Double = 1.4
    @AppStorage("WifiTouchMouse.invertScroll") private var invertScroll: Bool = false

    @State private var showManualIPSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var manualIPInput: String = ""
    @State private var touchGlowNormalized: CGPoint? = nil
    @State private var isMagnifierActive: Bool = false
    @State private var suppressNextDisconnectWarning: Bool = false
    @State private var releasedDragOnLeftPress: Bool = false

    private var isDark: Bool {
        colorScheme == .dark
    }

    private var transportMode: TransportMode {
        TransportMode(rawValue: transportModeRaw) ?? .wifi
    }

    private var transportModeBinding: Binding<TransportMode> {
        Binding(
            get: { transportMode },
            set: { newMode in
                guard newMode != transportMode else { return }
                HapticManager.shared.selection()
                withAnimation(.snappy(duration: 0.25)) {
                    switchTransportMode(to: newMode)
                }
            }
        )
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

    // MARK: - 浅色 / 深色双态自适应视觉色板

    private var accentCyan: Color {
        isDark
            ? Color(red: 0.48, green: 0.90, blue: 1.0)
            : Color(red: 0.03, green: 0.48, blue: 0.78)
    }

    private var prominentCyanTint: Color {
        isDark
            ? Color(red: 0.08, green: 0.60, blue: 0.88)
            : Color(red: 0.04, green: 0.50, blue: 0.84)
    }

    private var accentIndigo: Color {
        isDark
            ? Color(red: 0.52, green: 0.58, blue: 1.0)
            : Color(red: 0.30, green: 0.35, blue: 0.88)
    }

    private var accentViolet: Color {
        isDark
            ? Color(red: 0.74, green: 0.60, blue: 1.0)
            : Color(red: 0.44, green: 0.32, blue: 0.82)
    }

    private var trackpadWellTop: Color {
        isDark
            ? Color(red: 0.059, green: 0.059, blue: 0.067) // #0F0F11 纯正深炭黑
            : Color(red: 0.962, green: 0.968, blue: 0.980) // 清爽珍珠浅白基底
    }

    private var trackpadWellBottom: Color {
        isDark
            ? Color(red: 0.078, green: 0.078, blue: 0.086) // #141416 纯正深炭黑
            : Color(red: 0.992, green: 0.994, blue: 1.000)
    }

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
                isDark: isDark,
                touchGlow: touchGlowNormalized,
                isDragLocked: activeIsDragLocked
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showManualIPSheet) {
            manualConnectionSheet
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
        }
        .onAppear {
            manualIPInput = client.lastSavedIP
            UIApplication.shared.isIdleTimerDisabled = true
            HapticManager.shared.prepareAll()
            activateCurrentTransport()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                HapticManager.shared.prepareAll()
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
        .onChange(of: invertScroll) { _, _ in
            HapticManager.shared.selection()
        }
        .onChange(of: activeConnectionState) { oldState, newState in
            if newState.isConnected && !oldState.isConnected {
                HapticManager.shared.notifyConnected()
            } else if case .failed = newState {
                if case .failed = oldState {
                    // 同状态文案刷新不重复报警震动
                } else {
                    HapticManager.shared.notifyFailed()
                }
            } else if case .disconnected = newState, oldState.isConnected {
                if suppressNextDisconnectWarning {
                    suppressNextDisconnectWarning = false
                } else {
                    HapticManager.shared.notifyDisconnected()
                }
            }

            if !newState.isConnected {
                isMagnifierActive = false
            }
        }
    }

    // MARK: - 顶部品牌栏与原生分段水滴 Picker

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(isDark ? Color.black : .white)
                .frame(width: 38, height: 38)
                .background(
                    LinearGradient(
                        colors: isDark
                            ? [Color(red: 0.45, green: 0.88, blue: 1.0), Color(red: 0.72, green: 0.58, blue: 1.0)]
                            : [Color(red: 0.08, green: 0.58, blue: 0.92), Color(red: 0.44, green: 0.36, blue: 0.90)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .accessibilityHidden(true)

            Text("无线触控板")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            Picker("连接方式", selection: transportModeBinding) {
                ForEach(TransportMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 128)
            .accessibilityLabel("切换 Wi-Fi 或蓝牙模式")
        }
        .padding(.horizontal, 3)
    }

    // MARK: - 顶部连接与参数卡片（iOS 26 原生液态玻璃容器 / 兼容降级）

    private var topStatusBar: some View {
        VStack(spacing: 10) {
            // 第一行：连接状态 + 刷新/IP连接/断开/设置 液态玻璃快捷按钮
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusIndicatorColor)
                        .frame(width: 9, height: 9)
                        .shadow(color: statusIndicatorColor.opacity(isDark ? 0.75 : 0.40), radius: 4)

                    Text(activeConnectionState.statusLabel)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if transportMode == .wifi {
                            Button {
                                HapticManager.shared.actionTap()
                                discovery.startScan()
                            } label: {
                                Image(systemName: discovery.isScanning ? "antenna.radiowaves.left.and.right" : "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(discovery.isScanning ? AnyShapeStyle(accentCyan) : AnyShapeStyle(.primary))
                                    .frame(width: 18, height: 18)
                            }
                            .adaptiveGlassButton(prominent: false, isCircle: true, isDark: isDark)
                            .accessibilityLabel("重新扫描局域网电脑")

                            Button {
                                HapticManager.shared.actionTap()
                                manualIPInput = client.connectedHostIP.isEmpty ? client.lastSavedIP : client.connectedHostIP
                                showManualIPSheet = true
                            } label: {
                                Label("IP 连接", systemImage: "network")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .adaptiveGlassButton(prominent: true, tint: prominentCyanTint, isCircle: false, isDark: isDark)
                        } else {
                            Button {
                                HapticManager.shared.actionTap()
                                if bleClient.isScanning {
                                    bleClient.stopScan()
                                } else {
                                    bleClient.startScan()
                                }
                            } label: {
                                Image(systemName: bleClient.isScanning ? "dot.radiowaves.left.and.right" : "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(bleClient.isScanning ? AnyShapeStyle(accentCyan) : AnyShapeStyle(.primary))
                                    .frame(width: 18, height: 18)
                            }
                            .adaptiveGlassButton(prominent: false, isCircle: true, isDark: isDark)
                            .accessibilityLabel("扫描蓝牙电脑")

                            if bleClient.connectionState.isConnected {
                                Button {
                                    HapticManager.shared.actionTap()
                                    suppressNextDisconnectWarning = true
                                    bleClient.disconnect(userInitiated: true)
                                } label: {
                                    Text("断开")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .contentShape(Capsule())
                                        .adaptiveGlass(
                                            .regular,
                                            tint: Color.red.opacity(isDark ? 0.72 : 0.86),
                                            interactive: true,
                                            in: .capsule,
                                            isDark: isDark
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("断开蓝牙连接")
                            }
                        }

                        Button {
                            HapticManager.shared.actionTap()
                            showSettingsSheet = true
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 18, height: 18)
                        }
                        .adaptiveGlassButton(prominent: false, isCircle: true, isDark: isDark)
                        .accessibilityLabel("设置")
                    }
                }
            }

            // 第二行：自动发现到的电脑快捷胶囊列表
            ScrollView(.horizontal, showsIndicators: false) {
                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if transportMode == .wifi {
                            if discovery.hosts.isEmpty {
                                Button {
                                    HapticManager.shared.actionTap()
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
                                    .foregroundStyle(.secondary)
                                }
                                .adaptiveGlassButton(prominent: false, isCircle: false, isDark: isDark)
                            } else {
                                ForEach(discovery.hosts) { host in
                                    let isSelected = client.connectionState.isConnected && client.connectedHostIP == host.ip
                                    Button {
                                        HapticManager.shared.selection()
                                        client.connect(to: host)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "desktopcomputer")
                                                .font(.system(size: 11))
                                                .foregroundStyle(isSelected ? .green : accentCyan)
                                            Text(host.hostname)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.primary)
                                            Text(host.ip)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .adaptiveGlassButton(
                                        prominent: false,
                                        tint: isSelected ? .green : nil,
                                        isCircle: false,
                                        isDark: isDark
                                    )
                                }
                            }
                        } else {
                            if bleClient.discoveredHosts.isEmpty {
                                Button {
                                    HapticManager.shared.actionTap()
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
                                    .foregroundStyle(.secondary)
                                }
                                .adaptiveGlassButton(prominent: false, isCircle: false, isDark: isDark)
                            } else {
                                ForEach(bleClient.discoveredHosts) { host in
                                    let isSelected = bleClient.connectionState.isConnected && bleClient.connectedPeripheralID == host.id
                                    Button {
                                        HapticManager.shared.selection()
                                        bleClient.connect(to: host)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right")
                                                .font(.system(size: 11))
                                                .foregroundStyle(isSelected ? .green : accentCyan)
                                            Text(host.name)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.primary)
                                            Text("\(host.rssi)dB")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .adaptiveGlassButton(
                                        prominent: false,
                                        tint: isSelected ? .green : nil,
                                        isCircle: false,
                                        isDark: isDark
                                    )
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 第三行：系统原生灵敏度滑块与原生滚轮反转开关
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "cursorarrow.motionlines")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    Slider(value: $sensitivity, in: 0.5...3.0, step: 0.1)
                        .tint(accentCyan)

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
                        .foregroundStyle(.primary.opacity(0.86))
                        .fixedSize()

                    Toggle("滚轮反转", isOn: $invertScroll)
                        .labelsHidden()
                        .tint(accentCyan)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .adaptiveGlass(.regular, in: .roundedRect(20), isDark: isDark)
    }

    // MARK: - 中央大面积沉降式触控区

    private var trackpadArea: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let active = activeIsLeftButtonHeld || activeIsRightButtonHeld || activeIsDragLocked
        let activeTintColor: Color = {
            if activeIsDragLocked {
                return accentIndigo
            }
            if isDark {
                return Color.white.opacity(0.42)
            }
            return activeIsRightButtonHeld ? accentViolet : accentCyan
        }()
        let iconColor: Color = {
            if activeIsDragLocked {
                return accentIndigo
            }
            if isDark {
                return active ? Color.white.opacity(0.95) : Color.white.opacity(0.72)
            }
            let lightHighlight = activeIsRightButtonHeld ? accentViolet : accentCyan
            return lightHighlight.opacity(active ? 1.0 : 0.88)
        }()

        return ZStack {
            // 沉降式基底：深色为纯正深炭黑（#0F0F11~#141416），浅色为清爽浅白柔面
            shape
                .fill(
                    LinearGradient(
                        colors: [trackpadWellTop, trackpadWellBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    if !isDark {
                        shape.strokeBorder(Color.black.opacity(0.06), lineWidth: 1)
                    }
                }
                .shadow(
                    color: isDark ? .black.opacity(0.55) : Color.black.opacity(0.06),
                    radius: isDark ? 10 : 8,
                    x: 0,
                    y: isDark ? 4 : 3
                )

            // 边缘轻透液态玻璃折射边界（允许穿透，不拦截手势）
            shape
                .fill(.clear)
                .adaptiveGlass(
                    .clear,
                    tint: active ? activeTintColor.opacity(isDark ? 0.22 : 0.20) : nil,
                    interactive: false,
                    in: .roundedRect(28),
                    isDark: isDark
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
                    .foregroundStyle(iconColor)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                Text(activeIsDragLocked ? "拖拽锁定中" : "触控区")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(activeIsDragLocked ? "单指滑动拖拽或框选" : "单指轻点左键 · 双指轻点右键\n双指滑动滚动")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 底部操作按键区（统一包裹在同一 GlassEffectContainer 内，与触控区物理隔离）

    private var bottomControlDeck: some View {
        AdaptiveGlassContainer(spacing: 12) {
            VStack(spacing: 9) {
                magnifierButtons.frame(height: 46)
                shortcutButtons.frame(height: 44)
                windowButtons.frame(height: 46)
                bottomPhysicalButtons.frame(height: 56)
                scrollButtons.frame(height: 44)
            }
        }
    }

    private var magnifierButtons: some View {
        let zoomInTint = isDark
            ? Color.cyan.opacity(0.32)
            : Color(red: 0.04, green: 0.52, blue: 0.86).opacity(0.18)
        let zoomInForeground: Color = {
            if isDark {
                return activeIsConnected ? .white : Color.white.opacity(0.48)
            } else {
                let deepCyan = Color(red: 0.02, green: 0.42, blue: 0.72)
                return activeIsConnected ? deepCyan : deepCyan.opacity(0.45)
            }
        }()

        return HStack(spacing: 10) {
            liquidActionButton(
                "放大",
                icon: "plus.magnifyingglass",
                glassTint: zoomInTint,
                foregroundOverride: zoomInForeground,
                fontSize: 15,
                haptic: {
                    if isMagnifierActive {
                        HapticManager.shared.magnifierStep()
                    } else {
                        HapticManager.shared.magnifierOpened()
                        isMagnifierActive = true
                    }
                },
                action: sendZoomIn
            )
            .accessibilityLabel("放大电脑屏幕")
            .accessibilityHint("开启电脑放大镜或继续放大屏幕画面")

            liquidActionButton(
                "缩小",
                icon: "minus.magnifyingglass",
                fontSize: 15,
                haptic: { HapticManager.shared.magnifierStep() },
                action: sendZoomOut
            )
            .accessibilityLabel("缩小电脑屏幕")
            .accessibilityHint("降低电脑放大镜倍率")

            liquidActionButton(
                "关放大",
                icon: "xmark.circle",
                fontSize: 15,
                haptic: {
                    HapticManager.shared.magnifierClosed()
                    isMagnifierActive = false
                },
                action: sendZoomClose
            )
            .accessibilityLabel("关闭电脑放大镜")
            .accessibilityHint("退出电脑放大镜并恢复正常大小")
        }
        .disabled(!activeIsConnected)
    }

    private var shortcutButtons: some View {
        let deleteGlassTint = isDark ? Color.red.opacity(0.42) : Color.red.opacity(0.22)
        let deleteForeground: Color = {
            if isDark {
                return activeIsConnected
                    ? Color(red: 1.0, green: 0.86, blue: 0.88)
                    : Color(red: 1.0, green: 0.62, blue: 0.66).opacity(0.62)
            } else {
                let crimson = Color(red: 0.72, green: 0.10, blue: 0.16)
                return activeIsConnected ? crimson : crimson.opacity(0.45)
            }
        }()

        return HStack(spacing: 10) {
            liquidActionButton(
                "复制",
                icon: "doc.on.doc",
                haptic: { HapticManager.shared.actionTap() },
                action: sendCopy
            )
            liquidActionButton(
                "粘贴",
                icon: "doc.on.clipboard",
                haptic: { HapticManager.shared.actionTap() },
                action: sendPaste
            )
            liquidActionButton(
                "删除",
                icon: "delete.left",
                glassTint: deleteGlassTint,
                foregroundOverride: deleteForeground,
                repeatable: true,
                haptic: { HapticManager.shared.actionTap() },
                action: sendBackspace
            )
            .accessibilityHint("删除光标左侧的字符或当前选中的内容")
        }
        .disabled(!activeIsConnected)
    }

    private var windowButtons: some View {
        HStack(spacing: 10) {
            liquidActionButton(
                "开始",
                icon: "square.grid.2x2",
                action: sendOpenStartMenu
            )
            .accessibilityLabel("打开 Windows 开始菜单")

            liquidActionButton(
                "关闭窗口",
                icon: "xmark.square",
                glassTint: Color.red.opacity(isDark ? 0.32 : 0.18),
                action: sendCloseActiveWindow
            )
            .accessibilityHint("只关闭电脑当前窗口，不关机")
        }
        .disabled(!activeIsConnected)
    }

    private var scrollButtons: some View {
        HStack(spacing: 10) {
            liquidActionButton(
                "向上滚动",
                icon: "arrow.up",
                repeatable: true,
                haptic: { HapticManager.shared.scrollDetent() }
            ) {
                sendScroll(dy: 120)
            }
            liquidActionButton(
                "向下滚动",
                icon: "arrow.down",
                repeatable: true,
                haptic: { HapticManager.shared.scrollDetent() }
            ) {
                sendScroll(dy: -120)
            }
        }
        .disabled(!activeIsConnected)
    }

    @ViewBuilder
    private func liquidActionButton(
        _ title: String,
        icon: String,
        glassTint: Color? = nil,
        foregroundOverride: Color? = nil,
        fontSize: CGFloat = 14,
        repeatable: Bool = false,
        haptic: (@MainActor () -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let defaultForeground: AnyShapeStyle = {
            if isDark {
                return AnyShapeStyle(activeIsConnected ? Color.white.opacity(0.92) : Color.white.opacity(0.45))
            } else {
                return AnyShapeStyle(activeIsConnected ? Color.primary : Color.secondary.opacity(0.60))
            }
        }()

        let btn = Button {
            if let haptic {
                haptic()
            } else {
                HapticManager.shared.actionTap()
            }
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(foregroundOverride.map { AnyShapeStyle($0) } ?? defaultForeground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
                .adaptiveGlass(.regular, tint: glassTint, interactive: true, in: .capsule, isDark: isDark)
        }
        .buttonStyle(.plain)

        if repeatable {
            btn.buttonRepeatBehavior(.enabled)
        } else {
            btn
        }
    }

    private var bottomPhysicalButtons: some View {
        let dragLockedTint = isDark
            ? Color.indigo.opacity(0.78)
            : Color(red: 0.30, green: 0.34, blue: 0.92).opacity(0.84)
        let leftHighlightColor = activeIsDragLocked ? accentIndigo : (isDark ? Color.white : accentCyan)
        let rightHighlightColor = isDark ? Color.white : accentViolet

        return HStack(spacing: 10) {
            PhysicalMouseButton(
                title: "左键",
                subtitle: nil,
                isDark: isDark,
                isHighlighted: activeIsLeftButtonHeld || activeIsDragLocked,
                highlightColor: leftHighlightColor,
                onPressDown: {
                    if activeIsDragLocked {
                        releasedDragOnLeftPress = true
                        toggleDragLock()
                        HapticManager.shared.dragLockReleased()
                    } else {
                        releasedDragOnLeftPress = false
                        HapticManager.shared.leftButtonDown()
                        sendLeftDown()
                    }
                },
                onPressUp: {
                    if releasedDragOnLeftPress {
                        releasedDragOnLeftPress = false
                    } else {
                        HapticManager.shared.mouseButtonUp()
                        sendLeftUp()
                    }
                }
            )
            .frame(maxWidth: .infinity)

            Button {
                let willLock = !activeIsDragLocked
                toggleDragLock()
                if willLock {
                    HapticManager.shared.dragLockEngaged()
                } else {
                    HapticManager.shared.dragLockReleased()
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: activeIsDragLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .semibold))
                    Text(activeIsDragLocked ? "释放拖拽" : "拖拽锁定")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(
                    activeIsDragLocked
                        ? AnyShapeStyle(.white)
                        : AnyShapeStyle(isDark ? Color.white.opacity(0.95) : Color.primary)
                )
                .frame(width: 88)
                .frame(maxHeight: .infinity)
                .contentShape(Capsule())
                .adaptiveGlass(
                    .regular,
                    tint: activeIsDragLocked ? dragLockedTint : nil,
                    interactive: true,
                    in: .capsule,
                    isDark: isDark
                )
            }
            .buttonStyle(.plain)

            PhysicalMouseButton(
                title: "右键",
                subtitle: nil,
                isDark: isDark,
                isHighlighted: activeIsRightButtonHeld,
                highlightColor: rightHighlightColor,
                onPressDown: {
                    HapticManager.shared.rightButtonDown()
                    sendRightDown()
                },
                onPressUp: {
                    HapticManager.shared.mouseButtonUp()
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
                        .foregroundStyle(.secondary)

                    TextField("例如：192.168.1.100", text: $manualIPInput)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .adaptiveGlass(.regular, in: .roundedRect(14), isDark: isDark)
                }

                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            HapticManager.shared.actionTap()
                            client.connect(ip: manualIPInput)
                            showManualIPSheet = false
                        } label: {
                            Text("连接电脑")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .adaptiveGlassButton(prominent: true, tint: prominentCyanTint, isCircle: false, isDark: isDark)

                        if client.connectionState.isConnected {
                            Button {
                                HapticManager.shared.actionTap()
                                suppressNextDisconnectWarning = true
                                client.disconnect(userInitiated: true)
                                showManualIPSheet = false
                            } label: {
                                Text("断开")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .contentShape(Capsule())
                                    .adaptiveGlass(
                                        .regular,
                                        tint: Color.red.opacity(isDark ? 0.72 : 0.86),
                                        interactive: true,
                                        in: .capsule,
                                        isDark: isDark
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Text("请确保 Windows 电脑端已运行，且手机与电脑处于同一局域网 Wi-Fi（默认端口 UDP 50000 / TCP 50001）。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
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
    }

    // MARK: - 设置弹窗（触感反馈总开关与三档强度切换）

    private var settingsSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("触感反馈", systemImage: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)

                        Spacer()

                        Text(hapticManager.strength.summary)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(hapticManager.strength == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(accentCyan))
                    }

                    // 使用 SwiftUI 原生分段 Picker，保留 iOS 26 滑动放大折射水滴动效
                    Picker("触感反馈", selection: $hapticManager.strength) {
                        ForEach(HapticStrength.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: hapticManager.strength) { _, _ in
                        HapticManager.shared.previewCurrentStrength()
                    }

                    Text("已针对左右键微动按压与回弹、拖拽锁定双脉冲、双指滚动机械棘轮刻度（40ms 节流）、放大镜调节与连接状态分别调校 Taptic Engine 触感。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .adaptiveGlass(.regular, in: .roundedRect(18), isDark: isDark)

                HStack {
                    Label("外观模式", systemImage: isDark ? "moon.fill" : "sun.max.fill")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("自动跟随系统（当前：\(isDark ? "深色 OLED" : "浅色模式")）")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .adaptiveGlass(.regular, in: .roundedRect(16), isDark: isDark)

                Text("无线触控板 v1.8.0 (Build 10) · 支持 Wi-Fi 与低功耗蓝牙双模")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)

                Spacer()
            }
            .padding(20)
            .navigationTitle("触控与反馈设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        showSettingsSheet = false
                    }
                }
            }
        }
        .presentationDetents([.height(340)])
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
        if activeIsConnected {
            suppressNextDisconnectWarning = true
        }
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

    private func sendOpenStartMenu() {
        if transportMode == .wifi { client.sendOpenStartMenu() } else { bleClient.sendOpenStartMenu() }
    }

    private func sendCloseActiveWindow() {
        if transportMode == .wifi { client.sendCloseActiveWindow() } else { bleClient.sendCloseActiveWindow() }
    }

    private func sendZoomIn() {
        if transportMode == .wifi { client.sendZoomIn() } else { bleClient.sendZoomIn() }
    }

    private func sendZoomOut() {
        if transportMode == .wifi { client.sendZoomOut() } else { bleClient.sendZoomOut() }
    }

    private func sendZoomClose() {
        if transportMode == .wifi { client.sendZoomClose() } else { bleClient.sendZoomClose() }
    }

    private func toggleDragLock() {
        if transportMode == .wifi { client.toggleDragLock() } else { bleClient.toggleDragLock() }
    }

    private var statusIndicatorColor: Color {
        switch activeConnectionState {
        case .connected:
            return Color(red: 0.133, green: 0.773, blue: 0.369)
        case .connecting:
            return isDark ? Color(red: 1.0, green: 0.78, blue: 0.38) : Color(red: 0.90, green: 0.56, blue: 0.08)
        case .disconnected:
            return Color.gray
        case .failed:
            return Color.red
        }
    }
}

// MARK: - iOS 26 原生液态玻璃与 iOS 26 以下毛玻璃降级兼容封装

private enum AdaptiveGlassShapeKind {
    case capsule
    case circle
    case roundedRect(CGFloat)

    var anyShape: AnyShape {
        switch self {
        case .capsule:
            return AnyShape(Capsule())
        case .circle:
            return AnyShape(Circle())
        case .roundedRect(let radius):
            return AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}

private enum AdaptiveGlassVariant {
    case regular
    case clear
}

private struct AdaptiveGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private extension View {
    @ViewBuilder
    func adaptiveGlass(
        _ variant: AdaptiveGlassVariant = .regular,
        tint: Color? = nil,
        interactive: Bool = false,
        in shapeKind: AdaptiveGlassShapeKind,
        isDark: Bool
    ) -> some View {
        if #available(iOS 26.0, *) {
            let baseGlass: Glass = variant == .clear ? .clear : .regular
            let tintedGlass = tint.map { baseGlass.tint($0) } ?? baseGlass
            let finalGlass = interactive ? tintedGlass.interactive() : tintedGlass
            switch shapeKind {
            case .capsule:
                self.glassEffect(finalGlass, in: .capsule)
            case .circle:
                self.glassEffect(finalGlass, in: .circle)
            case .roundedRect(let radius):
                self.glassEffect(finalGlass, in: .rect(cornerRadius: radius))
            }
        } else {
            let shape = shapeKind.anyShape
            self
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .opacity(variant == .clear ? 0.45 : 1.0)
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(0.24))
                            }
                        }
                        .overlay {
                            shape.stroke(Color.white.opacity(isDark ? 0.14 : 0.70), lineWidth: 0.75)
                        }
                }
                .clipShape(shape)
                .shadow(
                    color: isDark ? .black.opacity(0.28) : Color.black.opacity(0.06),
                    radius: 6,
                    x: 0,
                    y: 2
                )
        }
    }

    @ViewBuilder
    func adaptiveGlassButton(
        prominent: Bool = false,
        tint: Color? = nil,
        isCircle: Bool = false,
        isDark: Bool
    ) -> some View {
        if #available(iOS 26.0, *) {
            let bordered = self
                .buttonBorderShape(isCircle ? .circle : .capsule)
                .controlSize(.small)
            if prominent {
                if let tint {
                    bordered.buttonStyle(.glassProminent).tint(tint)
                } else {
                    bordered.buttonStyle(.glassProminent)
                }
            } else {
                if let tint {
                    bordered.buttonStyle(.glass).tint(tint)
                } else {
                    bordered.buttonStyle(.glass)
                }
            }
        } else {
            if prominent {
                let base = self
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(isCircle ? .circle : .capsule)
                    .controlSize(.small)
                if let tint {
                    base.tint(tint)
                } else {
                    base
                }
            } else {
                let shapeKind: AdaptiveGlassShapeKind = isCircle ? .circle : .capsule
                self
                    .buttonStyle(.plain)
                    .padding(.horizontal, isCircle ? 7 : 10)
                    .padding(.vertical, isCircle ? 7 : 5)
                    .adaptiveGlass(.regular, tint: tint, interactive: true, in: shapeKind, isDark: isDark)
            }
        }
    }
}

// MARK: - 底层双态画布（深色 OLED 纯黑 + 浅色系统浅灰白）

private struct LiquidBackdropView: View {
    let isDark: Bool
    let touchGlow: CGPoint?
    let isDragLocked: Bool

    var body: some View {
        if isDark {
            ZStack {
                // 深色模式：纯正 OLED 黑色 (#000000)
                Color.black

                // 手指滑动时投射极克制的中性冷白/银灰微光，点亮四周液态玻璃边缘折射
                if let glow = touchGlow {
                    let center = UnitPoint(
                        x: 0.12 + glow.x * 0.76,
                        y: 0.26 + glow.y * 0.46
                    )
                    let primary = isDragLocked
                        ? Color(red: 0.56, green: 0.54, blue: 0.98).opacity(0.14)
                        : Color(red: 0.90, green: 0.93, blue: 0.97).opacity(0.11)
                    RadialGradient(
                        colors: [
                            primary,
                            Color(white: 0.72).opacity(0.04),
                            .clear
                        ],
                        center: center,
                        startRadius: 8,
                        endRadius: 205
                    )
                    .blendMode(.screen)
                    .animation(.easeOut(duration: 0.18), value: touchGlow)
                }
            }
        } else {
            ZStack {
                // 浅色模式：清爽浅灰白底色，确保液态玻璃边界、阴影与高光层次分明
                Color(.systemGroupedBackground)

                if let glow = touchGlow {
                    let center = UnitPoint(
                        x: 0.12 + glow.x * 0.76,
                        y: 0.26 + glow.y * 0.46
                    )
                    let primary = isDragLocked
                        ? Color(red: 0.36, green: 0.42, blue: 0.95)
                        : Color(red: 0.14, green: 0.66, blue: 0.96)
                    RadialGradient(
                        colors: [
                            primary.opacity(0.14),
                            Color(red: 0.56, green: 0.48, blue: 0.94).opacity(0.06),
                            .clear
                        ],
                        center: center,
                        startRadius: 10,
                        endRadius: 205
                    )
                    .animation(.easeOut(duration: 0.18), value: touchGlow)
                }
            }
        }
    }
}

/// 物理按压风格鼠标按键：按下即发送 down，松手即发送 up，表面采用真·原生交互液态玻璃与弹性缩放反馈
private struct PhysicalMouseButton: View {
    let title: String
    let subtitle: String?
    let isDark: Bool
    let isHighlighted: Bool
    let highlightColor: Color
    let onPressDown: () -> Void
    let onPressUp: () -> Void

    @State private var isPressed = false

    var body: some View {
        let active = isHighlighted || isPressed
        let activeTintOpacity: Double = isDark ? (highlightColor == .white ? 0.22 : 0.55) : 0.28

        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isDark ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Capsule())
        .adaptiveGlass(
            .regular,
            tint: active ? highlightColor.opacity(activeTintOpacity) : nil,
            interactive: true,
            in: .capsule,
            isDark: isDark
        )
        .scaleEffect(isPressed ? 0.97 : 1.0)
        .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.72), value: isPressed)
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
