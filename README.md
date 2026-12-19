# WifiTouchMouse — 局域网 Wi-Fi 无线触控板鼠标

通过同一局域网 Wi-Fi，将 iPhone 变成 Windows 电脑的低延迟无线触控板。支持键盘输入、电脑截图和把手机图片粘贴到电脑当前输入框。

## 一键发图

1. 使用 iOS 1.11.0（构建 16）和 Windows 接收端 1.8.0 或更高版本，通过 Wi-Fi 连接。
2. 在电脑上点进支持图片粘贴的聊天框，例如 ChatGPT 网页或反重力的聊天输入框。
3. 轻点触控板底部「粘贴」旁的 **发图**。有剪贴板图片时直接发送，没有时弹出系统选图器。**长按发图** 总是从相册选图，不读取剪贴板。选中即发，取消不发。首次跨应用读取剪贴板时，iOS 可能询问是否允许粘贴。
4. 电脑会把图片放入剪贴板并执行一次 Ctrl+V，**不会按回车**。可继续补充文字。手机的成功提示表示 Windows 已接受按键，附件是否出现取决于目标应用，请以电脑预览为准。若未收到回执，重试前先检查输入框，避免重复粘贴。

发图会替换电脑剪贴板内容。发送期间请保持目标窗口在前台。图片在手机上等比缩小至长边不超过 2048 像素，使用 JPEG 或 PNG 发送，透明区域在电脑上合成白底。此功能沿用局域网 TCP 控制连接，没有额外的身份验证或图片加密，请只在可信局域网使用。蓝牙和旧版接收端仍可使用原有功能。

## 项目结构

```text
WifiTouchMouse/
├── 启动无线鼠标.bat                   # 双击启动 Windows 接收端
├── server/
│   ├── mouse_server.py               # ctypes SendInput + Tkinter 深色状态窗
│   ├── image_paste.py                # 图片分块接收、Pillow 解码、Windows CF_DIB
│   ├── screen_capture.py             # 加密截图
│   └── requirements.txt             # Windows 接收端依赖
├── WifiTouchMouseServer.spec         # PyInstaller 单文件打包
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
| 手机发图 | 同一条 TCP `50001` | 仅当欢迎包包含 `"image_paste_v1": true` 时启用。每块为一行 JSON 头、一个 LF 和紧跟的原始二进制内容，块间可以穿插控制指令 |

发图头示例（单块）和回执如下。`id` 为同一张图片共用的 UUID，`size` 是图片总字节数，`offset` 从 0 连续递增，`length` 是本块字节数。正文后没有分隔符。单块上限 64 KiB，单张上限 20 MiB，空闲超时 5 秒，总时限 20 秒。长度或顺序无效时断开连接，避免将剩余图像解析为指令。失败回执含 `"ok": false` 和 `reason`，不自动重发。

```json
{"cmd":"image_paste","id":"f25369b8-df0b-4db1-ae77-8f82b9077077","size":19812,"offset":0,"length":19812}
```

```json
{"cmd":"image_paste_result","id":"f25369b8-df0b-4db1-ae77-8f82b9077077","ok":true,"reason":""}
```

## 快速开始

### 1. Windows 电脑接收端
1. 可以直接运行打包好的 `WifiTouchMouseServer.exe`。如使用源码，请安装带 Tkinter 的 64 位 Python（已测试 3.12），在项目根目录的 PowerShell 中执行以下命令。

   ```powershell
   python -m venv .venv
   .\.venv\Scripts\python.exe -m pip install -r server\requirements.txt
   .\启动无线鼠标.bat --check
   ```

2. 源码版双击根目录下的 `启动无线鼠标.bat`，脚本会优先使用项目的 `.venv`。同一时间只运行一个接收端。
3. 首次使用建议点击状态窗口底部的 **「一键添加防火墙放行规则」** 按钮放行 UDP `50000`/`50002` 和 TCP `50001`。

### 2. iOS 触控板 App（无线触控板）
1. 推送到 `main` 或 `master` 后，GitHub Actions 会先验证重连和 Swift → Python 图片分块，再用 XcodeGen 和 Xcode 编译无签名 `WifiTouchMouse.ipa`。
2. 在仓库 **Actions -> Build Unsigned iOS IPA -> Artifacts** 中下载 `WifiTouchMouse-ipa`。
3. 使用 AltStore / SideStore / Sideloadly / 巨魔商店（TrollStore）安装到 iPhone。
4. 首次打开时请允许 **「本地网络」** 权限，点击搜索到的电脑或手动输入电脑 IP 即可使用。

### 3. Windows 测试与构建

在完成上面的源码环境准备后运行。测试使用本地套接字和模拟输入，不会向真实聊天框发图。打包包含 Pillow 的 JPEG、PNG 和 BMP 编解码器，剪贴板只调用 Windows 原生接口。

```powershell
.\.venv\Scripts\python.exe -m unittest discover -s tests -v
.\.venv\Scripts\python.exe -m pip install "pyinstaller>=6.10,<7"
.\.venv\Scripts\python.exe -m PyInstaller --noconfirm --distpath dist\1.8.0 WifiTouchMouseServer.spec
```

## 手势与按键说明

- **单指滑动**：移动光标（内置平滑加速曲线，慢滑精准微调、快滑跨屏移动）
- **单指轻点**：左键单击
- **双指轻点**：右键单击
- **双指上下滑动**：平滑滚轮滚动（支持顶部切换滚轮方向反转）
- **底部物理按键**：大号左键、拖拽锁定开关（点一下锁定左键方便单指拖拽窗口或框选文字，再点释放）、大号右键
