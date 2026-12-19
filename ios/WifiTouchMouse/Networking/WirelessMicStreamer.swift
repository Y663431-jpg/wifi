import AVFoundation
import Combine
import Foundation
import Network

/// Shared wire format for iPhone -> Windows UDP 50003 wireless microphone streaming.
/// Matches `server/mic_receiver.py`: 48000 Hz, Mono, Int16 little-endian PCM, 10 ms (480 samples = 960 bytes),
/// prefixed with 4-byte ASCII magic "WMIC" + 4-byte little-endian UInt32 sequence number (968 bytes total).
enum WirelessMicPacket {
    static let defaultPort: UInt16 = 50003
    static let magic = Data([0x57, 0x4D, 0x49, 0x43]) // "WMIC"
    static let sampleRate: Double = 48_000
    static let channels: AVAudioChannelCount = 1
    static let frameSamples: Int = 480
    static let frameBytes: Int = 960
    static let headerBytes: Int = 8
    static let packetBytes: Int = headerBytes + frameBytes

    static func encode(sequence: UInt32, pcmFrame: Data) -> Data? {
        guard pcmFrame.count == frameBytes else { return nil }
        var packet = Data(capacity: packetBytes)
        packet.append(magic)
        var leSeq = sequence.littleEndian
        withUnsafeBytes(of: &leSeq) { packet.append(contentsOf: $0) }
        packet.append(pcmFrame)
        return packet
    }
}

struct MicServerReply: Equatable {
    let ok: Bool
    let available: Bool
    let active: Bool
    let port: UInt16
    let device: String
    let reason: String
    let message: String
}

/// Real-time audio capture, resampling (48 kHz / Mono / Int16), 10 ms framing, and UDP 50003 streaming.
final class WirelessMicAudioEngine {
    private let stateLock = NSLock()
    private let sendQueue = DispatchQueue(label: "com.wifitouchmouse.mic.udp", qos: .userInteractive)

    private var engine: AVAudioEngine?
    private var udpConnection: NWConnection?
    private var accumulator = Data(capacity: WirelessMicPacket.frameBytes * 4)
    private var sequence: UInt32 = 0
    private var running = false
    private var hostIP: String = ""
    private var port: UInt16 = WirelessMicPacket.defaultPort
    private var onError: (@Sendable (String) -> Void)?
    private var observers: [NSObjectProtocol] = []

    deinit {
        stop()
    }

