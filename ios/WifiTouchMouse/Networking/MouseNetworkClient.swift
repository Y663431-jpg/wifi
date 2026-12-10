import Foundation
import Network
import UIKit

@MainActor
final class MouseNetworkClient: ObservableObject {
    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var connectedHostIP: String = ""
    @Published private(set) var connectedHostName: String = ""
    @Published private(set) var isDragLocked: Bool = false
    @Published private(set) var isLeftButtonHeld: Bool = false
    @Published private(set) var isRightButtonHeld: Bool = false

    static let lastIPStorageKey = "WifiTouchMouse.lastHostIP"
    static let lastNameStorageKey = "WifiTouchMouse.lastHostName"

    private let networkQueue = DispatchQueue(label: "com.wifitouchmouse.network", qos: .userInteractive)
    private var udpConnection: NWConnection?
    private var tcpConnection: NWConnection?
    private var heartbeatTask: Task<Void, Never>?
    private var tcpReceiveBuffer = Data()
    private var userInitiatedDisconnect = false
    private var activeUDPPort: UInt16 = 50000
    private var activeTCPPort: UInt16 = 50001
    private var connectionToken = UUID()

    var lastSavedIP: String {
        UserDefaults.standard.string(forKey: Self.lastIPStorageKey) ?? ""
    }

    var lastSavedHostName: String {
        UserDefaults.standard.string(forKey: Self.lastNameStorageKey) ?? ""
    }

    func connect(to host: DiscoveredHost) {
        connect(ip: host.ip, displayName: host.hostname, udpPort: host.udpPort, tcpPort: host.tcpPort)
    }

    func connect(
        ip rawIP: String,
        displayName: String = "",
        udpPort: UInt16 = 50000,
        tcpPort: UInt16 = 50001
    ) {
        let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else {
            connectionState = .failed("请输入有效的电脑 IP")
            return
        }

        guard let nwUDPPort = NWEndpoint.Port(rawValue: udpPort),
              let nwTCPPort = NWEndpoint.Port(rawValue: tcpPort) else {
            connectionState = .failed("端口号无效")
            return
        }

        teardownConnections(resetUserFlag: false)
        userInitiatedDisconnect = false
        activeUDPPort = udpPort
        activeTCPPort = tcpPort

        let token = UUID()
        connectionToken = token

        let resolvedName = displayName.isEmpty ? (ip == lastSavedIP ? lastSavedHostName : "") : displayName
        connectedHostIP = ip
        connectedHostName = resolvedName
        connectionState = .connecting(host: ip)

        UserDefaults.standard.set(ip, forKey: Self.lastIPStorageKey)
        if !resolvedName.isEmpty {
            UserDefaults.standard.set(resolvedName, forKey: Self.lastNameStorageKey)
        }

        let endpointHost = NWEndpoint.Host(ip)

        // 1. 高频 UDP 50000 通道（移动与滚轮）
        let udpConn = NWConnection(host: endpointHost, port: nwUDPPort, using: .udp)
        udpConnection = udpConn
        udpConn.start(queue: networkQueue)

        // 2. 可靠 TCP 50001 通道（点击与拖拽，禁用 Nagle 算法）
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.connectionTimeout = 5

        let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)
        tcpParams.serviceClass = .interactiveVoice

        let tcpConn = NWConnection(host: endpointHost, port: nwTCPPort, using: tcpParams)
        tcpConnection = tcpConn
        tcpReceiveBuffer.removeAll(keepingCapacity: true)

