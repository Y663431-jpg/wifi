import Combine
import Foundation
import UIKit

/// 主界面与设置页共用的 Wake-on-LAN 状态控制器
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

    private var wakeTask: Task<Void, Never>?
    private var resetPhaseTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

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
        showNotice("已恢复默认唤醒参数（\(WakeOnLanConfig.defaultIP):\(WakeOnLanConfig.defaultPort)）")
    }

    /// 电脑上线连上后清理唤醒过程态，确保下次关机重新展示按钮时回到初始待机状态
    func handleHostConnected() {
        resetPhaseTask?.cancel()
        resetPhaseTask = nil
        if phase != .idle {
            phase = .idle
        }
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
        announceForVoiceOver("正在向 \(config.ip) 发送唤醒信号")

        wakeTask = Task { [weak self] in
            do {
                let result = try await WakeOnLanSender.sendMagicPacket(config: config)
                guard let self, !Task.isCancelled else { return }
                let message = "已广播唤醒信号至 \(result.ip):\(result.port)"
                self.phase = .succeeded(message)
                HapticManager.shared.notifyConnected()
                self.showNotice(message, duration: 3.5)
                self.announceForVoiceOver("已发送唤醒信号，电脑正在启动")
                self.scheduleResetPhase(after: 3.5)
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
    }

    private func scheduleResetPhase(after seconds: Double) {
        resetPhaseTask?.cancel()
        resetPhaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.phase = .idle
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
