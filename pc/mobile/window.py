"""桌面配对与设置窗口（严格遵循 AddonSDKWife 原生不透明圆角卡片风格，桌面端零液态玻璃）。"""
from __future__ import annotations

import threading
import time

import segno
from PySide6.QtCore import QRectF, Qt, QTimer, Signal
from PySide6.QtGui import QColor, QImage, QPainter, QPixmap
from PySide6.QtWidgets import QButtonGroup, QComboBox, QLabel, QPushButton, QRadioButton, QVBoxLayout, QWidget
from wife_addon.style import AddonWindow, control_row, label, section, toggle_row

from . import bt_pan
from .link import PAIRING_SECONDS
from .relay_capture import endpoints

FIND = [("ipv6", "在家更新地址", "外出时直连家里的电脑。家里要支持 IPv6，地址变了，回家连上同一网络就会更新。"),
        ("dht", "借助公共网络找电脑", "连不上时，手机会向公共节点查询加密地址。电脑也会帮其他人转存查找信息。"),
        ("pair", "回家重新配对", "只用扫码时的地址。地址变了，回家再扫一次。")]


def qr_pixmap(text: str, size: int = 280) -> QPixmap:
    matrix = [list(row) for row in segno.make(text, error="m").matrix_iter(border=3)]
    image = QImage(size, size, QImage.Format.Format_RGB32)
    image.fill(QColor("white"))
    cell = size / len(matrix)
    painter = QPainter(image)
    painter.setPen(Qt.PenStyle.NoPen)
    painter.setBrush(QColor("#2b2220"))
    for y, row in enumerate(matrix):
        for x, dark in enumerate(row):
            if dark:
                painter.drawRect(QRectF(x * cell, y * cell, cell + 0.5, cell + 0.5))
    painter.end()
    return QPixmap.fromImage(image)


