# -*- mode: python ; coding: utf-8 -*-
from pathlib import Path
from PyInstaller.utils.hooks import collect_data_files, collect_dynamic_libs

# Fail early if the codecs are missing instead of shipping a receiver without paste.
from PIL import BmpImagePlugin, JpegImagePlugin, PngImagePlugin
import numpy
import sounddevice

sd_binaries = collect_dynamic_libs('_sounddevice_data')
sd_datas = collect_data_files('_sounddevice_data')

root = Path(SPECPATH)
local_icon = root / "app_icon.ico"
app_icon = root / "ios/WifiTouchMouse/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"


a = Analysis(
    ['server/mouse_server.py'],
    pathex=['server'],
    binaries=sd_binaries,
    datas=([(str(local_icon), ".")] if local_icon.exists() else []) + sd_datas,
    hiddenimports=[
        'image_paste',
        'mic_receiver',
        'screen_capture',
        'numpy',
        'sounddevice',
        '_sounddevice_data',
        '_cffi_backend',
        'PIL.Image',
        'PIL.ImageOps',
        'PIL.BmpImagePlugin',
        'PIL.JpegImagePlugin',
        'PIL.PngImagePlugin',
        'PIL.ImageGrab',
        'cryptography.hazmat.primitives.asymmetric.x25519',
        'cryptography.hazmat.primitives.ciphers.aead',
        'winrt',
        'winrt.runtime',
        'winrt.system',
        'winrt.windows.foundation',
        'winrt.windows.foundation.collections',
        'winrt.windows.devices.bluetooth',
        'winrt.windows.devices.bluetooth.genericattributeprofile',
        'winrt.windows.storage.streams',
    ],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name='WifiTouchMouseServer',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
    uac_admin=True,
    icon=[str(local_icon if local_icon.exists() else app_icon)],
)
