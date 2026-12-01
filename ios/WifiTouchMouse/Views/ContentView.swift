import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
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

    private var isDark: Bool {
        colorScheme == .dark
    }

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
            ? Color(red: 0.059, green: 0.059, blue: 0.067) // #0F0F11 中性极深炭黑
            : Color(red: 0.895, green: 0.922, blue: 0.962).opacity(0.72)
    }

    private var trackpadWellBottom: Color {
        isDark
            ? Color(red: 0.078, green: 0.078, blue: 0.086) // #141416 中性极深炭黑
            : Color(red: 0.945, green: 0.955, blue: 0.985).opacity(0.66)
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
                reduceMotion: reduceMotion,
                touchGlow: touchGlowNormalized,
                isDragLocked: activeIsDragLocked
            )
            .ignoresSafeArea()
        }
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
                .font(.system(size: 23, weight: .bold))
                .foregroundStyle(.primary)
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
                    let selectedTint = isDark
                        ? Color(red: 0.14, green: 0.64, blue: 0.92).opacity(0.55)
                        : Color(red: 0.05, green: 0.52, blue: 0.86).opacity(0.84)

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
                        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary.opacity(0.76)))
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .contentShape(Capsule())
                        .glassEffect(
                            selected
                                ? .regular.tint(selectedTint).interactive()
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
                        .shadow(color: statusIndicatorColor.opacity(isDark ? 0.75 : 0.45), radius: 4)

                    Text(activeConnectionState.statusLabel)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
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
                                    .foregroundStyle(discovery.isScanning ? AnyShapeStyle(accentCyan) : AnyShapeStyle(.primary))
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.small)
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
                            .tint(prominentCyanTint)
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
                                    .foregroundStyle(bleClient.isScanning ? AnyShapeStyle(accentCyan) : AnyShapeStyle(.primary))
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.small)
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
                                .tint(Color.red.opacity(isDark ? 0.78 : 0.85))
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
                                    .foregroundStyle(.secondary)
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
                                                .foregroundStyle(.primary)
                                            Text(host.ip)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.secondary)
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
                                    .foregroundStyle(.secondary)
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
                                                .foregroundStyle(.primary)
                                            Text("\(host.rssi)dB")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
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
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    // MARK: - 中央大面积沉降式触控区（深浅双态沉降质感 + 边缘极轻 .clear 玻璃层次）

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
            // 沉降式基底：深色为中性极深炭黑（#0F0F11~#141416，零蓝紫偏色），浅色为浅雾灰/珍珠白柔面
            shape
                .fill(
                    LinearGradient(
                        colors: [trackpadWellTop, trackpadWellBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(
                    color: isDark ? .black.opacity(0.55) : Color(red: 0.34, green: 0.44, blue: 0.62).opacity(0.14),
                    radius: isDark ? 10 : 8,
                    x: 0,
                    y: isDark ? 4 : 3
                )

            // 边缘极轻 .clear 原生透明玻璃折射边界（低延迟、不发糊）
            shape
                .fill(.clear)
                .glassEffect(
                    active ? .clear.tint(activeTintColor.opacity(isDark ? 0.22 : 0.20)) : .clear,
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

    // MARK: - 底部操作按键区（统一包裹在同一 GlassEffectContainer 内，含放大镜 / 编辑 / 键鼠 / 滚轮）

    private var bottomControlDeck: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 9) {
                magnifierButtons.frame(height: 46)
                shortcutButtons.frame(height: 44)
                bottomPhysicalButtons.frame(height: 56)
                scrollButtons.frame(height: 44)
            }
        }
    }

    private var magnifierButtons: some View {
        let zoomInTint = isDark
            ? Color.cyan.opacity(0.32)
            : Color(red: 0.04, green: 0.52, blue: 0.86).opacity(0.20)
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
                action: sendZoomIn
            )
            .accessibilityLabel("放大电脑屏幕")
            .accessibilityHint("开启电脑放大镜或继续放大屏幕画面")

            liquidActionButton(
                "缩小",
                icon: "minus.magnifyingglass",
                fontSize: 15,
                action: sendZoomOut
            )
            .accessibilityLabel("缩小电脑屏幕")
            .accessibilityHint("降低电脑放大镜倍率")

            liquidActionButton(
                "关放大",
                icon: "xmark.circle",
                fontSize: 15,
                action: sendZoomClose
            )
            .accessibilityLabel("关闭电脑放大镜")
            .accessibilityHint("退出电脑放大镜并恢复正常大小")
        }
        .disabled(!activeIsConnected)
    }

    private var shortcutButtons: some View {
        let deleteGlassTint = isDark ? Color.red.opacity(0.42) : Color.red.opacity(0.24)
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
            liquidActionButton("复制", icon: "doc.on.doc", action: sendCopy)
            liquidActionButton("粘贴", icon: "doc.on.clipboard", action: sendPaste)
            liquidActionButton(
                "删除",
                icon: "delete.left",
                glassTint: deleteGlassTint,
                foregroundOverride: deleteForeground,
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
        glassTint: Color? = nil,
        foregroundOverride: Color? = nil,
        fontSize: CGFloat = 14,
        repeatable: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let defaultForeground: AnyShapeStyle = {
            if isDark {
                return AnyShapeStyle(activeIsConnected ? Color.white.opacity(0.90) : Color.white.opacity(0.48))
            } else {
                return AnyShapeStyle(activeIsConnected ? Color.primary.opacity(0.92) : Color.primary.opacity(0.38))
            }
        }()

        let btn = Button {
            triggerMediumHaptic()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(foregroundOverride.map { AnyShapeStyle($0) } ?? defaultForeground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
                .glassEffect(
                    glassTint != nil ? .regular.tint(glassTint!).interactive() : .regular.interactive(),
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
                .foregroundStyle(
                    activeIsDragLocked
                        ? AnyShapeStyle(.white)
                        : AnyShapeStyle(isDark ? Color.white.opacity(0.95) : Color.primary.opacity(0.92))
                )
                .frame(width: 88)
                .frame(maxHeight: .infinity)
                .contentShape(Capsule())
                .glassEffect(
                    activeIsDragLocked
                        ? .regular.tint(dragLockedTint).interactive()
                        : .regular.interactive(),
                    in: .capsule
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

    // MARK: - 手动输入 IP 连接弹窗（全自适应原生液态玻璃风格）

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
                        .tint(prominentCyanTint)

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

    private func triggerLightHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    private func triggerMediumHaptic() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
    }
}

/// 底层背景：深色模式采用极致 OLED 纯黑 (#000000) + 极克制中性冷白微光，浅色模式保持冰白浅天蓝薰衣草流动 MeshGradient
private struct LiquidBackdropView: View {
    let isDark: Bool
    let reduceMotion: Bool
    let touchGlow: CGPoint?
    let isDragLocked: Bool

    private var lightColors: [Color] {
        [
            Color(red: 0.935, green: 0.965, blue: 0.998),
            Color(red: 0.835, green: 0.925, blue: 0.992),
            Color(red: 0.905, green: 0.928, blue: 0.995),

            Color(red: 0.860, green: 0.942, blue: 0.994),
            Color(red: 0.905, green: 0.888, blue: 0.988),
            Color(red: 0.932, green: 0.896, blue: 0.985),

            Color(red: 0.945, green: 0.968, blue: 0.998),
            Color(red: 0.888, green: 0.882, blue: 0.984),
            Color(red: 0.848, green: 0.938, blue: 0.992)
        ]
    }

    var body: some View {
        if isDark {
            ZStack {
                // 静止态绝对纯黑 (#000000)，与 OLED 手机黑边完全融为一体
                Color.black

                // 手指滑动时投射极克制的中性冷白/银灰微光，轻柔点亮四周液态玻璃边缘折射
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
                        colors: lightColors
                    )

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
                                primary.opacity(0.24),
                                Color(red: 0.56, green: 0.48, blue: 0.94).opacity(0.11),
                                .clear
                            ],
                            center: center,
                            startRadius: 10,
                            endRadius: 210
                        )
                        .animation(.easeOut(duration: 0.18), value: touchGlow)
                    }
                }
            }
        }
    }
}

/// 物理按压风格鼠标按键：按下即发送 down，松手即发送 up，表面采用真·原生交互液态玻璃（纯黑烟熏 / 浅色冰透双态）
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
        .glassEffect(
            active
                ? .regular.tint(highlightColor.opacity(activeTintOpacity)).interactive()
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
