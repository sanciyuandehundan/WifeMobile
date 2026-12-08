"""在独立 asyncio 线程上运行 Link 与 Her，并与桌面端 Qt 设置窗口桥接。"""
from __future__ import annotations

import asyncio
import concurrent.futures
import logging
import sys
import threading
import winreg
from pathlib import Path

from PySide6.QtCore import QObject, Signal

from . import bt_pan
from .her import Her
from .link import Link
from .store import Store

logger = logging.getLogger("mobile.bridge")
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"


class Bridge(QObject):
    paired = Signal(str)
    changed = Signal()
    show = Signal()

    def __init__(self, root: Path) -> None:
        super().__init__()
        self.root = root
        self.binding = root / "wife-binding.json"
        self.store = Store(root / "data")
        self.loop = asyncio.new_event_loop()
        self.link = Link(self.store, on_session=self._connected, on_ended=self._ended,
                         on_paired=self._paired, on_show=self.show.emit, on_here=self._here_changed)
        self.her: Her | None = None

    def start(self) -> None:
        """启动网络线程；若端口已被另一进程占用则抛 OSError。"""
        ready = concurrent.futures.Future()

        def run() -> None:
            asyncio.set_event_loop(self.loop)
            try:
                self.loop.run_until_complete(self.link.start())
                self.loop.run_until_complete(self._her())
            except Exception as exc:
                ready.set_exception(exc)
                return
            ready.set_result(None)
            self.loop.run_forever()

        threading.Thread(target=run, name="link", daemon=True).start()
        ready.result(10)
        if not self.binding.is_file():
            threading.Thread(target=self._bind, daemon=True).start()
        threading.Thread(target=self._init_pan_state, name="bt-pan-init", daemon=True).start()

    def _init_pan_state(self) -> None:
        st = bt_pan.sync_preference(self.store.settings.get("bt_pan_guard"))
        if st.available:
            self.sync_pan_state(st.protected)

    def sync_pan_state(self, protected: bool | None) -> None:
        def apply() -> None:
            if self.her is not None and self.her.bt_pan_protected != protected:
                self.her.bt_pan_protected = protected
                self.her._tell_all(self.her._state())
        self.loop.call_soon_threadsafe(apply)

    def _bind(self) -> None:
        wife = self.root.parent.parent / "WifeBody"
        if (wife / "wife_manager.py").is_file():
            from wife_addon.binding import bind
            try:
                bind(wife, self.root / "wife-addon.json")
                logger.info("已和 Wife 绑定")
            except Exception:
                logger.exception("和 Wife 绑定失败")

    async def _her(self) -> None:
        self.her = Her(self.binding, self.root / "data" / "chat", list(self.store.devices.values()), store=self.store,
                       here=self.link.here, changed=self.changed.emit)
        self.her.start()

    def stop(self) -> None:
        asyncio.run_coroutine_threadsafe(self.her.relay.stop(), self.loop).result(8)
        self.run(self.her.stop)
        self.run(self.link.stop)
        self.loop.call_soon_threadsafe(self.loop.stop)

    def run(self, function, *args):
        """在网络线程执行 ``function`` 并等待结果。"""
        future = concurrent.futures.Future()

        def call() -> None:
            try:
                future.set_result(function(*args))
            except Exception as exc:
                future.set_exception(exc)

        self.loop.call_soon_threadsafe(call)
        return future.result(5)

    # ── 手机连接列表（网络线程） ──
    def _connected(self, session, device) -> None:
        self.her.connected(session, device)
        self.changed.emit()

    def _ended(self, session, device) -> None:
        self.her.ended(session, device)
        self.changed.emit()

    def _here_changed(self, message) -> None:
        if self.her is not None:
            self.her.here_changed(message)

    def phones(self) -> list[tuple[str, str]]:
        """返回当前已连接手机的 ``(名称, 连接状态说明)``。"""
        def phones() -> list[tuple[str, str]]:
            her, out = self.her, []
            active = her.relay.active
            for phone in her.phones.values():
                if not phone.connected:
                    continue
                parts = []
                if phone.usb_connected:
                    parts.append("USB")
                if phone.wireless:
                    parts.append("无线")
                if phone.ble_connected:
                    parts.append("蓝牙")
                doing = "与".join(parts) + "连着"
                if active is not None and active.wire.device is phone.device:
                    doing += "，" + {"usb": "USB", "wireless": "无线", "bluetooth": "蓝牙"}[active.kind] + "音频中转中"
                elif her.call is not None and her.call.phone is phone:
                    doing += "，通话中"
                out.append((phone.device.name, doing))
            return out
        return self.run(phones)

    # ── 设置与配对管理 ──
    def _paired(self, device) -> None:
        if self.her is not None:
            self.her.paired(device)
        self.paired.emit(device.name)

    def forget(self, dev: bytes) -> None:
        def forget() -> None:
            for session, device in list(self.link.sessions.values()):
                if device.dev == dev:
                    session.hang_up()
            if dev in self.store.devices:
                self.her.forget(self.store.devices[dev])
            self.store.forget(dev)
        self.run(forget)
        self.changed.emit()

    def here(self) -> dict:
        return self.run(self.link.here)

    @staticmethod
    def starts_with_windows() -> bool:
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
                winreg.QueryValueEx(key, "WifeMobile")
                return True
        except OSError:
            return False

    def set_start_with_windows(self, on: bool) -> None:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
            if on:
                pythonw = Path(sys.executable).with_name("pythonw.exe")
                winreg.SetValueEx(key, "WifeMobile", 0, winreg.REG_SZ, f'"{pythonw}" "{self.root / "main.py"}"')
            else:
                winreg.DeleteValue(key, "WifeMobile")
