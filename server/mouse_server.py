#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
WifiTouchMouse - Windows 局域网无线触控板接收端
纯 Python 3 标准库实现，零第三方依赖，在 Windows 上开箱即用。

通信协议：
- UDP 50002: 局域网自动发现（收到 "DISCOVER_WIFI_MOUSE" 回复主机名、IP、端口 JSON）
- UDP 50000: 高频相对位移与平滑滚轮滚动（非阻塞极速响应）
- TCP 50001: 点击、按下、抬起、拖拽等可靠事件（开启 TCP_NODELAY，按行 JSON，断连自动防卡键）
"""

import argparse
import ctypes
import json
import os
import platform
import queue
import socket
import subprocess
import sys
import threading
import time

# 端口常量
UDP_MOVE_PORT = 50000
TCP_CLICK_PORT = 50001
UDP_DISCOVER_PORT = 50002

DISCOVER_MAGIC = "DISCOVER_WIFI_MOUSE"
SERVICE_NAME = "WIFI_TOUCH_MOUSE"
APP_VERSION = "1.2.0"

# ============================================================================
# Windows 原生 SendInput 鼠标模拟（user32.dll）
# ============================================================================

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
VK_BACK = 0x08
VK_CONTROL = 0x11
VK_C = 0x43
VK_V = 0x56

MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x01000

ULONG_PTR = ctypes.c_uint64 if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_uint32


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", ctypes.c_long),
        ("dy", ctypes.c_long),
        ("mouseData", ctypes.c_uint32),
        ("dwFlags", ctypes.c_uint32),
        ("time", ctypes.c_uint32),
        ("dwExtraInfo", ULONG_PTR),
    ]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", ctypes.c_uint16),
        ("wScan", ctypes.c_uint16),
        ("dwFlags", ctypes.c_uint32),
        ("time", ctypes.c_uint32),
        ("dwExtraInfo", ULONG_PTR),
    ]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", ctypes.c_uint32),
        ("wParamL", ctypes.c_uint16),
        ("wParamH", ctypes.c_uint16),
    ]


class _INPUT_UNION(ctypes.Union):
    _fields_ = [
        ("mi", MOUSEINPUT),
        ("ki", KEYBDINPUT),
        ("hi", HARDWAREINPUT),
    ]


class INPUT(ctypes.Structure):
    _anonymous_ = ("_u",)
    _fields_ = [
        ("type", ctypes.c_uint32),
        ("_u", _INPUT_UNION),
    ]


class WindowsMouseController:
    """直接调用 Windows user32.dll 的 SendInput 实现高精度低延迟鼠标控制。"""

    def __init__(self, dry_run: bool = False):
        self.dry_run = dry_run or (platform.system() != "Windows")
        self._state_lock = threading.Lock()
        self.left_down_state = False
        self.right_down_state = False
        self.send_fail_count = 0
        self.last_send_error = 0
        self._on_send_error = None
        self._user32 = None

        if not self.dry_run:
            self._user32 = ctypes.WinDLL("user32", use_last_error=True)
            self._user32.SendInput.argtypes = (
                ctypes.c_uint,
                ctypes.POINTER(INPUT),
                ctypes.c_int,
            )
            self._user32.SendInput.restype = ctypes.c_uint

    @staticmethod
    def _make_mouse_input(dx: int = 0, dy: int = 0, mouse_data: int = 0, flags: int = 0) -> INPUT:
        inp = INPUT()
        inp.type = INPUT_MOUSE
        inp.mi.dx = int(dx)
        inp.mi.dy = int(dy)
        inp.mi.mouseData = int(mouse_data) & 0xFFFFFFFF
        inp.mi.dwFlags = int(flags)
        inp.mi.time = 0
        inp.mi.dwExtraInfo = 0
        return inp

    def _send_inputs(self, *inputs: INPUT) -> int:
        if self.dry_run or self._user32 is None:
            return len(inputs)
        count = len(inputs)
        arr = (INPUT * count)(*inputs)
        ctypes.set_last_error(0)
        sent = self._user32.SendInput(count, arr, ctypes.sizeof(INPUT))
        if sent != count:
            err = ctypes.get_last_error()
            self.send_fail_count += 1
            self.last_send_error = err
            if self._on_send_error is not None:
                self._on_send_error(sent, count, err)
        return sent

    @staticmethod
    def _make_key_input(virtual_key: int, flags: int = 0) -> INPUT:
        inp = INPUT()
        inp.type = INPUT_KEYBOARD
        inp.ki.wVk = virtual_key
        inp.ki.dwFlags = flags
        return inp

    def _send_control_shortcut(self, virtual_key: int) -> None:
        control_up = self._make_key_input(VK_CONTROL, KEYEVENTF_KEYUP)
        key_up = self._make_key_input(virtual_key, KEYEVENTF_KEYUP)
        with self._state_lock:
            sent = self._send_inputs(
                self._make_key_input(VK_CONTROL), self._make_key_input(virtual_key), key_up, control_up
            )
            if sent == 2:
                self._send_inputs(key_up, control_up)
            elif sent in (1, 3):
                self._send_inputs(control_up)

    def copy(self) -> None:
        self._send_control_shortcut(VK_C)

    def paste(self) -> None:
        self._send_control_shortcut(VK_V)

    def backspace(self) -> None:
        key_up = self._make_key_input(VK_BACK, KEYEVENTF_KEYUP)
        with self._state_lock:
            if self._send_inputs(self._make_key_input(VK_BACK), key_up) == 1:
                self._send_inputs(key_up)

    def move(self, dx: int, dy: int) -> None:
        if dx == 0 and dy == 0:
            return
        self._send_inputs(self._make_mouse_input(dx=dx, dy=dy, flags=MOUSEEVENTF_MOVE))

    def scroll(self, dy: int) -> None:
        if dy == 0:
            return
        self._send_inputs(self._make_mouse_input(mouse_data=dy, flags=MOUSEEVENTF_WHEEL))

    def hscroll(self, dx: int) -> None:
        if dx == 0:
            return
        self._send_inputs(self._make_mouse_input(mouse_data=dx, flags=MOUSEEVENTF_HWHEEL))

    def left_down(self) -> None:
        with self._state_lock:
            self.left_down_state = True
            self._send_inputs(self._make_mouse_input(flags=MOUSEEVENTF_LEFTDOWN))

    def left_up(self) -> None:
        with self._state_lock:
            self.left_down_state = False
            self._send_inputs(self._make_mouse_input(flags=MOUSEEVENTF_LEFTUP))

    def left_click(self) -> None:
        with self._state_lock:
            self.left_down_state = False
            self._send_inputs(
                self._make_mouse_input(flags=MOUSEEVENTF_LEFTDOWN),
                self._make_mouse_input(flags=MOUSEEVENTF_LEFTUP),
            )

    def left_double_click(self) -> None:
        self.left_click()
        time.sleep(0.03)
        self.left_click()

    def right_down(self) -> None:
        with self._state_lock:
            self.right_down_state = True
            self._send_inputs(self._make_mouse_input(flags=MOUSEEVENTF_RIGHTDOWN))

    def right_up(self) -> None:
        with self._state_lock:
            self.right_down_state = False
            self._send_inputs(self._make_mouse_input(flags=MOUSEEVENTF_RIGHTUP))

    def right_click(self) -> None:
        with self._state_lock:
            self.right_down_state = False
            self._send_inputs(
                self._make_mouse_input(flags=MOUSEEVENTF_RIGHTDOWN),
                self._make_mouse_input(flags=MOUSEEVENTF_RIGHTUP),
            )

    def middle_click(self) -> None:
        with self._state_lock:
            self._send_inputs(
                self._make_mouse_input(flags=MOUSEEVENTF_MIDDLEDOWN),
                self._make_mouse_input(flags=MOUSEEVENTF_MIDDLEUP),
            )

    def release_all_buttons(self) -> bool:
        """释放可能处于按住状态的按键，防止断线或切换应用后卡键。"""
        released = False
        with self._state_lock:
            events = []
            if self.left_down_state:
                self.left_down_state = False
                events.append(self._make_mouse_input(flags=MOUSEEVENTF_LEFTUP))
                released = True
            if self.right_down_state:
                self.right_down_state = False
                events.append(self._make_mouse_input(flags=MOUSEEVENTF_RIGHTUP))
                released = True
            if events:
                self._send_inputs(*events)
        return released


# ============================================================================
# 局域网 IP 获取与防火墙工具
# ============================================================================


def _is_private_lan_ip(ip: str) -> bool:
    """判断是否为常见的局域网私有 IPv4（排除回环、APIPA 与 VPN/TUN 198.18.0.0/15）。"""
    parts = ip.split(".")
    if len(parts) != 4:
        return False
    try:
        a, b, c, d = (int(p) for p in parts)
    except ValueError:
        return False
    if a == 192 and b == 168:
        return True
    if a == 10:
        return True
    if a == 172 and 16 <= b <= 31:
        return True
    return False


def _ip_priority_key(ip: str) -> tuple:
    """对局域网 IP 排序：192.168.* 最优先，其次 10.*，再其次 172.16-31.*，最后其他。"""
    if ip.startswith("192.168."):
        # 常见家用路由网关网段优先级更高，避免排到虚拟网卡后面
        return (0, ip)
    if ip.startswith("10."):
        return (1, ip)
    if _is_private_lan_ip(ip):
        return (2, ip)
    return (3, ip)


def get_all_lan_ips() -> list:
    """列出本机所有可用局域网 IPv4 地址，优先真实私有局域网 IP，过滤 TUN 虚拟网卡。"""
    found = []

    def _add(ip: str) -> None:
        if (
            ip
            and not ip.startswith("127.")
            and not ip.startswith("169.254.")
            and not ip.startswith("198.18.")
            and not ip.startswith("198.19.")
            and ip not in found
        ):
            found.append(ip)

    # 先通过连接常见局域网网关探测系统路由优先出口
    for target_ip in ("192.168.1.1", "192.168.0.1", "10.0.0.1", "172.16.0.1", "8.8.8.8"):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect((target_ip, 80))
            ip = s.getsockname()[0]
            if _is_private_lan_ip(ip):
                _add(ip)
        except OSError:
            continue
        finally:
            s.close()

    # 再补充本机全部网卡的私有局域网 IP
    host_ips = []
    try:
        host_ips = socket.gethostbyname_ex(socket.gethostname())[2]
    except OSError:
        pass

    for ip in sorted(host_ips, key=_ip_priority_key):
        _add(ip)

    if not found:
        return ["127.0.0.1"]

    # 如果列表里存在私有局域网 IP，优先把私有 IP 排在最前面
    private_ips = [ip for ip in found if _is_private_lan_ip(ip)]
    other_ips = [ip for ip in found if not _is_private_lan_ip(ip)]
    return private_ips + other_ips


def get_primary_lan_ip() -> str:
    """获取本机优先用于局域网通信的 IPv4 地址。"""
    return get_all_lan_ips()[0]


def get_local_ip_for_peer(peer_ip: str) -> str:
    """根据客户端来源 IP 确定最准确的本机网卡 IP。"""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((peer_ip, 50002))
        ip = s.getsockname()[0]
        if ip and not ip.startswith("127.") and not ip.startswith("198.18.") and not ip.startswith("198.19."):
            return ip
    except OSError:
        pass
    finally:
        s.close()
    return get_primary_lan_ip()


def add_windows_firewall_rules() -> tuple:
    """
    通过 UAC 提权调用 netsh 添加 Windows 防火墙入站放行规则。
    放行端口：UDP 50000、UDP 50002、TCP 50001。
    返回 (ok: bool, message: str)
    """
    if platform.system() != "Windows":
        return False, "当前系统不是 Windows，无法添加 Windows 防火墙规则。"

    commands = [
        'netsh advfirewall firewall delete rule name="WifiTouchMouse UDP Move" >nul 2>&1',
        'netsh advfirewall firewall delete rule name="WifiTouchMouse UDP Discover" >nul 2>&1',
        'netsh advfirewall firewall delete rule name="WifiTouchMouse TCP Click" >nul 2>&1',
        (
            f'netsh advfirewall firewall add rule name="WifiTouchMouse UDP Move" '
            f'dir=in action=allow protocol=UDP localport={UDP_MOVE_PORT} profile=any'
        ),
        (
            f'netsh advfirewall firewall add rule name="WifiTouchMouse UDP Discover" '
            f'dir=in action=allow protocol=UDP localport={UDP_DISCOVER_PORT} profile=any'
        ),
        (
            f'netsh advfirewall firewall add rule name="WifiTouchMouse TCP Click" '
            f'dir=in action=allow protocol=TCP localport={TCP_CLICK_PORT} profile=any'
        ),
    ]
    cmd_line = "/c " + " & ".join(commands)

    # 先判断当前是否已经是管理员
    is_admin = False
    try:
        is_admin = bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        is_admin = False

    if is_admin:
        try:
            for del_cmd in commands[:3]:
                subprocess.run(
                    ["cmd.exe", "/c", del_cmd],
                    capture_output=True,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
            res = subprocess.run(
                ["cmd.exe", "/c", " && ".join(commands[3:])],
                capture_output=True,
                text=True,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            if res.returncode == 0:
                return True, "防火墙规则已成功放行（UDP 50000/50002, TCP 50001）。"
            return False, f"添加规则失败：{res.stderr.strip() or res.stdout.strip()}"
        except Exception as exc:
            return False, f"执行 netsh 异常：{exc}"

    # 非管理员时通过 ShellExecuteW 请求 UAC 提权执行
    try:
        ret = ctypes.windll.shell32.ShellExecuteW(
            None,
            "runas",
            "cmd.exe",
            cmd_line,
            None,
            0,  # SW_HIDE
        )
        if ret > 32:
            return True, "已请求管理员权限并执行防火墙放行（UDP 50000/50002, TCP 50001）。"
        return False, "未能获取管理员权限（用户取消或被系统阻止）。"
    except Exception as exc:
        return False, f"请求提权失败：{exc}"


# ============================================================================
# 网络服务端核心（UDP 发现 + UDP 移动/滚轮 + TCP 点击）
# ============================================================================


class WifiMouseServer:
    def __init__(
        self,
        udp_move_port: int = UDP_MOVE_PORT,
        tcp_click_port: int = TCP_CLICK_PORT,
        udp_discover_port: int = UDP_DISCOVER_PORT,
        dry_run: bool = False,
    ):
        self.udp_move_port = udp_move_port
        self.tcp_click_port = tcp_click_port
        self.udp_discover_port = udp_discover_port
        self.mouse = WindowsMouseController(dry_run=dry_run)
        self.hostname = socket.gethostname()

        self._stop_event = threading.Event()
        self._threads = []
        self._sockets = []
        self._lock = threading.Lock()

        # 连接状态与统计（供 GUI 读取）
        self.connected_client_ip = None
        self.connected_device_name = None
        self.last_activity_ts = 0.0
        self.packet_count = 0
        self.udp_move_count = 0
        self.udp_raw_count = 0
        self.tcp_click_count = 0
        self._last_send_err_log_ts = 0.0
        self.active_tcp_conn = None
        self.status_log = queue.Queue(maxsize=200)
        self.mouse._on_send_error = self._handle_send_error

    def _handle_send_error(self, sent: int, expected: int, err: int) -> None:
        now = time.time()
        if now - self._last_send_err_log_ts < 5.0:
            return
        self._last_send_err_log_ts = now
        if err == 5:
            self._log(
                f"警告：SendInput 被系统拒绝（错误码 5），可能是当前前台窗口为管理员权限或服务未在桌面会话运行"
            )
        else:
            self._log(f"警告：SendInput 注入失败（返回 {sent}/{expected}，错误码 {err}）")

    def _log(self, msg: str) -> None:
        timestamp = time.strftime("%H:%M:%S")
        line = f"[{timestamp}] {msg}"
        try:
            self.status_log.put_nowait(line)
        except queue.Full:
            try:
                self.status_log.get_nowait()
                self.status_log.put_nowait(line)
            except queue.Empty:
                pass

    def start(self) -> None:
        if self._threads:
            return
        self._stop_event.clear()

        # 在主线程中提前绑定三个端口，确保端口冲突能被立刻捕获并提示
        discover_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        discover_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            discover_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        except OSError:
            pass

        move_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        move_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            move_sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 262144)
        except OSError:
            pass

        tcp_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)

        try:
            discover_sock.bind(("0.0.0.0", self.udp_discover_port))
            discover_sock.settimeout(0.5)

            move_sock.bind(("0.0.0.0", self.udp_move_port))
            move_sock.settimeout(0.5)

            tcp_sock.bind(("0.0.0.0", self.tcp_click_port))
            tcp_sock.listen(4)
            tcp_sock.settimeout(0.5)
        except OSError:
            for s in (discover_sock, move_sock, tcp_sock):
                try:
                    s.close()
                except OSError:
                    pass
            raise

        self._register_socket(discover_sock)
        self._register_socket(move_sock)
        self._register_socket(tcp_sock)

        workers = [
            ("UDP-Discover", self._discover_loop, (discover_sock,)),
            ("UDP-Move", self._udp_move_loop, (move_sock,)),
            ("TCP-Click", self._tcp_click_loop, (tcp_sock,)),
        ]
        for name, target, args in workers:
            t = threading.Thread(target=target, args=args, name=name, daemon=True)
            t.start()
            self._threads.append(t)

        self._log(
            f"服务已启动：UDP {self.udp_move_port} / TCP {self.tcp_click_port} / 发现 UDP {self.udp_discover_port}"
        )

    def stop(self) -> None:
        self._stop_event.set()
        self.mouse.release_all_buttons()

        with self._lock:
            if self.active_tcp_conn is not None:
                try:
                    self.active_tcp_conn.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    self.active_tcp_conn.close()
                except OSError:
                    pass
                self.active_tcp_conn = None

            for sock in self._sockets:
                try:
                    sock.close()
                except OSError:
                    pass
            self._sockets.clear()

        for t in self._threads:
            t.join(timeout=1.0)
        self._threads.clear()

    def _register_socket(self, sock: socket.socket) -> None:
        with self._lock:
            self._sockets.append(sock)

    def _discover_loop(self, sock: socket.socket) -> None:
        """监听 UDP 50002，响应手机局域网广播发现包。"""
        while not self._stop_event.is_set():
            try:
                data, addr = sock.recvfrom(1024)
            except socket.timeout:
                continue
            except OSError:
                break

            try:
                text = data.decode("utf-8", errors="ignore").strip()
            except Exception:
                continue

            if DISCOVER_MAGIC in text:
                reply_ip = get_local_ip_for_peer(addr[0])
                payload = {
                    "service": SERVICE_NAME,
                    "hostname": self.hostname,
                    "ip": reply_ip,
                    "udp_port": self.udp_move_port,
                    "tcp_port": self.tcp_click_port,
                    "version": APP_VERSION,
                }
                try:
                    sock.sendto(json.dumps(payload, ensure_ascii=False).encode("utf-8"), addr)
                    self._log(f"响应局域网发现探测：{addr[0]} -> 回复 {reply_ip}")
                except OSError:
                    pass

    def _udp_move_loop(self, sock: socket.socket) -> None:
        """监听 UDP 50000，极低延迟处理高频相对位移与滚轮滚动。"""
        while not self._stop_event.is_set():
            try:
                data, _addr = sock.recvfrom(2048)
            except socket.timeout:
                continue
            except OSError:
                break

            if not data:
                continue

            self.udp_raw_count += 1

            try:
                text = data.decode("utf-8", errors="ignore").strip()
                if not text:
                    continue

                handled = False
                if text[0] == "{":
                    msg = json.loads(text)
                    msg_type = msg.get("t") or msg.get("type")
                    if msg_type in ("m", "move"):
                        dx = int(round(float(msg.get("x", msg.get("dx", 0)))))
                        dy = int(round(float(msg.get("y", msg.get("dy", 0)))))
                        self.mouse.move(dx, dy)
                        handled = True
                    elif msg_type in ("s", "scroll"):
                        dy = int(round(float(msg.get("dy", msg.get("y", 0)))))
                        self.mouse.scroll(dy)
                        handled = True
                    elif msg_type in ("h", "hscroll"):
                        dx = int(round(float(msg.get("dx", msg.get("x", 0)))))
                        self.mouse.hscroll(dx)
                        handled = True
                else:
                    # 兼容极简文本指令：m dx dy / s dy / h dx
                    parts = text.split()
                    if len(parts) >= 3 and parts[0] == "m":
                        self.mouse.move(int(round(float(parts[1]))), int(round(float(parts[2]))))
                        handled = True
                    elif len(parts) >= 2 and parts[0] == "s":
                        self.mouse.scroll(int(round(float(parts[1]))))
                        handled = True
                    elif len(parts) >= 2 and parts[0] == "h":
                        self.mouse.hscroll(int(round(float(parts[1]))))
                        handled = True

                if handled:
                    self.udp_move_count += 1
                self.packet_count += 1
                self.last_activity_ts = time.time()
            except Exception:
                # 忽略畸形 UDP 包，绝不阻塞主循环
                continue

    def _tcp_click_loop(self, srv: socket.socket) -> None:
        """监听 TCP 50001（禁用 Nagle 算法），可靠处理点击、按下、抬起事件。"""
        while not self._stop_event.is_set():
            try:
                conn, addr = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break

            # 开启 TCP_NODELAY 禁用 Nagle 延迟，并启用 KeepAlive
            try:
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
            except OSError:
                pass

            # 若已有旧连接，平滑接管并先释放按键防卡键
            with self._lock:
                old_conn = self.active_tcp_conn
                self.active_tcp_conn = conn
            if old_conn is not None:
                try:
                    old_conn.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    old_conn.close()
                except OSError:
                    pass

            t = threading.Thread(
                target=self._handle_tcp_client,
                args=(conn, addr),
                name=f"TCP-Client-{addr[0]}",
                daemon=True,
            )
            t.start()

    def _handle_tcp_client(self, conn: socket.socket, addr: tuple) -> None:
        client_ip = addr[0]
        with self._lock:
            self.connected_client_ip = client_ip
            self.connected_device_name = "iPhone"
        self._log(f"手机已连接：{client_ip}")

        # 主动发送欢迎包
        try:
            welcome = {
                "cmd": "welcome",
                "hostname": self.hostname,
                "version": APP_VERSION,
            }
            conn.sendall((json.dumps(welcome, ensure_ascii=False) + "\n").encode("utf-8"))
        except OSError:
            pass

        buffer = b""
        conn.settimeout(1.0)

        try:
            while not self._stop_event.is_set():
                try:
                    chunk = conn.recv(4096)
                except socket.timeout:
                    continue
                except OSError:
                    break

                if not chunk:
                    break

                buffer += chunk
                while b"\n" in buffer:
                    raw_line, buffer = buffer.split(b"\n", 1)
                    line = raw_line.decode("utf-8", errors="ignore").strip()
                    if not line:
                        continue
                    self._process_tcp_command(conn, line)
        finally:
            try:
                conn.close()
            except OSError:
                pass

            with self._lock:
                is_current = self.active_tcp_conn is conn
                if is_current:
                    self.active_tcp_conn = None
                    self.connected_client_ip = None
                    self.connected_device_name = None

            if is_current:
                if self.mouse.release_all_buttons():
                    self._log("连接断开，已自动释放按住的鼠标按键（防卡键）")
                self._log(f"手机已断开：{client_ip}")

    def _process_tcp_command(self, conn: socket.socket, line: str) -> None:
        try:
            if line[0] == "{":
                msg = json.loads(line)
                cmd = msg.get("cmd") or msg.get("t") or ""
            else:
                msg = {}
                cmd = line
        except Exception:
            return

        self.packet_count += 1
        self.last_activity_ts = time.time()

        if cmd == "left_click":
            self.tcp_click_count += 1
            self.mouse.left_click()
        elif cmd == "left_double_click":
            self.tcp_click_count += 1
            self.mouse.left_double_click()
        elif cmd == "left_down":
            self.tcp_click_count += 1
            self.mouse.left_down()
        elif cmd == "left_up":
            self.tcp_click_count += 1
            self.mouse.left_up()
        elif cmd == "right_click":
            self.tcp_click_count += 1
            self.mouse.right_click()
        elif cmd == "right_down":
            self.tcp_click_count += 1
            self.mouse.right_down()
        elif cmd == "right_up":
            self.tcp_click_count += 1
            self.mouse.right_up()
        elif cmd == "middle_click":
            self.tcp_click_count += 1
            self.mouse.middle_click()
        elif cmd == "copy":
            self.tcp_click_count += 1
            self.mouse.copy()
        elif cmd == "paste":
            self.tcp_click_count += 1
            self.mouse.paste()
        elif cmd == "backspace":
            self.tcp_click_count += 1
            self.mouse.backspace()
        elif cmd == "release_all":
            self.mouse.release_all_buttons()
        elif cmd == "hello":
            device = str(msg.get("device", "")).strip()
            if device:
                with self._lock:
                    self.connected_device_name = device[:32]
                self._log(f"设备握手完成：{device}")
        elif cmd == "ping":
            try:
                conn.sendall(b'{"cmd":"pong"}\n')
            except OSError:
                pass

    def get_snapshot(self) -> dict:
        with self._lock:
            return {
                "connected": self.connected_client_ip is not None,
                "client_ip": self.connected_client_ip,
                "device_name": self.connected_device_name,
                "left_down": self.mouse.left_down_state,
                "right_down": self.mouse.right_down_state,
                "packet_count": self.packet_count,
                "udp_move_count": self.udp_move_count,
                "udp_raw_count": self.udp_raw_count,
                "tcp_click_count": self.tcp_click_count,
                "send_fail_count": self.mouse.send_fail_count,
                "last_send_error": self.mouse.last_send_error,
                "last_activity_ts": self.last_activity_ts,
            }


# ============================================================================
# Tkinter 深色护眼状态窗口
# ============================================================================


def enable_windows_dpi_awareness() -> None:
    if platform.system() != "Windows":
        return
    try:
        # Windows 10 1607+ Per-Monitor V2
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    except Exception:
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(1)
        except Exception:
            try:
                ctypes.windll.user32.SetProcessDPIAware()
            except Exception:
                pass


class DarkStatusWindow:
    BG = "#0B1021"
    CARD_BG = "#182746"
    CARD_BORDER = "#3D567F"
    WELL_BG = "#101A32"
    BADGE_BG = "#1E3154"
    TEXT_PRIMARY = "#F7FAFF"
    TEXT_SECONDARY = "#C0CCEA"
    ACCENT = "#A6EAFF"
    ACCENT_HOVER = "#C8F5FF"
    ACCENT_INK = "#102044"
    VIOLET = "#D7BBFF"
    SUCCESS = "#8FFFE0"
    WARNING = "#FFE0B3"
    DANGER = "#FFB9BC"
    BTN_SECONDARY = "#2C3B63"
    BTN_SECONDARY_HOVER = "#41527C"

    def __init__(self, server: WifiMouseServer):
        import tkinter as tk
        from tkinter import messagebox

        self.tk = tk
        self.messagebox = messagebox
        self.server = server

        enable_windows_dpi_awareness()

        self.root = tk.Tk()
        self.root.withdraw()
        self.root.title("无线触控板 · Windows 接收端")
        self.root.configure(bg=self.BG)
        self.root.resizable(False, False)

        self._lan_ips = get_all_lan_ips()
        self._primary_ip = self._lan_ips[0]
        self._build_ui()
        self.root.update_idletasks()

        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        # 按实际字体尺寸计算窗口，避免高 DPI 下裁切文字和操作按钮。
        win_w = min(max(500, self.root.winfo_reqwidth()), screen_w - 32)
        win_h = min(max(590, self.root.winfo_reqheight()), screen_h - 80)
        pos_x = max((screen_w - win_w) // 2, 0)
        pos_y = max((screen_h - win_h) // 2, 0)
        self.root.geometry(f"{win_w}x{win_h}+{pos_x}+{pos_y}")

        # 启动时短暂置顶并提至前台，避免被其他窗口遮挡
        self.root.deiconify()
        self.root.lift()
        self.root.attributes("-topmost", True)
        self.root.after(600, lambda: self.root.attributes("-topmost", False))

        # 设置窗口标题栏在 Windows 10/11 上使用深色模式
        self._apply_windows_dark_titlebar()

        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

    def _apply_windows_dark_titlebar(self) -> None:
        if platform.system() != "Windows":
            return
        try:
            self.root.update_idletasks()
            hwnd = ctypes.windll.user32.GetParent(self.root.winfo_id())
            value = ctypes.c_int(1)
            # DWMWA_USE_IMMERSIVE_DARK_MODE = 20 (Win11 / Win10 2004+)
            ctypes.windll.dwmapi.DwmSetWindowAttribute(
                hwnd, 20, ctypes.byref(value), ctypes.sizeof(value)
            )
        except Exception:
            pass

    def _build_ui(self) -> None:
        tk = self.tk
        font_family = "Microsoft YaHei UI" if platform.system() == "Windows" else "Sans"

        outer = tk.Frame(self.root, bg=self.BG, padx=20, pady=18)
        outer.pack(fill="both", expand=True)

        # 顶部标题与连接状态徽章
        header = tk.Frame(outer, bg=self.BG)
        header.pack(fill="x", pady=(0, 14))

        mark = tk.Canvas(header, width=42, height=42, bg=self.BG, highlightthickness=0)
        mark.pack(side="left", padx=(0, 11))
        mark.create_polygon(
            13, 1, 29, 1, 40, 8, 41, 29, 34, 40, 13, 41, 2, 34, 1, 13,
            fill=self.ACCENT, outline="#DAF7FF", smooth=True
        )
        mark.create_polygon(13, 9, 30, 24, 23, 24, 26, 31, 22, 33, 18, 26, 13, 29,
                            fill=self.ACCENT_INK, outline="")

        title_box = tk.Frame(header, bg=self.BG)
        title_box.pack(side="left")

        tk.Label(
            title_box,
            text="无线触控板",
            font=(font_family, 17, "bold"),
            fg=self.TEXT_PRIMARY,
            bg=self.BG,
        ).pack(anchor="w")

        tk.Label(
            title_box,
            text=f"Windows 接收端 · {self.server.hostname}",
            font=(font_family, 9),
            fg=self.TEXT_SECONDARY,
            bg=self.BG,
        ).pack(anchor="w", pady=(2, 0))

        self.status_badge = tk.Frame(
            header,
            bg=self.BADGE_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=10,
            pady=5,
        )
        self.status_badge.pack(side="right", anchor="n")

        self.status_dot = tk.Canvas(
            self.status_badge, width=10, height=10, bg=self.BADGE_BG, highlightthickness=0
        )
        self.status_dot.pack(side="left", padx=(0, 6))
        self.dot_id = self.status_dot.create_oval(1, 1, 9, 9, fill=self.WARNING, outline="")

        self.status_text = tk.Label(
            self.status_badge,
            text="等待连接",
            font=(font_family, 9, "bold"),
            fg=self.TEXT_PRIMARY,
            bg=self.BADGE_BG,
        )
        self.status_text.pack(side="left")

        # 卡片 1：网络与端口信息
        net_card = tk.Frame(
            outer,
            bg=self.CARD_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=16,
            pady=14,
        )
        net_card.pack(fill="x", pady=(0, 12))

        ip_row = tk.Frame(net_card, bg=self.CARD_BG)
        ip_row.pack(fill="x")

        tk.Label(
            ip_row,
            text="本机局域网 IP",
            font=(font_family, 9),
            fg=self.TEXT_SECONDARY,
            bg=self.CARD_BG,
        ).pack(side="left")

        copy_btn = tk.Button(
            ip_row,
            text="复制 IP",
            command=self._copy_ip,
            font=(font_family, 8),
            fg=self.TEXT_PRIMARY,
            bg=self.BTN_SECONDARY,
            activebackground=self.BTN_SECONDARY_HOVER,
            activeforeground=self.TEXT_PRIMARY,
            relief="flat",
            bd=0,
            padx=8,
            pady=2,
            cursor="hand2",
        )
        copy_btn.pack(side="right")

        self.ip_label = tk.Label(
            net_card,
            text=self._primary_ip,
            font=("Consolas", 20, "bold"),
            fg=self.ACCENT,
            bg=self.CARD_BG,
        )
        self.ip_label.pack(anchor="w", pady=(4, 2))

        if len(self._lan_ips) > 1:
            extra_ips = "  |  ".join(self._lan_ips[1:4])
            tk.Label(
                net_card,
                text=f"其他网卡：{extra_ips}",
                font=(font_family, 8),
                fg=self.TEXT_SECONDARY,
                bg=self.CARD_BG,
            ).pack(anchor="w", pady=(0, 6))

        tk.Frame(net_card, bg=self.CARD_BORDER, height=1).pack(fill="x", pady=8)

        ports_text = (
            f"移动/滚轮 UDP {self.server.udp_move_port}   ·   "
            f"点击 TCP {self.server.tcp_click_port}   ·   "
            f"发现 UDP {self.server.udp_discover_port}"
        )
        tk.Label(
            net_card,
            text=ports_text,
            font=(font_family, 9),
            fg=self.TEXT_SECONDARY,
            bg=self.CARD_BG,
        ).pack(anchor="w")

        # 卡片 2：当前连接与输入状态
        conn_card = tk.Frame(
            outer,
            bg=self.CARD_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=16,
            pady=12,
        )
        conn_card.pack(fill="x", pady=(0, 12))

        self.client_label = tk.Label(
            conn_card,
            text="当前手机：未连接（请确保手机与电脑在同一 Wi-Fi）",
            font=(font_family, 9),
            fg=self.TEXT_PRIMARY,
            bg=self.CARD_BG,
        )
        self.client_label.pack(anchor="w")

        self.state_label = tk.Label(
            conn_card,
            text="按键状态：正常   |   总指令：0",
            font=(font_family, 9),
            fg=self.TEXT_SECONDARY,
            bg=self.CARD_BG,
        )
        self.state_label.pack(anchor="w", pady=(6, 8))

        # 实时收包计数器（区分 UDP 移动/滚轮 与 TCP 点击）
        counter_row = tk.Frame(conn_card, bg=self.CARD_BG)
        counter_row.pack(fill="x")

        udp_box = tk.Frame(
            counter_row,
            bg=self.WELL_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=10,
            pady=6,
        )
        udp_box.pack(side="left", fill="x", expand=True, padx=(0, 6))
        tk.Label(
            udp_box,
            text=f"移动与滚动 · UDP {self.server.udp_move_port}",
            font=(font_family, 8),
            fg=self.TEXT_SECONDARY,
            bg=self.WELL_BG,
        ).pack(anchor="w")
        self.udp_count_label = tk.Label(
            udp_box,
            text="0",
            font=("Consolas", 14, "bold"),
            fg=self.ACCENT,
            bg=self.WELL_BG,
        )
        self.udp_count_label.pack(anchor="w", pady=(2, 0))

        tcp_box = tk.Frame(
            counter_row,
            bg=self.WELL_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=10,
            pady=6,
        )
        tcp_box.pack(side="right", fill="x", expand=True, padx=(6, 0))
        tk.Label(
            tcp_box,
            text=f"点击与按键 · TCP {self.server.tcp_click_port}",
            font=(font_family, 8),
            fg=self.TEXT_SECONDARY,
            bg=self.WELL_BG,
        ).pack(anchor="w")
        self.tcp_count_label = tk.Label(
            tcp_box,
            text="0",
            font=("Consolas", 14, "bold"),
            fg=self.VIOLET,
            bg=self.WELL_BG,
        )
        self.tcp_count_label.pack(anchor="w", pady=(2, 0))

        self.inject_warn_label = tk.Label(
            conn_card,
            text="",
            font=(font_family, 8),
            fg=self.DANGER,
            bg=self.CARD_BG,
        )
        self.inject_warn_label.pack(anchor="w", pady=(4, 0))

        # 卡片 3：日志简报
        log_card = tk.Frame(
            outer,
            bg=self.CARD_BG,
            highlightbackground=self.CARD_BORDER,
            highlightthickness=1,
            padx=12,
            pady=10,
        )
        tk.Label(
            log_card,
            text="运行日志",
            font=(font_family, 8, "bold"),
            fg=self.TEXT_SECONDARY,
            bg=self.CARD_BG,
        ).pack(anchor="w", pady=(0, 4))

        self.log_text = tk.Text(
            log_card,
            width=42,
            height=4,
            bg=self.WELL_BG,
            fg=self.TEXT_SECONDARY,
            padx=8,
            pady=6,
            font=("Consolas", 8),
            relief="flat",
            bd=0,
            wrap="word",
            state="disabled",
        )
        self.log_text.pack(fill="both", expand=True)

        # 底部操作按钮区
        btn_row = tk.Frame(outer, bg=self.BG)

        self.fw_btn = tk.Button(
            btn_row,
            text="一键添加防火墙放行规则",
            command=self._on_add_firewall,
            font=(font_family, 10, "bold"),
            fg=self.ACCENT_INK,
            bg=self.ACCENT,
            activebackground=self.ACCENT_HOVER,
            activeforeground=self.ACCENT_INK,
            relief="flat",
            bd=0,
            padx=14,
            pady=9,
            cursor="hand2",
        )
        self.fw_btn.pack(side="left", fill="x", expand=True, padx=(0, 8))

        release_btn = tk.Button(
            btn_row,
            text="释放按键",
            command=self._on_release_keys,
            font=(font_family, 9),
            fg=self.TEXT_PRIMARY,
            bg=self.BTN_SECONDARY,
            activebackground=self.BTN_SECONDARY_HOVER,
            activeforeground=self.TEXT_PRIMARY,
            relief="flat",
            bd=0,
            padx=12,
            pady=9,
            cursor="hand2",
        )
        release_btn.pack(side="right")

        self.tip_label = tk.Label(
            outer,
            text="提示：若手机搜不到电脑，请先点击上方按钮放行防火墙端口。",
            font=(font_family, 8),
            fg=self.TEXT_SECONDARY,
            bg=self.BG,
            anchor="w",
        )
        self.tip_label.pack(side="bottom", fill="x", pady=(8, 0))
        btn_row.pack(side="bottom", fill="x")
        log_card.pack(fill="both", expand=True, pady=(0, 12))

    def _copy_ip(self) -> None:
        self.root.clipboard_clear()
        self.root.clipboard_append(self._primary_ip)
        self.root.update()
        self._append_log(f"已复制局域网 IP：{self._primary_ip}")

    def _on_add_firewall(self) -> None:
        ok, msg = add_windows_firewall_rules()
        self._append_log(msg)
        if ok:
            self.messagebox.showinfo("防火墙放行", msg, parent=self.root)
        else:
            self.messagebox.showwarning("防火墙放行", msg, parent=self.root)

    def _on_release_keys(self) -> None:
        self.server.mouse.release_all_buttons()
        self._append_log("已手动释放鼠标左右键状态。")

    def _append_log(self, text: str) -> None:
        self.log_text.configure(state="normal")
        self.log_text.insert("end", text + "\n")
        # 仅保留最近 50 行，避免长时间运行占用内存
        line_count = int(self.log_text.index("end-1c").split(".")[0])
        if line_count > 50:
            self.log_text.delete("1.0", f"{line_count - 50}.0")
        self.log_text.see("end")
        self.log_text.configure(state="disabled")

    def _poll_status(self) -> None:
        snap = self.server.get_snapshot()

        if snap["connected"]:
            dev = snap["device_name"] or "手机"
            ip = snap["client_ip"]
            self.status_dot.itemconfig(self.dot_id, fill=self.SUCCESS)
            self.status_text.configure(text="已连接")
            self.client_label.configure(
                text=f"当前手机：{dev}（{ip}）",
                fg=self.SUCCESS,
            )
        else:
            self.status_dot.itemconfig(self.dot_id, fill=self.WARNING)
            self.status_text.configure(text="等待连接")
            self.client_label.configure(
                text="当前手机：未连接（请确保手机与电脑在同一 Wi-Fi）",
                fg=self.TEXT_PRIMARY,
            )

        drag_text = "左键按住/拖拽中" if snap["left_down"] else "正常"
        drag_color = self.WARNING if snap["left_down"] else self.TEXT_SECONDARY
        self.state_label.configure(
            text=f"按键状态：{drag_text}   |   累计指令：{snap['packet_count']}",
            fg=drag_color,
        )
        self.udp_count_label.configure(text=str(snap["udp_move_count"]))
        self.tcp_count_label.configure(text=str(snap["tcp_click_count"]))

        if snap["send_fail_count"] > 0:
            err_code = snap["last_send_error"]
            hint = "（权限不足/管理员窗口拦截）" if err_code == 5 else f"（错误码 {err_code}）"
            self.inject_warn_label.configure(
                text=f"⚠ 光标注入失败 {snap['send_fail_count']} 次{hint}"
            )
        else:
            self.inject_warn_label.configure(text="")

        # 刷新日志队列
        while True:
            try:
                line = self.server.status_log.get_nowait()
            except queue.Empty:
                break
            self._append_log(line)

        self.root.after(150, self._poll_status)

    def _on_close(self) -> None:
        self.server.stop()
        self.root.destroy()

    def run(self) -> None:
        self.root.after(100, self._poll_status)
        self.root.mainloop()


# ============================================================================
# 入口
# ============================================================================


def main() -> int:
    parser = argparse.ArgumentParser(description="WifiTouchMouse Windows 局域网无线触控板接收端")
    parser.add_argument("--headless", action="store_true", help="无界面后台模式运行")
    parser.add_argument("--dry-run", action="store_true", help="仅测试网络协议，不真实移动系统鼠标")
    parser.add_argument("--udp-move-port", type=int, default=UDP_MOVE_PORT)
    parser.add_argument("--tcp-click-port", type=int, default=TCP_CLICK_PORT)
    parser.add_argument("--udp-discover-port", type=int, default=UDP_DISCOVER_PORT)
    args = parser.parse_args()

    server = WifiMouseServer(
        udp_move_port=args.udp_move_port,
        tcp_click_port=args.tcp_click_port,
        udp_discover_port=args.udp_discover_port,
        dry_run=args.dry_run,
    )

    try:
        server.start()
    except OSError as exc:
        err_msg = f"端口启动失败（可能已被占用）：{exc}"
        print(err_msg, file=sys.stderr)
        if not args.headless:
            try:
                import tkinter as tk
                from tkinter import messagebox

                r = tk.Tk()
                r.withdraw()
                messagebox.showerror("启动失败", err_msg)
                r.destroy()
            except Exception:
                pass
        return 1

    if args.headless:
        lan_ip = get_primary_lan_ip()
        print(
            f"[WifiTouchMouse] 无界面模式运行中 | IP: {lan_ip} | "
            f"UDP {args.udp_move_port} / TCP {args.tcp_click_port} / Discover UDP {args.udp_discover_port}",
            flush=True,
        )
        try:
            while True:
                time.sleep(0.5)
        except KeyboardInterrupt:
            pass
        finally:
            server.stop()
        return 0

    try:
        app = DarkStatusWindow(server)
        app.run()
    except KeyboardInterrupt:
        server.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