    func start(
        hostIP: String,
        port: UInt16,
        onError: @escaping @Sendable (String) -> Void
    ) throws {
        stop()

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(
                domain: "WirelessMicAudioEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "音频端口无效"]
            )
        }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
        )
        try session.setPreferredSampleRate(WirelessMicPacket.sampleRate)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)

        let udpParams = NWParameters.udp
        udpParams.serviceClass = .interactiveVoice
        let connection = NWConnection(host: NWEndpoint.Host(hostIP), port: nwPort, using: udpParams)
        connection.start(queue: sendQueue)

        stateLock.lock()
        self.hostIP = hostIP
        self.port = port
        self.onError = onError
        self.udpConnection = connection
        self.accumulator.removeAll(keepingCapacity: true)
        self.sequence = 0
        self.running = true
        stateLock.unlock()

        do {
            try startCaptureGraph()
            installAudioSessionObservers()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        removeAudioSessionObservers()

        stateLock.lock()
        let currentEngine = engine
        let currentConn = udpConnection
        engine = nil
        udpConnection = nil
        running = false
        onError = nil
        accumulator.removeAll(keepingCapacity: false)
        sequence = 0
        stateLock.unlock()

        if let currentEngine {
            currentEngine.inputNode.removeTap(onBus: 0)
            currentEngine.stop()
            currentEngine.reset()
        }
        currentConn?.cancel()

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startCaptureGraph() throws {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: WirelessMicPacket.sampleRate,
            channels: WirelessMicPacket.channels,
            interleaved: true
        ) else {
            throw NSError(
                domain: "WirelessMicAudioEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法初始化 48kHz PCM 音频格式"]
            )
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(
                domain: "WirelessMicAudioEngine",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "无法获取 iPhone 麦克风输入格式"]
            )
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(
                domain: "WirelessMicAudioEngine",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "无法创建音频重采样转换器"]
            )
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, inputFormat: inputFormat, targetFormat: targetFormat, converter: converter)
        }

        newEngine.prepare()
        try newEngine.start()

        stateLock.lock()
        self.engine = newEngine
        stateLock.unlock()
    }

    private func processInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter
    ) {
        guard buffer.frameLength > 0 else { return }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return
        }

        var provided = false
        var convError: NSError?
        let status = converter.convert(to: converted, error: &convError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard convError == nil,
              status == .haveData || status == .inputRanDry,
              converted.frameLength > 0,
              let channelPtr = converted.int16ChannelData?[0] else {
            return
        }

        let byteCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
        let pcmChunk = Data(bytes: channelPtr, count: byteCount)

        var packetsToSend: [Data] = []
        var activeConn: NWConnection?

        stateLock.lock()
        if running, let conn = udpConnection {
            activeConn = conn
            accumulator.append(pcmChunk)
            while accumulator.count >= WirelessMicPacket.frameBytes {
                let frame = accumulator.prefix(WirelessMicPacket.frameBytes)
                accumulator.removeFirst(WirelessMicPacket.frameBytes)
                if let packet = WirelessMicPacket.encode(sequence: sequence, pcmFrame: Data(frame)) {
                    packetsToSend.append(packet)
                    sequence &+= 1
                }
            }
            // Prevent unbounded growth if the callback ever stalled.
            if accumulator.count > WirelessMicPacket.frameBytes * 8 {
                accumulator.removeAll(keepingCapacity: true)
            }
        }
        stateLock.unlock()

        guard let conn = activeConn, !packetsToSend.isEmpty else { return }
        for packet in packetsToSend {
            conn.send(content: packet, completion: .contentProcessed { _ in })
        }
    }

    private func installAudioSessionObservers() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleInterruption(note)
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleRouteChange(note)
        }
        stateLock.lock()
        observers = [interruption, routeChange]
        stateLock.unlock()
    }

    private func removeAudioSessionObservers() {
        stateLock.lock()
        let current = observers
        observers.removeAll()
        stateLock.unlock()
        let center = NotificationCenter.default
        for token in current {
            center.removeObserver(token)
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        switch type {
        case .began:
            stateLock.lock()
            let currentEngine = engine
            stateLock.unlock()
            currentEngine?.pause()
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            stateLock.lock()
            let stillRunning = running
            let errorHandler = onError
            stateLock.unlock()
            guard stillRunning else { return }
            if options.contains(.shouldResume) {
                rebuildCaptureGraphAfterRouteOrInterruption(errorHandler: errorHandler)
            } else {
                errorHandler?("麦克风已被系统音频中断，已自动关闭")
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
            return
        }
        guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override else {
            return
        }
        stateLock.lock()
        let stillRunning = running
        let errorHandler = onError
        stateLock.unlock()
        guard stillRunning else { return }
        rebuildCaptureGraphAfterRouteOrInterruption(errorHandler: errorHandler)
    }

    private func rebuildCaptureGraphAfterRouteOrInterruption(errorHandler: (@Sendable (String) -> Void)?) {
        stateLock.lock()
        let oldEngine = engine
        engine = nil
        accumulator.removeAll(keepingCapacity: true)
        stateLock.unlock()

        if let oldEngine {
            oldEngine.inputNode.removeTap(onBus: 0)
            oldEngine.stop()
            oldEngine.reset()
        }

        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startCaptureGraph()
        } catch {
            errorHandler?("音频设备切换后重启失败，请重新开启麦克风")
        }
    }
}

