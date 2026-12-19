#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
WifiTouchMouse - Windows 局域网无线触控板接收端
发图使用 Pillow，截图另需 cryptography。

通信协议：
- UDP 50002: 局域网自动发现（收到 "DISCOVER_WIFI_MOUSE" 回复主机名、IP、端口 JSON）
- UDP 50000: 高频相对位移与平滑滚轮滚动（非阻塞极速响应）
- TCP 50001: 按行 JSON 控制指令，image_paste 头后紧跟 length 字节的图片分块
- UDP 50003: 手机无线麦克风低延迟音频流（48kHz / Mono / Int16 / 10ms，路由至 VB-CABLE Input）
"""

if __package__:
    from . import image_paste, mic_receiver
else:
    import image_paste
    import mic_receiver

try:
    from screen_capture import SCREEN_CAPTURE_AVAILABLE, ScreenSession
except Exception:
    SCREEN_CAPTURE_AVAILABLE = False
    ScreenSession = None
import argparse
import asyncio
import atexit
import ctypes
import ctypes.wintypes as wintypes
import json
import os
import platform
import queue
import socket
import struct
import subprocess
import sys
import threading
import time
import uuid
from collections import deque
from enum import IntEnum
from typing import Optional

# 端口与 BLE UUID 常量
UDP_MOVE_PORT = 50000
TCP_CLICK_PORT = 50001
UDP_DISCOVER_PORT = 50002
UDP_MIC_PORT = mic_receiver.UDP_MIC_PORT

BLE_SERVICE_UUID = "7F3A0001-9B4C-4E1A-A8F0-5C6D7E8F9A01"
BLE_MOVE_CHAR_UUID = "7F3A0002-9B4C-4E1A-A8F0-5C6D7E8F9A01"
BLE_CMD_CHAR_UUID = "7F3A0003-9B4C-4E1A-A8F0-5C6D7E8F9A01"
BLE_INFO_CHAR_UUID = "7F3A0004-9B4C-4E1A-A8F0-5C6D7E8F9A01"

DISCOVER_MAGIC = "DISCOVER_WIFI_MOUSE"
SERVICE_NAME = "WIFI_TOUCH_MOUSE"
APP_VERSION = "1.9.0"

ZOOM_LEVELS = (1.0, 1.5, 2.0, 2.5, 3.0, 4.0, 5.0, 6.0, 8.0)
MONITOR_DEFAULTTONEAREST = 2
WM_CLOSE = 0x0010
REMOTE_TEXT_MAX_BYTES = 4096
BLE_TEXT_PACKET = 0x80
BLE_ZOOM_STATUS_PACKET = 0x81

# ============================================================================
# Windows 原生 SendInput 鼠标模拟（user32.dll）
# ============================================================================

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1
KEYEVENTF_EXTENDEDKEY = 0x0001
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
VK_BACK = 0x08
VK_RETURN = 0x0D
VK_CONTROL = 0x11
VK_ESCAPE = 0x1B
VK_C = 0x43
VK_V = 0x56
VK_Z = 0x5A
VK_LWIN = 0x5B
VK_OEM_PLUS = 0xBB
VK_OEM_MINUS = 0xBD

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


class MONITORINFO(ctypes.Structure):
    _fields_ = [
        ("cbSize", ctypes.c_uint32),
        ("rcMonitor", wintypes.RECT),
        ("rcWork", wintypes.RECT),
        ("dwFlags", ctypes.c_uint32),
    ]


class WindowsMagnifierController:
    """
    基于 Windows 原生 DWM Magnification.dll 的全屏跟手放大镜引擎：
    - 直接通过 MagInitialize / MagSetFullscreenTransform / MagShowSystemCursor 控制全屏硬件放大；
    - 彻底绕开新版本 Windows 更新后 Win + +/- 全局快捷键与 UIPI 拦截导致的失效问题；
    - 所有 Magnification.dll 调用集中于单一守护线程，60Hz 光标居中跟手，恢复 1.0x 后零功耗休眠；
    - 若原生 API 初始化失败，自动降级至带扫描码分步热键 + Magnify.exe 兜底方案。
    """

    def __init__(self, dry_run: bool = False, fallback_send_win=None, log_cb=None):
        self.dry_run = dry_run or (platform.system() != "Windows")
        self._fallback_send_win = fallback_send_win
        self._log_cb = log_cb

        self._lock = threading.Lock()
        self._wake_event = threading.Event()
        self._stop_event = threading.Event()
        self._done_cond = threading.Condition()

        self._level_index = 0
        self._target_level = ZOOM_LEVELS[0]
        self._engine = "dry_run" if self.dry_run else "mag_api"
        self._last_offset = (0, 0)
        self._actual_level = 1.0
        self._actual_offset = (0, 0)
        self._last_cursor = None
        self._last_error = 0
        self._pending_seq = 0
        self._done_seq = 0
        self._force_apply = False

        self._user32 = None
        self._mag = None
        self._mag_initialized = False
        self._worker_thread = None

        if not self.dry_run:
            self._worker_thread = threading.Thread(
                target=self._worker_loop, name="Magnifier-Worker", daemon=True
            )
            self._worker_thread.start()
            atexit.register(self.shutdown)

    def _emit_log(self, text: str) -> None:
        if self._log_cb is not None:
            try:
                self._log_cb(text)
            except Exception:
                pass

    def _init_win_apis(self) -> bool:
        if self._user32 is None:
            user32 = ctypes.WinDLL("user32", use_last_error=True)
            user32.GetCursorPos.argtypes = (ctypes.POINTER(wintypes.POINT),)
            user32.GetCursorPos.restype = wintypes.BOOL
            user32.MonitorFromPoint.argtypes = (wintypes.POINT, ctypes.c_uint32)
            user32.MonitorFromPoint.restype = wintypes.HMONITOR
            user32.GetMonitorInfoW.argtypes = (wintypes.HMONITOR, ctypes.POINTER(MONITORINFO))
            user32.GetMonitorInfoW.restype = wintypes.BOOL
            user32.GetSystemMetrics.argtypes = (ctypes.c_int,)
            user32.GetSystemMetrics.restype = ctypes.c_int
            user32.FindWindowW.argtypes = (ctypes.c_wchar_p, ctypes.c_wchar_p)
            user32.FindWindowW.restype = wintypes.HWND
            user32.PostMessageW.argtypes = (wintypes.HWND, ctypes.c_uint, wintypes.WPARAM, wintypes.LPARAM)
            user32.PostMessageW.restype = wintypes.BOOL
            self._user32 = user32

        if self._mag_initialized:
            return True

        try:
            mag = ctypes.WinDLL("Magnification.dll", use_last_error=True)
            mag.MagInitialize.argtypes = ()
            mag.MagInitialize.restype = wintypes.BOOL
            mag.MagUninitialize.argtypes = ()
            mag.MagUninitialize.restype = wintypes.BOOL
            mag.MagSetFullscreenTransform.argtypes = (ctypes.c_float, ctypes.c_int, ctypes.c_int)
            mag.MagSetFullscreenTransform.restype = wintypes.BOOL
            mag.MagGetFullscreenTransform.argtypes = (
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_int),
            )
            mag.MagGetFullscreenTransform.restype = wintypes.BOOL
            mag.MagShowSystemCursor.argtypes = (wintypes.BOOL,)
            mag.MagShowSystemCursor.restype = wintypes.BOOL

            ctypes.set_last_error(0)
            if not mag.MagInitialize():
                self._last_error = ctypes.get_last_error()
                return False

            self._mag = mag
            self._mag_initialized = True
            return True
        except Exception:
            self._last_error = ctypes.get_last_error()
            return False

    def _close_system_magnify_window(self) -> None:
        if self._user32 is None:
            return
        try:
            hwnd = self._user32.FindWindowW("MagUIClass", None)
            if hwnd:
                self._user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
        except Exception:
            pass

    def _get_cursor_and_monitor_bounds(self) -> tuple:
        pt = wintypes.POINT(0, 0)
        if not self._user32.GetCursorPos(ctypes.byref(pt)):
            return 0, 0, 0, 0, 1920, 1080

        hmon = self._user32.MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST)
        if hmon:
            mi = MONITORINFO()
            mi.cbSize = ctypes.sizeof(MONITORINFO)
            if self._user32.GetMonitorInfoW(hmon, ctypes.byref(mi)):
                r = mi.rcMonitor
                return pt.x, pt.y, r.left, r.top, r.right, r.bottom

        vx = self._user32.GetSystemMetrics(76)  # SM_XVIRTUALSCREEN
        vy = self._user32.GetSystemMetrics(77)  # SM_YVIRTUALSCREEN
        vw = max(1, self._user32.GetSystemMetrics(78))  # SM_CXVIRTUALSCREEN
        vh = max(1, self._user32.GetSystemMetrics(79))  # SM_CYVIRTUALSCREEN
        return pt.x, pt.y, vx, vy, vx + vw, vy + vh

    def _compute_transform(self, level: float) -> tuple:
        if level <= 1.0:
            return 0, 0, (0, 0)
        cx, cy, left, top, right, bottom = self._get_cursor_and_monitor_bounds()
        width = max(1, right - left)
        height = max(1, bottom - top)
        view_w = width / level
        view_h = height / level
        max_x = max(float(left), float(right) - view_w)
        max_y = max(float(top), float(bottom) - view_h)
        ox = int(round(max(float(left), min(max_x, float(cx) - view_w / 2.0))))
        oy = int(round(max(float(top), min(max_y, float(cy) - view_h / 2.0))))
        return ox, oy, (cx, cy)

    def _read_actual_transform(self) -> None:
        if not self._mag_initialized or self._mag is None:
            return
        lvl = ctypes.c_float(1.0)
        ox = ctypes.c_int(0)
        oy = ctypes.c_int(0)
        if self._mag.MagGetFullscreenTransform(ctypes.byref(lvl), ctypes.byref(ox), ctypes.byref(oy)):
            self._actual_level = round(float(lvl.value), 3)
            self._actual_offset = (int(ox.value), int(oy.value))

    def _apply_transform_on_worker(self, level: float, force: bool = False) -> bool:
        if not self._init_win_apis():
            return False

        if level <= 1.0:
            if force or self._actual_level > 1.01 or self._last_offset != (0, 0):
                ctypes.set_last_error(0)
                ok = bool(self._mag.MagSetFullscreenTransform(ctypes.c_float(1.0), 0, 0))
                if not ok:
                    self._last_error = ctypes.get_last_error()
                    return False
                self._mag.MagShowSystemCursor(True)
                self._last_offset = (0, 0)
                self._last_cursor = None
                self._read_actual_transform()
            return True

        ox, oy, cur = self._compute_transform(level)
        if not force and cur == self._last_cursor and (ox, oy) == self._last_offset:
            return True

        if force:
            # 避免系统内置 Magnify.exe 与原生 DWM 全屏放大冲突
            self._close_system_magnify_window()

        ctypes.set_last_error(0)
        ok = bool(self._mag.MagSetFullscreenTransform(ctypes.c_float(level), ctypes.c_int(ox), ctypes.c_int(oy)))
        if not ok:
            self._last_error = ctypes.get_last_error()
            return False

        self._mag.MagShowSystemCursor(True)
        self._last_offset = (ox, oy)
        self._last_cursor = cur
        if force:
            self._read_actual_transform()
        return True

    def _worker_loop(self) -> None:
        last_applied_level = 1.0
        while not self._stop_event.is_set():
            with self._lock:
                target = self._target_level
                force = self._force_apply
                seq = self._pending_seq
                engine = self._engine
                self._force_apply = False

            if engine == "mag_api":
                if target > 1.0 or force or last_applied_level > 1.0:
                    ok = self._apply_transform_on_worker(target, force=force or (target != last_applied_level))
                    if ok:
                        last_applied_level = target
                    else:
                        with self._lock:
                            self._engine = "fallback"
                        self._emit_log(
                            f"原生放大镜接口返回失败（错误码 {self._last_error}），已切换热键兜底模式"
                        )
                        self._run_fallback_for_transition(last_applied_level, target)
                        last_applied_level = target
                elif force:
                    self._read_actual_transform()
            elif force and target <= 1.0:
                self._close_system_magnify_window()

            with self._done_cond:
                if seq > self._done_seq:
                    self._done_seq = seq
                self._done_cond.notify_all()

            with self._lock:
                active_follow = (not self._stop_event.is_set()) and (self._engine == "mag_api") and (self._target_level > 1.0)

            if active_follow:
                self._wake_event.wait(0.016)
            else:
                self._wake_event.wait()
            self._wake_event.clear()

        # 退出工作线程前务必复位屏幕至 1.0x 并反初始化
        if self._mag_initialized and self._mag is not None:
            try:
                self._mag.MagSetFullscreenTransform(ctypes.c_float(1.0), 0, 0)
                self._mag.MagShowSystemCursor(True)
                self._mag.MagUninitialize()
            except Exception:
                pass
            self._mag_initialized = False

    def _run_fallback_for_transition(self, old_level: float, new_level: float) -> None:
        if self._fallback_send_win is None:
            return
        if new_level <= 1.0:
            self._fallback_send_win(VK_ESCAPE)
            time.sleep(0.1)
            self._close_system_magnify_window()
        elif new_level > old_level:
            self._fallback_launch_or_step(VK_OEM_PLUS, is_initial=(old_level <= 1.0))
        else:
            self._fallback_send_win(VK_OEM_MINUS)

    def _fallback_launch_or_step(self, vk: int, is_initial: bool = False) -> None:
        if self._fallback_send_win is not None:
            self._fallback_send_win(vk)
        if is_initial and self._user32 is not None:
            time.sleep(0.25)
            if not self._user32.FindWindowW("MagUIClass", None):
                try:
                    ctypes.windll.shell32.ShellExecuteW(None, "open", "magnify.exe", None, None, 1)
                except Exception:
                    pass

    def _dispatch_and_wait(self, timeout: float = 0.6) -> dict:
        if self.dry_run:
            self._actual_level = self._target_level
            return self.get_snapshot()

        with self._lock:
            self._pending_seq += 1
            target_seq = self._pending_seq
            self._force_apply = True
            self._wake_event.set()

        deadline = time.monotonic() + timeout
        with self._done_cond:
            while self._done_seq < target_seq:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self._done_cond.wait(timeout=remaining)

        return self.get_snapshot()

    def zoom_in(self) -> dict:
        with self._lock:
            old_level = self._target_level
            if self._level_index < len(ZOOM_LEVELS) - 1:
                self._level_index += 1
            self._target_level = ZOOM_LEVELS[self._level_index]
            new_level = self._target_level
            engine = self._engine

        if engine == "fallback":
            self._fallback_launch_or_step(VK_OEM_PLUS, is_initial=(old_level <= 1.0))
            return self.get_snapshot()

        snap = self._dispatch_and_wait()
        if snap["engine"] == "fallback" and engine != "fallback":
            # 工作线程已在首次失败时自动完成兜底动作
            return snap
        return snap

    def zoom_out(self) -> dict:
        with self._lock:
            if self._level_index > 0:
                self._level_index -= 1
            self._target_level = ZOOM_LEVELS[self._level_index]
            new_level = self._target_level
            engine = self._engine

        if engine == "fallback":
            if self._fallback_send_win is not None:
                self._fallback_send_win(VK_OEM_MINUS if new_level > 1.0 else VK_ESCAPE)
            return self.get_snapshot()

        return self._dispatch_and_wait()

    def zoom_close(self) -> dict:
        with self._lock:
            self._level_index = 0
            self._target_level = ZOOM_LEVELS[0]
            self._last_cursor = None
            engine = self._engine

        if engine == "fallback":
            if self._fallback_send_win is not None:
                self._fallback_send_win(VK_ESCAPE)
            self._close_system_magnify_window()
            return self.get_snapshot()

        return self._dispatch_and_wait()

    def get_snapshot(self) -> dict:
        with self._lock:
            return {
                "level": self._target_level,
                "actual_level": self._actual_level,
                "offset": list(self._actual_offset),
                "engine": self._engine,
                "last_error": self._last_error,
            }

    def get_status(self) -> dict:
        snap = self.get_snapshot()
        if snap["engine"] == "fallback":
            active = snap["level"] > 1.0 and bool(
                self._user32 and self._user32.FindWindowW("MagUIClass", None)
            )
        else:
            active = snap["actual_level"] > 1.01
        return {**snap, "active": active}

    def shutdown(self) -> None:
        if self.dry_run:
            return
        with self._lock:
            self._level_index = 0
            self._target_level = ZOOM_LEVELS[0]
        self._stop_event.set()
        self._wake_event.set()
        if self._worker_thread is not None and self._worker_thread.is_alive():
            self._worker_thread.join(timeout=1.5)


class TextInputResult(IntEnum):
    REJECTED = 0
    SENT = 1
    TEXT_ONLY = 2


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
        self._info_log_cb = None

        if not self.dry_run:
            self._user32 = ctypes.WinDLL("user32", use_last_error=True)
            self._user32.SendInput.argtypes = (
                ctypes.c_uint,
                ctypes.POINTER(INPUT),
                ctypes.c_int,
            )
            self._user32.SendInput.restype = ctypes.c_uint
            self._user32.GetForegroundWindow.argtypes = ()
            self._user32.GetForegroundWindow.restype = wintypes.HWND
            self._user32.GetShellWindow.argtypes = ()
            self._user32.GetShellWindow.restype = wintypes.HWND
            self._user32.GetDesktopWindow.argtypes = ()
            self._user32.GetDesktopWindow.restype = wintypes.HWND
            self._user32.GetClassNameW.argtypes = (wintypes.HWND, wintypes.LPWSTR, ctypes.c_int)
            self._user32.GetClassNameW.restype = ctypes.c_int
            self._user32.PostMessageW.argtypes = (wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)
            self._user32.PostMessageW.restype = wintypes.BOOL

        self.magnifier = WindowsMagnifierController(
            dry_run=self.dry_run,
            fallback_send_win=self._send_win_shortcut,
            log_cb=lambda msg: self._info_log_cb(msg) if self._info_log_cb else None,
        )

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

    def _make_key_input(self, virtual_key: int, flags: int = 0) -> INPUT:
        inp = INPUT()
        inp.type = INPUT_KEYBOARD
        inp.ki.wVk = virtual_key
        if not self.dry_run and self._user32 is not None:
            try:
                inp.ki.wScan = self._user32.MapVirtualKeyW(virtual_key, 0) & 0xFFFF
            except Exception:
                inp.ki.wScan = 0
        inp.ki.dwFlags = flags
        return inp

    def _send_control_shortcut(self, virtual_key: int) -> bool:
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
            return sent == 4

    def copy(self) -> None:
        self._send_control_shortcut(VK_C)

    def paste(self) -> bool:
        return self._send_control_shortcut(VK_V)

    def undo(self) -> None:
        self._send_control_shortcut(VK_Z)

    def send_text(self, text: str, *, press_enter: bool = False) -> TextInputResult:
        if not isinstance(text, str) or not text or "\0" in text:
            return TextInputResult.REJECTED
        try:
            if len(text.encode("utf-8")) > REMOTE_TEXT_MAX_BYTES:
                return TextInputResult.REJECTED
            # Win32 编辑控件以 CR 表示换行，Unicode 输入无需切换输入法或剪贴板。
            utf16 = text.replace("\r\n", "\r").replace("\n", "\r").encode("utf-16-le")
        except UnicodeError:
            return TextInputResult.REJECTED

        inputs = []
        for (code_unit,) in struct.iter_unpack("<H", utf16):
            down = INPUT()
            down.type = INPUT_KEYBOARD
            down.ki = KEYBDINPUT(0, code_unit, KEYEVENTF_UNICODE, 0, 0)
            up = INPUT()
            up.type = INPUT_KEYBOARD
            up.ki = KEYBDINPUT(0, code_unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP, 0, 0)
            inputs.extend((down, up))

        text_events = len(inputs)
        if press_enter:
            inputs.extend((
                self._make_key_input(VK_RETURN),
                self._make_key_input(VK_RETURN, KEYEVENTF_KEYUP),
            ))

        with self._state_lock:
            # 一次提交文字和回车，避免其他输入插入它们之间。
            sent = self._send_inputs(*inputs)
            if sent % 2:
                self._send_inputs(inputs[sent])
        if sent < text_events:
            return TextInputResult.REJECTED
        if press_enter and sent == text_events:
            return TextInputResult.TEXT_ONLY
        return TextInputResult.SENT

    def backspace(self) -> None:
        key_up = self._make_key_input(VK_BACK, KEYEVENTF_KEYUP)
        with self._state_lock:
            if self._send_inputs(self._make_key_input(VK_BACK), key_up) == 1:
                self._send_inputs(key_up)

    def open_start_menu(self) -> None:
        win_down = self._make_key_input(VK_LWIN, KEYEVENTF_EXTENDEDKEY)
        win_up = self._make_key_input(VK_LWIN, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP)
        with self._state_lock:
            if self._send_inputs(win_down, win_up) == 1:
                self._send_inputs(win_up)

    def close_active_window(self) -> None:
        """Ask only the foreground window to close, preserving its normal save prompt."""
        if self.dry_run or self._user32 is None:
            return
        api = self._user32
        hwnd = api.GetForegroundWindow()
        if not hwnd or hwnd in (api.GetShellWindow(), api.GetDesktopWindow()):
            return
        class_name = ctypes.create_unicode_buffer(256)
        if not api.GetClassNameW(hwnd, class_name, len(class_name)):
            return
        if class_name.value.casefold() in {"progman", "workerw", "shell_traywnd", "shell_secondarytraywnd"}:
            return
        # Do not close a window that lost focus while being checked.
        if api.GetForegroundWindow() == hwnd:
            api.PostMessageW(hwnd, WM_CLOSE, 0, 0)

    def _send_win_shortcut(self, virtual_key: int) -> None:
        """分步带扫描码发送 Win + 组合键（兜底控制 Windows 系统放大镜），内置防卡键释放。"""
        win_down = self._make_key_input(VK_LWIN, KEYEVENTF_EXTENDEDKEY)
        win_up = self._make_key_input(VK_LWIN, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP)
        key_down = self._make_key_input(virtual_key, 0)
        key_up = self._make_key_input(virtual_key, KEYEVENTF_KEYUP)
        with self._state_lock:
            try:
                self._send_inputs(win_down)
                time.sleep(0.025)
                self._send_inputs(key_down)
                time.sleep(0.025)
                self._send_inputs(key_up)
                time.sleep(0.025)
            finally:
                self._send_inputs(win_up)

    def zoom_in(self) -> dict:
        """开启全屏放大镜或继续放大一档。"""
        return self.magnifier.zoom_in()

    def zoom_out(self) -> dict:
        """缩小放大镜倍率。"""
        return self.magnifier.zoom_out()

    def zoom_close(self) -> dict:
        """关闭放大镜并恢复 100% 原始画面。"""
        return self.magnifier.zoom_close()

    def get_zoom_status(self) -> dict:
        return self.magnifier.get_status()

    def shutdown(self) -> None:
        self.magnifier.shutdown()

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
    放行端口：UDP 50000、UDP 50002、UDP 50003、TCP 50001。
    返回 (ok: bool, message: str)
    """
    if platform.system() != "Windows":
        return False, "当前系统不是 Windows，无法添加 Windows 防火墙规则。"

    commands = [
        'netsh advfirewall firewall delete rule name="WifiTouchMouse UDP Move" >nul 2>&1',
        'netsh advfirewall firewall delete rule name="WifiTouchMouse UDP Discover" >nul 2>&1',
        'netsh advfirewall firewall delete rule name="WifiTouchMouse TCP Click" >nul 2>&1',
        'netsh advfirewall firewall delete rule name="WifiTouchMouse UDP Mic" >nul 2>&1',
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
        (
            f'netsh advfirewall firewall add rule name="WifiTouchMouse UDP Mic" '
            f'dir=in action=allow protocol=UDP localport={UDP_MIC_PORT} profile=any'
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
            for del_cmd in commands[:4]:
                subprocess.run(
                    ["cmd.exe", "/c", del_cmd],
                    capture_output=True,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
            res = subprocess.run(
                ["cmd.exe", "/c", " && ".join(commands[4:])],
                capture_output=True,
                text=True,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            if res.returncode == 0:
                return True, "防火墙规则已成功放行（UDP 50000/50002/50003, TCP 50001）。"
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
            return True, "已请求管理员权限并执行防火墙放行（UDP 50000/50002/50003, TCP 50001）。"
        return False, "未能获取管理员权限（用户取消或被系统阻止）。"
    except Exception as exc:
        return False, f"请求提权失败：{exc}"


# ============================================================================
# Windows 原生 BLE GATT 蓝牙鼠标接收服务（基于 WinRT）
# ============================================================================


class BleMouseService:
    """Windows 10/11 原生 BLE Peripheral (GATT Server)，供 iPhone 蓝牙直连控制。"""

    def __init__(self, server: "WifiMouseServer"):
        self.server = server
        self._thread = None
        self._loop = None
        self._stop_async_event = None
        self._provider = None
        self._move_char = None
        self._cmd_char = None
        self._info_char = None
        self._tokens = []

        self.available = False
        self.advertising = False
        self.status_text = "未启动"

    def start(self) -> None:
        if platform.system() != "Windows":
            self.status_text = "仅支持 Windows"
            return
        if self._thread is not None and self._thread.is_alive():
            return
        self.status_text = "正在启动蓝牙..."
        self._thread = threading.Thread(target=self._thread_entry, name="BLE-GATT", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        loop = self._loop
        ev = self._stop_async_event
        if loop is not None and ev is not None and not loop.is_closed():
            try:
                loop.call_soon_threadsafe(ev.set)
            except Exception:
                pass
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.0)
        self._thread = None
        self.advertising = False

    def _thread_entry(self) -> None:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        self._loop = loop
        try:
            loop.run_until_complete(self._serve_async())
        except Exception as exc:
            self.status_text = f"蓝牙异常：{exc}"
            self.server._log(f"蓝牙 BLE 服务异常：{exc}")
        finally:
            try:
                pending = asyncio.all_tasks(loop)
                for task in pending:
                    task.cancel()
                if pending:
                    loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
            except Exception:
                pass
            loop.close()
            self._loop = None

    @staticmethod
    def _read_ibuffer(ibuffer) -> bytes:
        from winrt.windows.storage.streams import DataReader

        reader = DataReader.from_buffer(ibuffer)
        length = reader.unconsumed_buffer_length
        if length <= 0:
            return b""
        buf = bytearray(length)
        reader.read_bytes(buf)
        return bytes(buf)

    async def _serve_async(self) -> None:
        try:
            from winrt.windows.devices.bluetooth import BluetoothAdapter, BluetoothError
            from winrt.windows.devices.bluetooth.genericattributeprofile import (
                GattCharacteristicProperties,
                GattLocalCharacteristicParameters,
                GattProtectionLevel,
                GattServiceProvider,
                GattServiceProviderAdvertisingParameters,
                GattWriteOption,
            )
            from winrt.windows.storage.streams import DataWriter
        except ImportError:
            self.available = False
            self.status_text = "未安装 WinRT 蓝牙模块（仅 Wi-Fi）"
            return

        adapter = await BluetoothAdapter.get_default_async()
        if adapter is None or not adapter.is_low_energy_supported:
            self.available = False
            self.status_text = "未检测到 BLE 蓝牙适配器"
            self.server._log("未检测到支持低功耗蓝牙 (BLE) 的适配器，仅启用 Wi-Fi 模式")
            return
        if not adapter.is_peripheral_role_supported:
            self.available = False
            self.status_text = "蓝牙网卡不支持外设广播"
            self.server._log("当前蓝牙网卡不支持 BLE Peripheral 广播角色，仅启用 Wi-Fi 模式")
            return

        self.available = True
        self._stop_async_event = asyncio.Event()

        res = await GattServiceProvider.create_async(uuid.UUID(BLE_SERVICE_UUID))
        if res.error != BluetoothError.SUCCESS or res.service_provider is None:
            self.status_text = f"蓝牙服务创建失败 (错误 {int(res.error)})"
            self.server._log(f"蓝牙 BLE 服务创建失败：error={res.error}（请确认系统蓝牙已开启）")
            return

        provider = res.service_provider
        self._provider = provider
        loop = asyncio.get_running_loop()

        # 1. 高频移动/滚轮通道（WriteWithoutResponse）
        move_params = GattLocalCharacteristicParameters()
        move_params.characteristic_properties = GattCharacteristicProperties.WRITE_WITHOUT_RESPONSE
        move_params.write_protection_level = GattProtectionLevel.PLAIN
        move_res = await provider.service.create_characteristic_async(
            uuid.UUID(BLE_MOVE_CHAR_UUID), move_params
        )
        if move_res.error != BluetoothError.SUCCESS or move_res.characteristic is None:
            self.status_text = "创建蓝牙移动通道失败"
            return
        self._move_char = move_res.characteristic

        # 2. 可靠点击/快捷键通道（Write | WriteWithoutResponse）
        cmd_params = GattLocalCharacteristicParameters()
        cmd_params.characteristic_properties = (
            GattCharacteristicProperties.WRITE
            | GattCharacteristicProperties.WRITE_WITHOUT_RESPONSE
        )
        cmd_params.write_protection_level = GattProtectionLevel.PLAIN
        cmd_res = await provider.service.create_characteristic_async(
            uuid.UUID(BLE_CMD_CHAR_UUID), cmd_params
        )
        if cmd_res.error != BluetoothError.SUCCESS or cmd_res.characteristic is None:
            self.status_text = "创建蓝牙指令通道失败"
            return
        self._cmd_char = cmd_res.characteristic

        # 3. 主机信息与连接订阅通道（Read | Notify）
        info_params = GattLocalCharacteristicParameters()
        info_params.characteristic_properties = (
            GattCharacteristicProperties.READ | GattCharacteristicProperties.NOTIFY
        )
        info_params.read_protection_level = GattProtectionLevel.PLAIN
        info_res = await provider.service.create_characteristic_async(
            uuid.UUID(BLE_INFO_CHAR_UUID), info_params
        )
        if info_res.error != BluetoothError.SUCCESS or info_res.characteristic is None:
            self.status_text = "创建蓝牙信息通道失败"
            return
        self._info_char = info_res.characteristic

        async def _handle_move_write(args, deferral):
            try:
                req = await args.get_request_async()
                if req is None:
                    return
                raw = self._read_ibuffer(req.value)
                if raw:
                    self.server.handle_ble_move_bytes(raw)
                if req.option == GattWriteOption.WRITE_WITH_RESPONSE:
                    req.respond()
            except Exception:
                pass
            finally:
                try:
                    deferral.complete()
                except Exception:
                    pass

        async def _handle_cmd_write(args, deferral):
            try:
                req = await args.get_request_async()
                if req is None:
                    return
                raw = self._read_ibuffer(req.value)
                reply = None
                if raw:
                    if raw[0] == BLE_TEXT_PACKET:
                        reply = self.server.handle_ble_text_packet(raw)
                    else:
                        text = raw.decode("utf-8", errors="ignore").strip()
                        if text:
                            reply = self.server.handle_ble_command(text)
                if req.option == GattWriteOption.WRITE_WITH_RESPONSE:
                    req.respond()
                if reply is not None and self._info_char is not None:
                    writer = DataWriter()
                    writer.write_bytes(reply)
                    await self._info_char.notify_value_async(writer.detach_buffer())
            except Exception:
                pass
            finally:
                try:
                    deferral.complete()
                except Exception:
                    pass

        async def _handle_info_read(args, deferral):
            try:
                req = await args.get_request_async()
                if req is None:
                    return
                info_json = json.dumps(
                    {
                        "service": SERVICE_NAME,
                        "hostname": self.server.hostname,
                        "version": APP_VERSION,
                        "keyboard_input": True,
                        "text_enter": True,
                        "zoom_active": self.server.mouse.get_zoom_status()["active"],
                    },
                    ensure_ascii=False,
                ).encode("utf-8")
                writer = DataWriter()
                writer.write_bytes(info_json)
                req.respond_with_value(writer.detach_buffer())
            except Exception:
                pass
            finally:
                try:
                    deferral.complete()
                except Exception:
                    pass

        def _on_move_write_cb(_sender, args):
            deferral = args.get_deferral()
            try:
                loop.call_soon_threadsafe(asyncio.create_task, _handle_move_write(args, deferral))
            except Exception:
                try:
                    deferral.complete()
                except Exception:
                    pass

        def _on_cmd_write_cb(_sender, args):
            deferral = args.get_deferral()
            try:
                loop.call_soon_threadsafe(asyncio.create_task, _handle_cmd_write(args, deferral))
            except Exception:
                try:
                    deferral.complete()
                except Exception:
                    pass

        def _on_info_read_cb(_sender, args):
            deferral = args.get_deferral()
            try:
                loop.call_soon_threadsafe(asyncio.create_task, _handle_info_read(args, deferral))
            except Exception:
                try:
                    deferral.complete()
                except Exception:
                    pass

        def _on_subscribed_changed(sender, _args):
            try:
                count = len(sender.subscribed_clients)
                if count > 0:
                    self.server.on_ble_connected()
                else:
                    self.server.on_ble_disconnected()
            except Exception:
                pass

        self._move_char.add_write_requested(_on_move_write_cb)
        self._cmd_char.add_write_requested(_on_cmd_write_cb)
        self._info_char.add_read_requested(_on_info_read_cb)
        self._info_char.add_subscribed_clients_changed(_on_subscribed_changed)

        adv_params = GattServiceProviderAdvertisingParameters()
        adv_params.is_connectable = True
        adv_params.is_discoverable = True
        provider.start_advertising(adv_params)

        self.advertising = True
        self.status_text = "广播中（手机可直接蓝牙连接）"
        self.server._log("蓝牙 BLE 服务已启动并开始广播（支持免 Wi-Fi 蓝牙直连）")

        try:
            await self._stop_async_event.wait()
        finally:
            self.advertising = False
            try:
                provider.stop_advertising()
            except Exception:
                pass
            self._provider = None
            self._move_char = None
            self._cmd_char = None
            self._info_char = None
            self.status_text = "已停止"


# ============================================================================
# 网络服务端核心（UDP 发现 + UDP 移动/滚轮 + TCP 点击 + BLE 蓝牙直连）
# ============================================================================


class WifiMouseServer:
    def __init__(
        self,
        udp_move_port: int = UDP_MOVE_PORT,
        tcp_click_port: int = TCP_CLICK_PORT,
        udp_discover_port: int = UDP_DISCOVER_PORT,
        udp_mic_port: int = UDP_MIC_PORT,
        dry_run: bool = False,
        enable_ble: bool = True,
    ):
        self.udp_move_port = udp_move_port
        self.tcp_click_port = tcp_click_port
        self.udp_discover_port = udp_discover_port
        self.udp_mic_port = udp_mic_port
        self.enable_ble = enable_ble
        self.mouse = WindowsMouseController(dry_run=dry_run)
        self.hostname = socket.gethostname()
        self.ble = BleMouseService(self) if enable_ble else None

        self._stop_event = threading.Event()
        self._threads = []
        self._sockets = []
        self._lock = threading.Lock()

        # 连接状态与统计（供 GUI 读取）
        self.connected_client_ip = None
        self.connected_device_name = None
        self.ble_connected = False
        self.ble_device_name = None
        self.last_activity_ts = 0.0
        self.packet_count = 0
        self.udp_move_count = 0
        self.udp_raw_count = 0
        self.tcp_click_count = 0
        self._last_send_err_log_ts = 0.0
        self.active_tcp_conn = None
        self._ble_text_transfers = {}
        self._ble_text_finished = deque(maxlen=64)
        self.screen_session = ScreenSession(log_cb=self._log) if ScreenSession is not None else None
        self.status_log = queue.Queue(maxsize=200)
        self.mic = mic_receiver.WirelessMicReceiver(
            udp_port=self.udp_mic_port,
            log_cb=self._log,
            allowed_ip_getter=lambda: self.connected_client_ip,
            dry_run=dry_run,
        )
        self.clipboard = None
        if not self.mouse.dry_run and image_paste.Image is not None:
            try:
                self.clipboard = image_paste.WindowsClipboard()
            except (AttributeError, OSError) as exc:
                self._log(f"无法初始化发图功能：{exc}")
        self.mouse._on_send_error = self._handle_send_error
        self.mouse._info_log_cb = self._log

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
            f"服务已启动：UDP {self.udp_move_port} / TCP {self.tcp_click_port} / "
            f"发现 UDP {self.udp_discover_port} / 麦克风 UDP {self.udp_mic_port}"
        )
        try:
            self.mic.start_listener()
        except OSError as exc:
            self._log(f"警告：无线麦克风 UDP {self.udp_mic_port} 启动失败：{exc}")
        if self.ble is not None:
            self.ble.start()

    def stop(self) -> None:
        self._stop_event.set()
        self.mic.stop_listener()
        if self.ble is not None:
            self.ble.stop()
        self.mouse.release_all_buttons()
        self.mouse.shutdown()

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
                    "mic_port": self.udp_mic_port,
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
        screen_ready = bool(
            SCREEN_CAPTURE_AVAILABLE and self.screen_session is not None and not self.mouse.dry_run
        )
        try:
            mic_status = self.mic.get_status(refresh=True)
            welcome = {
                "cmd": "welcome",
                "screen_v1": screen_ready,
                "screen_v2": screen_ready,
                "image_paste_v1": self.clipboard is not None,
                "mic_v1": True,
                "mic_port": self.udp_mic_port,
                "mic_available": mic_status["available"],
                "mic_device": mic_status["device"],
                "mic_active": mic_status["active"],
                "hostname": self.hostname,
                "version": APP_VERSION,
                "keyboard_input": True,
                "text_enter": True,
                "zoom_active": self.mouse.get_zoom_status()["active"],
            }
            conn.sendall((json.dumps(welcome, ensure_ascii=False) + "\n").encode("utf-8"))
        except OSError:
            pass

        buffer = bytearray()
        upload = None
        try:
            conn.settimeout(1.0)
            while self._current_client(conn):
                if upload is not None:
                    upload.check_timeout()
                try:
                    chunk = conn.recv(image_paste.CHUNK_BYTES)
                except socket.timeout:
                    continue
                if not chunk:
                    if upload is not None:
                        raise image_paste.FrameError("truncated")
                    break

                buffer.extend(chunk)
                while self._current_client(conn):
                    end = buffer.find(b"\n")
                    if end > 65536 or (end < 0 and len(buffer) > 65536):
                        raise image_paste.FrameError("invalid")
                    if end < 0:
                        break
                    line = buffer[:end].decode("utf-8").strip()
                    del buffer[:end + 1]
                    cmd, msg = self._parse_control_line(line)
                    if cmd != "image_paste":
                        if cmd:
                            self._dispatch_control_command(cmd, msg, conn=conn)
                        continue

                    # Never split or UTF-8 decode the binary body. A following command
                    # can share the same recv() as the tail of this frame.
                    if upload is None:
                        target = self.clipboard.user.GetForegroundWindow() if self.clipboard else None
                        upload = image_paste.ImageUpload(msg.get("id"), target)
                    if self.clipboard is None:
                        raise image_paste.FrameError("unavailable")
                    if upload.receive(msg, conn, buffer):
                        self._finish_image(conn, upload)
                        upload = None
        except image_paste.FrameError as exc:
            # Invalid lengths/timeouts lose framing. Reconnect instead of interpreting
            # arbitrary image bytes as keystrokes.
            if upload is not None and self._current_client(conn):
                self._image_reply(conn, upload.id, str(exc))
        except (OSError, UnicodeError):
            pass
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
                self.mic.stop_stream()
                if self.mouse.release_all_buttons():
                    self._log("连接断开，已自动释放按住的鼠标按键（防卡键）")
                self._log(f"手机已断开：{client_ip}")

    def _current_client(self, conn):
        return self.active_tcp_conn is conn and not self._stop_event.is_set()

    def _image_reply(self, conn, request_id, reason):
        self._send_tcp_reply(conn, {
            "cmd": "image_paste_result", "id": request_id, "ok": not reason, "reason": reason,
        })

    def _finish_image(self, conn, upload):
        self.packet_count += 1
        self.last_activity_ts = time.time()
        try:
            reason = self.clipboard.paste(upload, self.mouse.paste, lambda: self._current_client(conn))
        except Exception as exc:
            self._log(f"发图处理异常：{type(exc).__name__}")
            reason = "failed"
        if self._current_client(conn):
            self._image_reply(conn, upload.id, reason)
            if not reason:
                self._log(f"收到手机图片（{max(1, upload.size // 1024)} KB），已执行粘贴")

    def on_ble_connected(self, device_name: str = "") -> None:
        log_new = False
        with self._lock:
            if not self.ble_connected:
                self.ble_connected = True
                log_new = True
            if device_name:
                self.ble_device_name = device_name[:32]
            elif not self.ble_device_name:
                self.ble_device_name = "iPhone"
        if log_new:
            self._log(f"手机已通过蓝牙连接：{self.ble_device_name}")

    def on_ble_disconnected(self) -> None:
        was_connected = False
        dev = None
        with self._lock:
            self._ble_text_transfers.clear()
            if self.ble_connected:
                was_connected = True
                dev = self.ble_device_name or "iPhone"
                self.ble_connected = False
                self.ble_device_name = None
        if was_connected:
            if self.mouse.release_all_buttons():
                self._log("蓝牙连接断开，已自动释放按住的鼠标按键（防卡键）")
            self._log(f"手机蓝牙已断开：{dev}")

    def handle_ble_move_bytes(self, raw: bytes) -> None:
        """解析 BLE 移动/滚轮数据包（优先 5 字节紧凑二进制，兼容 JSON）。"""
        if not raw:
            return
        with self._lock:
            if not self.ble_connected:
                self.ble_connected = True
                if not self.ble_device_name:
                    self.ble_device_name = "iPhone"
        try:
            handled = False
            if len(raw) >= 5 and raw[0] in (1, 2):
                opcode = raw[0]
                v1, v2 = struct.unpack_from("<hh", raw, 1)
                if opcode == 1:
                    self.mouse.move(v1, v2)
                    handled = True
                elif opcode == 2:
                    if v1 != 0:
                        self.mouse.scroll(v1)
                    if v2 != 0:
                        self.mouse.hscroll(v2)
                    handled = True
            elif raw[0] == ord("{"):
                msg = json.loads(raw.decode("utf-8", errors="ignore"))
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
            if handled:
                self.udp_move_count += 1
                self.packet_count += 1
                self.last_activity_ts = time.time()
        except Exception:
            pass

    def handle_ble_text_packet(self, packet: bytes) -> Optional[bytes]:
        if not 9 <= len(packet) <= 512:
            return None

        # 标记、请求 ID、序号、标志、原始 UTF-8 字节。标志 3 表示收尾并回车。
        request_id = packet[1:5]
        sequence = int.from_bytes(packet[5:7], "big")
        flags = packet[7]
        final = flags in (1, 3)
        payload = packet[8:]
        reply_prefix = bytes((BLE_TEXT_PACKET,)) + request_id

        with self._lock:
            if request_id in self._ble_text_finished:
                return None
            now = time.monotonic()
            if sequence == 0:
                self._ble_text_transfers = {
                    key: transfer for key, transfer in self._ble_text_transfers.items()
                    if transfer[0] > now
                }
                if len(self._ble_text_transfers) < 8:
                    self._ble_text_transfers.setdefault(request_id, (now + 60, 0, bytearray()))
            transfer = self._ble_text_transfers.pop(request_id, None)
            if transfer is None or transfer[0] <= now or sequence != transfer[1]:
                return reply_prefix + b"\0" if final else None
            deadline, _, received = transfer
            if flags not in (0, 1, 3) or len(received) + len(payload) > REMOTE_TEXT_MAX_BYTES:
                return reply_prefix + b"\0"
            received.extend(payload)
            if not final:
                self._ble_text_transfers[request_id] = (deadline, sequence + 1, received)
                return None
            self._ble_text_finished.append(request_id)

        try:
            text = received.decode("utf-8")
        except UnicodeError:
            return reply_prefix + b"\0"
        result = self.mouse.send_text(text, press_enter=flags == 3)
        return reply_prefix + bytes((result,))

    def handle_ble_command(self, line: str) -> Optional[bytes]:
        """处理 BLE 可靠控制通道发来的点击、快捷键、握手与断开指令。"""
        cmd, msg = self._parse_control_line(line)
        if cmd and cmd != "image_paste":
            return self._dispatch_control_command(cmd, msg, is_ble=True)
        return None

    @staticmethod
    def _parse_control_line(line: str) -> tuple:
        if not line.startswith("{"):
            return line, {}
        try:
            msg = json.loads(line)
            return msg.get("cmd") or msg.get("t") or "", msg
        except (ValueError, RecursionError):
            return "", {}

    def _dispatch_control_command(self, cmd: str, msg: dict, conn=None, is_ble: bool = False) -> Optional[bytes]:
        if is_ble and cmd != "bye":
            with self._lock:
                if not self.ble_connected:
                    self.ble_connected = True
                    if not self.ble_device_name:
                        self.ble_device_name = "iPhone"

        self.packet_count += 1
        self.last_activity_ts = time.time()

        if cmd in ("screen_grab", "screen_pair", "screen_take"):
            if not is_ble and conn is not None and self.screen_session is not None and not self.mouse.dry_run:
                def push(data):
                    conn.sendall((json.dumps(data) + "\n").encode("utf-8"))

                self.screen_session.handle(
                    msg,
                    push,
                    lambda: self.active_tcp_conn is conn and not self._stop_event.is_set(),
                )
            return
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
        elif cmd == "undo":
            self.tcp_click_count += 1
            self.mouse.undo()
        elif cmd in ("input_text", "input_text_enter") and conn is not None:
            request_id = msg.get("id")
            if isinstance(request_id, str) and 1 <= len(request_id) <= 10 and request_id.isascii() and request_id.isdigit():
                result = self.mouse.send_text(msg.get("text"), press_enter=cmd == "input_text_enter")
                reply = {"cmd": "input_text_result", "id": request_id, "ok": result == TextInputResult.SENT}
                if result == TextInputResult.TEXT_ONLY:
                    reply["text_only"] = True
                self._send_tcp_reply(conn, reply)
        elif cmd == "backspace":
            self.tcp_click_count += 1
            self.mouse.backspace()
        elif cmd == "open_start_menu":
            self.tcp_click_count += 1
            self.mouse.open_start_menu()
        elif cmd == "close_active_window":
            self.tcp_click_count += 1
            self.mouse.close_active_window()
        elif cmd == "zoom_in":
            self.tcp_click_count += 1
            snap = self.mouse.zoom_in()
            engine_label = "原生 DWM 引擎" if snap.get("engine") == "mag_api" else "热键兜底模式"
            self._log(f"放大镜：放大至 {snap.get('level', 1.0):.1f}x（{engine_label}）")
        elif cmd == "zoom_out":
            self.tcp_click_count += 1
            snap = self.mouse.zoom_out()
            if snap.get("level", 1.0) <= 1.0:
                self._log("放大镜：已恢复 1.0x 正常比例")
            else:
                self._log(f"放大镜：缩小至 {snap.get('level', 1.0):.1f}x")
        elif cmd == "zoom_close":
            self.tcp_click_count += 1
            self.mouse.zoom_close()
            self._log("放大镜：已关闭并恢复 1.0x")
        elif cmd == "zoom_status":
            if conn is not None:
                snap = self.mouse.get_zoom_status()
                resp = {"cmd": "zoom_status", **snap}
                self._send_tcp_reply(conn, resp)
        elif cmd == "mic_status" and not is_ble and conn is not None:
            status = self.mic.get_status(refresh=True)
            self._send_tcp_reply(conn, {"cmd": "mic_status", **status})
        elif cmd == "mic_start" and not is_ble and conn is not None:
            ok, status = self.mic.start_stream()
            self._send_tcp_reply(conn, {"cmd": "mic_status", "ok": ok, **status})
        elif cmd == "mic_stop" and not is_ble and conn is not None:
            status = self.mic.stop_stream()
            self._send_tcp_reply(conn, {"cmd": "mic_status", "ok": True, **status})
        elif cmd == "release_all":
            self.mouse.release_all_buttons()
        elif cmd == "hello":
            device = str(msg.get("device", "")).strip()
            if is_ble:
                self.on_ble_connected(device or "iPhone")
                if device:
                    self._log(f"蓝牙设备握手完成：{device}")
            elif device:
                with self._lock:
                    self.connected_device_name = device[:32]
                self._log(f"设备握手完成：{device}")
        elif cmd == "bye":
            if is_ble:
                self.on_ble_disconnected()
        elif cmd == "ping":
            if conn is not None:
                try:
                    conn.sendall(b'{"cmd":"pong"}\n')
                except OSError:
                    pass

        if is_ble and cmd in ("zoom_in", "zoom_out", "zoom_close"):
            return bytes((BLE_ZOOM_STATUS_PACKET, self.mouse.get_zoom_status()["active"]))
        return None

    @staticmethod
    def _send_tcp_reply(conn: socket.socket, response: dict) -> None:
        try:
            conn.sendall((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
        except OSError:
            pass

    def get_snapshot(self) -> dict:
        with self._lock:
            wifi_connected = self.connected_client_ip is not None
            ble_connected = self.ble_connected
            return {
                "connected": wifi_connected or ble_connected,
                "wifi_connected": wifi_connected,
                "ble_connected": ble_connected,
                "ble_available": bool(self.ble and self.ble.available),
                "ble_advertising": bool(self.ble and self.ble.advertising),
                "ble_status_text": self.ble.status_text if self.ble else "已禁用",
                "ble_device_name": self.ble_device_name,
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


# ============================================================================
# Windows 原生系统托盘图标（纯 ctypes，零第三方依赖）
# ============================================================================


def _find_app_icon_path() -> str:
    """查找项目或打包目录中的 app_icon.ico。"""
    candidates = []
    meipass = getattr(sys, "_MEIPASS", None)
    if meipass:
        candidates.append(os.path.join(meipass, "app_icon.ico"))
    script_dir = os.path.dirname(os.path.abspath(__file__))
    candidates.extend([
        os.path.join(script_dir, "app_icon.ico"),
        os.path.join(os.path.dirname(script_dir), "app_icon.ico"),
        os.path.join(os.path.dirname(os.path.abspath(sys.executable)), "app_icon.ico"),
    ])
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return ""


def _create_fallback_hicon_bytes(size: int = 32) -> bytes:
    """生成 32x32 32-bit BGRA 内存图标（深海蓝圆角底 + 冰蓝光标箭头，零外部依赖）。"""
    # BITMAPINFOHEADER (40 bytes), biHeight = size * 2 (XOR + AND mask)
    header = struct.pack(
        "<IiiHHIIiiII",
        40,
        size,
        size * 2,
        1,
        32,
        0,
        size * size * 4,
        0,
        0,
        0,
        0,
    )

    # 简单多边形点内判断（冰蓝光标箭头）
    arrow = [
        (9.5, 6.5),
        (24.0, 18.5),
        (17.5, 19.0),
        (20.5, 25.0),
        (17.2, 26.5),
        (14.2, 20.5),
        (9.5, 23.5),
    ]

    def _point_in_poly(px: float, py: float, poly: list) -> bool:
        inside = False
        j = len(poly) - 1
        for i in range(len(poly)):
            xi, yi = poly[i]
            xj, yj = poly[j]
            if ((yi > py) != (yj > py)) and (px < (xj - xi) * (py - yi) / (yj - yi + 1e-9) + xi):
                inside = not inside
            j = i
        return inside

    # DIB 像素按自底向上存储（BGRA）
    pixels = bytearray(size * size * 4)
    radius = 7.0
    half = size / 2.0
    for y in range(size):
        dib_y = size - 1 - y
        for x in range(size):
            # 圆角矩形 SDF
            dx = abs((x + 0.5) - half) - (half - 1.5 - radius)
            dy = abs((y + 0.5) - half) - (half - 1.5 - radius)
            dist = ((max(dx, 0.0) ** 2 + max(dy, 0.0) ** 2) ** 0.5) + min(max(dx, dy), 0.0) - radius
            idx = (dib_y * size + x) * 4
            if dist > 0.75:
                # 透明背景
                continue

            alpha = 255 if dist <= -0.5 else int(max(0.0, min(1.0, (0.75 - dist) / 1.25)) * 255)
            # 深海蓝底 + 亮冰蓝描边 + 冰蓝箭头
            if _point_in_poly(x + 0.5, y + 0.5, arrow):
                r, g, b = 166, 234, 255
            elif dist >= -2.1:
                r, g, b = 120, 212, 255
            else:
                t = (x + y) / (2.0 * size)
                r = int(14 + 18 * t)
                g = int(28 + 32 * t)
                b = int(58 + 56 * t)

            pixels[idx] = b
            pixels[idx + 1] = g
            pixels[idx + 2] = r
            pixels[idx + 3] = alpha

    # AND mask: 每行按 32-bit 对齐，全 0 表示完全由 32-bit Alpha 控制透明
    row_bytes = ((size + 31) // 32) * 4
    and_mask = bytes(row_bytes * size)
    return header + bytes(pixels) + and_mask


class WindowsTrayIcon:
    """Windows 原生系统托盘图标：支持左键恢复窗口、右键菜单、动态提示与气泡通知。"""

    WM_NULL = 0x0000
    WM_DESTROY = 0x0002
    WM_CLOSE = 0x0010
    WM_CONTEXTMENU = 0x007B
    WM_LBUTTONUP = 0x0202
    WM_LBUTTONDBLCLK = 0x0203
    WM_RBUTTONUP = 0x0205
    WM_APP = 0x8000
    WM_TRAYICON = WM_APP + 1

    NIM_ADD = 0x00000000
    NIM_MODIFY = 0x00000001
    NIM_DELETE = 0x00000002
    NIF_MESSAGE = 0x00000001
    NIF_ICON = 0x00000002
    NIF_TIP = 0x00000004
    NIF_INFO = 0x00000010
    NIIF_INFO = 0x00000001

    IMAGE_ICON = 1
    LR_LOADFROMFILE = 0x00000010
    LR_DEFAULTSIZE = 0x00000040
    IDI_APPLICATION = 32512

    MF_STRING = 0x00000000
    MF_SEPARATOR = 0x00000800
    TPM_LEFTALIGN = 0x0000
    TPM_BOTTOMALIGN = 0x0020
    TPM_RIGHTBUTTON = 0x0002
    TPM_RETURNCMD = 0x0100

    ID_SHOW = 1001
    ID_COPY_IP = 1002
    ID_RELEASE = 1003
    ID_EXIT = 1004

    def __init__(
        self,
        tooltip: str,
        on_show,
        on_copy_ip,
        on_release_keys,
        on_exit,
    ):
        self._tooltip = tooltip[:127]
        self._on_show = on_show
        self._on_copy_ip = on_copy_ip
        self._on_release_keys = on_release_keys
        self._on_exit = on_exit

        self._hwnd = None
        self._hicon = None
        self._owns_hicon = False
        self._class_name = f"WifiTouchMouseTray_{os.getpid()}_{id(self)}"
        self._wndproc_ref = None
        self._taskbar_created_msg = 0
        self._ready_event = threading.Event()
        self._started = False
        self._stopped = False
        self._thread = None

        self._user32 = None
        self._shell32 = None
        self._kernel32 = None
        self._nid_cls = None
        self._point_cls = None

    @property
    def is_running(self) -> bool:
        return self._started and not self._stopped and self._hwnd is not None

    def start(self, timeout: float = 2.0) -> bool:
        if platform.system() != "Windows":
            return False
        if self._thread is not None:
            return self.is_running
        self._thread = threading.Thread(target=self._run_loop, name="Win32-Tray", daemon=True)
        self._thread.start()
        self._ready_event.wait(timeout=timeout)
        return self.is_running

    def stop(self) -> None:
        if self._stopped:
            return
        self._stopped = True
        hwnd = self._hwnd
        if hwnd and self._user32 is not None:
            try:
                self._user32.PostMessageW(hwnd, self.WM_CLOSE, 0, 0)
            except Exception:
                pass
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=1.5)

    def update_tooltip(self, tooltip: str) -> None:
        self._tooltip = tooltip[:127]
        if not self.is_running or self._shell32 is None or self._nid_cls is None:
            return
        try:
            nid = self._nid_cls()
            nid.cbSize = ctypes.sizeof(self._nid_cls)
            nid.hWnd = self._hwnd
            nid.uID = 1
            nid.uFlags = self.NIF_TIP
            nid.szTip = self._tooltip
            self._shell32.Shell_NotifyIconW(self.NIM_MODIFY, ctypes.byref(nid))
        except Exception:
            pass

    def show_balloon(self, title: str, message: str) -> None:
        if not self.is_running or self._shell32 is None or self._nid_cls is None:
            return
        try:
            nid = self._nid_cls()
            nid.cbSize = ctypes.sizeof(self._nid_cls)
            nid.hWnd = self._hwnd
            nid.uID = 1
            nid.uFlags = self.NIF_INFO
            nid.szInfoTitle = title[:63]
            nid.szInfo = message[:255]
            nid.dwInfoFlags = self.NIIF_INFO
            self._shell32.Shell_NotifyIconW(self.NIM_MODIFY, ctypes.byref(nid))
        except Exception:
            pass

    def _init_win32_apis(self) -> None:
        from ctypes import wintypes

        LRESULT = ctypes.c_ssize_t
        WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)

        class WNDCLASSEXW(ctypes.Structure):
            _fields_ = [
                ("cbSize", wintypes.UINT),
                ("style", wintypes.UINT),
                ("lpfnWndProc", WNDPROC),
                ("cbClsExtra", ctypes.c_int),
                ("cbWndExtra", ctypes.c_int),
                ("hInstance", wintypes.HINSTANCE),
                ("hIcon", wintypes.HICON),
                ("hCursor", wintypes.HANDLE),
                ("hbrBackground", wintypes.HBRUSH),
                ("lpszMenuName", wintypes.LPCWSTR),
                ("lpszClassName", wintypes.LPCWSTR),
                ("hIconSm", wintypes.HICON),
            ]

        class GUID(ctypes.Structure):
            _fields_ = [
                ("Data1", wintypes.DWORD),
                ("Data2", wintypes.WORD),
                ("Data3", wintypes.WORD),
                ("Data4", ctypes.c_ubyte * 8),
            ]

        class NOTIFYICONDATAW(ctypes.Structure):
            _fields_ = [
                ("cbSize", wintypes.DWORD),
                ("hWnd", wintypes.HWND),
                ("uID", wintypes.UINT),
                ("uFlags", wintypes.UINT),
                ("uCallbackMessage", wintypes.UINT),
                ("hIcon", wintypes.HICON),
                ("szTip", wintypes.WCHAR * 128),
                ("dwState", wintypes.DWORD),
                ("dwStateMask", wintypes.DWORD),
                ("szInfo", wintypes.WCHAR * 256),
                ("uVersion", wintypes.UINT),
                ("szInfoTitle", wintypes.WCHAR * 64),
                ("dwInfoFlags", wintypes.DWORD),
                ("guidItem", GUID),
                ("hBalloonIcon", wintypes.HICON),
            ]

        class POINT(ctypes.Structure):
            _fields_ = [("x", wintypes.LONG), ("y", wintypes.LONG)]

        class MSG(ctypes.Structure):
            _fields_ = [
                ("hwnd", wintypes.HWND),
                ("message", wintypes.UINT),
                ("wParam", wintypes.WPARAM),
                ("lParam", wintypes.LPARAM),
                ("time", wintypes.DWORD),
                ("pt", POINT),
            ]

        user32 = ctypes.WinDLL("user32", use_last_error=True)
        shell32 = ctypes.WinDLL("shell32", use_last_error=True)
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

        kernel32.GetModuleHandleW.argtypes = (wintypes.LPCWSTR,)
        kernel32.GetModuleHandleW.restype = wintypes.HMODULE

        user32.RegisterClassExW.argtypes = (ctypes.POINTER(WNDCLASSEXW),)
        user32.RegisterClassExW.restype = wintypes.ATOM
        user32.UnregisterClassW.argtypes = (wintypes.LPCWSTR, wintypes.HINSTANCE)
        user32.UnregisterClassW.restype = wintypes.BOOL
        user32.CreateWindowExW.argtypes = (
            wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
            ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
            wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, wintypes.LPVOID,
        )
        user32.CreateWindowExW.restype = wintypes.HWND
        user32.DestroyWindow.argtypes = (wintypes.HWND,)
        user32.DestroyWindow.restype = wintypes.BOOL
        user32.DefWindowProcW.argtypes = (wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)
        user32.DefWindowProcW.restype = LRESULT
        user32.GetMessageW.argtypes = (ctypes.POINTER(MSG), wintypes.HWND, wintypes.UINT, wintypes.UINT)
        user32.GetMessageW.restype = wintypes.BOOL
        user32.TranslateMessage.argtypes = (ctypes.POINTER(MSG),)
        user32.TranslateMessage.restype = wintypes.BOOL
        user32.DispatchMessageW.argtypes = (ctypes.POINTER(MSG),)
        user32.DispatchMessageW.restype = LRESULT
        user32.PostQuitMessage.argtypes = (ctypes.c_int,)
        user32.PostQuitMessage.restype = None
        user32.PostMessageW.argtypes = (wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)
        user32.PostMessageW.restype = wintypes.BOOL
        user32.RegisterWindowMessageW.argtypes = (wintypes.LPCWSTR,)
        user32.RegisterWindowMessageW.restype = wintypes.UINT
        user32.LoadImageW.argtypes = (
            wintypes.HINSTANCE, wintypes.LPCWSTR, wintypes.UINT,
            ctypes.c_int, ctypes.c_int, wintypes.UINT,
        )
        user32.LoadImageW.restype = wintypes.HANDLE
        user32.LoadIconW.argtypes = (wintypes.HINSTANCE, ctypes.c_void_p)
        user32.LoadIconW.restype = wintypes.HICON
        user32.CreateIconFromResourceEx.argtypes = (
            ctypes.c_char_p, wintypes.DWORD, wintypes.BOOL, wintypes.DWORD,
            ctypes.c_int, ctypes.c_int, wintypes.UINT,
        )
        user32.CreateIconFromResourceEx.restype = wintypes.HICON
        user32.DestroyIcon.argtypes = (wintypes.HICON,)
        user32.DestroyIcon.restype = wintypes.BOOL
        user32.CreatePopupMenu.argtypes = ()
        user32.CreatePopupMenu.restype = wintypes.HMENU
        user32.AppendMenuW.argtypes = (wintypes.HMENU, wintypes.UINT, ctypes.c_size_t, wintypes.LPCWSTR)
        user32.AppendMenuW.restype = wintypes.BOOL
        user32.SetMenuDefaultItem.argtypes = (wintypes.HMENU, wintypes.UINT, wintypes.UINT)
        user32.SetMenuDefaultItem.restype = wintypes.BOOL
        user32.TrackPopupMenu.argtypes = (
            wintypes.HMENU, wintypes.UINT, ctypes.c_int, ctypes.c_int,
            ctypes.c_int, wintypes.HWND, ctypes.c_void_p,
        )
        user32.TrackPopupMenu.restype = wintypes.BOOL
        user32.DestroyMenu.argtypes = (wintypes.HMENU,)
        user32.DestroyMenu.restype = wintypes.BOOL
        user32.SetForegroundWindow.argtypes = (wintypes.HWND,)
        user32.SetForegroundWindow.restype = wintypes.BOOL
        user32.GetCursorPos.argtypes = (ctypes.POINTER(POINT),)
        user32.GetCursorPos.restype = wintypes.BOOL

        shell32.Shell_NotifyIconW.argtypes = (wintypes.DWORD, ctypes.POINTER(NOTIFYICONDATAW))
        shell32.Shell_NotifyIconW.restype = wintypes.BOOL
        shell32.ExtractIconExW.argtypes = (
            wintypes.LPCWSTR,
            ctypes.c_int,
            ctypes.POINTER(wintypes.HICON),
            ctypes.POINTER(wintypes.HICON),
            wintypes.UINT,
        )
        shell32.ExtractIconExW.restype = wintypes.UINT

        self._user32 = user32
        self._shell32 = shell32
        self._kernel32 = kernel32
        self._wndproc_type = WNDPROC
        self._wndclass_cls = WNDCLASSEXW
        self._nid_cls = NOTIFYICONDATAW
        self._point_cls = POINT
        self._msg_cls = MSG

    def _load_tray_icon(self):
        from ctypes import wintypes

        # 1. 优先加载项目或打包目录自带的 app_icon.ico
        ico_path = _find_app_icon_path()
        if ico_path:
            hicon = self._user32.LoadImageW(
                None,
                ico_path,
                self.IMAGE_ICON,
                32,
                32,
                self.LR_LOADFROMFILE,
            )
            if hicon:
                self._owns_hicon = True
                return hicon

        # 2. 若以 PyInstaller 单文件 exe 运行，直接提取 exe 内置的高清图标
        if getattr(sys, "frozen", False):
            try:
                small_icon = wintypes.HICON()
                count = self._shell32.ExtractIconExW(
                    sys.executable, 0, None, ctypes.byref(small_icon), 1
                )
                if count > 0 and small_icon.value:
                    self._owns_hicon = True
                    return small_icon.value
            except Exception:
                pass

        # 3. 内存生成专属冰蓝光标图标
        try:
            dib = _create_fallback_hicon_bytes(32)
            hicon = self._user32.CreateIconFromResourceEx(
                dib, len(dib), True, 0x00030000, 32, 32, 0
            )
            if hicon:
                self._owns_hicon = True
                return hicon
        except Exception:
            pass

        # 4. 兜底使用系统默认应用图标
        self._owns_hicon = False
        return self._user32.LoadIconW(None, ctypes.c_void_p(self.IDI_APPLICATION))

    def _add_notify_icon(self) -> bool:
        nid = self._nid_cls()
        nid.cbSize = ctypes.sizeof(self._nid_cls)
        nid.hWnd = self._hwnd
        nid.uID = 1
        nid.uFlags = self.NIF_MESSAGE | self.NIF_ICON | self.NIF_TIP
        nid.uCallbackMessage = self.WM_TRAYICON
        nid.hIcon = self._hicon
        nid.szTip = self._tooltip
        return bool(self._shell32.Shell_NotifyIconW(self.NIM_ADD, ctypes.byref(nid)))

    def _delete_notify_icon(self) -> None:
        if not self._hwnd or self._shell32 is None:
            return
        try:
            nid = self._nid_cls()
            nid.cbSize = ctypes.sizeof(self._nid_cls)
            nid.hWnd = self._hwnd
            nid.uID = 1
            self._shell32.Shell_NotifyIconW(self.NIM_DELETE, ctypes.byref(nid))
        except Exception:
            pass

    def _show_context_menu(self) -> None:
        hmenu = self._user32.CreatePopupMenu()
        if not hmenu:
            return
        selected = 0
        try:
            self._user32.AppendMenuW(hmenu, self.MF_STRING, self.ID_SHOW, "显示主窗口")
            self._user32.SetMenuDefaultItem(hmenu, self.ID_SHOW, 0)
            self._user32.AppendMenuW(hmenu, self.MF_STRING, self.ID_COPY_IP, "复制局域网 IP")
            self._user32.AppendMenuW(hmenu, self.MF_STRING, self.ID_RELEASE, "释放鼠标按键")
            self._user32.AppendMenuW(hmenu, self.MF_SEPARATOR, 0, None)
            self._user32.AppendMenuW(hmenu, self.MF_STRING, self.ID_EXIT, "退出程序")

            pt = self._point_cls()
            self._user32.GetCursorPos(ctypes.byref(pt))
            self._user32.SetForegroundWindow(self._hwnd)
            selected = int(
                self._user32.TrackPopupMenu(
                    hmenu,
                    self.TPM_LEFTALIGN | self.TPM_BOTTOMALIGN | self.TPM_RIGHTBUTTON | self.TPM_RETURNCMD,
                    pt.x,
                    pt.y,
                    0,
                    self._hwnd,
                    None,
                )
            )
            self._user32.PostMessageW(self._hwnd, self.WM_NULL, 0, 0)
        finally:
            self._user32.DestroyMenu(hmenu)

        if selected == self.ID_SHOW and self._on_show:
            self._on_show()
        elif selected == self.ID_COPY_IP and self._on_copy_ip:
            self._on_copy_ip()
        elif selected == self.ID_RELEASE and self._on_release_keys:
            self._on_release_keys()
        elif selected == self.ID_EXIT and self._on_exit:
            self._on_exit()

    def _run_loop(self) -> None:
        hinst = None
        try:
            self._init_win32_apis()
            hinst = self._kernel32.GetModuleHandleW(None)
            self._taskbar_created_msg = self._user32.RegisterWindowMessageW("TaskbarCreated")

            def _wndproc(hwnd, msg, wparam, lparam):
                if msg == self.WM_TRAYICON:
                    event = lparam & 0xFFFF
                    if event in (self.WM_LBUTTONUP, self.WM_LBUTTONDBLCLK):
                        if self._on_show:
                            self._on_show()
                        return 0
                    if event in (self.WM_RBUTTONUP, self.WM_CONTEXTMENU):
                        self._show_context_menu()
                        return 0
                elif self._taskbar_created_msg and msg == self._taskbar_created_msg:
                    self._add_notify_icon()
                    return 0
                elif msg == self.WM_CLOSE:
                    self._delete_notify_icon()
                    self._user32.DestroyWindow(hwnd)
                    return 0
                elif msg == self.WM_DESTROY:
                    self._delete_notify_icon()
                    self._user32.PostQuitMessage(0)
                    return 0
                return self._user32.DefWindowProcW(hwnd, msg, wparam, lparam)

            self._wndproc_ref = self._wndproc_type(_wndproc)
            wc = self._wndclass_cls()
            wc.cbSize = ctypes.sizeof(self._wndclass_cls)
            wc.lpfnWndProc = self._wndproc_ref
            wc.hInstance = hinst
            wc.lpszClassName = self._class_name
            if not self._user32.RegisterClassExW(ctypes.byref(wc)):
                self._ready_event.set()
                return

            self._hwnd = self._user32.CreateWindowExW(
                0, self._class_name, "WifiTouchMouseTrayWindow", 0,
                0, 0, 0, 0, None, None, hinst, None,
            )
            if not self._hwnd:
                self._ready_event.set()
                return

            self._hicon = self._load_tray_icon()
            if not self._add_notify_icon():
                self._user32.DestroyWindow(self._hwnd)
                self._hwnd = None
                self._ready_event.set()
                return

            self._started = True
            self._ready_event.set()

            msg = self._msg_cls()
            while self._user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
                self._user32.TranslateMessage(ctypes.byref(msg))
                self._user32.DispatchMessageW(ctypes.byref(msg))
        except Exception:
            self._ready_event.set()
        finally:
            self._delete_notify_icon()
            if self._hicon and self._owns_hicon and self._user32 is not None:
                try:
                    self._user32.DestroyIcon(self._hicon)
                except Exception:
                    pass
            self._hicon = None
            self._hwnd = None
            if hinst and self._user32 is not None:
                try:
                    self._user32.UnregisterClassW(self._class_name, hinst)
                except Exception:
                    pass


class DarkStatusWindow:
    BG = "#101115"
    CARD_BG = "#191B21"
    CARD_BORDER = "#323641"
    WELL_BG = "#13151A"
    BADGE_BG = "#20232B"
    TEXT_PRIMARY = "#F1F3F7"
    TEXT_SECONDARY = "#B2B8C5"
    ACCENT = "#A1E5F0"
    ACCENT_HOVER = "#C0F2FA"
    ACCENT_INK = "#11242B"
    SUCCESS = "#89DFB4"
    WARNING = "#F2CC90"
    DANGER = "#FFADB5"
    BTN_SECONDARY = "#262A33"
    BTN_SECONDARY_HOVER = "#343947"

    def __init__(self, server: WifiMouseServer, start_minimized: bool = False):
        import tkinter as tk
        from tkinter import messagebox

        self.tk = tk
        self.messagebox = messagebox
        self.server = server
        self._closing = False
        self._hidden_to_tray = False
        self._tray_notified_once = False
        self._last_tray_tip = ""
        self._tray = None
        self._copy_feedback_job = None

        enable_windows_dpi_awareness()

        self.root = tk.Tk()
        self.root.withdraw()
        self.root.title("无线触控板 · Windows 接收端")
        self.root.configure(bg=self.BG)
        self.root.resizable(True, True)

        # 为主窗口设置专属任务栏/标题栏图标（优先 app_icon.ico，其次 exe 内置图标）
        if platform.system() == "Windows":
            ico_path = _find_app_icon_path()
            icon_source = ico_path or (sys.executable if getattr(sys, "frozen", False) else "")
            if icon_source:
                try:
                    self.root.iconbitmap(default=icon_source)
                except Exception:
                    pass

        self._lan_ips = get_all_lan_ips()
        self._primary_ip = self._lan_ips[0]
        self._build_ui()
        self.root.update_idletasks()

        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        # 按实际字体尺寸计算窗口，避免高 DPI 下裁切文字和操作按钮。
        win_w = min(max(540, self.root.winfo_reqwidth()), screen_w - 32)
        win_h = min(max(560, self.root.winfo_reqheight()), screen_h - 80)
        self.root.minsize(min(win_w, 510), min(win_h, self.root.winfo_reqheight() - 30))
        pos_x = max((screen_w - win_w) // 2, 0)
        pos_y = max((screen_h - win_h) // 2, 0)
        self.root.geometry(f"{win_w}x{win_h}+{pos_x}+{pos_y}")

        # 初始化 Windows 系统托盘图标（关闭窗口时自动驻留托盘后台运行）
        if platform.system() == "Windows":
            initial_tip = f"无线触控板接收端 · {self._primary_ip}"
            self._last_tray_tip = initial_tip
            tray = WindowsTrayIcon(
                tooltip=initial_tip,
                on_show=lambda: self._schedule_ui(self._show_window),
                on_copy_ip=lambda: self._schedule_ui(self._copy_ip),
                on_release_keys=lambda: self._schedule_ui(self._on_release_keys),
                on_exit=lambda: self._schedule_ui(self._quit_app),
            )
            if tray.start():
                self._tray = tray

        if start_minimized and self._tray is not None:
            self._hidden_to_tray = True
            self.root.withdraw()
        else:
            # 启动时短暂置顶并提至前台，避免被其他窗口遮挡
            self.root.deiconify()
            self.root.lift()
            self.root.attributes("-topmost", True)
            self.root.after(600, lambda: self.root.attributes("-topmost", False))

        # 设置窗口标题栏在 Windows 10/11 上使用深色模式
        self._apply_windows_dark_titlebar()

        if self._tray is None:
            self.tip_label.configure(text="关闭窗口会停止接收。")
        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

    def _schedule_ui(self, fn) -> None:
        if self._closing:
            return
        try:
            self.root.after(0, fn)
        except Exception:
            pass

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

        def label(parent, text, *, bg, size=9, bold=False, color=None, monospace=False):
            return tk.Label(
                parent, text=text, bg=bg, fg=color or self.TEXT_PRIMARY,
                font=("Consolas" if monospace else font_family, size, "bold" if bold else "normal"),
                anchor="w", justify="left", padx=0, pady=0,
            )

        def card(parent, *, padx=14, pady=12):
            return tk.Frame(
                parent, bg=self.CARD_BG, padx=padx, pady=pady,
                highlightthickness=1, highlightbackground=self.CARD_BORDER,
            )

        def button(parent, text, command, *, surface, primary=False, color=None):
            text_color = color or (self.ACCENT_INK if primary else self.TEXT_PRIMARY)
            return tk.Button(
                parent, text=text, command=command, font=(font_family, 9, "bold" if primary else "normal"),
                fg=text_color, bg=self.ACCENT if primary else self.BTN_SECONDARY,
                activeforeground=text_color, activebackground=self.ACCENT_HOVER if primary else self.BTN_SECONDARY_HOVER,
                relief="flat", overrelief="flat", bd=0, padx=12, pady=6, cursor="hand2",
                highlightthickness=1, highlightbackground=surface, highlightcolor=self.ACCENT, takefocus=True,
            )

        outer = tk.Frame(self.root, bg=self.BG, padx=18, pady=15)
        outer.pack(fill="both", expand=True)
        outer.grid_columnconfigure(0, weight=1)
        outer.grid_rowconfigure(3, weight=1)

        header = tk.Frame(outer, bg=self.BG)
        header.grid(row=0, column=0, sticky="ew", pady=(0, 14))
        header.grid_columnconfigure(1, weight=1)

        mark = tk.Canvas(header, width=40, height=40, bg=self.BG, highlightthickness=0)
        mark.grid(row=0, column=0, padx=(0, 10))
        mark.create_polygon(
            11, 2, 29, 2, 38, 11, 38, 29, 29, 38, 11, 38, 2, 29, 2, 11,
            fill=self.ACCENT, outline="", smooth=True,
        )
        mark.create_polygon(
            12, 9, 29, 23, 22, 24, 25, 31, 21, 33, 17, 26, 12, 30,
            fill=self.ACCENT_INK, outline="",
        )

        title_box = tk.Frame(header, bg=self.BG)
        title_box.grid(row=0, column=1, sticky="w")
        label(title_box, "无线触控板", bg=self.BG, size=17, bold=True).pack(anchor="w")
        label(
            title_box, f"Windows 接收端 · {self.server.hostname}",
            bg=self.BG, color=self.TEXT_SECONDARY,
        ).pack(anchor="w", pady=(2, 0))

        status_badge = tk.Frame(
            header, bg=self.BADGE_BG, padx=10, pady=5,
            highlightthickness=1, highlightbackground=self.CARD_BORDER,
        )
        status_badge.grid(row=0, column=2, sticky="e", padx=(10, 0))
        self.status_dot = tk.Canvas(
            status_badge, width=9, height=9, bg=self.BADGE_BG, highlightthickness=0,
        )
        self.status_dot.pack(side="left", padx=(0, 6))
        self.dot_id = self.status_dot.create_oval(1, 1, 8, 8, fill=self.WARNING, outline="")
        self.status_text = label(status_badge, "等待连接", bg=self.BADGE_BG, bold=True)
        self.status_text.pack(side="left")

        network = card(outer)
        network.grid(row=1, column=0, sticky="ew", pady=(0, 10))
        address = tk.Frame(network, bg=self.CARD_BG)
        address.pack(fill="x")
        address.grid_columnconfigure(0, weight=1)
        address_box = tk.Frame(address, bg=self.CARD_BG)
        address_box.grid(row=0, column=0, sticky="w")
        label(address_box, "本机局域网 IP", bg=self.CARD_BG, color=self.TEXT_SECONDARY).pack(anchor="w")
        label(
            address_box, self._primary_ip, bg=self.CARD_BG, size=24, bold=True, monospace=True,
        ).pack(anchor="w", pady=(2, 0))
        self.copy_ip_button = button(
            address, "复制 IP", self._copy_ip, surface=self.CARD_BG, primary=True,
        )
        self.copy_ip_button.grid(row=0, column=1, sticky="e", padx=(12, 0))

        if len(self._lan_ips) > 1:
            extra_ips = "  ·  ".join(self._lan_ips[1:4])
            label(
                network, f"其他网卡  {extra_ips}", bg=self.CARD_BG, size=8, color=self.TEXT_SECONDARY,
            ).pack(anchor="w", pady=(4, 0))

        tk.Frame(network, bg=self.CARD_BORDER, height=1).pack(fill="x", pady=(10, 8))
        transports = tk.Frame(network, bg=self.CARD_BG)
        transports.pack(fill="x")
        transports.grid_columnconfigure((0, 1), weight=1, uniform="transports")
        for column, title in enumerate(("Wi-Fi", "蓝牙 BLE")):
            cell = tk.Frame(transports, bg=self.CARD_BG)
            cell.grid(row=0, column=column, sticky="new", padx=(0, 8) if column == 0 else (8, 0))
            label(cell, title, bg=self.CARD_BG, bold=True).pack(anchor="w")
            status = label(cell, "", bg=self.CARD_BG, color=self.TEXT_SECONDARY)
            status.pack(anchor="w", fill="x", pady=(2, 0))
            cell.bind("<Configure>", lambda event, item=status: item.configure(wraplength=event.width))
            if column == 0:
                self.wifi_label = status
            else:
                self.ble_label = status

        ports_text = (
            f"端口  移动 UDP {self.server.udp_move_port}  ·  控制 TCP {self.server.tcp_click_port}"
            f"  ·  发现 UDP {self.server.udp_discover_port}  ·  麦克风 UDP {self.server.udp_mic_port}"
        )
        label(network, ports_text, bg=self.CARD_BG, size=8, color=self.TEXT_SECONDARY).pack(
            anchor="w", pady=(8, 0),
        )

        device = card(outer)
        device.grid(row=2, column=0, sticky="ew", pady=(0, 10))
        label(device, "当前手机", bg=self.CARD_BG, color=self.TEXT_SECONDARY).pack(anchor="w")
        self.client_label = label(device, "未连接", bg=self.CARD_BG, size=14, bold=True)
        self.client_label.pack(anchor="w", fill="x", pady=(3, 0))
        self.client_detail_label = label(
            device, "在手机上选择这台电脑，或手动输入上方 IP。", bg=self.CARD_BG, color=self.TEXT_SECONDARY,
        )
        self.client_detail_label.pack(anchor="w", fill="x", pady=(2, 0))
        self.client_label.bind("<Configure>", lambda event: self.client_label.configure(wraplength=event.width))
        self.client_detail_label.bind(
            "<Configure>", lambda event: self.client_detail_label.configure(wraplength=event.width),
        )

        counters = tk.Frame(device, bg=self.CARD_BG)
        counters.pack(fill="x", pady=(10, 0))
        counters.grid_columnconfigure((0, 1), weight=1, uniform="counters")
        for column, title in enumerate(("移动与滚动", "点击与按键")):
            cell = tk.Frame(counters, bg=self.WELL_BG, padx=10, pady=6)
            cell.grid(row=0, column=column, sticky="ew", padx=(0, 4) if column == 0 else (4, 0))
            label(cell, title, bg=self.WELL_BG, size=8, color=self.TEXT_SECONDARY).pack(anchor="w")
            count = label(cell, "0", bg=self.WELL_BG, size=13, bold=True, monospace=True)
            count.pack(anchor="w", pady=(1, 0))
            if column == 0:
                self.udp_count_label = count
            else:
                self.tcp_count_label = count

        self.state_label = label(device, "按键正常  ·  累计 0 条指令", bg=self.CARD_BG, size=8, color=self.TEXT_SECONDARY)
        self.state_label.pack(anchor="w", pady=(7, 0))
        self.inject_warn_label = label(device, "", bg=self.CARD_BG, size=8, color=self.DANGER)

        logs = card(outer, padx=12, pady=9)
        logs.grid(row=3, column=0, sticky="nsew", pady=(0, 11))
        label(logs, "运行日志", bg=self.CARD_BG, bold=True).pack(anchor="w", pady=(0, 5))
        self.log_text = tk.Text(
            logs, width=35, height=3, bg=self.WELL_BG, fg=self.TEXT_SECONDARY,
            padx=9, pady=6, font=(font_family, 8), relief="flat", bd=0,
            wrap="word", state="disabled", highlightthickness=0,
        )
        self.log_text.pack(fill="both", expand=True)

        actions = tk.Frame(outer, bg=self.BG)
        actions.grid(row=4, column=0, sticky="ew")
        button(actions, "防火墙放行", self._on_add_firewall, surface=self.BG).pack(side="left")
        button(actions, "退出", self._quit_app, surface=self.BG, color=self.DANGER).pack(side="right")
        button(actions, "释放按键", self._on_release_keys, surface=self.BG).pack(side="right", padx=(0, 8))

        self.tip_label = label(
            outer, "关闭窗口后，接收器会继续在系统托盘运行。",
            bg=self.BG, size=8, color=self.TEXT_SECONDARY,
        )
        self.tip_label.grid(row=5, column=0, sticky="ew", pady=(7, 0))

    def _copy_ip(self) -> None:
        self.root.clipboard_clear()
        self.root.clipboard_append(self._primary_ip)
        self.root.update()
        self._append_log(f"已复制局域网 IP：{self._primary_ip}")
        if self._copy_feedback_job is not None:
            self.root.after_cancel(self._copy_feedback_job)
        self.copy_ip_button.configure(text="已复制")
        self._copy_feedback_job = self.root.after(1400, self._clear_copy_feedback)

    def _clear_copy_feedback(self) -> None:
        self._copy_feedback_job = None
        self.copy_ip_button.configure(text="复制 IP")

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
        wifi_connected = snap["wifi_connected"]
        ble_connected = snap["ble_connected"]
        self.wifi_label.configure(
            text="已连接" if wifi_connected else "监听中",
            fg=self.SUCCESS if wifi_connected else self.ACCENT,
        )

        if ble_connected:
            self.ble_label.configure(text="已连接", fg=self.SUCCESS)
        elif snap["ble_advertising"]:
            self.ble_label.configure(text="广播中", fg=self.ACCENT)
        else:
            self.ble_label.configure(text=snap["ble_status_text"], fg=self.TEXT_SECONDARY)

        if wifi_connected:
            dev = snap["device_name"] or "手机"
            ip = snap["client_ip"]
            detail = f"Wi-Fi · {ip}"
            if ble_connected:
                detail += "  +  蓝牙 BLE"
                tray_tip = f"无线触控板 · 已连接 {dev} (Wi-Fi + 蓝牙)"
            else:
                tray_tip = f"无线触控板 · Wi-Fi 已连接 {dev} ({ip})"
        elif ble_connected:
            dev = snap["ble_device_name"] or "iPhone"
            detail = "蓝牙 BLE 直连"
            tray_tip = f"无线触控板 · 蓝牙已连接 {dev}"
        else:
            dev = "未连接"
            detail = "在手机上选择这台电脑，或手动输入上方 IP。"
            tray_tip = f"无线触控板接收端 · {self._primary_ip} / 蓝牙待命"

        connected = wifi_connected or ble_connected
        self.status_dot.itemconfig(self.dot_id, fill=self.SUCCESS if connected else self.WARNING)
        self.status_text.configure(text="已连接" if connected else "等待连接")
        self.client_label.configure(text=dev)
        self.client_detail_label.configure(text=detail)

        if self._tray is not None and tray_tip != self._last_tray_tip:
            self._last_tray_tip = tray_tip
            self._tray.update_tooltip(tray_tip)

        held_buttons = []
        if snap["left_down"]:
            held_buttons.append("左键")
        if snap["right_down"]:
            held_buttons.append("右键")
        key_state = f"{'、'.join(held_buttons)}按住" if held_buttons else "按键正常"
        self.state_label.configure(
            text=f"{key_state}  ·  累计 {snap['packet_count']:,} 条指令",
            fg=self.WARNING if held_buttons else self.TEXT_SECONDARY,
        )
        self.udp_count_label.configure(text=f"{snap['udp_move_count']:,}")
        self.tcp_count_label.configure(text=f"{snap['tcp_click_count']:,}")

        if snap["send_fail_count"] > 0:
            err_code = snap["last_send_error"]
            hint = "（权限不足或目标窗口权限较高）" if err_code == 5 else f"（错误码 {err_code}）"
            self.inject_warn_label.configure(text=f"输入注入失败 {snap['send_fail_count']:,} 次{hint}")
            if not self.inject_warn_label.winfo_manager():
                self.inject_warn_label.pack(anchor="w", pady=(5, 0))
        elif self.inject_warn_label.winfo_manager():
            self.inject_warn_label.pack_forget()

        # 刷新日志队列
        while True:
            try:
                line = self.server.status_log.get_nowait()
            except queue.Empty:
                break
            self._append_log(line)

        if not self._closing:
            self.root.after(150, self._poll_status)

    def _show_window(self) -> None:
        if self._closing:
            return
        self._hidden_to_tray = False
        self.root.deiconify()
        try:
            self.root.state("normal")
        except Exception:
            pass
        self.root.lift()
        self.root.focus_force()
        self.root.attributes("-topmost", True)
        self.root.after(250, lambda: self.root.attributes("-topmost", False) if not self._closing else None)
        self._apply_windows_dark_titlebar()

    def _hide_to_tray(self) -> None:
        if self._closing:
            return
        self._hidden_to_tray = True
        self.root.withdraw()
        self._append_log("窗口已最小化到系统托盘，后台持续接收手机控制。")
        if self._tray is not None and not self._tray_notified_once:
            self._tray_notified_once = True
            self._tray.show_balloon(
                "无线触控板仍在后台运行",
                "点击系统托盘图标可重新打开窗口，右键托盘图标可彻底退出。",
            )

    def _on_close(self) -> None:
        # Windows 托盘可用时，点击右上角关闭按钮改为隐藏到系统托盘
        if self._tray is not None and self._tray.is_running:
            self._hide_to_tray()
            return
        self._quit_app()

    def _quit_app(self) -> None:
        if self._closing:
            return
        self._closing = True
        if self._tray is not None:
            self._tray.stop()
            self._tray = None
        self.server.stop()
        try:
            self.root.destroy()
        except Exception:
            pass

    def run(self) -> None:
        self.root.after(100, self._poll_status)
        try:
            self.root.mainloop()
        finally:
            if not self._closing:
                self._quit_app()


# ============================================================================
# 入口
# ============================================================================


def main() -> int:
    enable_windows_dpi_awareness()

    parser = argparse.ArgumentParser(description="WifiTouchMouse Windows 局域网无线触控板接收端")
    parser.add_argument("--headless", action="store_true", help="无界面后台模式运行")
    parser.add_argument("--minimized", action="store_true", help="启动时直接最小化到系统托盘")
    parser.add_argument("--no-ble", action="store_true", help="禁用蓝牙 BLE 服务，仅使用 Wi-Fi")
    parser.add_argument("--dry-run", action="store_true", help="仅测试网络协议，不真实移动系统鼠标")
    parser.add_argument("--udp-move-port", type=int, default=UDP_MOVE_PORT)
    parser.add_argument("--tcp-click-port", type=int, default=TCP_CLICK_PORT)
    parser.add_argument("--udp-discover-port", type=int, default=UDP_DISCOVER_PORT)
    parser.add_argument("--udp-mic-port", type=int, default=UDP_MIC_PORT)
    args = parser.parse_args()

    server = WifiMouseServer(
        udp_move_port=args.udp_move_port,
        tcp_click_port=args.tcp_click_port,
        udp_discover_port=args.udp_discover_port,
        udp_mic_port=args.udp_mic_port,
        dry_run=args.dry_run,
        enable_ble=not args.no_ble,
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
        app = DarkStatusWindow(server, start_minimized=args.minimized)
        app.run()
    except KeyboardInterrupt:
        server.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
