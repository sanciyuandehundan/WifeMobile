"""电脑端 UDP 18766 端口（protocol.md）：配对、握手、会话漫游，以及可选的对等 BT DHT 发布（零 STUN、零白嫖）。"""
from __future__ import annotations

import asyncio
import logging
import os
import socket
import time
from dataclasses import dataclass, field
from urllib.parse import quote

from cryptography.exceptions import InvalidTag

from . import bt_pan
from .crypto import Seen, b64, day, dht_key, hk, link_key, open_sealed, seal, stamp, unb64, x25519_pair
from .dht import BOOTSTRAP, Node
from .mail_beacon import MailBeaconClient
from .net import PORT, addr, global_ipv6, lan_ipv4
from .session import Session, session_keys
from .store import Device, Store

logger = logging.getLogger("mobile.link")
PAIRING_SECONDS = 300


@dataclass
class Pairing:
    secret: bytes
    private: object
    public: bytes
    until: float
    answered: dict = field(default_factory=dict)       # 手机公钥 → 配对回包缓存（防止首个回包丢失）


class _Port(asyncio.DatagramProtocol):
    def __init__(self, link: "Link") -> None:
        self.link = link

    def datagram_received(self, data: bytes, address) -> None:
        self.link.received(data, address[:2])

    def error_received(self, exc: Exception) -> None:      # Windows UDP 端口不可达 ICMP 回调忽略
        pass


