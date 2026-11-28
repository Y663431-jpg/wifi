# WifiTouchMouse — 局域网 Wi-Fi 无线触控板鼠标

通过同一局域网 Wi-Fi，将 iPhone 变成 Windows 电脑的低延迟无线触控板鼠标。项目零第三方依赖，包含 Windows 接收端与 iOS 原生 App。

## 项目结构

```text
WifiTouchMouse/
├── 启动无线鼠标.bat                   # 双击启动 Windows 接收端
├── server/
│   └── mouse_server.py               # 纯 Python 3 标准库接收端（ctypes SendInput + Tkinter 深色状态窗）
├── ios/
│   ├── project.yml                   # XcodeGen 工程配置
│   └── WifiTouchMouse/               # 纯原生 SwiftUI + UIKit + Network.framework（显示名：无线触控板）
│       ├── Info.plist                # 已配置 NSLocalNetworkUsageDescription
│       ├── WifiTouchMouseApp.swift
│       ├── Models/DiscoveredHost.swift
│       ├── Networking/LanDiscoveryService.swift
│       ├── Networking/MouseNetworkClient.swift
│       ├── Views/TrackpadUIView.swift
│       └── Views/ContentView.swift
└── .github/workflows/build-ipa.yml   # GitHub Actions 自动编译无签名 WifiTouchMouse.ipa
```

## 局域网通信协议

| 通道 | 协议与端口 | 用途 |
| :--- | :--- | :--- |
| 自动发现 | UDP `50002` | 手机广播 `DISCOVER_WIFI_MOUSE`，电脑回复 JSON（主机名、局域网 IP、端口） |
| 高频移动/滚轮 | UDP `50000` | 非阻塞实时传输相对位移 `{"t":"m","x":dx,"y":dy}` 与平滑滚轮 `{"t":"s","dy":delta}` |
| 可靠点击/拖拽 | TCP `50001` | 开启 `TCP_NODELAY` 按行传输 JSON 点击/按下/抬起命令，断连自动释放按键防卡键 |

## 快速开始

### 1. Windows 电脑接收端
1. 确保本机已安装 Python 3（无需安装任何第三方库）。
2. 双击根目录下的 `启动无线鼠标.bat`。
3. 首次使用建议点击状态窗口底部的 **「一键添加防火墙放行规则」** 按钮放行 UDP `50000`/`50002` 和 TCP `50001`。

### 2. iOS 触控板 App（无线触控板）
1. 将本项目推送到 GitHub 仓库后，GitHub Actions 会自动在 `macos-latest` 环境下编译无签名 `WifiTouchMouse.ipa`。
2. 在仓库 **Actions -> Build Unsigned iOS IPA -> Artifacts** 中下载 `WifiTouchMouse-ipa`。
3. 使用 AltStore / SideStore / Sideloadly / 巨魔商店（TrollStore）安装到 iPhone。
4. 首次打开时请允许 **「本地网络」** 权限，点击搜索到的电脑或手动输入电脑 IP 即可使用。

## 手势与按键说明

- **单指滑动**：移动光标（内置平滑加速曲线，慢滑精准微调、快滑跨屏移动）
- **单指轻点**：左键单击
- **双指轻点**：右键单击
- **双指上下滑动**：平滑滚轮滚动（支持顶部切换滚轮方向反转）
- **底部物理按键**：大号左键、拖拽锁定开关（点一下锁定左键方便单指拖拽窗口或框选文字，再点释放）、大号右键