class Window(AddonWindow):
    _pan_updated = Signal(bool, bool, bool, bool)

    def __init__(self, bridge) -> None:
        super().__init__("手机", "用手机当她的耳机和麦克风；不在电脑旁也能和她说话。", mark="机")
        self.bridge = bridge
        self._until = 0.0
        self._pan_busy = False
        self._pan_updated.connect(self._apply_pan_result)

        rows = section("配对新手机", self.body)
        self.show_code = QPushButton("显示配对码")
        self.show_code.clicked.connect(self._begin)
        rows.add_row(control_row("配对码", "手机和电脑连上同一个无线网络再扫码。扫过一次、关掉窗口或过了 5 分钟就会失效。", self.show_code))
        self.code = QLabel()
        self.code.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.code_note = label("", "managementSmall")
        self.code_note.setAlignment(Qt.AlignmentFlag.AlignCenter)
        holder = QWidget()
        column = QVBoxLayout(holder)
        column.setContentsMargins(20, 10, 20, 16)
        column.addWidget(self.code)
        column.addWidget(self.code_note)
        self.code_box = holder
        holder.hide()
        rows.add_row(holder)

        self.devices = section("配对过的手机", self.body)

        relay = section("把声音送到耳机", self.body)
        self.endpoint = QComboBox()
        self._endpoints()
        self.endpoint.currentIndexChanged.connect(self._select_endpoint)
        relay.add_row(control_row("播放设备", "手机开启后，耳机里也能听到这台设备的声音。电脑仍会出声。", self.endpoint))
        bluetooth = toggle_row(relay, "用蓝牙连接", "自动用蓝牙连接配对过的 iPhone，可以聊天，也可以中转电脑音频。",
                               bool(bridge.store.settings.get("relay_bluetooth", True)))
        bluetooth.toggled.connect(lambda on: bridge.run(lambda: bridge.store.set(relay_bluetooth=on)))
        self.pan_guard = toggle_row(
            relay, "防止蓝牙热点走手机流量",
            "开启后，电脑只用蓝牙热点连接手机。想借手机流量上网时再关掉，切换时需要管理员确认。",
            bool(bridge.store.settings.get("bt_pan_guard", False)),
        )
        self.pan_guard.toggled.connect(self._toggle_pan_guard)
        remote = toggle_row(relay, "外出时也能听电脑声音", "需要家里支持 IPv6，外出收听可能消耗手机流量。",
                            bool(bridge.store.settings.get("relay_remote")))
        remote.toggled.connect(lambda on: bridge.run(lambda: bridge.store.set(relay_remote=on)))

        find = section("你不在电脑旁时，手机怎么找到电脑", self.body)
        self.choices = QButtonGroup(self)
        for value, title, description in FIND:
            button = QRadioButton()
            button.setChecked(bridge.store.find == value)
            button.toggled.connect(lambda on, value=value: on and self._find(value))
            self.choices.addButton(button)
            find.add_row(control_row(title, description, button))
        self.address = label("", "managementSmall")
        find.add_row(control_row("这台电脑现在的外出地址", "", self.address))

        other = section("其他", self.body)
        start = toggle_row(other, "开机自动运行", "登录 Windows 后在后台等手机打来；关掉这个窗口也会继续等。",
                           bridge.starts_with_windows())
        start.toggled.connect(bridge.set_start_with_windows)

        self.add_button("关闭", self.close, primary=True)
        self._ticker = QTimer(self, interval=1000, timeout=self._tick)
        bridge.paired.connect(self._paired)
        bridge.changed.connect(self.refresh)
        self._sync_pan_guard()
        self.refresh()

    def present(self) -> None:
        self._endpoints()
        self._sync_pan_guard()
        self.refresh()
        self.show()
        self.raise_()
        self.activateWindow()

    def _sync_pan_guard(self) -> None:
        if self._pan_busy:
            return
        wanted = self.bridge.store.settings.get("bt_pan_guard")
        st = bt_pan.sync_preference(wanted)
        self.pan_guard.blockSignals(True)
        self.pan_guard.setEnabled(st.available)
        self.pan_guard.setChecked(st.available and st.protected)
        self.pan_guard.blockSignals(False)
        if st.available:
            self.bridge.sync_pan_state(st.protected)

    def _toggle_pan_guard(self, on: bool) -> None:
        if self._pan_busy:
            return
        self._pan_busy = True
        self.pan_guard.setEnabled(False)
        self.status.setText("正在调整热点用量保护，请在系统提示里确认…")

        def worker() -> None:
            ok, st = bt_pan.set_protected(on)
            self._pan_updated.emit(on, ok, st.available, st.protected)

        threading.Thread(target=worker, name="bt-pan", daemon=True).start()

    def _apply_pan_result(self, wanted: bool, ok: bool, available: bool, protected: bool) -> None:
        self._pan_busy = False
        self.pan_guard.blockSignals(True)
        self.pan_guard.setEnabled(available)
        self.pan_guard.setChecked(available and protected)
        self.pan_guard.blockSignals(False)
        if ok:
            self.bridge.run(lambda: self.bridge.store.set(bt_pan_guard=wanted))
        if available:
            self.bridge.sync_pan_state(protected)
        if not available:
            self.status.setText("这台电脑暂时用不了蓝牙热点。")
        elif ok and wanted:
            self.status.setText("已开启热点用量保护：连上蓝牙热点后仅直连手机，不走手机外网流量。")
            self.refresh()
        elif ok:
            self.status.setText("已关闭热点用量保护：允许电脑通过蓝牙热点上网。")
            self.refresh()
        else:
            self.status.setText("没能更改热点设置（可能取消了管理员确认），状态未改变。")

    def _endpoints(self):
        self.endpoint.blockSignals(True)
        self.endpoint.clear()
        self.endpoint.addItem("不转发电脑音频", "")
        current = self.bridge.store.settings.get("relay_endpoint", "")
        for identifier, name in endpoints():
            self.endpoint.addItem(name, identifier)
        if current and self.endpoint.findData(current) < 0:
            self.endpoint.addItem("上次选择的设备不在", current)
        self.endpoint.setCurrentIndex(self.endpoint.findData(current))
        self.endpoint.blockSignals(False)

    def _select_endpoint(self, index):
        endpoint = self.endpoint.itemData(index)
        self.bridge.run(lambda: self.bridge.store.set(relay_endpoint=endpoint))

    def refresh(self) -> None:
        phones = self.bridge.phones()
        if phones:
            self.set_state("● 连着：" + "、".join(f"{name}（{doing}）" for name, doing in phones), lit=True)
        else:
            self.set_state("○ 现在没有手机连着")
        while self.devices.rows.count():
            item = self.devices.rows.takeAt(0)
            if item.widget():
                item.widget().deleteLater()
        for device in sorted(self.bridge.store.devices.values(), key=lambda d: d.paired):
            forget = QPushButton("忘记")
            forget.clicked.connect(lambda _=False, dev=device.dev: self.bridge.forget(dev))
            self.devices.add_row(control_row(device.name, f"{time.strftime('%Y-%m-%d', time.localtime(device.paired))}"
                                             " 配对。忘记以后它就再也连不上，要重新扫码。", forget))
        if not self.bridge.store.devices:
            self.devices.add_row(control_row("还没有", "点上面的“显示配对码”，用手机上的 Wife 扫一下。", QWidget()))
        away = self.bridge.here()["away"]
        self.address.setText("、".join(away) if away else "暂时只能在家连接")

    def _find(self, value: str) -> None:
        self.bridge.run(lambda: self.bridge.store.set(find=value))
        self.status.setText("下次在家连上无线网络，手机就会更新。")
        QTimer.singleShot(1500, self.refresh)

    # ── 一次性配对二维码 ──
    def _begin(self) -> None:
        text = self.bridge.run(self.bridge.link.begin_pairing)
        self.code.setPixmap(qr_pixmap(text))
        self._until = time.monotonic() + PAIRING_SECONDS
        self.code_box.show()
        self.show_code.setText("换一个")
        self._ticker.start()
        self._tick()

    def _tick(self) -> None:
        left = int(self._until - time.monotonic())
        if left <= 0:
            self._end("配对码过期了，没有用过。")
        else:
            self.code_note.setText(f"用手机上的 Wife 扫这个码。{left // 60}:{left % 60:02d} 后作废。")

    def _end(self, note: str) -> None:
        self._ticker.stop()
        self.bridge.run(self.bridge.link.end_pairing)
        self.code.clear()
        self.code_box.hide()
        self.show_code.setText("显示配对码")
        self.status.setText(note)

    def _paired(self, name: str) -> None:
        self._end(f"配对好了：{name}。这个配对码已经作废。")
        self.refresh()

    def hideEvent(self, event) -> None:
        if self._ticker.isActive():
            self._end("关掉窗口，配对码作废了。")
        super().hideEvent(event)
