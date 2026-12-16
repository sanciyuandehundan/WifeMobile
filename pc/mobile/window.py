"""桌面配对与设置窗口（严格遵循 AddonSDKWife 原生不透明圆角卡片风格，桌面端零液态玻璃）。"""
from __future__ import annotations

import asyncio
import ipaddress
import threading
import time

import segno
from PySide6.QtCore import QBuffer, QIODevice, QRectF, Qt, QTimer, Signal
from PySide6.QtGui import QColor, QImage, QPainter, QPixmap
from PySide6.QtWidgets import QApplication, QDialog, QFileDialog, QFormLayout, QLineEdit, QSpinBox
from PySide6.QtWidgets import QButtonGroup, QComboBox, QLabel, QPushButton, QRadioButton, QVBoxLayout, QWidget
from wife_addon.style import AddonWindow, control_row, label, section, toggle_row

from . import bt_pan
from .link import PAIRING_SECONDS
from .mail_beacon import PRESETS, encode_here_uri
from .relay_capture import endpoints

FIND = [("mail", "自己的邮箱暗号（推荐）", "iPhone 拨不通时只查一次加密草稿，找到新地址就直连。"),
        ("ipv6", "IPv6 直连", "在家连上后自动记住公网地址。"),
        ("dht", "BT 无中心网络", "拨不通时向公共节点查加密地址，电脑也会帮其他人存查找信息。"),
        ("pair", "仅在家 / 手动更新", "外出地址保留到下次手动更新，换 IP 后不用重新配对。")]