        tcpConn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.connectionToken == token else { return }
                self.handleTCPStateChange(state, ip: ip, displayName: resolvedName)
            }
        }

        tcpConn.start(queue: networkQueue)
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            userInitiatedDisconnect = true
        }
        releaseHeldButtonsIfNeeded()
        teardownConnections(resetUserFlag: false)
        connectionState = .disconnected
    }

    /// 切回前台时自动重连上次电脑
    func reconnectIfNeeded() {
        guard !userInitiatedDisconnect else { return }
        switch connectionState {
        case .connected, .connecting:
            return
        case .disconnected, .failed:
            let savedIP = lastSavedIP
            guard !savedIP.isEmpty else { return }
            connect(
                ip: savedIP,
                displayName: lastSavedHostName,
                udpPort: activeUDPPort,
                tcpPort: activeTCPPort
            )
        }
    }

    /// App 进入后台、非活跃状态或断开前，自动释放已按住的按键防止卡键
    func handleSceneBackgroundOrInactive() {
        releaseHeldButtonsIfNeeded()
    }

    func releaseHeldButtonsIfNeeded() {
        var needRelease = false
        if isDragLocked {
            isDragLocked = false
            needRelease = true
        }
        if isLeftButtonHeld {
            isLeftButtonHeld = false
            needRelease = true
        }
        if isRightButtonHeld {
            isRightButtonHeld = false
            needRelease = true
        }
        if needRelease {
            sendTCPCommand("left_up")
            sendTCPCommand("release_all")
        }
    }

    // MARK: - 高频 UDP 指令（移动与平滑滚轮）

    func sendMove(dx: Int, dy: Int) {
        guard (dx != 0 || dy != 0), let udpConn = udpConnection else { return }
        let payload = "{\"t\":\"m\",\"x\":\(dx),\"y\":\(dy)}"
        sendUDPString(payload, on: udpConn)
    }

    func sendScroll(dy: Int) {
        guard dy != 0, let udpConn = udpConnection else { return }
        let payload = "{\"t\":\"s\",\"dy\":\(dy)}"
        sendUDPString(payload, on: udpConn)
    }

    private func sendUDPString(_ text: String, on conn: NWConnection) {
        guard let data = text.data(using: .utf8) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: - 可靠 TCP 指令（点击、按下、抬起、拖拽锁定）

    func sendLeftClick() {
        if isDragLocked {
            isDragLocked = false
            sendTCPCommand("left_up")
            return
        }
        sendTCPCommand("left_click")
    }

    func sendLeftDoubleClick() {
        if isDragLocked {
            isDragLocked = false
            sendTCPCommand("left_up")
        }
        sendTCPCommand("left_double_click")
    }

    func sendLeftDown() {
        if isDragLocked {
            isDragLocked = false
        }
        isLeftButtonHeld = true
        sendTCPCommand("left_down")
    }

    func sendLeftUp() {
        guard isLeftButtonHeld else { return }
        isLeftButtonHeld = false
        if !isDragLocked {
            sendTCPCommand("left_up")
        }
    }

    func sendRightClick() {
        sendTCPCommand("right_click")
    }

    func sendRightDown() {
        isRightButtonHeld = true
        sendTCPCommand("right_down")
    }

    func sendRightUp() {
        guard isRightButtonHeld else { return }
        isRightButtonHeld = false
        sendTCPCommand("right_up")
    }

    func sendMiddleClick() {
        sendTCPCommand("middle_click")
    }

    func sendCopy() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("copy")
    }

    func sendPaste() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("paste")
    }

    func sendBackspace() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("backspace")
    }

    func sendOpenStartMenu() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("open_start_menu")
    }

    func sendCloseActiveWindow() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("close_active_window")
    }

    func sendZoomIn() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_in")
    }

    func sendZoomOut() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_out")
    }

    func sendZoomClose() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_close")
    }

    func toggleDragLock() {
        if isDragLocked {
            isDragLocked = false
            isLeftButtonHeld = false
            sendTCPCommand("left_up")
        } else {
            isDragLocked = true
            sendTCPCommand("left_down")
        }
    }

    private func sendTCPCommand(_ cmd: String, extra: [String: String] = [:]) {
        guard let tcpConn = tcpConnection else { return }
        var dict: [String: String] = ["cmd": cmd]
        for (k, v) in extra {
            dict[k] = v
        }
        guard var data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        data.append(0x0A) // '\n'
        tcpConn.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: - 连接状态与心跳

    private func handleTCPStateChange(_ state: NWConnection.State, ip: String, displayName: String) {
        switch state {
        case .ready:
            connectionState = .connected(host: ip, displayName: displayName)
            sendTCPCommand("hello", extra: ["device": UIDevice.current.name])
            startTCPReceiveLoop(token: connectionToken)
            startHeartbeat(token: connectionToken)

        case .waiting(let error):
            connectionState = .connecting(host: ip)
            if case .posix(let code) = error, code == .ECONNREFUSED {
                connectionState = .failed("电脑未启动服务 (\(ip))")
            }

        case .failed(let error):
            clearLocalButtonStatesOnDisconnect()
            teardownConnections(resetUserFlag: false)
            connectionState = .failed("连接失败：\(shortErrorDescription(error))")

        case .cancelled:
            clearLocalButtonStatesOnDisconnect()

        default:
            break
        }
    }

    private func startTCPReceiveLoop(token: UUID) {
        guard let tcpConn = tcpConnection else { return }
        tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, self.connectionToken == token else { return }

                if let data, !data.isEmpty {
                    self.consumeIncomingTCPData(data)
                }

                if isComplete || error != nil {
                    self.clearLocalButtonStatesOnDisconnect()
                    self.teardownConnections(resetUserFlag: false)
                    if !self.userInitiatedDisconnect {
                        self.connectionState = .disconnected
                    }
                    return
                }

                self.startTCPReceiveLoop(token: token)
            }
        }
    }

    private func consumeIncomingTCPData(_ chunk: Data) {
        tcpReceiveBuffer.append(chunk)
        while let newlineIdx = tcpReceiveBuffer.firstIndex(of: 0x0A) {
            let lineData = tcpReceiveBuffer.subdata(in: tcpReceiveBuffer.startIndex..<newlineIdx)
            tcpReceiveBuffer.removeSubrange(tcpReceiveBuffer.startIndex...newlineIdx)
            guard
                let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                let cmd = obj["cmd"] as? String
            else {
                continue
            }

            if cmd == "welcome", let hostname = obj["hostname"] as? String, !hostname.isEmpty {
                connectedHostName = hostname
                UserDefaults.standard.set(hostname, forKey: Self.lastNameStorageKey)
                if case .connected(let ip, _) = connectionState {
                    connectionState = .connected(host: ip, displayName: hostname)
                }
            }
        }
    }

    private func startHeartbeat(token: UUID) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    guard let self, self.connectionToken == token, self.connectionState.isConnected else { return }
                    self.sendTCPCommand("ping")
                }
            }
        }
    }

    private func clearLocalButtonStatesOnDisconnect() {
        isDragLocked = false
        isLeftButtonHeld = false
        isRightButtonHeld = false
    }

    private func teardownConnections(resetUserFlag: Bool) {
        connectionToken = UUID()
        heartbeatTask?.cancel()
        heartbeatTask = nil

        tcpConnection?.stateUpdateHandler = nil
        tcpConnection?.cancel()
        tcpConnection = nil

        udpConnection?.cancel()
        udpConnection = nil

        tcpReceiveBuffer.removeAll(keepingCapacity: false)
        if resetUserFlag {
            userInitiatedDisconnect = false
        }
    }

    private func shortErrorDescription(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "端口被拒绝"
            case .ETIMEDOUT: return "连接超时"
            case .EHOSTUNREACH, .ENETUNREACH: return "无法访问目标主机"
            default: return "网络错误 (\(code.rawValue))"
            }
        default:
            return error.localizedDescription
        }
    }
}
