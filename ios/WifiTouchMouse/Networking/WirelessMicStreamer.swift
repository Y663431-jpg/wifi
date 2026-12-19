import AudioToolbox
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
    static let channels: UInt32 = 1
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

/// Real-time 10 ms low-latency microphone capture using CoreAudio VoiceProcessingIO AudioUnit.
/// Delivers evenly paced 48 kHz / Mono / Int16 PCM frames (960 bytes) over UDP 50003 without the
/// ~100 ms batching latency imposed by AVAudioInputNode.installTap.
final class WirelessMicAudioEngine {
    private let sendQueue = DispatchQueue(label: "com.wifitouchmouse.mic.udp", qos: .userInteractive)
    private let renderScratchCapacityFrames: UInt32 = 8192
    private let renderScratch: UnsafeMutablePointer<Int16>

    private var audioUnit: AudioComponentInstance?
    private var udpConnection: NWConnection?
    private var accumulator = Data(capacity: WirelessMicPacket.frameBytes * 4)
    private var sequence: UInt32 = 0
    private var running = false
    private var onError: (@Sendable (String) -> Void)?
    private var observers: [NSObjectProtocol] = []

    init() {
        renderScratch = UnsafeMutablePointer<Int16>.allocate(capacity: Int(renderScratchCapacityFrames))
    }

    deinit {
        stop()
        renderScratch.deallocate()
    }