def avatar_jpeg(image: QImage) -> bytes:
    if image.isNull():
        return b""
    square = image.scaled(160, 160, Qt.AspectRatioMode.KeepAspectRatioByExpanding, Qt.TransformationMode.SmoothTransformation)
    buffer = QBuffer()
    buffer.open(QIODevice.OpenModeFlag.WriteOnly)
    square.copy((square.width() - 160) // 2, (square.height() - 160) // 2, 160, 160).save(buffer, "JPEG", 90)
    return bytes(buffer.data())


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
    _mail_done = Signal()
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
        avatars = section("手机头像", self.body)
        choose = QPushButton("选择图片")
        choose.clicked.connect(lambda: self._choose_avatar())
        avatars.add_row(control_row("当前角色", "电脑上的她没有提供头像时，手机显示这里选的图片。", choose))
        clear = QPushButton("清除备用头像")
        clear.clicked.connect(lambda: self._choose_avatar(clear=True))
        avatars.add_row(control_row("恢复默认", "只清除当前角色的备用图片。", clear))

        guide = section("近处与远处怎么连接", self.body)
        guide.add_row(control_row("近处 · 在家或电脑旁", "同一 Wi-Fi 自动直连。USB 数据线无损、延迟最低。"
                                  "开个人热点让电脑用蓝牙或 USB 连时，建议打开下方防偷跑开关。", QWidget()))
        guide.add_row(control_row("远处 · 出门在外", "直拨家里公网 IPv6 或映射的 IPv4。换 IP 后用自己的邮箱暗号找回，"
                                  "也能把加密地址暗号或二维码发给自己，粘贴或扫码即连。确认后全程端到端直连，无第三方中转。", QWidget()))
        relay = section("把声音送到耳机", self.body)
        self.endpoint = QComboBox()
        self._endpoints()
        self.endpoint.currentIndexChanged.connect(self._select_endpoint)
        relay.add_row(control_row("播放设备", "手机开启后，耳机里也能听到这台设备的声音。电脑仍会出声。", self.endpoint))
        bluetooth = toggle_row(relay, "用蓝牙连接", "自动用蓝牙连接配对过的 iPhone，可以聊天，也可以中转电脑音频。",
                               bool(bridge.store.settings.get("relay_bluetooth", True)))
        bluetooth.toggled.connect(lambda on: bridge.run(lambda: bridge.store.set(relay_bluetooth=on)))
        self.pan_guard = toggle_row(
            relay, "防电脑通过手机热点偷跑流量",
            "蓝牙 / USB 个人热点只直连手机传声音和消息，不借手机流量上外网。普通 Wi-Fi 热点不在保护范围。切换需管理员确认。",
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
            if value == "mail":
                self._mail_form(find)
        self.mapping = QLineEdit(bridge.store.settings.get("mapped_ipv4", ""))
        self.mapping.setPlaceholderText("公网 IPv4:外部端口")
        self.mapping.editingFinished.connect(self._mapping)
        find.add_row(control_row("手动填 IPv4 映射（可选）", "路由器需转发到电脑 UDP 18766。清空即移除。", self.mapping))
        self.address = label("", "managementSmall")
        find.add_row(control_row("这台电脑现在的外出地址", "", self.address))

        other = section("其他", self.body)
        start = toggle_row(other, "开机自动运行", "登录 Windows 后在后台等手机打来；关掉这个窗口也会继续等。",
                           bridge.starts_with_windows())
        start.toggled.connect(bridge.set_start_with_windows)

        self.add_button("关闭", self.close, primary=True)
        self._ticker = QTimer(self, interval=1000, timeout=self._tick)
        bridge.pan_changed.connect(self._show_pan)
        bridge.pan_requested.connect(self._toggle_pan_guard)
        bridge.mail_note.connect(self.mail_status.setText)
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
        self._show_pan(self.bridge.run(lambda: self.bridge.her.bt_pan_protected))

    def _show_pan(self, protected):
        if self._pan_busy:
            return
        self.pan_guard.blockSignals(True)
        self.pan_guard.setEnabled(protected is not None)
        self.pan_guard.setChecked(bool(protected))
        self.pan_guard.blockSignals(False)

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
        self.bridge.sync_pan_state(protected if available else None)
        if not available:
            self.status.setText("这台电脑暂时没检测到蓝牙或 USB 热点网卡。")
        elif ok and wanted:
            self.status.setText("已开启热点用量保护：连上蓝牙或 USB 热点后仅直连手机，不走手机外网流量。")
            self.refresh()
        elif ok:
            self.status.setText("已关闭热点用量保护：允许电脑通过蓝牙或 USB 热点上网。")
            self.refresh()
        else:
            self.status.setText("没能更改热点设置（可能取消了管理员确认），状态未改变。")

    def _choose_avatar(self, *, clear=False):
        her = self.bridge.her
        role, name = self.bridge.run(lambda: (her.character or her.name, her.name))
        if not role:
            self.status.setText("请先在电脑上打开角色。")
            return
        jpeg = None
        if not clear:
            path, _ = QFileDialog.getOpenFileName(self, f"给{name}选手机头像", "", "图片 (*.jpg *.jpeg *.png *.webp)")
            if not path:
                return
            jpeg = avatar_jpeg(QImage(path))
            if not jpeg:
                self.status.setText("这张图片打不开，请重新选择。")
                return
        self.bridge.run(her.set_avatar, role, jpeg)
        self.status.setText(f"{name}的手机备用头像已" + ("清除" if clear else "更新"))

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
            actions = QWidget()
            column = QVBoxLayout(actions)
            for title, show in (("复制地址暗号", False), ("显示地址二维码", True)):
                button = QPushButton(title)
                button.clicked.connect(lambda _=False, d=device, qr=show: self._address_code(d, qr))
                column.addWidget(button)
            forget = QPushButton("忘记")
            forget.clicked.connect(lambda _=False, dev=device.dev: self.bridge.forget(dev))
            column.addWidget(forget)
            self.devices.add_row(control_row(device.name, f"{time.strftime('%Y-%m-%d', time.localtime(device.paired))}"
                                             " 配对。忘记以后它就再也连不上，要重新扫码。", actions))
        if not self.bridge.store.devices:
            self.devices.add_row(control_row("还没有", "点上面的“显示配对码”，用手机上的 Wife 扫一下。", QWidget()))
        away = self.bridge.here()["away"]
        self.address.setText("、".join(away) if away else "暂时只能在家连接")

    def _address_code(self, device, qr):
        here = self.bridge.here()
        text = encode_here_uri(device.key, device.dev, here)
        self.status.setText("仅这部手机可用。" if here["away"] else "当前只有内网地址，外出暂时无法直连。")
        if not qr:
            QApplication.clipboard().setText(text)
            self.status.setText("已复制地址暗号。" + self.status.text())
            return
        dialog = QDialog(self)
        dialog.setWindowTitle(device.name + " · 地址二维码")
        code = QLabel()
        code.setPixmap(qr_pixmap(text, 440))
        QVBoxLayout(dialog).addWidget(code)
        dialog.exec()

    def _mapping(self):
        value = self.mapping.text().strip()
        if value:
            try:
                ip, port = value.split(":")
                if not ipaddress.IPv4Address(ip).is_global or not 0 < int(port) <= 65535:
                    raise ValueError
                value = f"{ip}:{int(port)}"
            except ValueError:
                self.status.setText("请填写公网 IPv4:端口。")
                return
        self.bridge.run(lambda: self.bridge.store.set(mapped_ipv4=value))
        self.refresh()

    def _mail_form(self, find):
        saved = self.bridge.store.mail_config or {}
        self.mail_form = QWidget()
        form = QFormLayout(self.mail_form)
        provider = QComboBox()
        provider.addItems(list(PRESETS))
        self.host = QLineEdit(saved.get("host", PRESETS["Gmail"]))
        provider.setCurrentText(next((k for k, v in PRESETS.items() if v == self.host.text()), "自定义 IMAP"))
        self.port = QSpinBox()
        self.port.setRange(1, 65535)
        self.port.setValue(saved.get("port", 993))
        provider.currentTextChanged.connect(lambda name: (self.host.setText(PRESETS[name]), self.port.setValue(993)))
        self.user = QLineEdit(saved.get("user", ""))
        self.password = QLineEdit(saved.get("password", ""))
        self.password.setEchoMode(QLineEdit.EchoMode.Password)
        self.host.textChanged.connect(self.password.clear)
        self.port.valueChanged.connect(self.password.clear)
        form.addRow("服务商", provider)
        form.addRow("IMAP 主机", self.host)
        form.addRow("TLS 端口", self.port)
        form.addRow("邮箱地址", self.user)
        form.addRow("应用专用密码", self.password)
        form.addRow(label("仅用 IMAP 写加密草稿，不发邮件。需支持密码登录。首次连接会把配置加密发给未配置的配对 iPhone。", "managementSmall"))
        test = QPushButton("测试并立即同步")
        test.clicked.connect(self._test_mail)
        sync = QPushButton("同步邮箱配置到手机")
        sync.clicked.connect(self._sync_mail)
        form.addRow(test, sync)
        self.mail_status = label("", "managementSmall")
        form.addRow(self.mail_status)
        self._mail_done.connect(lambda: self.mail_form.setEnabled(True))
        find.add_row(self.mail_form)
        self.mail_form.setVisible(self.bridge.store.find == "mail")

    def _sync_mail(self):
        count = self.bridge.run(self.bridge.her.sync_mail)
        self.mail_status.setText(f"已向 {count} 部在线手机发送保存的配置。" if count else "请先验证邮箱并连上手机。")

    def _test_mail(self):
        config = dict(host=self.host.text().strip(), port=self.port.value(),
                      user=self.user.text().strip(), password=self.password.text())
        if not all(config.values()):
            self.mail_status.setText("请填完整邮箱配置。")
            return
        self.mail_form.setEnabled(False)
        self.mail_status.setText("正在验证邮箱…")

        async def test():
            try:
                if await self.bridge.link.publish_mail(config):
                    self.bridge.her.sync_mail()
            finally:
                self._mail_done.emit()

        asyncio.run_coroutine_threadsafe(test(), self.bridge.loop)

    def _find(self, value: str) -> None:
        self.mail_form.setVisible(value == "mail")

        def update():
            self.bridge.store.set(find=value)
            self.bridge.her._tell_all(self.bridge.link.here())

        self.bridge.run(update)
        self.status.setText("已更新寻址方式，离线手机会在下次连接时同步。")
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
