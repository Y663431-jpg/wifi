import Combine
import Foundation
import QuartzCore
import UIKit

/// Taptic Engine 触感反馈强度档位
enum HapticStrength: String, CaseIterable, Identifiable, Hashable {
    case off
    case subtle
    case crisp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:
            return "关闭"
        case .subtle:
            return "细腻"
        case .crisp:
            return "清脆"
        }
    }

    var summary: String {
        switch self {
        case .off:
            return "已关闭震动"
        case .subtle:
            return "轻柔细腻"
        case .crisp:
            return "清脆微动 · 推荐"
        }
    }

    var multiplier: Double {
        switch self {
        case .off:
            return 0.0
        case .subtle:
            return 0.7
        case .crisp:
            return 1.0
        }
    }
}

/// 基于 iPhone Taptic Engine 的低延迟单例触感调度器：
/// 复用系统反馈生成器实例并提前 prepare 预热，避免主线程卡顿与高频震动糊连。
@MainActor
final class HapticManager: ObservableObject {
    static let shared = HapticManager()

    private let defaultsKey = "WifiTouchMouse.hapticStrength"

    @Published var strength: HapticStrength {
        didSet {
            UserDefaults.standard.set(strength.rawValue, forKey: defaultsKey)
            if strength == .off {
                dragLockPulseTask?.cancel()
                dragLockPulseTask = nil
            } else {
                prepareAll()
            }
        }
    }

    // 复用反馈生成器实例，严禁每次交互新建对象
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    private let selectionGenerator = UISelectionFeedbackGenerator()
    private let notificationGenerator = UINotificationFeedbackGenerator()

    private var lastScrollDetentTime: CFTimeInterval = 0
    private let scrollDetentMinInterval: CFTimeInterval = 0.040
    private var dragLockPulseTask: Task<Void, Never>?

    private init() {
        if let savedRaw = UserDefaults.standard.string(forKey: defaultsKey),
           let saved = HapticStrength(rawValue: savedRaw) {
            self.strength = saved
        } else {
            self.strength = .crisp
        }
        prepareAll()
    }

    // MARK: - 马达预热

    func prepareAll() {
        guard strength != .off else { return }
        rigidImpact.prepare()
        mediumImpact.prepare()
        lightImpact.prepare()
        softImpact.prepare()
        selectionGenerator.prepare()
        notificationGenerator.prepare()
    }

    func prepareMouseButtons() {
        guard strength != .off else { return }
        rigidImpact.prepare()
        mediumImpact.prepare()
        lightImpact.prepare()
    }

    func prepareScroll() {
        guard strength != .off else { return }
        softImpact.prepare()
        selectionGenerator.prepare()
    }

    // MARK: - 鼠标左右键两段式微动与拖拽锁定

    func leftButtonDown() {
        guard let intensity = scaledIntensity(0.72) else { return }
        rigidImpact.impactOccurred(intensity: intensity)
        lightImpact.prepare()
    }

    func rightButtonDown() {
        guard let intensity = scaledIntensity(0.85) else { return }
        mediumImpact.impactOccurred(intensity: intensity)
        lightImpact.prepare()
    }

    func mouseButtonUp() {
        guard let intensity = scaledIntensity(0.35) else { return }
        lightImpact.impactOccurred(intensity: intensity)
        rigidImpact.prepare()
    }

    func dragLockEngaged() {
        dragLockPulseTask?.cancel()
        guard let first = scaledIntensity(0.68),
              let second = scaledIntensity(0.76) else {
            return
        }
        rigidImpact.impactOccurred(intensity: first)
        rigidImpact.prepare()

        dragLockPulseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 55_000_000)
            guard let self, !Task.isCancelled, self.strength != .off else { return }
            self.rigidImpact.impactOccurred(intensity: second)
            self.rigidImpact.prepare()
        }
    }

    func dragLockReleased() {
        dragLockPulseTask?.cancel()
        dragLockPulseTask = nil
        guard let intensity = scaledIntensity(0.40) else { return }
        lightImpact.impactOccurred(intensity: intensity)
        rigidImpact.prepare()
    }

    // MARK: - 触控板轻点与机械棘轮滚动

    func tapLeftClick() {
        guard let intensity = scaledIntensity(0.58) else { return }
        rigidImpact.impactOccurred(intensity: intensity)
        rigidImpact.prepare()
    }

    func tapRightClick() {
        guard let intensity = scaledIntensity(0.75) else { return }
        mediumImpact.impactOccurred(intensity: intensity)
        mediumImpact.prepare()
    }

    func scrollDetent() {
        guard let intensity = scaledIntensity(0.45) else { return }
        let now = CACurrentMediaTime()
        guard (now - lastScrollDetentTime) >= scrollDetentMinInterval else { return }
        lastScrollDetentTime = now
        softImpact.impactOccurred(intensity: intensity)
        softImpact.prepare()
    }

    // MARK: - 放大镜、快捷按钮与模式选择

    func magnifierOpened() {
        guard let intensity = scaledIntensity(0.78) else { return }
        rigidImpact.impactOccurred(intensity: intensity)
        selectionGenerator.prepare()
    }

    func magnifierClosed() {
        guard let intensity = scaledIntensity(0.50) else { return }
        softImpact.impactOccurred(intensity: intensity)
        softImpact.prepare()
    }

    func magnifierStep() {
        selection()
    }

    func selection() {
        guard strength != .off else { return }
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    func actionTap() {
        guard let intensity = scaledIntensity(0.55) else { return }
        lightImpact.impactOccurred(intensity: intensity)
        lightImpact.prepare()
    }

    // MARK: - 连接状态系统通知震动

    func notifyConnected() {
        guard strength != .off else { return }
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }

    func notifyDisconnected() {
        guard strength != .off else { return }
        notificationGenerator.notificationOccurred(.warning)
        notificationGenerator.prepare()
    }

    func notifyFailed() {
        guard strength != .off else { return }
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }

    /// 设置页切换档位时即时试震预览当前强度手感
    func previewCurrentStrength() {
        guard let intensity = scaledIntensity(0.72) else { return }
        rigidImpact.impactOccurred(intensity: intensity)
        rigidImpact.prepare()
    }

    private func scaledIntensity(_ base: Double) -> CGFloat? {
        guard strength != .off else { return nil }
        let value = min(max(base * strength.multiplier, 0.15), 1.0)
        return CGFloat(value)
    }
}
