import Foundation
import Combine
import Network
import UIKit

enum RemoteTextResult {
    case sent
    case textOnly
    case rejected
    case unconfirmed
}

@MainActor
final class RemoteTextSubmission {
    static let maximumBytes = 4096

    private var pending: (id: UInt32, reply: CheckedContinuation<RemoteTextResult, Never>)?
    private var timeoutTask: Task<Void, Never>?

    func send(timeout: UInt64, transmit: (UInt32) -> Void) async -> RemoteTextResult {
        guard pending == nil else { return .rejected }
        let id = UInt32.random(in: 1...UInt32.max)
        return await withCheckedContinuation { reply in
            pending = (id, reply)
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeout)
                guard !Task.isCancelled else { return }
                self?.finish(id: id, result: .unconfirmed)
            }
            transmit(id)
        }
    }

    func finish(id: UInt32, result: RemoteTextResult) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        request.reply.resume(returning: result)
    }

    func connectionLost() {
        if let id = pending?.id {
            finish(id: id, result: .unconfirmed)
        }
    }
}

@MainActor
final class MouseNetworkClient: ObservableObject {
    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var connectedHostIP: String = ""
    @Published private(set) var connectedHostName: String = ""
    @Published private(set) var isDragLocked: Bool = false
    @Published private(set) var isLeftButtonHeld: Bool = false
    @Published private(set) var isRightButtonHeld: Bool = false
    @Published private(set) var supportsKeyboardCommands = false
    @Published private(set) var supportsTextEnter = false
    @Published private(set) var imagePasteSession: UUID?
    @Published private(set) var isMagnifierActive = false
    @Published private(set) var supportsWirelessMic = false
    @Published private(set) var micPort: UInt16 = WirelessMicPacket.defaultPort
    @Published private(set) var micAvailableOnHost = false
    @Published private(set) var micHostDeviceName: String = ""

    static let lastIPStorageKey = "WifiTouchMouse.lastHostIP"
    static let lastNameStorageKey = "WifiTouchMouse.lastHostName"

    private let networkQueue = DispatchQueue(label: "com.wifitouchmouse.network", qos: .userInteractive)
    private var udpConnection: NWConnection?
    private var tcpConnection: NWConnection?
    private var heartbeatTask: Task<Void, Never>?
    let screen = ScreenTransfer()
    func screenCommand(_ cmd: String, _ fields: [String:String]) {
        sendTCPCommand(cmd, extra:fields) { [weak self] in
            if self?.screen.working == true { self?.screen.fail("无法发送截图请求") }
        }
    }
    private var tcpReceiveBuffer = Data()
    private var userInitiatedDisconnect = false
    private weak var discovery: LanDiscoveryService?
    private var retryTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var retryDelay: UInt64 = 1
    private var foreground = false
    private var missedReplies = 0
    private(set) var isAutoConnecting = false
    private var connectionToken = UUID()
    private let textSubmission = RemoteTextSubmission()
    private let imageTransfer = ImagePasteTransfer()
    private var pendingMicReply: (continuation: CheckedContinuation<MicServerReply?, Never>, timeout: Task<Void, Never>)?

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
        tcpPort: UInt16 = 50001,
        automatic: Bool = false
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

        cancelRetry()
        releaseHeldButtonsIfNeeded()
        teardownConnections(resetUserFlag: false)
        userInitiatedDisconnect = false
        isAutoConnecting = automatic
        if !automatic { retryDelay = 1 }

        let token = UUID()
        connectionToken = token

