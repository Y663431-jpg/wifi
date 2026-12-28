import SwiftUI
import Network
import PhotosUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var client = MouseNetworkClient()
    @StateObject private var bleClient = BluetoothMouseClient()
    @StateObject private var discovery = LanDiscoveryService()
    @StateObject private var imagePaste = ImagePasteModel()
    @StateObject private var wirelessMic = WirelessMicController()
    @StateObject private var wakeOnLan = WakeOnLanController()
    @ObservedObject private var hapticManager = HapticManager.shared

    @AppStorage("WifiTouchMouse.transportMode") private var transportModeRaw: String = TransportMode.wifi.rawValue
    @AppStorage("WifiTouchMouse.sensitivity") private var sensitivity: Double = 1.4
    @AppStorage("WifiTouchMouse.invertScroll") private var invertScroll: Bool = false

    @State private var showManualIPSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showDevicesSheet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opening = true
    @State private var expanded = false
    @State private var showScreenshot = false
    @State private var wifiNotice = false
    @State private var showKeyboardSheet = false
    @State private var showsShortcutFade = false
    @State private var manualIPInput: String = ""
    @State private var keyboardDraft = ""
    @State private var touchGlowNormalized: CGPoint? = nil
    @State private var suppressNextDisconnectWarning: Bool = false
    @State private var releasedDragOnLeftPress: Bool = false
    @State private var wakeShakeTrigger: CGFloat = 0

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

    private var shouldShowWakeBanner: Bool {
        !activeIsConnected
    }

    private var wakeBannerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .move(edge: .top)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.92, anchor: .top)),
            removal: .move(edge: .top)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.88, anchor: .top))
        )
    }

    private var isMagnifierActive: Bool {
        activeIsConnected && (transportMode == .wifi ? client.isMagnifierActive : bleClient.isMagnifierActive)
    }

    private var supportsKeyboardCommands: Bool {
        activeIsConnected && (transportMode == .wifi ? client.supportsKeyboardCommands : bleClient.supportsKeyboardCommands)
    }

    private var supportsTextEnter: Bool {
        activeIsConnected && (transportMode == .wifi ? client.supportsTextEnter : bleClient.supportsTextEnter)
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
            if shouldShowWakeBanner {
                wakeComputerBanner
                    .transition(wakeBannerTransition)
                    .zIndex(1)
            }
            trackpadArea
                .frame(minHeight: 110, maxHeight: .infinity)
                .layoutPriority(1)
                .overlay(alignment: .bottom) { imagePasteNotice }
            bottomControlDeck
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.52, bounce: 0.18),
            value: shouldShowWakeBanner
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .safeAreaPadding(.bottom, 8)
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
        .overlay {
            if opening && !reduceMotion {
                OpeningGlass(expanded: expanded)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .task {
            guard opening && !reduceMotion else { opening = false; return }
            do {
                try await Task.sleep(for: .milliseconds(320))
                withAnimation(.spring(duration:0.56,bounce:0.12)) { expanded = true }
                try await Task.sleep(for: .milliseconds(380))
                withAnimation(.easeOut(duration:0.24)) { opening = false }
            } catch { opening = false }
        }
        .sheet(isPresented: $showScreenshot, onDismiss: { client.screen.cancel() }) {
            ComputerScreenSheet(transfer:client.screen, client:client)
        }
        .alert("截图需要 Wi-Fi 连接", isPresented:$wifiNotice) {
            Button("好", role:.cancel) {}
        }
        .sheet(isPresented: $showManualIPSheet) {
            manualConnectionSheet
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
        }
        .sheet(isPresented: $showDevicesSheet) {
            devicesSheet
        }
        .sheet(isPresented: $showKeyboardSheet) {
            RemoteKeyboardSheet(
                draft: $keyboardDraft,
                isConnected: activeIsConnected,
                canSend: supportsKeyboardCommands,
                canSendWithEnter: supportsTextEnter,
                send: sendText
            )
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
                wakeOnLan.reloadFromDefaults()
                activateCurrentTransport()
                if transportMode == .wifi {
                    client.refreshMagnifierStatus()
                } else {
                    bleClient.refreshMagnifierStatus()
                }
            case .inactive, .background:
                if newPhase == .background { imagePaste.didEnterBackground() }
                UIApplication.shared.isIdleTimerDisabled = false
                touchGlowNormalized = nil
                discovery.stopScan()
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
            if !newState.isConnected && wirelessMic.isActive {
                wirelessMic.stopForDisconnect(showNotice: true)
            }
            if newState.isConnected && !oldState.isConnected {
                wakeOnLan.handleHostConnected()
                HapticManager.shared.notifyConnected()
            } else if case .failed = newState, transportMode != .wifi || !client.isAutoConnecting {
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
        }
        .onChange(of: wakeOnLan.phase) { _, newPhase in
            if case .failed = newPhase, !reduceMotion {
                withAnimation(.easeInOut(duration: 0.36)) {
                    wakeShakeTrigger += 1
                }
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
        HStack(spacing: 6) {
            Circle()
                .fill(statusIndicatorColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusIndicatorColor.opacity(isDark ? 0.65 : 0.35), radius: 4)
                .accessibilityHidden(true)

            if case let .connected(host, displayName) = activeConnectionState {
                let label = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = label.isEmpty || (transportMode == .wifi && label == host)
                    || IPv4Address(label) != nil || IPv6Address(label) != nil
                    ? "我的电脑" : label

                ViewThatFits(in: .horizontal) {
                    connectionIdentity(name: name)
                    ScrollView(.horizontal, showsIndicators: false) {
                        connectionIdentity(name: name)
                            .frame(height: 44)
                    }
                    .defaultScrollAnchor(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已连接 \(name)")
            } else {
                Text(connectionSummary)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            AdaptiveGlassContainer(spacing: 2) {
                HStack(spacing: 2) {
                    let scanning = transportMode == .wifi ? discovery.isScanning : bleClient.isScanning
                    connectionAction("刷新设备", icon: "arrow.clockwise", tint: scanning ? accentCyan : nil) {
                        scanForHosts()
                        showDevicesSheet = true
                    }

                    if transportMode == .wifi {
                        connectionAction("IP 连接", icon: "network") {
                            manualIPInput = client.connectedHostIP.isEmpty ? client.lastSavedIP : client.connectedHostIP
                            showManualIPSheet = true
                        }
                    }

                    connectionAction("设置", icon: "gearshape") {
                        showSettingsSheet = true
                    }
                }
            }
        }
        .frame(height: 44)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .adaptiveGlass(.regular, in: .roundedRect(20), isDark: isDark)
    }

    // MARK: - 主界面显眼大尺寸「唤醒电脑」按钮（高对比度 + VoiceOver 旁白优化 + 液态玻璃）

    private var wakeComputerBanner: some View {
        let tintColor: Color = {
            switch wakeOnLan.phase {
            case .idle:
                return isDark
                    ? Color(red: 0.04, green: 0.62, blue: 0.36)
                    : Color(red: 0.02, green: 0.48, blue: 0.27)
            case .sending:
                return isDark
                    ? Color(red: 0.08, green: 0.56, blue: 0.86)
                    : Color(red: 0.04, green: 0.45, blue: 0.78)
            case .succeeded:
                return isDark
                    ? Color(red: 0.08, green: 0.68, blue: 0.38)
                    : Color(red: 0.04, green: 0.54, blue: 0.29)
            case .failed:
                return isDark
                    ? Color(red: 0.86, green: 0.20, blue: 0.22)
                    : Color(red: 0.78, green: 0.12, blue: 0.16)
            }
        }()

        let titleText: String = {
            switch wakeOnLan.phase {
            case .idle:
                return "唤醒电脑"
            case .sending:
                return "正在唤醒电脑…"
            case .succeeded:
                return "已发送唤醒信号"
            case .failed:
                return "唤醒失败，点此重试"
            }
        }()

        let subtitleText: String = {
            switch wakeOnLan.phase {
            case .idle:
                return wakeOnLan.displayTargetIP
            case .sending:
                return "UDP 广播"
            case .succeeded:
                return wakeOnLan.displayTargetIP
            case .failed:
                return "请检查 Wi-Fi 与权限"
            }
        }()

        let iconName: String = {
            switch wakeOnLan.phase {
            case .idle, .sending:
                return "power"
            case .succeeded:
                return "checkmark.circle.fill"
            case .failed:
                return "exclamationmark.triangle.fill"
            }
        }()

        let accessibilityValueText: String = {
            switch wakeOnLan.phase {
            case .idle:
                return "准备就绪，目标地址 \(wakeOnLan.displayTargetIP)"
            case .sending:
                return "正在发送唤醒信号"
            case .succeeded(let message):
                return message
            case .failed(let message):
                return "失败，\(message)"
            }
        }()

        return AdaptiveGlassContainer(spacing: 8) {
            Button {
                wakeOnLan.wakeComputer()
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        WakePulseRing(phase: wakeOnLan.phase, reduceMotion: reduceMotion)

                        if wakeOnLan.isSending {
                            ProgressView()
                                .tint(.white)
                                .controlSize(.regular)
                        } else {
                            Image(systemName: iconName)
                                .font(.system(size: 20, weight: .bold))
                                .contentTransition(.symbolEffect(.replace.downUp))
                        }
                    }
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)

                    Text(titleText)
                        .font(.system(size: 18, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .contentTransition(.interpolate)

                    Spacer(minLength: 6)

                    Text(subtitleText)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .contentTransition(.interpolate)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.22), in: Capsule())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 48)
                .overlay {
                    WakeBannerShimmerOverlay(phase: wakeOnLan.phase, reduceMotion: reduceMotion)
                }
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .adaptiveWakeButtonStyle(tint: tintColor)
            .modifier(WakeShakeEffect(shakes: wakeShakeTrigger))
            .animation(
                reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.32),
                value: wakeOnLan.phase
            )
            .disabled(wakeOnLan.isSending)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("唤醒电脑")
            .accessibilityValue(accessibilityValueText)
            .accessibilityHint("通过局域网 UDP 广播发送 102 字节魔术包远程开启电脑")
        }
    }

    private var connectionSummary: String {
        if transportMode == .wifi, case .connecting = activeConnectionState {
            return "正在连接…"
        }
        return activeConnectionState.statusLabel
    }

    private func connectionIdentity(name: String) -> some View {
        Text(name)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func connectionAction(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            HapticManager.shared.actionTap()
            action()
        } label: {
            Image(systemName: icon)
        }
        .buttonStyle(ConnectionIconButtonStyle(tint: tint, isDark: isDark))
        .accessibilityLabel(title)
    }

    private var devicesSheet: some View {
        NavigationStack {
            List {
                if transportMode == .wifi {
                    if discovery.hosts.isEmpty {
                        discoveryStatus(
                            discovery.isScanning ? "正在扫描同一 Wi-Fi 下的电脑…" : "未找到电脑，可重新扫描或手动输入 IP。",
                            scanning: discovery.isScanning
                        )
                    }
                    ForEach(discovery.hosts) { host in
                        deviceRow(host.hostname, detail: host.ip, selected: activeIsConnected && client.connectedHostIP == host.ip) {
                            client.connect(to: host)
                        }
                    }
                } else {
                    if bleClient.discoveredHosts.isEmpty {
                        discoveryStatus(bleClient.bluetoothStatusHint, scanning: bleClient.isScanning)
                    }
                    ForEach(bleClient.discoveredHosts) { host in
                        deviceRow(host.name, detail: "\(host.rssi) dBm", selected: activeIsConnected && bleClient.connectedPeripheralID == host.id) {
                            bleClient.connect(to: host)
                        }
                    }
                }

                if activeIsConnected {
                    Section {
                        Button("断开当前连接", role: .destructive) {
                            suppressNextDisconnectWarning = true
                            if transportMode == .wifi {
                                wirelessMic.stop(client: client)
                                client.disconnect(userInitiated: true)
                            } else {
                                bleClient.disconnect(userInitiated: true)
                            }
                        }
                    }
                }
            }
            .navigationTitle("附近电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新", systemImage: "arrow.clockwise", action: scanForHosts)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showDevicesSheet = false }
                }
            }
        }
    }

    private func discoveryStatus(_ message: String, scanning: Bool) -> some View {
        HStack(spacing: 10) {
            if scanning {
                ProgressView()
            }
            Text(message)
                .foregroundStyle(.secondary)
        }
    }

    private func deviceRow(_ name: String, detail: String, selected: Bool, connect: @escaping () -> Void) -> some View {
        Button {
            HapticManager.shared.selection()
            if !selected { connect() }
            showDevicesSheet = false
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).foregroundStyle(.primary)
                    Text(detail)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("已连接")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

            Canvas { ctx, size in
                for x in stride(from: CGFloat(12), to: size.width-8, by: 17) {
                    for y in stride(from: CGFloat(12), to: size.height-8, by: 17) {
                        let dx = x-size.width/2, dy = y-size.height/2
                        let fade = min(1,max(0,(sqrt(dx*dx+dy*dy)-72)/60))
                        ctx.fill(Path(ellipseIn:CGRect(x:x,y:y,width:1.4,height:1.4)),
                                 with:.color(Color.blue.opacity(0.20*Double(fade))))
                    }
                }
            }.clipShape(shape).allowsHitTesting(false)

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
        VStack(spacing: 8) {
            AdaptiveGlassContainer(spacing: 10) {
                bottomPhysicalButtons.frame(height: 56)
            }
            AdaptiveGlassContainer(spacing: 10) {
                scrollButtons.frame(height: 44)
            }
            shortcutBar
        }
    }

    private var shortcutBar: some View {
        let edgeColor = isDark ? Color.black : Color(uiColor: .systemGroupedBackground)

        return ScrollView(.horizontal) {
            AdaptiveGlassContainer(spacing: 7) {
                HStack(spacing: 7) {
                    liquidActionButton("复制", icon: "doc.on.doc", shortcut: true, action: sendCopy)
                    liquidActionButton("粘贴", icon: "doc.on.clipboard", shortcut: true, action: sendPaste)
                    imagePasteButton
                    wirelessMicButton
                    liquidActionButton("撤回", icon: "arrow.uturn.backward", shortcut: true, action: sendUndo)
                        .disabled(!supportsKeyboardCommands)
                        .accessibilityHint(supportsKeyboardCommands ? "向电脑发送 Ctrl+Z" : "请更新电脑接收端")
                    liquidActionButton("键盘", icon: "keyboard", shortcut: true) { showKeyboardSheet = true }
                        .accessibilityHint("打开手机输入法，将文字发送到电脑")

                    liquidActionButton(
                        "放大",
                        icon: "plus.magnifyingglass",
                        glassTint: isMagnifierActive ? .cyan.opacity(0.32) : nil,
                        shortcut: true,
                        haptic: {
                            if isMagnifierActive { HapticManager.shared.magnifierStep() }
                            else { HapticManager.shared.magnifierOpened() }
                        },
                        action: sendZoomIn
                    )
                    .accessibilityLabel("放大电脑屏幕")
                    .accessibilityValue(isMagnifierActive ? "已开启" : "未开启")

                    liquidActionButton("缩小", icon: "minus.magnifyingglass", shortcut: true, haptic: {
                        HapticManager.shared.magnifierStep()
                    }, action: sendZoomOut)
                    .accessibilityLabel("缩小电脑屏幕")

                    liquidActionButton("关放大", icon: "xmark.circle", shortcut: true, haptic: {
                        HapticManager.shared.magnifierClosed()
                    }, action: sendZoomClose)
                    .accessibilityLabel("关闭电脑放大镜")

                    liquidActionButton("开始", icon: "square.grid.2x2", shortcut: true, action: sendOpenStartMenu)
                        .accessibilityLabel("打开 Windows 开始菜单")

                    HoldActionButton(title: "删除", icon: "delete.left", isDark: isDark, action: sendBackspace)
                        .frame(width: 86)
                    HoldActionButton(title: "关闭窗口", icon: "xmark.square", isDark: isDark, action: sendCloseActiveWindow)
                        .frame(width: 114)
                    liquidActionButton("截图", icon: "camera.viewfinder", shortcut: true) {
                        if transportMode == .wifi { showScreenshot = true }
                        else { wifiNotice = true }
                    }
                    .accessibilityLabel("截取电脑主屏幕")
                }
                .frame(height: 44)
                .padding(.bottom, 4)
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView) else { return false }
                    return proxy.frame(in: .scrollView).maxX > viewport.width + 1
                } action: { hasMoreShortcuts in
                    showsShortcutFade = hasMoreShortcuts
                }
            }
        }
        .disabled(!activeIsConnected || scenePhase != .active)
        .photosPicker(isPresented: $imagePaste.showingPicker, selection: $imagePaste.selection,
                      matching: .images, preferredItemEncoding: .current)
        .onChange(of: imagePaste.selection) { _, item in
            if let item { imagePaste.picked(item, client: client) }
        }
        .overlay(alignment: .trailing) {
            LinearGradient(colors: [edgeColor.opacity(0), edgeColor], startPoint: .leading, endPoint: .trailing)
                .frame(width: 28)
                .padding(.bottom, 4)
                .opacity(showsShortcutFade ? 1 : 0)
                .animation(.easeOut(duration: 0.18), value: showsShortcutFade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var imagePasteButton: some View {
        let press = LongPressGesture(minimumDuration: 0.45, maximumDistance: 10)
            .exclusively(before: TapGesture())
            .onEnded { value in
                switch value {
                case .first: beginImagePaste(fromAlbum: true)
                case .second: beginImagePaste(fromAlbum: false)
                }
            }
        return Label("发图", systemImage: "photo")
            .labelStyle(ShortcutLabelStyle())
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color.primary)
            .opacity(imagePaste.busy ? 0 : 1)
            .frame(maxHeight: .infinity)
            .overlay { if imagePaste.busy { ProgressView().controlSize(.small) } }
            .contentShape(Capsule())
            .adaptiveGlass(.regular, tint: imagePaste.busy ? .cyan.opacity(0.25) : nil,
                           interactive: true, in: .capsule, isDark: isDark)
            .opacity(activeIsConnected ? 1 : 0.45)
            .simultaneousGesture(press)
            .disabled(imagePaste.busy)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(imagePaste.busy ? "正在发图" : "发图")
            .accessibilityHint("轻点优先发送剪贴板图片，长按从相册选择")
            .accessibilityAction { beginImagePaste(fromAlbum: false) }
            .accessibilityAction(named: "从相册选择") { beginImagePaste(fromAlbum: true) }
    }

    private var wirelessMicButton: some View {
        let active = wirelessMic.isActive
        let busy = wirelessMic.isBusy
        let tintColor: Color? = {
            if active {
                return Color.red.opacity(isDark ? 0.78 : 0.88)
            }
            if busy {
                return Color.red.opacity(0.28)
            }
            return nil
        }()
        let labelForeground: AnyShapeStyle = {
            if active {
                return AnyShapeStyle(.white)
            }
            if isDark {
                return AnyShapeStyle(activeIsConnected ? Color.white.opacity(0.92) : Color.white.opacity(0.45))
            }
            return AnyShapeStyle(activeIsConnected ? Color.primary : Color.secondary.opacity(0.60))
        }()

        return Button {
            wirelessMic.toggle(client: client, wifi: transportMode == .wifi)
        } label: {
            Label(active ? "开麦中" : "麦克风", systemImage: active ? "mic.fill" : "mic")
                .labelStyle(ShortcutLabelStyle())
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(labelForeground)
                .opacity(busy ? 0 : 1)
                .frame(maxHeight: .infinity)
                .overlay {
                    if busy {
                        ProgressView().controlSize(.small)
                    }
                }
                .contentShape(Capsule())
                .adaptiveGlass(.regular, tint: tintColor, interactive: true, in: .capsule, isDark: isDark)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(active ? "关闭无线麦克风" : "开启无线麦克风")
        .accessibilityValue(active ? "正在收音" : "未开启")
        .accessibilityHint("通过 Wi-Fi 将 iPhone 话筒作为电脑麦克风使用")
    }

    private func beginImagePaste(fromAlbum: Bool) {
        guard activeIsConnected, scenePhase == .active else { return }
        imagePaste.begin(client: client, wifi: transportMode == .wifi, fromAlbum: fromAlbum)
    }

    @ViewBuilder
    private var imagePasteNotice: some View {
        if let notice = imagePaste.notice ?? wirelessMic.notice ?? wakeOnLan.notice {
            Text(notice)
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 15)
                .padding(.vertical, 9)
                .adaptiveGlass(.regular, in: .capsule, isDark: isDark)
                .padding(12)
                .allowsHitTesting(false)
        }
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
        fontSize: CGFloat = 14,
        shortcut: Bool = false,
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
            Group {
                if shortcut {
                    Label(title, systemImage: icon)
                        .labelStyle(ShortcutLabelStyle())
                } else {
                    Label(title, systemImage: icon)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                }
            }
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(defaultForeground)
            .frame(maxHeight: .infinity)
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
                                wirelessMic.stop(client: client)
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

    // MARK: - 触控与反馈设置

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("触控") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("光标灵敏度", systemImage: "cursorarrow.motionlines")
                            Spacer()
                            Text(String(format: "%.1f×", sensitivity))
                                .font(.body.monospacedDigit())
                                .foregroundStyle(accentCyan)
                        }
                        Slider(value: $sensitivity, in: 0.5...3.0, step: 0.1) {
                            Text("光标灵敏度")
                        }
                        .tint(accentCyan)
                    }
                    Toggle("滚轮反转", isOn: $invertScroll)
                        .tint(accentCyan)
                }

                Section("触感反馈") {
                    Picker("触感反馈", selection: $hapticManager.strength) {
                        ForEach(HapticStrength.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: hapticManager.strength) { _, _ in
                        HapticManager.shared.previewCurrentStrength()
                    }
                    Text(hapticManager.strength.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    HStack {
                        Text("广播 / 目标 IP")
                        Spacer(minLength: 12)
                        TextField(WakeOnLanConfig.defaultIP, text: $wakeOnLan.ipInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .font(.body.monospaced())
                            .accessibilityLabel("唤醒目标广播或电脑 IP 地址")
                    }

                    HStack {
                        Text("目标 MAC")
                        Spacer(minLength: 12)
                        TextField(WakeOnLanConfig.defaultMAC, text: $wakeOnLan.macInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.characters)
                            .font(.body.monospaced())
                            .accessibilityLabel("唤醒目标电脑 MAC 地址")
                    }

                    HStack {
                        Text("UDP 端口")
                        Spacer(minLength: 12)
                        TextField(String(WakeOnLanConfig.defaultPort), text: $wakeOnLan.portInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                            .accessibilityLabel("唤醒目标 UDP 端口")
                    }

                    if let validationError = wakeOnLan.validationError {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else if case .succeeded(let message) = wakeOnLan.phase {
                        Label(message, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    } else if case .failed(let message) = wakeOnLan.phase {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    Button {
                        wakeOnLan.wakeComputer()
                    } label: {
                        HStack {
                            Label(
                                wakeOnLan.isSending ? "正在发送唤醒信号…" : "立即测试唤醒电脑",
                                systemImage: "power"
                            )
                            Spacer()
                            if wakeOnLan.isSending {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(wakeOnLan.isSending || wakeOnLan.validationError != nil)

                    Button("恢复默认唤醒参数", role: .destructive) {
                        wakeOnLan.resetToDefaults()
                    }
                } header: {
                    Text("远程唤醒（Wake-on-LAN）")
                } footer: {
                    Text("使用标准 102 字节局域网 UDP 广播魔术包唤醒电脑，不依赖 ARP 缓存，关机很久也能唤醒（填电脑 IP 或 .255 广播地址均可）。可直接对 Siri 说「用无线触控板打开电脑」，或在「快捷指令」App 中调用「唤醒电脑」。")
                }

                Section {
                    LabeledContent("外观", value: "跟随系统")
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                       let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                        LabeledContent("版本", value: "\(version) (\(build))")
                    }
                }
            }
            .navigationTitle("触控与反馈设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showSettingsSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 辅助方法与双模指令路由

    private func scanForHosts() {
        if transportMode == .wifi {
            discovery.startScan()
        } else {
            bleClient.startScan()
        }
    }

    private func activateCurrentTransport() {
        switch transportMode {
        case .wifi:
            client.activateWiFi(discovery)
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
            client.activateWiFi(discovery)
        } else {
            discovery.stopScan()
            if wirelessMic.isActive {
                wirelessMic.stop(client: client, noticeMessage: "已切至蓝牙，无线麦克风已关闭")
            }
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

    private func sendUndo() {
        if transportMode == .wifi { client.sendUndo() } else { bleClient.sendUndo() }
    }

    private func sendText(_ text: String, pressEnter: Bool) async -> RemoteTextResult {
        if transportMode == .wifi {
            return await client.sendText(text, pressEnter: pressEnter)
        }
        return await bleClient.sendText(text, pressEnter: pressEnter)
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

private struct ConnectionIconButtonStyle: ButtonStyle {
    let tint: Color?
    let isDark: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 34, height: 34)
            .adaptiveGlass(.regular, tint: tint, interactive: true, in: .circle, isDark: isDark)
            .overlay {
                Circle()
                    .fill(Color.white.opacity(configuration.isPressed ? 0.10 : 0))
                    .allowsHitTesting(false)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ShortcutLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            configuration.title.lineLimit(1)
        }
        .padding(.horizontal, 15)
        .fixedSize(horizontal: true, vertical: false)
    }
}

@MainActor
private struct HoldActionButton: View {
    let title: String
    let icon: String
    let isDark: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var isTracking = false
    @State private var didStartHold = false
    @State private var progress: CGFloat = 0
    @State private var holdTask: Task<Void, Never>?
    @State private var showConfirmation = false

    var body: some View {
        GeometryReader { proxy in
            Label(title, systemImage: icon)
                .labelStyle(ShortcutLabelStyle())
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isDark ? Color.white : Color(red: 0.63, green: 0.08, blue: 0.15))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .adaptiveGlass(.regular, tint: .red.opacity(isDark ? 0.33 : 0.20), in: .capsule, isDark: isDark)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.white.opacity(0.28))
                        .frame(width: proxy.size.width * progress)
                        .allowsHitTesting(false)
                }
                .clipShape(Capsule())
                .contentShape(Capsule())
                .simultaneousGesture(holdGesture(in: proxy.frame(in: .global)))
        }
        .opacity(isEnabled ? 1 : 0.45)
        .onChange(of: isTracking) { _, tracking in
            if !tracking { finishTouch() }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { finishTouch() }
        }
        .onDisappear { finishTouch() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint("按住半秒触发，也可打开确认对话框")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if isEnabled { showConfirmation = true }
        }
        .confirmationDialog("确认\(title)？", isPresented: $showConfirmation, titleVisibility: .visible) {
            Button(title, role: .destructive) {
                if isEnabled { performAction() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func holdGesture(in bounds: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($isTracking) { _, tracking, _ in tracking = true }
            .onChanged { touch in
                guard isEnabled else { return }
                guard Capsule().path(in: bounds).contains(touch.location),
                      abs(touch.translation.width) <= 12, abs(touch.translation.height) <= 12 else {
                    didStartHold = true
                    cancelHold()
                    return
                }
                guard !didStartHold else { return }

                didStartHold = true
                withAnimation(.linear(duration: 0.5)) { progress = 1 }
                holdTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled else { return }
                    performAction()
                }
            }
            .onEnded { _ in finishTouch() }
    }

    private func cancelHold() {
        holdTask?.cancel()
        holdTask = nil
        withAnimation(.none) { progress = 0 }
    }

    private func finishTouch() {
        cancelHold()
        didStartHold = false
    }

    private func performAction() {
        HapticManager.shared.actionTap()
        action()
    }
}

@MainActor
private struct RemoteKeyboardSheet: View {
    @Binding var draft: String
    let isConnected: Bool
    let canSend: Bool
    let canSendWithEnter: Bool
    let send: @MainActor (String, Bool) async -> RemoteTextResult

    @Environment(\.dismiss) private var dismiss
    @State private var editor = RemoteTextView()
    @State private var isSending = false
    @State private var failure: String?

    private var isTooLong: Bool {
        draft.utf8.count > RemoteTextSubmission.maximumBytes
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                RemoteKeyboardEditor(view: editor, draft: $draft, isEditable: canSend && !isSending)
                    .frame(minHeight: 88, maxHeight: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("输入要发送的文字")
                                .foregroundStyle(.secondary)
                                .padding(12)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }

                if isSending {
                    ProgressView("正在发送…")
                } else if !isConnected {
                    Text("连接电脑后即可发送，草稿会保留。")
                        .foregroundStyle(.secondary)
                } else if !canSend {
                    Text("请更新 Windows 接收端以使用键盘输入。")
                        .foregroundStyle(.secondary)
                } else if isTooLong {
                    Text("单次最多发送 4 KB，请缩短文字。")
                        .foregroundStyle(.red)
                } else if let failure {
                    Text(failure)
                        .foregroundStyle(.red)
                } else if !canSendWithEnter {
                    Text("更新 Windows 接收端后可使用「发送并回车」。")
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button {
                        submit(pressEnter: false)
                    } label: {
                        Text("发送")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        submit(pressEnter: true)
                    } label: {
                        Label("发送并回车", systemImage: "return")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSendWithEnter)
                }
                .font(.body.weight(.semibold))
                .controlSize(.large)
                .disabled(!canSend || isSending || draft.isEmpty || isTooLong)
            }
            .font(.footnote)
            .padding(16)
            .navigationTitle("发送文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .disabled(isSending)
                }
            }
        }
        .interactiveDismissDisabled(isSending)
        .onChange(of: canSend) { _, available in
            if available && !isSending {
                editor.becomeFirstResponder()
            }
        }
        .onChange(of: draft) { _, current in
            if !current.isEmpty { failure = nil }
        }
    }

    private func submit(pressEnter: Bool) {
        guard canSend, !isSending, !pressEnter || canSendWithEnter else { return }
        // 先结束中文输入法的标记文本，再读取编辑框中的完整内容。
        editor.unmarkText()
        draft = editor.text ?? ""
        guard !draft.isEmpty, !isTooLong else { return }

        let text = draft
        editor.resignFirstResponder()
        failure = nil
        isSending = true
        Task { @MainActor in
            let result = await send(text, pressEnter)
            isSending = false
            switch result {
            case .sent:
                draft = ""
                dismiss()
            case .textOnly:
                editor.text = ""
                draft = ""
                failure = "文字已输入电脑，请在电脑上按回车。"
            case .rejected:
                failure = "电脑未能完整输入，草稿已保留。"
            case .unconfirmed:
                failure = "未收到电脑确认。请先核对电脑上的文字，再决定是否重发。"
            }
        }
    }
}

private final class RemoteTextView: UITextView {
    private var didFocusOnAppear = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, isEditable, !didFocusOnAppear {
            didFocusOnAppear = becomeFirstResponder()
        }
    }
}

private struct RemoteKeyboardEditor: UIViewRepresentable {
    let view: RemoteTextView
    @Binding var draft: String
    let isEditable: Bool

    func makeUIView(context: Context) -> UITextView {
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        view.accessibilityLabel = "要发送的文字"
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.isEditable = isEditable
        view.text = draft
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.draft = $draft
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(draft: $draft)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var draft: Binding<String>

        init(draft: Binding<String>) {
            self.draft = draft
        }

        func textViewDidChange(_ textView: UITextView) {
            draft.wrappedValue = textView.text ?? ""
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
    func adaptiveWakeButtonStyle(tint: Color) -> some View {
        if #available(iOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(tint)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(tint)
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
                RadialGradient(colors:[Color.indigo.opacity(0.32), .clear],center:.bottomTrailing,startRadius:0,endRadius:380)
                RadialGradient(colors:[Color.blue.opacity(0.22), .clear],center:.bottomLeading,startRadius:0,endRadius:330)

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
                RadialGradient(colors:[Color.blue.opacity(0.22), .clear],center:.bottomLeading,startRadius:0,endRadius:350)
                RadialGradient(colors:[Color.indigo.opacity(0.16), .clear],center:.bottomTrailing,startRadius:0,endRadius:310)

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


private struct OpeningGlass: View {
    let expanded: Bool
    @State private var signal = false
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(uiColor:.systemGroupedBackground)
                RadialGradient(colors:[Color.cyan.opacity(0.20),.clear],center:.center,startRadius:5,endRadius:320)
                RoundedRectangle(cornerRadius:30,style:.continuous)
                    .fill(LinearGradient(colors:[.cyan,.blue], startPoint:.topLeading,endPoint:.bottomTrailing))
                    .opacity(expanded ? 0.10 : 1)
                    .overlay {
                        ZStack {
                            Image(systemName:"cursorarrow").font(.system(size:44,weight:.bold)).offset(x:-10,y:9)
                            Image(systemName:"wifi").font(.system(size:32,weight:.semibold))
                                .rotationEffect(.degrees(44)).offset(x:17,y:-17)
                                .opacity(signal ? 1 : 0)
                        }.foregroundStyle(.white).opacity(expanded ? 0 : 1)
                    }
                    .frame(width:expanded ? max(1,geo.size.width-24) : 114,
                           height:expanded ? geo.size.height*0.54 : 114)
                    .scaleEffect(signal ? 1 : 0.80)
                    .shadow(color:.blue.opacity(0.18), radius:24,y:8)
            }
            .onAppear { withAnimation(.spring(duration:0.31,bounce:0.16)) { signal = true } }
        }
    }
}

// MARK: - 唤醒按钮微交互动效（脉冲光环、液态扫光与失败轻抖）

private struct WakePulseRing: View {
    let phase: WakeOnLanController.Phase
    let reduceMotion: Bool

    @State private var ringScale: CGFloat = 0.85
    @State private var ringOpacity: Double = 0

    private var phaseKey: Int {
        switch phase {
        case .idle: return 0
        case .sending: return 1
        case .succeeded: return 2
        case .failed: return 3
        }
    }

    var body: some View {
        Circle()
            .stroke(Color.white.opacity(ringOpacity), lineWidth: 1.8)
            .frame(width: 24, height: 24)
            .scaleEffect(ringScale)
            .allowsHitTesting(false)
            .task(id: "\(phaseKey)-\(reduceMotion)") {
                ringScale = 0.85
                ringOpacity = 0
                guard !reduceMotion else { return }

                switch phaseKey {
                case 0:
                    while !Task.isCancelled {
                        ringScale = 0.85
                        ringOpacity = 0.45
                        withAnimation(.easeOut(duration: 1.45)) {
                            ringScale = 1.65
                            ringOpacity = 0
                        }
                        try? await Task.sleep(for: .seconds(2.4))
                    }
                case 1:
                    while !Task.isCancelled {
                        ringScale = 0.82
                        ringOpacity = 0.72
                        withAnimation(.easeOut(duration: 0.72)) {
                            ringScale = 1.85
                            ringOpacity = 0
                        }
                        try? await Task.sleep(for: .milliseconds(800))
                    }
                case 2:
                    ringScale = 0.85
                    ringOpacity = 0.85
                    withAnimation(.easeOut(duration: 0.55)) {
                        ringScale = 2.05
                        ringOpacity = 0
                    }
                default:
                    break
                }
            }
    }
}

private struct WakeBannerShimmerOverlay: View {
    let phase: WakeOnLanController.Phase
    let reduceMotion: Bool

    @State private var progress: CGFloat = -0.35

    private var phaseKey: Int {
        switch phase {
        case .idle: return 0
        case .sending: return 1
        case .succeeded: return 2
        case .failed: return 3
        }
    }

    private var peakOpacity: Double {
        switch phaseKey {
        case 1: return 0.34
        case 2: return 0.38
        default: return 0.17
        }
    }

    var body: some View {
        GeometryReader { geo in
            if !reduceMotion && phaseKey != 3 {
                let bandWidth = max(68, geo.size.width * 0.32)
                let travel = geo.size.width + bandWidth * 2
                LinearGradient(
                    colors: [
                        .clear,
                        Color.white.opacity(peakOpacity),
                        .clear
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: bandWidth, height: geo.size.height * 2.2)
                .rotationEffect(.degrees(16))
                .offset(x: -bandWidth + progress * travel, y: -geo.size.height * 0.6)
                .blendMode(.plusLighter)
            }
        }
        .allowsHitTesting(false)
        .task(id: "\(phaseKey)-\(reduceMotion)") {
            progress = -0.35
            guard !reduceMotion else { return }

            switch phaseKey {
            case 0:
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1.8))
                    guard !Task.isCancelled else { break }
                    progress = -0.35
                    withAnimation(.easeInOut(duration: 1.15)) {
                        progress = 1.35
                    }
                    try? await Task.sleep(for: .seconds(1.6))
                }
            case 1:
                while !Task.isCancelled {
                    progress = -0.35
                    withAnimation(.linear(duration: 0.85)) {
                        progress = 1.35
                    }
                    try? await Task.sleep(for: .milliseconds(900))
                }
            case 2:
                progress = -0.35
                withAnimation(.easeOut(duration: 0.65)) {
                    progress = 1.35
                }
            default:
                break
            }
        }
    }
}

private struct WakeShakeEffect: GeometryEffect {
    var shakes: CGFloat

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = sin(shakes * .pi * 4) * 6
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}