@MainActor
final class WirelessMicController: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isBusy = false
    @Published private(set) var notice: String?

    private let audioEngine = WirelessMicAudioEngine()
    private var hideNoticeTask: Task<Void, Never>?

    func toggle(client: MouseNetworkClient, wifi: Bool) {
        guard !isBusy else { return }
        if isActive {
            stop(client: client, noticeMessage: "无线麦克风已关闭")
        } else {
            start(client: client, wifi: wifi)
        }
    }

    private func start(client: MouseNetworkClient, wifi: Bool) {
        guard wifi else {
            HapticManager.shared.notifyFailed()
            show("无线麦克风需要 Wi-Fi 连接")
            return
        }
        guard client.connectionState.isConnected else {
            HapticManager.shared.notifyFailed()
            show("请先连接 Windows 电脑")
            return
        }
        guard client.supportsWirelessMic else {
            HapticManager.shared.notifyFailed()
            show("请更新电脑接收端（1.9.0 以上）以使用无线麦克风")
            return
        }

        isBusy = true
        Task {
            defer { isBusy = false }

            let granted = await requestRecordPermission()
            guard granted else {
                HapticManager.shared.notifyFailed()
                show("请在「系统设置 → 无线触控板」中开启麦克风权限")
                return
            }

            guard client.connectionState.isConnected else {
                show("电脑连接已断开")
                return
            }

            guard let reply = await client.requestMicStart() else {
                HapticManager.shared.notifyFailed()
                show("电脑未响应麦克风请求，请重试")
                return
            }

            guard reply.ok else {
                HapticManager.shared.notifyFailed()
                if reply.reason == "no_cable" {
                    show("电脑未检测到 CABLE Input 虚拟声卡，请先安装 VB-CABLE")
                } else if !reply.message.isEmpty {
                    show(reply.message)
                } else {
                    show("电脑无法启动虚拟声卡，请检查音频设置")
                }
                return
            }

            let targetIP = client.connectedHostIP
            let targetPort = reply.port > 0 ? reply.port : client.micPort
            guard !targetIP.isEmpty else {
                client.requestMicStop()
                show("未找到电脑 IP 地址")
                return
            }

            do {
                try audioEngine.start(hostIP: targetIP, port: targetPort) { [weak self, weak client] reason in
                    Task { @MainActor [weak self, weak client] in
                        self?.handleEngineError(reason, client: client)
                    }
                }
                isActive = true
                HapticManager.shared.dragLockEngaged()
                show("无线麦克风已开启 · 锁屏可保持收音")
            } catch {
                client.requestMicStop()
                HapticManager.shared.notifyFailed()
                show("麦克风启动失败：\(error.localizedDescription)")
            }
        }
    }

    func stop(client: MouseNetworkClient?, noticeMessage: String? = nil) {
        let wasActive = isActive
        audioEngine.stop()
        isActive = false
        if let client, client.connectionState.isConnected {
            client.requestMicStop()
        }
        if wasActive {
            HapticManager.shared.dragLockReleased()
        }
        if let noticeMessage {
            show(noticeMessage)
        }
    }

    func stopForDisconnect(showNotice: Bool = true) {
        let wasActive = isActive
        audioEngine.stop()
        isActive = false
        if wasActive && showNotice {
            show("连接已断开，无线麦克风已关闭")
        }
    }

    private func handleEngineError(_ reason: String, client: MouseNetworkClient?) {
        guard isActive else { return }
        audioEngine.stop()
        isActive = false
        if let client, client.connectionState.isConnected {
            client.requestMicStop()
        }
        HapticManager.shared.notifyFailed()
        show(reason)
    }

    private func requestRecordPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { allowed in
                    continuation.resume(returning: allowed)
                }
            }
        @unknown default:
            return false
        }
    }

    private func show(_ message: String) {
        notice = message
        hideNoticeTask?.cancel()
        hideNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3.0)) } catch { return }
            self?.notice = nil
        }
    }
}