        let resolvedName = displayName.isEmpty ? (ip == lastSavedIP ? lastSavedHostName : "") : displayName
        connectedHostIP = ip
        connectedHostName = resolvedName
        connectionState = .connecting(host: ip)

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
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            guard let self, self.connectionToken == token else { return }
            self.connectionLost("等待电脑响应超时")
        }
    }

    func disconnect(userInitiated: Bool = true) {
        cancelRetry()
        if !userInitiated { foreground = false }
        isAutoConnecting = false
        if userInitiated {
            userInitiatedDisconnect = true
        }
        releaseHeldButtonsIfNeeded()
        teardownConnections(resetUserFlag: false)
        connectionState = .disconnected
    }

    func activateWiFi(_ service: LanDiscoveryService) {
        foreground = true
        discovery = service
        service.onResults = { [weak self] hosts in self?.resumeConnection(hosts) }
        cancelRetry()
        retryDelay = 1
        service.startScan()
    }

    // 只使用本轮结果。广播受限时可回退到旧 IP，握手仍须核对电脑名。
    private func resumeConnection(_ hosts: [DiscoveredHost]) {
        guard foreground, !userInitiatedDisconnect, tcpConnection == nil,
              !lastSavedIP.isEmpty else { return }
        guard let target = ReconnectTarget.choose(hosts, ip: lastSavedIP, name: lastSavedHostName) else {
            connectionState = .disconnected
            scheduleRetry()
            return
        }
        connect(ip: target.ip, displayName: target.hostname, udpPort: target.udpPort,
                tcpPort: target.tcpPort, automatic: true)
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func scheduleRetry() {
        guard foreground, !userInitiatedDisconnect, !lastSavedIP.isEmpty, retryTask == nil else { return }
        let delay = retryDelay
        retryDelay = min(15, delay * 2)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            guard let self, self.foreground, !self.userInitiatedDisconnect, self.tcpConnection == nil else { return }
            self.retryTask = nil
            self.discovery?.startScan()
        }
    }

    private func connectionLost(_ reason: String) {
        let shouldRetry = isAutoConnecting || connectionState.isConnected
        clearLocalButtonStatesOnDisconnect()
        teardownConnections(resetUserFlag: false)
        connectionState = .failed(reason)
        if shouldRetry { scheduleRetry() }
    }

    /// App 进入后台、非活跃状态或断开前，自动释放已按住的按键防止卡键
    func handleSceneBackgroundOrInactive() {
        foreground = false
        cancelRetry()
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
        guard connectionState.isConnected, let data = text.data(using: .utf8) else { return }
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

    func sendImage(_ data: Data, session: UUID) async -> ImagePasteResult {
        // Do not send a photo selected for a previous computer after reconnecting.
        guard session == imagePasteSession, connectionState.isConnected,
              let connection = tcpConnection else { return .failed("disconnected") }
        return await imageTransfer.send(data) { frame, done in
            connection.send(content: frame, completion: .contentProcessed { error in
                Task { @MainActor in done(error == nil) }
            })
        }
    }

    func sendUndo() {
        guard connectionState.isConnected, supportsKeyboardCommands else { return }
        sendTCPCommand("undo")
    }

    func sendText(_ text: String, pressEnter: Bool) async -> RemoteTextResult {
        guard connectionState.isConnected, supportsKeyboardCommands,
              !pressEnter || supportsTextEnter,
              !text.isEmpty, text.utf8.count <= RemoteTextSubmission.maximumBytes else { return .rejected }

        return await textSubmission.send(timeout: 5_000_000_000) { id in
            let command = pressEnter ? "input_text_enter" : "input_text"
            sendTCPCommand(command, extra: ["id": String(id), "text": text]) { [weak self] in
                self?.textSubmission.finish(id: id, result: .unconfirmed)
            }
        }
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
        refreshMagnifierStatus()
    }

    func sendZoomOut() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_out")
        refreshMagnifierStatus()
    }

    func sendZoomClose() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_close")
        refreshMagnifierStatus()
    }

    func refreshMagnifierStatus() {
        guard connectionState.isConnected else { return }
        sendTCPCommand("zoom_status")
    }

    func refreshMicStatus() {
        guard connectionState.isConnected, supportsWirelessMic else { return }
        sendTCPCommand("mic_status")
    }

    func requestMicStart() async -> MicServerReply? {
        guard connectionState.isConnected, supportsWirelessMic else { return nil }
        finishPendingMicReply(nil)
        return await withCheckedContinuation { continuation in
            let timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finishPendingMicReply(nil)
            }
            pendingMicReply = (continuation, timeout)
            sendTCPCommand("mic_start") { [weak self] in
                self?.finishPendingMicReply(nil)
            }
        }
    }

    func requestMicStop() {
        guard connectionState.isConnected, supportsWirelessMic else { return }
        sendTCPCommand("mic_stop")
    }

    private func finishPendingMicReply(_ reply: MicServerReply?) {
        guard let pending = pendingMicReply else { return }
        pendingMicReply = nil
        pending.timeout.cancel()
        pending.continuation.resume(returning: reply)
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

    private func sendTCPCommand(
        _ cmd: String,
        extra: [String: String] = [:],
        onFailure: (@MainActor () -> Void)? = nil
    ) {
        guard connectionState.isConnected, let tcpConn = tcpConnection else {
            onFailure?()
            return
        }
        var dict: [String: String] = ["cmd": cmd]
        for (k, v) in extra {
            dict[k] = v
        }
        guard var data = try? JSONSerialization.data(withJSONObject: dict) else {
            onFailure?()
            return
        }
        data.append(0x0A) // '\n'
        tcpConn.send(content: data, completion: .contentProcessed { error in
            if error != nil, let onFailure {
                Task { @MainActor in onFailure() }
            }
        })
    }

    // MARK: - 连接状态与心跳

    private func handleTCPStateChange(_ state: NWConnection.State, ip: String, displayName: String) {
        switch state {
        case .ready:
            startTCPReceiveLoop(token: connectionToken)
        case .waiting(let error):
            if connectionState.isConnected {
                connectionLost(shortErrorDescription(error))
            } else if case .posix(.ECONNREFUSED) = error {
                connectionLost(shortErrorDescription(error))
            }
        case .failed(let error):
            connectionLost("连接失败：\(shortErrorDescription(error))")
        case .cancelled:
            connectionLost("连接已取消")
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

                guard self.connectionToken == token else { return }
                if isComplete || error != nil {
                    self.connectionLost("电脑连接已断开")
                    return
                }

                self.startTCPReceiveLoop(token: token)
            }
        }
    }

    private func consumeIncomingTCPData(_ chunk: Data) {
        tcpReceiveBuffer.append(chunk)
        if tcpReceiveBuffer.count > 2_097_152 {
            connectionLost("电脑数据异常")
            return
        }
        while let newlineIdx = tcpReceiveBuffer.firstIndex(of: 0x0A) {
            let lineData = tcpReceiveBuffer.subdata(in: tcpReceiveBuffer.startIndex..<newlineIdx)
            tcpReceiveBuffer.removeSubrange(tcpReceiveBuffer.startIndex...newlineIdx)
            guard
                let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                let cmd = obj["cmd"] as? String
            else {
                continue
            }

            switch cmd {
            case "screen_key", "screen_challenge", "screen_error", "screen_data", "screen_done":
                screen.receive(cmd, obj)
            case "welcome":
                guard !connectionState.isConnected,
                      let hostname = obj["hostname"] as? String, !hostname.isEmpty else { continue }
                if isAutoConnecting && !lastSavedHostName.isEmpty &&
                    hostname.caseInsensitiveCompare(lastSavedHostName) != .orderedSame {
                    connectionLost("电脑名称不匹配，请重新选择")
                    return
                }
                timeoutTask?.cancel()
                timeoutTask = nil
                retryDelay = 1
                isAutoConnecting = false
                missedReplies = 0
                connectedHostName = hostname
                UserDefaults.standard.set(connectedHostIP, forKey: Self.lastIPStorageKey)
                UserDefaults.standard.set(hostname, forKey: Self.lastNameStorageKey)
                screen.available = (obj["screen_v2"] as? Bool == true) || (obj["screen_v1"] as? Bool == true)
                supportsKeyboardCommands = obj["keyboard_input"] as? Bool == true
                supportsTextEnter = obj["text_enter"] as? Bool == true
                imagePasteSession = obj["image_paste_v1"] as? Bool == true ? connectionToken : nil
                isMagnifierActive = obj["zoom_active"] as? Bool == true
                supportsWirelessMic = obj["mic_v1"] as? Bool == true
                if let portInt = obj["mic_port"] as? Int, portInt > 0, portInt <= Int(UInt16.max) {
                    micPort = UInt16(portInt)
                } else {
                    micPort = WirelessMicPacket.defaultPort
                }
                micAvailableOnHost = obj["mic_available"] as? Bool == true
                micHostDeviceName = obj["mic_device"] as? String ?? ""
                connectionState = .connected(host: connectedHostIP, displayName: hostname)
                sendTCPCommand("hello", extra: ["device": UIDevice.current.name])
                startHeartbeat(token: connectionToken)
                refreshMagnifierStatus()
            case "pong":
                missedReplies = 0
            case "zoom_status":
                isMagnifierActive = (obj["active"] as? Bool)
                    ?? ((obj["actual_level"] as? Double ?? 1) > 1.01)
            case "mic_status":
                let available = obj["available"] as? Bool == true
                let active = obj["active"] as? Bool == true
                let ok = (obj["ok"] as? Bool) ?? available
                let device = obj["device"] as? String ?? ""
                let reason = obj["reason"] as? String ?? ""
                let message = obj["message"] as? String ?? ""
                let port: UInt16
                if let portInt = obj["port"] as? Int, portInt > 0, portInt <= Int(UInt16.max) {
                    port = UInt16(portInt)
                } else {
                    port = micPort
                }
                micPort = port
                micAvailableOnHost = available
                micHostDeviceName = device
                finishPendingMicReply(
                    MicServerReply(
                        ok: ok,
                        available: available,
                        active: active,
                        port: port,
                        device: device,
                        reason: reason,
                        message: message
                    )
                )
            case "image_paste_result":
                imageTransfer.receive(obj)
            case "input_text_result":
                guard let rawID = obj["id"] as? String, let id = UInt32(rawID) else { continue }
                let result: RemoteTextResult
                if obj["ok"] as? Bool == true {
                    result = .sent
                } else if obj["text_only"] as? Bool == true {
                    result = .textOnly
                } else {
                    result = .rejected
                }
                textSubmission.finish(id: id, result: result)
            default:
                break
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
                    guard self.foreground else { return }
                    if self.missedReplies >= 2 {
                        self.connectionLost("电脑没有响应")
                        return
                    }
                    self.missedReplies += 1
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
        imagePasteSession = nil
        imageTransfer.disconnected()
        supportsKeyboardCommands = false
        supportsTextEnter = false
        isMagnifierActive = false
        supportsWirelessMic = false
        micPort = WirelessMicPacket.defaultPort
        micAvailableOnHost = false
        micHostDeviceName = ""
        finishPendingMicReply(nil)
        screen.disconnected()
        textSubmission.connectionLost()
        timeoutTask?.cancel()
        timeoutTask = nil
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
