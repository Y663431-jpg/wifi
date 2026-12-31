import Combine
import Foundation
import UIKit

/// 主界面与设置页共用的 Wake-on-LAN 状态与电脑开机探测器
@MainActor
final class WakeOnLanController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case sending
        case succeeded(String)
        case failed(String)
    }

    @Published var ipInput: String {
        didSet { persistIfValid() }
    }

    @Published var macInput: String {
        didSet { persistIfValid() }
    }

    @Published var portInput: String {
        didSet { persistIfValid() }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: String?

    /// 检测到电脑已开机（无需等待无线触控板服务端连上，仅凭系统网络栈在线即可确认）
    @Published private(set) var isComputerAwake: Bool = false

    /// 首次开机状态探测是否已完成（避免电脑已开机时启动瞬间闪现唤醒按钮）
    @Published private(set) var hasCompletedInitialPowerCheck: Bool = false

    private var wakeTask: Task<Void, Never>?
    private var resetPhaseTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    private var isMonitoringActive: Bool = false
    private var isAppConnected: Bool = false
    private var currentProbeIP: String = WakeOnLanConfig.defaultHostIP
    private var rapidCheckUntil: Date?
    private var consecutiveOfflineCount: Int = 0
    private var expectingBootFromWake: Bool = false

    init() {
        let config = WakeOnLanConfig.load()
        self.ipInput = config.ip
        self.macInput = config.mac
        self.portInput = String(config.port)
        // 确保首次启动即将默认配置写入 UserDefaults，供 App Intents 与设置页一致读取
        config.save()
    }

    var isSending: Bool {
        phase == .sending
    }

    var validationError: String? {
        do {
            _ = try validatedConfig()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var displayTargetIP: String {
        let trimmed = ipInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? WakeOnLanConfig.defaultIP : trimmed
    }

    /// 只要无线触控板已连上，或探测到电脑系统已开机启动，即隐藏主界面唤醒按钮；
    /// 电脑关机离线后重新显示；首屏探测完成前先不闪现，除非用户已在操作唤醒。
    func shouldShowWakeButton(isAppConnected: Bool) -> Bool {
        if isAppConnected || isComputerAwake {
            return false
        }
        if hasCompletedInitialPowerCheck {
            return true
        }
        return phase != .idle
    }

    func reloadFromDefaults() {
        let config = WakeOnLanConfig.load()
        if ipInput != config.ip { ipInput = config.ip }
        if macInput != config.mac { macInput = config.mac }
        let portString = String(config.port)
        if portInput != portString { portInput = portString }
    }

    func resetToDefaults() {
        HapticManager.shared.selection()
        WakeOnLanConfig.resetToDefault()
        ipInput = WakeOnLanConfig.defaultIP
        macInput = WakeOnLanConfig.defaultMAC
        portInput = String(WakeOnLanConfig.defaultPort)
        showNotice("已恢复默认唤醒参数")
    }

    /// 电脑上线连上后清理唤醒过程态并标记电脑已启动
    func handleHostConnected() {
        resetPhaseTask?.cancel()
        resetPhaseTask = nil
        expectingBootFromWake = false
        rapidCheckUntil = nil
        consecutiveOfflineCount = 0
        hasCompletedInitialPowerCheck = true
        isComputerAwake = true
        if phase != .idle {
            phase = .idle
        }
    }

    /// 同步当前探测目标 IP 与连接状态；在前台时自动开启或按需触发即时开机检测
    func updatePowerMonitorContext(
        isForeground: Bool,
        isAppConnected: Bool,
        connectedIP: String,
        lastSavedIP: String,
        discoveredIP: String?
    ) {
        let wasConnected = self.isAppConnected
        self.isAppConnected = isAppConnected

        if let resolved = WakeOnLanPacket.resolveProbeHostIP(
            connectedIP: connectedIP,
            configuredIP: ipInput,
            lastSavedIP: lastSavedIP,
            discoveredIP: discoveredIP
        ) {
            currentProbeIP = resolved
        }

        if isAppConnected {
            handleHostConnected()
        }

        if !isForeground {
            stopPowerMonitoring()
            return
        }

        if isAppConnected {
            // 已连接状态下直接信赖心跳，暂停后台轮询节省电量
            stopPowerMonitoring()
            return
        }

        // 若刚刚从已连接状态断开（可能是电脑关机），立即触发快速复检
        let needsImmediateRestart = !isMonitoringActive || wasConnected
        if needsImmediateRestart {
            if wasConnected {
                // 刚断开时允许更快确认关机
                rapidCheckUntil = Date().addingTimeInterval(8)
            }
            startPowerMonitoring()
        }
    }

    func stopPowerMonitoring() {
        isMonitoringActive = false
        monitorTask?.cancel()
        monitorTask = nil
    }

    func wakeComputer() {
        guard !isSending else { return }

        HapticManager.shared.actionTap()
        resetPhaseTask?.cancel()
        wakeTask?.cancel()

        let config: WakeOnLanConfig
        do {
            config = try validatedConfig()
            config.save()
        } catch {
            let message = error.localizedDescription
            phase = .failed(message)
            HapticManager.shared.notifyFailed()
            showNotice(message, duration: 4.5)
            announceForVoiceOver("唤醒失败，\(message)")
            scheduleResetPhase(after: 4.5)
            return
        }

        phase = .sending
        announceForVoiceOver("正在发送唤醒信号")

        wakeTask = Task { [weak self] in
            do {
                _ = try await WakeOnLanSender.sendMagicPacket(config: config)
                guard let self, !Task.isCancelled else { return }
                let message = "已发送唤醒信号，正在等待电脑启动"
                self.phase = .succeeded(message)
                self.expectingBootFromWake = true
                self.rapidCheckUntil = Date().addingTimeInterval(60)
                HapticManager.shared.notifyConnected()
                self.showNotice(message, duration: 3.5)
                self.announceForVoiceOver("已发送唤醒信号，正在等待电脑启动")
                // 发包后立刻重启高频开机探测（每 1.5s 探测一次），电脑一启动就让按钮消失
                if !self.isAppConnected {
                    self.startPowerMonitoring()
                }
                self.scheduleResetPhase(after: 15.0)
            } catch {
                guard let self, !Task.isCancelled else { return }
                let message = error.localizedDescription
                self.phase = .failed(message)
                HapticManager.shared.notifyFailed()
                self.showNotice(message, duration: 5.0)
                self.announceForVoiceOver("唤醒失败，\(message)")
                self.scheduleResetPhase(after: 5.0)
            }
        }
    }

    private func startPowerMonitoring() {
        monitorTask?.cancel()
        isMonitoringActive = true

        monitorTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.isAppConnected {
                    self.isMonitoringActive = false
                    return
                }

                let probeIP = self.currentProbeIP
                let awake = await HostPowerProbe.isHostAwake(ip: probeIP, timeoutMilliseconds: 900)
                guard !Task.isCancelled else { return }
                if self.isAppConnected {
                    self.isMonitoringActive = false
                    return
                }

                self.applyPowerProbeResult(awake: awake)

                let interval = self.nextPollIntervalSeconds()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func applyPowerProbeResult(awake: Bool) {
        let wasAwake = isComputerAwake
        let isFirstCheck = !hasCompletedInitialPowerCheck
        hasCompletedInitialPowerCheck = true

        if awake {
            consecutiveOfflineCount = 0
            if !wasAwake {
                isComputerAwake = true
                if expectingBootFromWake {
                    expectingBootFromWake = false
                    rapidCheckUntil = nil
                    resetPhaseTask?.cancel()
                    resetPhaseTask = nil
                    phase = .idle
                    HapticManager.shared.notifyConnected()
                    showNotice("检测到电脑已启动", duration: 2.6)
                    announceForVoiceOver("检测到电脑已启动")
                } else if phase != .idle {
                    resetPhaseTask?.cancel()
                    resetPhaseTask = nil
                    phase = .idle
                }
            }
        } else {
            consecutiveOfflineCount += 1
            if isFirstCheck {
                isComputerAwake = false
            } else if wasAwake && consecutiveOfflineCount >= 2 {
                // 连续两次探测均无响应，确认电脑已关机或休眠，重新显示唤醒按钮
                isComputerAwake = false
            }
        }
    }

    private func nextPollIntervalSeconds() -> Double {
        if let until = rapidCheckUntil, Date() < until {
            return 1.5
        }
        rapidCheckUntil = nil
        if isComputerAwake {
            // 电脑在线但服务未连接时，若已有一次离线探测则快速复检一次确认是否关机
            return consecutiveOfflineCount == 1 ? 0.6 : 4.0
        }
        return 3.0
    }

    private func validatedConfig() throws -> WakeOnLanConfig {
        let validIP = try WakeOnLanPacket.validateTargetIP(ipInput)
        let macBytes = try WakeOnLanPacket.parseMAC(macInput)
        let formattedMAC = WakeOnLanPacket.formatMAC(macBytes)
        let validPort = try WakeOnLanPacket.validatePort(string: portInput)
        return WakeOnLanConfig(ip: validIP, mac: formattedMAC, port: validPort)
    }

    private func persistIfValid() {
        guard let config = try? validatedConfig() else { return }
        config.save()
        if WakeOnLanPacket.isUnicastHostIP(config.ip) {
            currentProbeIP = config.ip
        }
    }

    private func scheduleResetPhase(after seconds: Double) {
        resetPhaseTask?.cancel()
        resetPhaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.phase = .idle
            self.expectingBootFromWake = false
        }
    }

    private func showNotice(_ message: String, duration: Double = 3.2) {
        noticeTask?.cancel()
        notice = message
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            self.notice = nil
        }
    }

    private func announceForVoiceOver(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}
