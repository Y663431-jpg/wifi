import CoreBluetooth
import Foundation
import UIKit

@MainActor
final class BluetoothMouseClient: ObservableObject {
    static let serviceUUID = CBUUID(string: "7F3A0001-9B4C-4E1A-A8F0-5C6D7E8F9A01")
    static let moveCharUUID = CBUUID(string: "7F3A0002-9B4C-4E1A-A8F0-5C6D7E8F9A01")
    static let cmdCharUUID = CBUUID(string: "7F3A0003-9B4C-4E1A-A8F0-5C6D7E8F9A01")
    static let infoCharUUID = CBUUID(string: "7F3A0004-9B4C-4E1A-A8F0-5C6D7E8F9A01")

    private static let lastPeripheralIDKey = "WifiTouchMouse.lastBLEPeripheralID"
    private static let lastPeripheralNameKey = "WifiTouchMouse.lastBLEPeripheralName"
    private static let textPacket: UInt8 = 0x80
    private static let zoomStatusPacket: UInt8 = 0x81

    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var discoveredHosts: [DiscoveredBluetoothHost] = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var bluetoothStatusHint: String = "点击扫描附近的蓝牙电脑"
    @Published private(set) var connectedPeripheralID: UUID?
    @Published private(set) var connectedHostName: String = ""
    @Published private(set) var isDragLocked: Bool = false
    @Published private(set) var isLeftButtonHeld: Bool = false
    @Published private(set) var isRightButtonHeld: Bool = false
    @Published private(set) var supportsKeyboardCommands = false
    @Published private(set) var supportsTextEnter = false
    @Published private(set) var isMagnifierActive = false

    private var centralManager: CBCentralManager?
    private var delegateProxy: DelegateProxy?
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var moveCharacteristic: CBCharacteristic?
    private var cmdCharacteristic: CBCharacteristic?
    private var infoCharacteristic: CBCharacteristic?
    private var receiverSupportsKeyboard = false
    private let textSubmission = RemoteTextSubmission()

    private var userInitiatedDisconnect = false
    private var pendingAutoScan = false
    private var pendingAutoReconnect = false
    private var scanTimeoutTask: Task<Void, Never>?

    // 高频 BLE WriteWithoutResponse 增量合并队列，防止丢位移或积压滞后
    private var pendingMoveDX: Int = 0
    private var pendingMoveDY: Int = 0
    private var pendingScrollDY: Int = 0

