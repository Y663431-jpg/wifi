import AppIntents
import Foundation

/// Siri 与「快捷指令」动作：无需打开 App，直接发送局域网 UDP 广播 Wake-on-LAN 魔术包唤醒电脑
struct WakeComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "唤醒电脑"
    static var description = IntentDescription(
        "通过局域网 UDP 广播发送 102 字节 Wake-on-LAN 魔术包，一键远程唤醒电脑。"
    )
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await WakeOnLanSender.sendMagicPacket()
            let message = "已向局域网 \(result.ip) 发送唤醒信号。"
            return .result(dialog: IntentDialog("\(message)"))
        } catch let error as WakeOnLanError {
            throw WakeComputerIntentError.failed(error.localizedDescription)
        } catch {
            throw WakeComputerIntentError.failed(error.localizedDescription)
        }
    }
}

private enum WakeComputerIntentError: Swift.Error, CustomLocalizedStringResourceConvertible {
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .failed(let message):
            return "\(message)"
        }
    }
}

/// 提供给 Siri 与「快捷指令」App 的默认短语（每条短语遵循 Apple AppIntents 规范包含应用名称）
struct WifiTouchMouseShortcuts: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .teal }

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: WakeComputerIntent(),
            phrases: [
                "用\(.applicationName)打开电脑",
                "用\(.applicationName)唤醒电脑",
                "\(.applicationName)打开电脑",
                "\(.applicationName)唤醒电脑",
                "打开电脑\(.applicationName)",
                "唤醒电脑\(.applicationName)"
            ],
            shortTitle: "唤醒电脑",
            systemImageName: "power"
        )
    }
}