    func start(
        hostIP: String,
        port: UInt16,
        onError: @escaping @Sendable (String) -> Void
    ) throws {
        stop()

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw makeError(-1, "音频端口无效")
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

        sendQueue.sync {
            self.onError = onError
            self.udpConnection = connection
            self.accumulator.removeAll(keepingCapacity: true)
            self.sequence = 0
            self.running = true
        }

        do {
            try startAudioUnit()
            installAudioSessionObservers()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        removeAudioSessionObservers()
        teardownAudioUnit()

        var connectionToCancel: NWConnection?
        sendQueue.sync {
            connectionToCancel = self.udpConnection
            self.udpConnection = nil
            self.running = false
            self.onError = nil
            self.accumulator.removeAll(keepingCapacity: false)
            self.sequence = 0
        }
        connectionToCancel?.cancel()

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startAudioUnit() throws {
        teardownAudioUnit()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw makeError(-2, "无法初始化 iPhone 语音处理音频单元")
        }

        var unit: AudioComponentInstance?
        let newStatus = AudioComponentInstanceNew(component, &unit)
        guard newStatus == noErr, let createdUnit = unit else {
            throw makeError(Int(newStatus), "创建音频采集单元失败 (\(newStatus))")
        }

        do {
            var enableInput: UInt32 = 1
            try checkStatus(
                AudioUnitSetProperty(
                    createdUnit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    1,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                message: "启用麦克风输入失败"
            )

            var enableOutput: UInt32 = 0
            _ = AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &enableOutput,
                UInt32(MemoryLayout<UInt32>.size)
            )

            var maxFrames: UInt32 = 4096
            _ = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxFrames,
                UInt32(MemoryLayout<UInt32>.size)
            )

            var streamFormat = AudioStreamBasicDescription(
                mSampleRate: WirelessMicPacket.sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: WirelessMicPacket.channels,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            try checkStatus(
                AudioUnitSetProperty(
                    createdUnit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Output,
                    1,
                    &streamFormat,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                message: "设置 48kHz Int16 音频格式失败"
            )

            var callbackStruct = AURenderCallbackStruct(
                inputProc: wirelessMicAudioUnitInputCallback,
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            try checkStatus(
                AudioUnitSetProperty(
                    createdUnit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    0,
                    &callbackStruct,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                ),
                message: "注册音频采集回调失败"
            )

            audioUnit = createdUnit
            try checkStatus(AudioUnitInitialize(createdUnit), message: "初始化音频采集单元失败")
            try checkStatus(AudioOutputUnitStart(createdUnit), message: "启动麦克风采集失败")
        } catch {
            audioUnit = nil
            AudioOutputUnitStop(createdUnit)
            AudioUnitUninitialize(createdUnit)
            AudioComponentInstanceDispose(createdUnit)
            throw error
        }
    }

    private func teardownAudioUnit() {
        guard let unit = audioUnit else { return }
        audioUnit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    fileprivate func handleAudioUnitInput(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard let unit = audioUnit, inNumberFrames > 0, inNumberFrames <= renderScratchCapacityFrames else {
            return noErr
        }

        let byteCount = Int(inNumberFrames) * MemoryLayout<Int16>.size
        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: WirelessMicPacket.channels,
                mDataByteSize: UInt32(byteCount),
                mData: UnsafeMutableRawPointer(renderScratch)
            )
        )

        let status = AudioUnitRender(unit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &bufferList)
        guard status == noErr, let dataPtr = bufferList.mBuffers.mData else {
            return status
        }
        let actualBytes = Int(bufferList.mBuffers.mDataByteSize)
        guard actualBytes > 0 else { return noErr }

        // Copy out of the realtime audio thread immediately so networking never blocks CoreAudio.
        let pcmChunk = Data(bytes: dataPtr, count: actualBytes)
        sendQueue.async { [weak self] in
            self?.enqueueAndSendPCM(pcmChunk)
        }
        return noErr
    }

    private func enqueueAndSendPCM(_ pcmChunk: Data) {
        guard running, let conn = udpConnection else { return }
        accumulator.append(pcmChunk)
        while accumulator.count >= WirelessMicPacket.frameBytes {
            let frame = accumulator.prefix(WirelessMicPacket.frameBytes)
            accumulator.removeFirst(WirelessMicPacket.frameBytes)
            if let packet = WirelessMicPacket.encode(sequence: sequence, pcmFrame: Data(frame)) {
                conn.send(content: packet, completion: .contentProcessed { _ in })
                sequence &+= 1
            }
        }
        if accumulator.count > WirelessMicPacket.frameBytes * 8 {
            accumulator.removeAll(keepingCapacity: true)
        }
    }

    private func installAudioSessionObservers() {
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleRouteChange(note)
        }
        observers = [interruption, routeChange]
    }

    private func removeAudioSessionObservers() {
        let center = NotificationCenter.default
        for token in observers {
            center.removeObserver(token)
        }
        observers.removeAll()
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        switch type {
        case .began:
            if let unit = audioUnit {
                AudioOutputUnitStop(unit)
            }
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            var stillRunning = false
            var errorHandler: (@Sendable (String) -> Void)?
            sendQueue.sync {
                stillRunning = self.running
                errorHandler = self.onError
            }
            guard stillRunning else { return }
            if options.contains(.shouldResume) {
                rebuildAudioUnit(errorHandler: errorHandler)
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
        var stillRunning = false
        var errorHandler: (@Sendable (String) -> Void)?
        sendQueue.sync {
            stillRunning = self.running
            errorHandler = self.onError
        }
        guard stillRunning else { return }
        rebuildAudioUnit(errorHandler: errorHandler)
    }

    private func rebuildAudioUnit(errorHandler: (@Sendable (String) -> Void)?) {
        teardownAudioUnit()
        sendQueue.sync {
            self.accumulator.removeAll(keepingCapacity: true)
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setPreferredSampleRate(WirelessMicPacket.sampleRate)
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
            try startAudioUnit()
        } catch {
            errorHandler?("音频设备切换后重启失败，请重新开启麦克风")
        }
    }

    private func checkStatus(_ status: OSStatus, message: String) throws {
        guard status == noErr else {
            throw makeError(Int(status), "\(message) (\(status))")
        }
    }

    private func makeError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "WirelessMicAudioEngine", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func wirelessMicAudioUnitInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let engine = Unmanaged<WirelessMicAudioEngine>.fromOpaque(inRefCon).takeUnretainedValue()
    return engine.handleAudioUnitInput(
        ioActionFlags: ioActionFlags,
        inTimeStamp: inTimeStamp,
        inBusNumber: inBusNumber,
        inNumberFrames: inNumberFrames
    )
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