    var lastSavedPeripheralID: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: Self.lastPeripheralIDKey) else { return nil }
        return UUID(uuidString: raw)
    }

    var lastSavedHostName: String {
        UserDefaults.standard.string(forKey: Self.lastPeripheralNameKey) ?? ""
    }

    func activateAndScan(autoReconnect: Bool = true) {
        ensureCentralManager()
        pendingAutoScan = true
        pendingAutoReconnect = autoReconnect && !userInitiatedDisconnect

        guard let central = centralManager else { return }
        if central.state == .poweredOn {
            if pendingAutoReconnect {
                attemptReconnectSavedPeripheral()
            }
            startScan()
        } else {
            updateStateHint(for: central.state)
        }
    }

    func startScan() {
        ensureCentralManager()
        guard let central = centralManager else { return }
        guard central.state == .poweredOn else {
            pendingAutoScan = true
            updateStateHint(for: central.state)
            return
        }

        pendingAutoScan = false
        scanTimeoutTask?.cancel()
        isScanning = true
        bluetoothStatusHint = "正在搜索开启蓝牙广播的电脑..."

        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scanTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.stopScan()
            }
        }
    }

    func stopScan() {
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
        if let central = centralManager, central.state == .poweredOn {
            central.stopScan()
        }
        isScanning = false
        if discoveredHosts.isEmpty && !connectionState.isConnected {
            bluetoothStatusHint = "未搜到蓝牙电脑 · 请确认电脑已打开新版接收端且蓝牙已开启"
        }
    }

    func connect(to host: DiscoveredBluetoothHost) {
        ensureCentralManager()
        guard let central = centralManager, central.state == .poweredOn else {
            connectionState = .failed("请先打开手机蓝牙")
            return
        }
        guard let peripheral = peripheralsByID[host.id] ?? central.retrievePeripherals(withIdentifiers: [host.id]).first else {
            connectionState = .failed("未找到该蓝牙设备，请重新扫描")
            return
        }
        connect(peripheral: peripheral, preferredName: host.name)
    }

    func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            userInitiatedDisconnect = true
        }
        stopScan()
        releaseHeldButtonsIfNeeded()
        sendBLECommand("bye", withResponse: false)

        if let central = centralManager, let peripheral = activePeripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        clearActiveConnectionState()
        connectionState = .disconnected
    }

    func reconnectIfNeeded() {
        guard !userInitiatedDisconnect else { return }
        switch connectionState {
        case .connected, .connecting:
            return
        case .disconnected, .failed:
            activateAndScan(autoReconnect: true)
        }
    }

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
            sendBLECommand("left_up", withResponse: false)
            sendBLECommand("release_all", withResponse: false)
        }
    }

    // MARK: - 高频移动与滚轮（5 字节二进制 WriteWithoutResponse + 队列合并）

    func sendMove(dx: Int, dy: Int) {
        guard (dx != 0 || dy != 0), connectionState.isConnected else { return }
        pendingMoveDX += dx
        pendingMoveDY += dy
        flushPendingMotionIfReady()
    }

    func sendScroll(dy: Int) {
        guard dy != 0, connectionState.isConnected else { return }
        pendingScrollDY += dy
        flushPendingMotionIfReady()
    }

    private func flushPendingMotionIfReady() {
        guard let peripheral = activePeripheral,
              let moveChar = moveCharacteristic,
              peripheral.state == .connected else {
            return
        }

        if pendingMoveDX != 0 || pendingMoveDY != 0 {
            guard peripheral.canSendWriteWithoutResponse else { return }
            let sendX = clampInt16(pendingMoveDX)
            let sendY = clampInt16(pendingMoveDY)
            pendingMoveDX -= Int(sendX)
            pendingMoveDY -= Int(sendY)
            let packet = makeBinaryPacket(opcode: 1, v1: sendX, v2: sendY)
            peripheral.writeValue(packet, for: moveChar, type: .withoutResponse)
        }

        if pendingScrollDY != 0 {
            guard peripheral.canSendWriteWithoutResponse else { return }
            let sendDY = clampInt16(pendingScrollDY)
            pendingScrollDY -= Int(sendDY)
            let packet = makeBinaryPacket(opcode: 2, v1: sendDY, v2: 0)
            peripheral.writeValue(packet, for: moveChar, type: .withoutResponse)
        }
    }

    private func clampInt16(_ value: Int) -> Int16 {
        if value > Int(Int16.max) { return Int16.max }
        if value < Int(Int16.min) { return Int16.min }
        return Int16(value)
    }

    private func makeBinaryPacket(opcode: UInt8, v1: Int16, v2: Int16) -> Data {
        var data = Data(capacity: 5)
        data.append(opcode)
        var le1 = v1.littleEndian
        var le2 = v2.littleEndian
        withUnsafeBytes(of: &le1) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &le2) { data.append(contentsOf: $0) }
        return data
    }

    // MARK: - 可靠点击、拖拽与快捷键通道

    func sendLeftClick() {
        if isDragLocked {
            isDragLocked = false
            sendBLECommand("left_up")
            return
        }
        sendBLECommand("left_click")
    }

    func sendLeftDoubleClick() {
        if isDragLocked {
            isDragLocked = false
            sendBLECommand("left_up")
        }
        sendBLECommand("left_double_click")
    }

    func sendLeftDown() {
        if isDragLocked {
            isDragLocked = false
        }
        isLeftButtonHeld = true
        sendBLECommand("left_down")
    }

    func sendLeftUp() {
        guard isLeftButtonHeld else { return }
        isLeftButtonHeld = false
        if !isDragLocked {
            sendBLECommand("left_up")
        }
    }

    func sendRightClick() {
        sendBLECommand("right_click")
    }

    func sendRightDown() {
        isRightButtonHeld = true
        sendBLECommand("right_down")
    }

    func sendRightUp() {
        guard isRightButtonHeld else { return }
        isRightButtonHeld = false
        sendBLECommand("right_up")
    }

    func sendMiddleClick() {
        sendBLECommand("middle_click")
    }

    func sendCopy() {
        guard connectionState.isConnected else { return }
        sendBLECommand("copy")
    }

    func sendPaste() {
        guard connectionState.isConnected else { return }
        sendBLECommand("paste")
    }

    func sendUndo() {
        guard connectionState.isConnected, supportsKeyboardCommands else { return }
        sendBLECommand("undo")
    }

    func sendText(_ text: String, pressEnter: Bool) async -> RemoteTextResult {
        let bytes = Array(text.utf8)
        guard connectionState.isConnected, supportsKeyboardCommands,
              !pressEnter || supportsTextEnter,
              !bytes.isEmpty, bytes.count <= RemoteTextSubmission.maximumBytes,
              let peripheral = activePeripheral, peripheral.state == .connected,
              let command = cmdCharacteristic, command.properties.contains(.write)
        else { return .rejected }

        // 标记、四字节请求 ID、两字节序号和结束标记，共八字节。
        // 以单个 ATT 写入包的上限分段，仍使用带确认的写入。
        let writeLimit = min(
            peripheral.maximumWriteValueLength(for: .withResponse),
            peripheral.maximumWriteValueLength(for: .withoutResponse),
            512
        )
        let payloadSize = writeLimit - 8
        guard payloadSize > 0 else { return .rejected }

        return await textSubmission.send(timeout: 40_000_000_000) { id in
            let idBytes = withUnsafeBytes(of: id.bigEndian) { Array($0) }
            for (index, start) in stride(from: 0, to: bytes.count, by: payloadSize).enumerated() {
                let end = min(start + payloadSize, bytes.count)
                let sequence = withUnsafeBytes(of: UInt16(index).bigEndian) { Array($0) }
                var packet = Data([Self.textPacket])
                packet.append(contentsOf: idBytes)
                packet.append(contentsOf: sequence)
                let finalFlags: UInt8 = pressEnter ? 3 : 1
                packet.append(end == bytes.count ? finalFlags : 0)
                packet.append(contentsOf: bytes[start..<end])
                peripheral.writeValue(packet, for: command, type: .withResponse)
            }
        }
    }

    func refreshMagnifierStatus() {
        guard connectionState.isConnected, let peripheral = activePeripheral,
              let info = infoCharacteristic, info.properties.contains(.read) else { return }
        peripheral.readValue(for: info)
    }

    func sendBackspace() {
        guard connectionState.isConnected else { return }
        sendBLECommand("backspace")
    }

    func sendOpenStartMenu() {
        guard connectionState.isConnected else { return }
        sendBLECommand("open_start_menu")
    }

    func sendCloseActiveWindow() {
        guard connectionState.isConnected else { return }
        sendBLECommand("close_active_window")
    }

    func sendZoomIn() {
        guard connectionState.isConnected else { return }
        sendBLECommand("zoom_in")
    }

    func sendZoomOut() {
        guard connectionState.isConnected else { return }
        sendBLECommand("zoom_out")
    }

    func sendZoomClose() {
        guard connectionState.isConnected else { return }
        sendBLECommand("zoom_close")
    }

    func toggleDragLock() {
        if isDragLocked {
            isDragLocked = false
            isLeftButtonHeld = false
            sendBLECommand("left_up")
        } else {
            isDragLocked = true
            sendBLECommand("left_down")
        }
    }

    private func sendBLECommand(_ cmd: String, extra: [String: String] = [:], withResponse: Bool = true) {
        guard let peripheral = activePeripheral,
              let cmdChar = cmdCharacteristic,
              peripheral.state == .connected else {
            return
        }
        var dict: [String: String] = ["cmd": cmd]
        for (k, v) in extra {
            dict[k] = v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let writeType: CBCharacteristicWriteType = (withResponse && cmdChar.properties.contains(.write))
            ? .withResponse
            : .withoutResponse
        peripheral.writeValue(data, for: cmdChar, type: writeType)
    }

    // MARK: - CoreBluetooth 内部连接与状态流转

    private func ensureCentralManager() {
        guard centralManager == nil else { return }
        let proxy = DelegateProxy(owner: self)
        delegateProxy = proxy
        centralManager = CBCentralManager(delegate: proxy, queue: nil)
    }

    private func attemptReconnectSavedPeripheral() {
        guard let central = centralManager,
              central.state == .poweredOn,
              let savedID = lastSavedPeripheralID,
              !connectionState.isConnected else {
            return
        }
        let retrieved = central.retrievePeripherals(withIdentifiers: [savedID])
        if let peripheral = retrieved.first {
            peripheralsByID[savedID] = peripheral
            let name = lastSavedHostName.isEmpty ? (peripheral.name ?? "Windows PC") : lastSavedHostName
            connect(peripheral: peripheral, preferredName: name)
        }
    }

    private func connect(peripheral: CBPeripheral, preferredName: String) {
        guard let central = centralManager else { return }
        stopScan()
        userInitiatedDisconnect = false

        if let existing = activePeripheral, existing.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(existing)
        }
        clearActiveConnectionState()

        activePeripheral = peripheral
        peripheral.delegate = delegateProxy
        let name = preferredName.isEmpty ? (peripheral.name ?? "Windows PC") : preferredName
        connectedHostName = name
        connectedPeripheralID = peripheral.identifier
        connectionState = .connecting(host: name)

        central.connect(peripheral, options: nil)
    }

    private func clearActiveConnectionState() {
        supportsKeyboardCommands = false
        supportsTextEnter = false
        receiverSupportsKeyboard = false
        isMagnifierActive = false
        textSubmission.connectionLost()
        moveCharacteristic = nil
        cmdCharacteristic = nil
        infoCharacteristic = nil
        activePeripheral = nil
        connectedPeripheralID = nil
        isDragLocked = false
        isLeftButtonHeld = false
        isRightButtonHeld = false
        pendingMoveDX = 0
        pendingMoveDY = 0
        pendingScrollDY = 0
    }

    private func updateStateHint(for state: CBManagerState) {
        switch state {
        case .poweredOn:
            bluetoothStatusHint = discoveredHosts.isEmpty ? "蓝牙已就绪 · 点击扫描电脑" : ""
        case .poweredOff:
            isScanning = false
            clearActiveConnectionState()
            connectionState = .failed("手机蓝牙未开启")
            bluetoothStatusHint = "请在控制中心或设置中打开蓝牙"
        case .unauthorized:
            isScanning = false
            connectionState = .failed("未授予蓝牙权限")
            bluetoothStatusHint = "请在系统设置中允许「无线触控板」使用蓝牙"
        case .unsupported:
            isScanning = false
            connectionState = .failed("当前设备不支持 BLE 蓝牙")
            bluetoothStatusHint = "当前设备不支持低功耗蓝牙"
        default:
            bluetoothStatusHint = "正在初始化手机蓝牙..."
        }
    }

    fileprivate func handleCentralStateUpdate(_ state: CBManagerState) {
        updateStateHint(for: state)
        if state == .poweredOn {
            if pendingAutoReconnect {
                pendingAutoReconnect = false
                attemptReconnectSavedPeripheral()
            }
            if pendingAutoScan {
                startScan()
            }
        }
    }

    fileprivate func handleDiscovered(peripheral: CBPeripheral, advertisedName: String?, rssi: Int) {
        peripheralsByID[peripheral.identifier] = peripheral
        let rawName = (advertisedName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Windows PC"

        let item = DiscoveredBluetoothHost(id: peripheral.identifier, name: rawName, rssi: rssi)
        if let idx = discoveredHosts.firstIndex(where: { $0.id == item.id }) {
            discoveredHosts[idx] = item
        } else {
            discoveredHosts.append(item)
        }
        discoveredHosts.sort { $0.rssi > $1.rssi }

        if !userInitiatedDisconnect,
           !connectionState.isConnected,
           let savedID = lastSavedPeripheralID,
           savedID == peripheral.identifier {
            connect(peripheral: peripheral, preferredName: rawName)
        }
    }

    fileprivate func handleDidConnect(peripheral: CBPeripheral) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        peripheral.delegate = delegateProxy
        peripheral.discoverServices([Self.serviceUUID])
    }

    fileprivate func handleDidFailToConnect(peripheral: CBPeripheral, error: Error?) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        clearActiveConnectionState()
        connectionState = .failed("蓝牙连接失败：\(error?.localizedDescription ?? "请重试")")
    }

    fileprivate func handleDidDisconnect(peripheral: CBPeripheral, error: Error?) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        clearActiveConnectionState()
        if userInitiatedDisconnect {
            connectionState = .disconnected
        } else if let error {
            connectionState = .failed("蓝牙已断开：\(error.localizedDescription)")
        } else {
            connectionState = .disconnected
        }
    }

    fileprivate func handleDiscoveredServices(for peripheral: CBPeripheral, error: Error?) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            connectionState = .failed("未找到触控板蓝牙服务")
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(
            [Self.moveCharUUID, Self.cmdCharUUID, Self.infoCharUUID],
            for: service
        )
    }

    fileprivate func handleDiscoveredCharacteristics(for peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        guard error == nil, let chars = service.characteristics else {
            connectionState = .failed("蓝牙通道初始化失败")
            return
        }

        for char in chars {
            switch char.uuid {
            case Self.moveCharUUID:
                moveCharacteristic = char
            case Self.cmdCharUUID:
                cmdCharacteristic = char
            case Self.infoCharUUID:
                infoCharacteristic = char
                if char.properties.contains(.read) {
                    peripheral.readValue(for: char)
                }
                if char.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: char)
                }
            default:
                break
            }
        }

        if moveCharacteristic != nil && cmdCharacteristic != nil {
            let hostLabel = connectedHostName.isEmpty ? (peripheral.name ?? "Windows PC") : connectedHostName
            connectedHostName = hostLabel
            connectedPeripheralID = peripheral.identifier
            connectionState = .connected(host: "蓝牙", displayName: hostLabel)

            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastPeripheralIDKey)
            UserDefaults.standard.set(hostLabel, forKey: Self.lastPeripheralNameKey)

            sendBLECommand("hello", extra: ["device": UIDevice.current.name])
            flushPendingMotionIfReady()
        }
    }

    fileprivate func handleNotificationState(for peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard activePeripheral?.identifier == peripheral.identifier,
              characteristic === infoCharacteristic else { return }
        updateKeyboardAvailability()
    }

    private func updateKeyboardAvailability() {
        supportsKeyboardCommands = receiverSupportsKeyboard &&
            infoCharacteristic?.isNotifying == true &&
            cmdCharacteristic?.properties.contains(.write) == true
    }

    fileprivate func handleUpdatedValue(for peripheral: CBPeripheral, characteristic: CBCharacteristic, data: Data) {
        guard activePeripheral?.identifier == peripheral.identifier, characteristic === infoCharacteristic else { return }
        if data.first == Self.textPacket, data.count == 6 {
            let id = data.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let result: RemoteTextResult
            switch data.last {
            case 1: result = .sent
            case 2: result = .textOnly
            default: result = .rejected
            }
            textSubmission.finish(id: id, result: result)
            return
        }
        if data.first == Self.zoomStatusPacket, data.count == 2 {
            isMagnifierActive = data.last == 1
            return
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        receiverSupportsKeyboard = obj["keyboard_input"] as? Bool == true
        supportsTextEnter = obj["text_enter"] as? Bool == true
        updateKeyboardAvailability()
        isMagnifierActive = obj["zoom_active"] as? Bool == true
        if let hostname = obj["hostname"] as? String, !hostname.isEmpty {
            connectedHostName = hostname
            UserDefaults.standard.set(hostname, forKey: Self.lastPeripheralNameKey)
            if case .connected = connectionState {
                connectionState = .connected(host: "蓝牙", displayName: hostname)
            }
        }
    }

    fileprivate func handleReadyToSendWithoutResponse(for peripheral: CBPeripheral) {
        guard activePeripheral?.identifier == peripheral.identifier else { return }
        flushPendingMotionIfReady()
    }

    // MARK: - CoreBluetooth Delegate 桥接

    private final class DelegateProxy: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
        weak var owner: BluetoothMouseClient?

        init(owner: BluetoothMouseClient) {
            self.owner = owner
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let state = central.state
            Task { @MainActor [weak owner] in
                owner?.handleCentralStateUpdate(state)
            }
        }

        func centralManager(
            _ central: CBCentralManager,
            didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any],
            rssi RSSI: NSNumber
        ) {
            let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let rssiVal = RSSI.intValue
            Task { @MainActor [weak owner] in
                owner?.handleDiscovered(peripheral: peripheral, advertisedName: advName, rssi: rssiVal)
            }
        }

        func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            Task { @MainActor [weak owner] in
                owner?.handleDidConnect(peripheral: peripheral)
            }
        }

        func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
            Task { @MainActor [weak owner] in
                owner?.handleDidFailToConnect(peripheral: peripheral, error: error)
            }
        }

        func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
            Task { @MainActor [weak owner] in
                owner?.handleDidDisconnect(peripheral: peripheral, error: error)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
            Task { @MainActor [weak owner] in
                owner?.handleDiscoveredServices(for: peripheral, error: error)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
            Task { @MainActor [weak owner] in
                owner?.handleDiscoveredCharacteristics(for: peripheral, service: service, error: error)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
            guard error == nil, let data = characteristic.value else { return }
            Task { @MainActor [weak owner] in
                owner?.handleUpdatedValue(for: peripheral, characteristic: characteristic, data: data)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
            Task { @MainActor [weak owner] in
                owner?.handleNotificationState(for: peripheral, characteristic: characteristic)
            }
        }

        func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
            Task { @MainActor [weak owner] in
                owner?.handleReadyToSendWithoutResponse(for: peripheral)
            }
        }
    }
}