class Link:
    def __init__(self, store: Store, *, port: int = PORT, on_session=lambda session, device: None,
                 on_ended=lambda session, device: None, on_paired=lambda device: None, on_show=lambda: None,
                 on_here=lambda message: None, on_pan=None, on_mail=lambda note: None,
                 local: bool = False, bootstrap=BOOTSTRAP) -> None:
        self.store, self.port = store, port
        self.on_session, self.on_ended, self.on_paired, self.on_show = on_session, on_ended, on_paired, on_show
        self.on_here, self.on_pan, self.on_mail = on_here, on_pan, on_mail
        self._mail_lock = asyncio.Lock()
        self._mail_task = None
        self._mail_last = store.settings.get("mail_published")
        self._mail_due = store.settings.get("mail_due", 0.0)
        self.local, self.bootstrap = local, bootstrap
        self.sessions: dict[bytes, tuple[Session, Device]] = {}
        self.pairing: Pairing | None = None
        self.dht: Node | None = None
        self._seen = Seen()
        self._v4 = self._v6 = None
        self._last_here: dict | None = None
        self._published = 0.0
        self._tasks: list[asyncio.Task] = []
        self._upkeep: asyncio.Task | None = None

    @property
    def name(self) -> str:
        return self.store.settings.get("name") or socket.gethostname()

    async def start(self) -> None:
        """绑定 IPv4/IPv6 UDP 端口；若端口已被另一实例占用则抛 OSError。"""
        loop = asyncio.get_running_loop()
        self._v4, _ = await loop.create_datagram_endpoint(lambda: _Port(self), local_addr=("0.0.0.0", self.port),
                                                          allow_broadcast=True)
        self.port = self._v4.get_extra_info("sockname")[1]       # 单元测试可传 port=0
        try:
            sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.bind(("::", self.port))
            self._v6, _ = await loop.create_datagram_endpoint(lambda: _Port(self), sock=sock)
        except OSError:
            logger.info("这台电脑没有 IPv6")
        self._tasks.append(asyncio.create_task(self._watch()))

    def stop(self) -> None:
        for session, _device in list(self.sessions.values()):
            session.hang_up()
        for task in self._tasks:
            task.cancel()
        if self._mail_task:
            self._mail_task.cancel()
        if self.dht:
            self.dht.save()
        for port in (self._v4, self._v6):
            if port:
                port.close()

    def send(self, data: bytes, address) -> None:
        port = self._v6 if ":" in address[0] else self._v4
        if port:
            try:
                port.sendto(data, address)
            except OSError:
                pass

    def received(self, data: bytes, address) -> None:
        if data[:1] == b"d":
            if self.dht:
                self.dht.received(data, address)
        elif data[:3] == b"WP1":
            self._pair(data, address)
        elif data[:3] == b"WM1":
            self._handshake(data, address)
        elif data[:2] == b"WC":
            entry = self.sessions.get(data[2:6])
            if entry:
                entry[0].received(data, address)
        elif data == b"WSHOW" and address[0] == "127.0.0.1":
            self.on_show()

    # ── 电脑当前可达地址 ──
    def here(self, *, nodes: bool = True) -> dict:
        guard_bt_pan = bool(self.store.settings.get("bt_pan_guard", True))
        away = [addr(ip, self.port) for ip in global_ipv6(exclude_bt_pan=guard_bt_pan)]
        if mapped := self.store.settings.get("mapped_ipv4"):
            away.append(mapped)
        if self.store.find == "dht" and self.dht and self.dht.external():
            away.append(addr(*self.dht.external()))
        here = {"type": "here", "name": self.name, "find": self.store.find,
                "lan": [addr(ip, self.port) for ip in lan_ipv4()], "away": away}
        if nodes and self.store.find == "dht" and self.dht:
            here["nodes"] = self.dht.good()
        return here

    async def _watch(self) -> None:
        """每 30 秒巡检地址变化、同步蓝牙热点防偷流设置，并在开启 DHT 时刷新地址记录。"""
        while True:
            if self.on_pan:
                st = await asyncio.to_thread(bt_pan.sync_preference, self.store.settings.get("bt_pan_guard"))
                self.on_pan(st.protected if st.available else None)
            await self._follow_find()
            here = self.here(nodes=False)
            changed = here != self._last_here
            self._last_here = here
            if changed:
                update = self.here()
                for session, _device in self.sessions.values():
                    session.message(update)
                self.on_here(update)
            if self.store.find == "mail" and self.store.settings.get("mail_dpapi"):
                if self._mail_task is None or self._mail_task.done():
                    self._mail_task = asyncio.create_task(self.publish_mail())
            if self.dht and (changed or time.time() - self._published > 3600):
                await self.publish()
            await asyncio.sleep(30)

    async def publish_mail(self, config=None) -> bool:
        async with self._mail_lock:
            if self.store.find != "mail":
                return False
            here = self.here(nodes=False)
            devices = list(self.store.devices.values())
            signature = [here["away"], sorted(b64(d.dev) for d in devices)]
            if config is None and (not devices or not here["away"] or
                                   (signature == self._mail_last and time.time() < self._mail_due)):
                return False
            try:
                current = config or self.store.mail_config
                client = MailBeaconClient(**current)
                folder = await asyncio.to_thread(client.publish, devices, here)
                if self.store.find != "mail":
                    return False
                due = time.time() + 6 * 3600
                self.store.save_mail(current, published=signature, due=due)
            except Exception:
                if config is None:
                    self._mail_last, self._mail_due = signature, time.time() + 300
                self.on_mail("邮箱同步失败，请核对 IMAP、网络和应用专用密码。")
                return False
            self._mail_last, self._mail_due = signature, due
            note = "邮箱已验证。" if not devices else "已更新地址暗号。"
            if not here["away"]:
                note += "目前没有可外出直连的公网地址。"
            if folder == "INBOX":
                note += "找不到草稿箱，已回退到收件箱 INBOX。"
            self.on_mail(note)
            return True

    async def _follow_find(self) -> None:
        """开启 DHT 时作为完整对等节点加入并维护路由表；切回其他方式时立即停止（代码检查-1117）。"""
        if self.store.find == "dht" and self.dht is None:
            self.dht = Node(self.send, cache=self.store.dht_file, local=self.local, bootstrap=self.bootstrap)
            self._upkeep = asyncio.create_task(self.dht.maintain())
            self._tasks.append(self._upkeep)
            await self.dht.join()
        elif self.store.find != "dht" and self.dht is not None:
            self.dht.save()
            self.dht = None
            if self._upkeep is not None:
                self._upkeep.cancel()
                self._upkeep = None

    async def publish(self) -> None:
        if not self.dht:
            return
        here = self.here(nodes=False)
        devices = list(self.store.devices.values())
        any_stored = not devices
        for device in devices:
            took = await self.dht.put(dht_key(device.key, day()), b"pc", seal(device.key, stamp(here), b"pc"))
            logger.info("在 BT 网络里更新了电脑的地址（%s，%d 个节点收下）", device.name, took)
            if took > 0:
                any_stored = True
        # 若休眠刚唤醒网络尚未通（0 个节点收下），保留 _published 为旧值以便下个 30s 周期立即补发，而不干等 1 小时
        if any_stored:
            self._published = time.time()

    # ── 配对 ──
    def begin_pairing(self) -> str:
        """生成一次性配对二维码；旧配对码立刻作废，密钥绝不落盘。"""
        private, public = x25519_pair()
        self.pairing = Pairing(os.urandom(32), private, public, time.monotonic() + PAIRING_SECONDS)
        lan = ",".join(addr(ip, self.port) for ip in lan_ipv4())
        return f"wife://pair?v=1&pc={b64(public)}&s={b64(self.pairing.secret)}&n={quote(self.name)}&l={lan}"

    def end_pairing(self) -> None:
        """关闭配对码显示；刚配对成功的缓存回包保留 60 秒以防手机漏收（代码检查-1117）。"""
        if self.pairing is not None and self.pairing.answered and time.monotonic() <= self.pairing.until:
            return
        self.pairing = None

    def _pair(self, data: bytes, address) -> None:
        pairing = self.pairing
        if pairing is None or time.monotonic() > pairing.until or len(data) < 35 + 28:
            return
        head, phone = data[:35], data[3:35]
        if phone in pairing.answered:
            return self.send(pairing.answered[phone], address)
        if pairing.secret is None:
            return
        try:
            request = open_sealed(hk(pairing.secret, b"pair"), data[35:], head)
        except InvalidTag:
            return
        if not self._seen.fresh(request):
            return
        key = link_key(pairing.private, pairing.public, phone, pairing.secret, pc_side=True)
        pairing.secret = pairing.private = None
        pairing.until = time.monotonic() + 60
        device = self.store.add(os.urandom(8), str(request.get("name") or "手机")[:40], key)
        reply = head + seal(key, stamp({**self.here(), "type": "paired", "dev": b64(device.dev)}), head)
        pairing.answered[phone] = reply
        self.send(reply, address)
        logger.info("配对了：%s", device.name)
        self.on_paired(device)

    # ── 握手与外网重连 ──
    def _handshake(self, data: bytes, address) -> None:
        device = self.store.devices.get(data[3:11])
        if device is None:
            return
        head = data[:11]
        try:
            message = open_sealed(device.key, data[11:], head)
        except InvalidTag:
            return
        kind = message.get("type")
        if kind == "offer":
            entry = self.sessions.get(unb64(message.get("sid", "")))
            if entry and entry[1] is device and getattr(entry[0], "answer_id", None) == message.get("id"):
                return self.send(entry[0].answer, address)
        if not self._seen.fresh(message):
            return
        if kind == "where":
            self.send(head + seal(device.key, stamp(self.here()), head), address)
        elif kind == "offer":
            self._answer(device, message, head, address)

    def _ended(self, sid: bytes, session: Session, device: Device) -> None:
        self.sessions.pop(sid, None)
        got = "、".join(f"{k} {v}" for k, v in session.got.items())
        logger.info("%s 断开了：收到 %s，最后一个包在 %.0f 秒前", device.name, got, time.monotonic() - session.heard)
        self.on_ended(session, device)

    def _answer(self, device: Device, offer: dict, head: bytes, address) -> None:
        for sid, (old, owner) in list(self.sessions.items()):
            if owner is device:
                old.close()
        sid, e_phone = unb64(offer["sid"]), unb64(offer["e"])
        private, e_pc = x25519_pair()
        to_pc, to_phone = session_keys(private, e_phone, device.key, sid, e_phone, e_pc)
        session = Session(self.send, sid, to_phone, to_pc, address, ping=float(offer.get("ping") or 5))
        session.answer_id = offer["id"]
        session.answer = head + seal(device.key, stamp({"type": "answer", "sid": offer["sid"], "re": offer["id"],
                                                        "e": b64(e_pc)}), head)
        self.sessions[sid] = (session, device)
        session.on_closed = lambda: self._ended(sid, session, device)
        self.send(session.answer, address)
        logger.info("%s 连上了（%s）", device.name, addr(*address[:2]))
        self.on_session(session, device)
        self._tasks = [t for t in self._tasks if not t.done()] + [asyncio.create_task(session.run())]
