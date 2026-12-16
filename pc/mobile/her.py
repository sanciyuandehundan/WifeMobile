"""手机端与电脑 Wife 的唯一桥接（Add-on API）：收发消息、实时通话与哄睡音频、感官上行、手机声纹注册及通道优先级仲裁。"""
from __future__ import annotations

import asyncio
import base64
import logging
import math
import time
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import soxr
from wife_addon import Client, WifeError

from .chat import Outbox, item_id, now_ms
from .crypto import b64, unb64
from .relay import Relay
from .relay_wire import BLE, USB
from .session import Session
from .store import Device
from .voice import TAIL, MicIn, VoiceOut, encode_her, her_recording, his_recording, wav

logger = logging.getLogger("mobile.her")

ADDON_ID = "wife-mobile"
TOPICS = ["reply.delta", "reply.final", "reply.cancel", "reply.audio_done", "presence", "share", "message", "mobile.haptic"]
TURN_SECONDS = 130
MISSING_VOICE_SECONDS = 20.0
TURN_VOICE_TAIL_SECONDS = 1.5
BLE_RETURN_AWAY_SECONDS = 900.0
BLE_RETURN_COOLDOWN_SECONDS = 300.0
# 写入她输入中【附属应用】的位置上下文
ON_PHONE = {"他在哪": "在用手机和她说话"}
OUT = {"他在哪": "不在电脑前，在用手机和她说话"}
REACHABLE = {"他在哪": "不在电脑前，她说的话会发到他手机上"}


@dataclass
class Phone:
    device: Device
    outbox: Outbox
    usb: USB | None = None
    session: Session | None = None
    bluetooth: BLE | None = None
    supports_mail: bool = False
    app: str = "standby"                      # hello: open（前台）、standby（后台常驻）、fetch（iOS 唤醒拉取）
    talked: list = field(default_factory=list)
    sleep: bool = False
    voice_replies: bool = False
    device_state: bool = False
    avatar_id: str | None = None  # hello 后才知道手机已有哪张图
    ble_waiting: str | None = None
    ble_connected_at: float | None = None
    ble_disconnected_at: float | None = None
    ble_return_reported_at: float = 0.0

    @property
    def usb_connected(self) -> bool:
        return self.usb is not None and not self.usb.closed and self.usb.session

    @property
    def wireless(self) -> bool:
        return self.session is not None and not self.session.closed

    @property
    def ble_connected(self) -> bool:
        return self.bluetooth is not None and not self.bluetooth.closed

    @property
    def connected(self) -> bool:
        return self.usb_connected or self.wireless or self.ble_connected

    def send(self, message: dict) -> bool:
        """严格遵循优先级：USB > Wi-Fi/蓝牙PAN（wireless） > BLE。"""
        if self.usb_connected and self.usb.message(message):
            return True
        if self.wireless:
            self.session.message(message)
            return True
        return self.ble_connected and self.bluetooth.message(message)


@dataclass
class Call:
    phone: Phone
    near: bool
    voice: VoiceOut
    mic: MicIn = field(default_factory=MicIn)
    ended_turn: int | None = None
    heard: asyncio.Queue = field(default_factory=lambda: asyncio.Queue(maxsize=100))
    tasks: list = field(default_factory=list)


@dataclass
class Bed:
    phone: Phone
    voice: VoiceOut
    task: asyncio.Task | None
    stream: int | None = None
    answers: int = 0
    tail_until: float = 0.


@dataclass
class _TurnVoice:
    item: dict | None
    phones: list[Phone]
    pcm: bytearray = field(default_factory=bytearray)
    rate: int = 0
    channels: int = 0
    relay_phone: bytes | None = None
    last_stream_id: int | None = None
    missing_handle: asyncio.TimerHandle | None = None
    flush_handle: asyncio.TimerHandle | None = None
    received_audio: bool = False
    audio_done: bool = False


class Her:
    def __init__(self, folder: Path, devices=(), *, store=None, here=None, changed=lambda: None, set_pan=None) -> None:
        """启动时为每部已配对手机初始化发件箱，离线期间她说的话会留在发件箱等手机连上。"""
        self.folder = folder
        self.loop = asyncio.get_running_loop()
        self.client: Client | None = None
        self.name, self.awake, self.away, self.voiceprints = "", None, False, 0
        self.character = ""
        self.avatar_id = ""
        self.avatar: dict | None = None
        self._avatar_retry = 0.
        self._avatar_task: asyncio.Task | None = None
        self.set_pan = set_pan
        self.store = store
        self.here, self.changed = here, changed
        self.phones: dict[bytes, Phone] = {}
        self.call: Call | None = None
        self.bed: Bed | None = None
        self.sleep_supported = False
        self.gates: dict[str, bool] | None = None
        self.bt_pan_protected: bool | None = None
        self._asking: Phone | None = None
        self._streams: dict[int, dict] = {}
        self._stream_turns: dict[int, int] = {}
        self._turns: dict[int, _TurnVoice] = {}
        self._connection: asyncio.Task | None = None
        self._poll: asyncio.Task | None = None
        self._voice_tasks: set[asyncio.Task] = set()
        self._waiting_state: dict[bytes, Phone] = {}
        self._subscription_lock = asyncio.Lock()
        self.relay = None if store is None else Relay(
            lambda: store.devices, store.settings,
            self._relay_request, self._relay_result,
            on_usb=self._usb, on_bluetooth=self._bluetooth, on_message=self._wire_message,
        )
        for device in devices:
            self._phone(device)

    def paired(self, device: Device) -> None:
        self._phone(device)
        if self._connection is not None and self.awake:
            asyncio.create_task(self._refresh_voiceprints())

    def start(self) -> None:
        self._connection = asyncio.create_task(self._connect())
        if self.relay is not None:
            self.relay.start()

    def stop(self) -> None:
        self._drop_bed(stop_source=False)
        self._end_call()
        if self._connection is not None:
            self._connection.cancel()
        if self._poll is not None:
            self._poll.cancel()
        if self._avatar_task is not None:
            self._avatar_task.cancel()
        for task in list(self._voice_tasks):
            task.cancel()
        for turn in list(self._turns):
            self._cancel_turn_voice(turn)
        if self.client is not None:
            self.client.close()

    # ── 手机连接生命周期（USB / 无线 / BLE） ──
    def connected(self, session: Session, device: Device) -> None:
        phone = self._phone(device)
        phone.session = session
        session.on_message = lambda message: self._message(phone, message)
        session.on_audio = lambda seq, frame: self._audio(phone, seq, frame)
        if self.relay is not None:
            session.on_relay = lambda data: self.relay.wireless(phone, data)
        self._request_state(phone)

    def _now(self) -> float:
        return time.time()

    def _usb(self, wire: USB, on: bool) -> None:
        if on:
            phone = self._phone(wire.device)
            phone.usb = wire
            phone.ble_waiting = None
            phone.ble_disconnected_at = None
            self._request_state(phone)
            if self.here is not None:
                wire.message(self.here())
            self._send_waiting(phone)
        else:
            phone = self.phones.get(wire.device.dev)
            if phone is not None and phone.usb is wire:
                phone.usb = None
                self._listen()
        self.changed()

    def _bluetooth(self, wire: BLE, on: bool) -> None:
        if on:
            phone = self._phone(wire.device)
            now = self._now()
            disconnected_at = phone.ble_disconnected_at
            phone.bluetooth = wire
            phone.ble_connected_at = now
            phone.ble_disconnected_at = None
            phone.ble_waiting = None
            if (not phone.usb_connected and disconnected_at is not None and phone.device_state
                    and self.awake and self.gates and self.gates.get("device_state")):
                elapsed_s = now - disconnected_at
                if (elapsed_s >= BLE_RETURN_AWAY_SECONDS
                        and now - phone.ble_return_reported_at >= BLE_RETURN_COOLDOWN_SECONDS):
                    phone.ble_return_reported_at = now
                    away_minutes = max(1, round(elapsed_s / 60.0))
                    asyncio.create_task(self._emit_ble_returned_room(phone, away_minutes, ts=now))
            if not phone.usb_connected and not phone.wireless:
                self._request_state(phone)
                if self.here is not None:
                    wire.message(self.here())
        else:
            phone = self.phones.get(wire.device.dev)
            if phone is not None and phone.bluetooth is wire:
                phone.bluetooth = None
                phone.ble_disconnected_at = None if phone.usb_connected else self._now()
                self._listen()
        self.changed()

    async def _emit_ble_returned_room(self, phone: Phone, away_minutes: int, *, ts: float) -> None:
        if self.client is None:
            return
        try:
            body = {
                "session": phone.device.dev.hex(),
                "ts": float(ts),
                "ble_returned_room": {"away_minutes": int(away_minutes)},
            }
            await asyncio.to_thread(self.client.request, "mobile.life_state", body, timeout=5)
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("蓝牙近场回屋事件没能送达：%s", exc)

    def _wire_message(self, wire: USB | BLE, message: dict) -> None:
        phone = self.phones.get(wire.device.dev)
        if phone is None:
            return
        if isinstance(wire, USB) and phone.usb is wire:
            self._message(phone, message, usb=True)
        elif isinstance(wire, BLE) and phone.bluetooth is wire:
            self._message(phone, message, bluetooth=True)

    def here_changed(self, message: dict) -> None:
        for phone in self.phones.values():
            if (phone.usb_connected or phone.ble_connected) and not phone.wireless:
                phone.send(message)

    def ended(self, session: Session, device: Device) -> None:
        if self.relay is not None:
            self.relay.ended(session)
        phone = self.phones.get(device.dev)
        if phone is not None and phone.session is session:
            phone.session = None
            if self.bed is not None and self.bed.phone is phone:
                self._drop_bed()
            if self.call is not None and self.call.phone is phone:
                self._end_call()
            self._listen()

    def forget(self, device: Device) -> None:
        if self.relay is not None:
            self.relay.forget(device)
        self.phones.pop(device.dev, None)

    def _phone(self, device: Device) -> Phone:
        if device.dev not in self.phones:
            self.phones[device.dev] = Phone(device, Outbox(self.folder / device.dev.hex()))
        phone = self.phones[device.dev]
        if not phone.connected:
            phone.avatar_id = None
        return phone

    _DEFAULT_DENY_GATES = {
        "camera": False,
        "heart_rate": False,
        "health_sleep": False,
        "motion_activity": False,
        "device_state": False,
        "haptics": False,
    }

    def _state(self) -> dict:
        state = {"type": "state", "name": self.name, "character": self.character,
                 "awake": bool(self.awake), "away": self.away,
                 "avatar_id": self.avatar_id, "voiceprint": self.voiceprints, "sleep": self.sleep_supported}
        state["gates"] = dict(self.gates) if (self.awake and self.gates is not None) else dict(self._DEFAULT_DENY_GATES)
        if self.bt_pan_protected is not None:
            state["bt_pan_protected"] = self.bt_pan_protected
        return state

    def _role(self) -> dict:
        return {"her": self.name, "character": self.character}

    def _matches_role(self, item: dict) -> bool:
        if item.get("character") and self.character:
            return item["character"] == self.character
        return not item.get("her") or item["her"] == self.name

    def _tell_all(self, message: dict) -> None:
        for phone in self.phones.values():
            phone.send(message)

    # ── 手机上行消息分发 ──
    def sync_mail(self, phone: Phone | None = None) -> int:
        if not self.store or self.store.find != "mail" or not (config := self.store.mail_config):
            return 0
        targets = [phone] if phone else self.phones.values()
        return sum(bool(p.send({"type": "mail_cfg", **config, "force": phone is None}))
                   for p in targets if p.connected and p.supports_mail and p.device.dev in self.store.devices)

    def _message(self, phone: Phone, message: dict, *, usb: bool = False, bluetooth: bool = False) -> None:
        kind = message.get("type")
        if bluetooth and kind in ("relay", "relay-record", "pace", "call"):
            if kind == "call" and message.get("on"):
                phone.send({"type": "call", "note": "实时通话需要无线连接，蓝牙可以发语音消息"})
            return
        if usb and kind in ("pace", "call") and not phone.wireless:
            if kind == "call" and message.get("on"):
                phone.send({"type": "call", "note": "连上无线网络就能通话，现在可以发语音"})
            return
        if kind == "bt-pan" and self.set_pan and isinstance(message.get("on"), bool):
            if self.bt_pan_protected is not None and message["on"] != self.bt_pan_protected:
                self.set_pan(message["on"])
        elif self.relay is not None and kind == "relay-retry":
            self.relay.retry()
        elif self.relay is not None and kind == "relay":
            self.relay.listen(phone, message.get("on") is True)
        elif self.relay is not None and kind == "relay-record" and isinstance(message.get("data"), str):
            try:
                data = unb64(message["data"])
            except ValueError:
                return
            self.relay.wireless(phone, data)
        elif kind == "hello":
            if bluetooth and (phone.usb_connected or phone.wireless):
                return
            phone.supports_mail = isinstance(message.get("need_mail"), bool)
            if message.get("need_mail") is True:
                self.sync_mail(phone)
            if self.here:
                phone.send(self.here())
            phone.app = str(message.get("app") or "open")
            phone.sleep = bool(message.get("sleep"))
            phone.voice_replies = message.get("voice_replies") is True
            phone.device_state = message.get("device_state") is True
            phone.avatar_id = message.get("avatar_id") or ""
            self._request_state(phone)
            self._send_waiting(phone)
            self._listen()
        elif kind == "state":
            phone.avatar_id = message.get("avatar_id") or ""
            self._request_state(phone)
        elif kind == "prefs":
            phone.voice_replies = message.get("voice_replies") is True
            phone.device_state = message.get("device_state") is True
            self._listen()
        elif kind == "pace" and phone.session is not None:
            phone.session.ping_every = float(message.get("ping") or 5)
        elif kind == "got":
            ids = message.get("ids") or []
            revs = message.get("revs") if isinstance(message.get("revs"), dict) else None
            phone.outbox.got(ids, revs=revs)
            acked_ids = [e["id"] if isinstance(e, dict) else e for e in ids]
            if phone.ble_waiting in acked_ids:
                phone.ble_waiting = None
                if phone.ble_connected and not phone.usb_connected and not phone.wireless:
                    self._send_waiting(phone)
        elif (kind in ("say", "voice", "photo") and message.get("id")
              and not any(item["id"] == message["id"] for item in phone.talked)):
            phone.talked.append(message)
            if len(phone.talked) == 1:
                asyncio.create_task(self._talk(phone))
            elif self._connection is not None:
                self._refresh()
        elif kind == "call":
            on, near = bool(message.get("on")), bool(message.get("near", True))
            if on and self.call is not None and self.call.phone is phone:
                self.call.near = near
            elif on:
                self._end_call()
                self._drop_bed()
                self._start_call(phone, near)
            elif self.call is not None and self.call.phone is phone:
                self._end_call()
            self._listen()
        elif kind == "sleep" and phone.sleep:
            asyncio.create_task(self._sleep(phone, on=bool(message.get("on"))))
        elif kind == "enroll":
            asyncio.create_task(self._enroll(phone, message))
        elif kind == "camera_frame":
            asyncio.create_task(self._camera_frame(phone, message))
        elif kind == "touch":
            asyncio.create_task(self._touch(phone, message))
        elif kind == "biometrics":
            asyncio.create_task(self._biometrics(phone, message))
        elif kind == "health":
            asyncio.create_task(self._health(phone, message))
        elif kind == "life_state":
            asyncio.create_task(self._life_state(phone, message))

    async def _talk(self, phone: Phone) -> None:
        while phone.talked:
            item = phone.talked[0]
            attempts = int(item.get("_attempts", 0))
            try:
                if self._connection is not None:
                    await self._refresh()
                if self.client is not None and phone.outbox.seen(item["id"]):
                    self._got(phone, item)
                elif self.client is not None and self.awake and self._matches_role(item):
                    await self._answer(phone, item)
                phone.talked.pop(0)
            except Exception as exc:
                is_transient = isinstance(exc, (OSError, TimeoutError)) or (
                    isinstance(exc, WifeError) and (exc.status >= 500 or exc.status == 0)
                )
                logger.warning("没能把他从手机发来的%s交给她：%s", {"say": "话", "voice": "语音", "photo": "照片"}[item["type"]],
                               exc)
                if is_transient and attempts < 2 and phone.connected:
                    item["_attempts"] = attempts + 1
                    await asyncio.sleep(min(4.0, 0.5 * (2 ** attempts)))
                    continue
                phone.talked.pop(0)

    @staticmethod
    def _got(phone: Phone, item: dict) -> None:
        phone.outbox.remember(item["id"])
        phone.send({"type": "got", "ids": [item["id"]], **Her._item_role(item)})

    @staticmethod
    def _item_role(item: dict) -> dict:
        return {key: item[key] for key in ("her", "character") if key in item}

    async def _answer(self, phone: Phone, item: dict) -> None:
        client, kind = self.client, item["type"]
        role = self._role()
        if kind == "voice":
            heard = await asyncio.to_thread(client.request, "stt", {"speaker": "phone"},
                                            upload=wav(his_recording(item["opus"])), timeout=60)
            reason = str(heard.get("reason") or "")
            if reason == "unavailable":
                raise WifeError("语音识别暂不可用", 503)
            his = bool(heard.get("master", True))
            heard_text = str(heard.get("text") or "")
            phone.send({"type": "heard", "id": item["id"], "text": heard_text, "ok": his,
                        **({"reason": reason} if reason else {}), **self._item_role(item)})
            if not his or not heard_text:
                return self._got(phone, item)
            text = heard_text
        seen = []
        if kind == "photo":
            try:
                resp = await asyncio.to_thread(client.request, "see", {"about": "他用手机拍了发给她的照片"},
                                               upload=unb64(item["jpeg"]), timeout=60)
                raw_text = resp.get("text") if isinstance(resp, dict) else ""
                desc = (raw_text or "").strip()
                seen = [f"他从手机发来一张照片：{desc}" if desc else "他从手机发来一张照片"]
            except WifeError:
                seen = ["他从手机发来一张照片，她现在看不了图片"]
            text = "[照片]" + str(item.get("text") or "")
        elif kind != "voice":
            text = str(item.get("text") or "").strip()[:2000]
        wants_sleep = (self.bed is not None and self.bed.phone is phone) or any(
            k in text for k in ("哄", "睡", "晚安", "失眠", "困"))
        sleep = (await self._sleep(phone, text=text)
                 if kind != "photo" and phone.sleep and self.sleep_supported and wants_sleep else {})
        bed = self.bed if self.bed is not None and self.bed.phone is phone else None
        live = bool(bed is not None and (sleep.get("active") or sleep.get("was_active")))
        voiced = live and bool(sleep.get("active") or kind == "voice" or item.get("voice"))
        if live:
            bed.answers += 1
            await self._resubscribe()
        self._asking = phone
        t0 = time.monotonic()
        try:
            result = await asyncio.to_thread(client.request, "input", {
                "text": text, "msg_id": item["id"], "input_type": "voice" if kind == "voice" else "text",
                "present": live, "voice": voiced, "wait": True, **({"seen": seen} if seen else {})},
                timeout=TURN_SECONDS)
        finally:
            self._asking = None
            if live:
                bed.answers -= 1
                self._bed_idle(bed)
        rtt_ms = getattr(phone.session, "rtt_ms", None)
        logger.info("手机消息回复耗时 %.0f ms（连接 RTT=%s ms）", (time.monotonic() - t0) * 1000,
                    rtt_ms if rtt_ms is not None else "-")
        self._got(phone, item)
        reply = str(result.get("reply") or "").strip()
        if not result.get("accepted") or not reply:
            return
        mine = self._her([phone], reply, **role)
        if not live and (kind == "voice" or item.get("voice")):
            self._spawn_voice(mine, [phone], result.get("emotion"))

    async def _sleep(self, phone, **request):
        client = self.client
        if not phone.connected or not self.awake or not self.sleep_supported or client is None:
            if "on" in request:
                phone.send({"type": "sleep", "on": False, "note": "先让电脑上的她醒着，再试一次"})
            return {}
        if ((self.bed is not None and self.bed.phone is not phone)
                or (self.call is not None and self.call.phone is not phone)):
            if request.get("on"):
                phone.send({"type": "sleep", "on": False, "note": "另一台手机正在听她"})
            return {}
        relayed = self.relay is not None and self.relay.active is not None and self.relay.active.wire.device is phone.device
        if not phone.wireless and not relayed:
            if request.get("on"):
                phone.send({"type": "sleep", "on": False, "note": "先把电脑声音转到耳机，就能听她哄你睡了"})
            return {}
        session = phone.session
        try:
            state = await asyncio.to_thread(client.request, "mobile.sleep", {"session": phone.device.dev.hex(), **request})
        except (WifeError, OSError, TimeoutError) as exc:
            logger.info("没能切换哄睡：%s", exc)
            if "on" in request:
                phone.send({"type": "sleep", "on": self.bed is not None and self.bed.phone is phone,
                            "note": "哄睡没能切换，再试一次"})
            return {}
        relayed = self.relay is not None and self.relay.active is not None and self.relay.active.wire.device is phone.device
        if state["active"] and phone.wireless and phone.session is session and not relayed:
            self._bed_for(phone)
        elif not state["enabled"] and request.get("on"):
            phone.send({"type": "sleep", "on": False, "note": "电脑上的声音关着"})
        return state

    def _bed_for(self, phone):
        if self.bed is None:
            if self.call is not None and self.call.phone is phone:
                voice, task = self.call.voice, None
            else:
                voice = VoiceOut(phone.session.audio, self._played, channels=2)
                task = asyncio.create_task(voice.run())
            self.bed = Bed(phone, voice, task)
            phone.send({"type": "sleep", "on": True})
            self._listen()
        return self.bed

    def _drop_bed(self, *, stop_source=True):
        bed, self.bed = self.bed, None
        if bed is None:
            return
        if bed.task is not None:
            bed.task.cancel()
            for stream_id in list(bed.voice.pending):
                self._finished(stream_id, False)
        if bed.stream is not None:
            bed.voice.end_bed(bed.stream)
        bed.phone.send({"type": "sleep", "on": False})
        if stop_source and self.client is not None:
            self.loop.run_in_executor(None, self.client.request, "mobile.sleep",
                                      {"session": bed.phone.device.dev.hex(), "on": False})
        self._listen()

    def _bed_idle(self, bed):
        def drained():
            if (self.bed is bed and bed.stream is None and not bed.voice.pending
                    and not bed.answers and self.loop.time() >= bed.tail_until):
                self._drop_bed(stop_source=False)
        self.loop.call_later(max(.35, bed.tail_until - self.loop.time() + .02), drained)

    def _her(self, phones: list[Phone], text: str, **role) -> dict:
        item = {"type": "her", "id": item_id(), "t": now_ms(), "rev": 1, "text": text, **role}
        self._keep(item, phones)
        return item

    def _keep(self, item: dict, phones: list[Phone], *, relay_phone=None, stream_id=None) -> None:
        item.setdefault("her", self.name)
        item.setdefault("character", self.character)
        for phone in phones:
            message = {**item, "relay_stream": stream_id} if phone.device.dev == relay_phone else item.copy()
            phone.outbox.put(message)
            phone.send(message)

    def _spawn_voice(self, item, phones, emotion) -> None:
        task = asyncio.create_task(self._voice(item, phones, emotion))
        self._voice_tasks.add(task)
        task.add_done_callback(self._voice_tasks.discard)

    async def _voice(self, item, phones, emotion):
        if self.client is None or self.call is not None:
            return
        try:
            audio = await asyncio.to_thread(self.client.request, "tts", {"text": item["text"], "emotion": emotion},
                                            timeout=90)
            item["opus"], item["ms"] = her_recording(audio.data)
            item["rev"] = int(item.get("rev", 1)) + 1
        except (OSError, TimeoutError, WifeError, ValueError) as exc:
            logger.warning("没能生成手机语音消息：%s", exc)
            return
        if self.call is None:
            self._keep(item, phones)

    @staticmethod
    def _send_waiting(phone: Phone) -> None:
        if phone.usb_connected or phone.wireless:
            for item in phone.outbox.waiting():
                phone.send(item)
        elif phone.ble_waiting is None:
            # 仅在低功耗蓝牙单通道时逐条排空，避免历史大量语音堵死 GATT 队列
            for item in phone.outbox.waiting():
                if phone.send(item):
                    phone.ble_waiting = item["id"]
                    break

    def _voiceprint(self, action: str, upload: bytes | None = None) -> int:
        if self.client is None:
            raise OSError("先连上电脑上的她")
        result = self.client.request("voiceprint", {"action": action}, upload=upload, timeout=60)
        count = result.get("count") if isinstance(result, dict) else None
        if type(count) is not int or count < 0:
            raise ValueError("电脑没有确认声纹数量")
        return count

    async def _enroll(self, phone: Phone, message: dict) -> None:
        try:
            previous = self.voiceprints
            if message.get("clear"):
                count = await asyncio.to_thread(self._voiceprint, action="clear")
            else:
                if not isinstance(message.get("opus"), str) or not message["opus"]:
                    raise ValueError("没有收到录音数据")
                pcm = his_recording(message["opus"])
                samples = np.frombuffer(pcm, dtype="<i2")
                if samples.size < 24000:
                    raise ValueError("录音太短（至少读满 1.5 秒），请按住按钮再读一次")
                rms = float(np.sqrt(np.mean(samples.astype(np.float32) ** 2)))
                if rms < 40.0:
                    raise ValueError("几乎没有录到人声，请靠近麦克风再读一次")
                count = await asyncio.to_thread(self._voiceprint, action="add", upload=wav(pcm))
            self.voiceprints = count
            phone.send({"type": "voiceprint", "count": self.voiceprints})
            if self.voiceprints != previous:
                self._tell_all(self._state())
        except Exception as exc:
            phone.send({"type": "voiceprint", "count": self.voiceprints, "error": str(exc)[:200]})

    async def _camera_frame(self, phone: Phone, message: dict) -> None:
        if self.client is None or not isinstance(message.get("jpeg"), str):
            return
        try:
            jpeg = unb64(message["jpeg"])
            if not jpeg:
                return
            raw_ts = float(message["ts"]) if message.get("ts") is not None else time.time()
            ts_sec = raw_ts / 1000.0 if raw_ts > 1e12 else raw_ts
            body = {
                "session": phone.device.dev.hex(),
                "ts": ts_sec,
                "timestamp": ts_sec,
                "trigger": str(message.get("trigger") or "periodic"),
                "facing": str(message.get("facing") or "front"),
            }
            await asyncio.to_thread(self.client.request, "mobile.camera", body, upload=jpeg, timeout=15)
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("手机摄像头抽帧没能送达：%s", exc)

    async def _touch(self, phone: Phone, message: dict) -> None:
        if self.client is None:
            return
        gesture = str(message.get("gesture") or "").strip()
        if not gesture:
            return
        try:
            body = {
                "session": phone.device.dev.hex(),
                "gesture": gesture,
                "intensity": float(message.get("intensity", 1.0)),
                "duration_ms": int(message.get("duration_ms", 0)),
            }
            await asyncio.to_thread(self.client.request, "mobile.touch", body, timeout=5)
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("手机触觉事件没能送达：%s", exc)

    async def _biometrics(self, phone: Phone, message: dict) -> None:
        if self.client is None or message.get("bpm") is None:
            return
        try:
            bpm = float(message["bpm"])
            ts_ms = int(message["ts_ms"]) if message.get("ts_ms") is not None else now_ms()
            timestamp = float(message["timestamp"]) if message.get("timestamp") is not None else ts_ms / 1000.0
            body = {
                "session": phone.device.dev.hex(),
                "source": str(message.get("source") or "healthkit"),
                "bpm": bpm,
                "baseline_bpm": float(message.get("baseline_bpm", bpm)),
                "delta_bpm": float(message.get("delta_bpm", 0.0)),
                "trend": str(message.get("trend") or "steady"),
                "quality": str(message.get("quality") or "good"),
                "ts_ms": ts_ms,
                "timestamp": timestamp,
            }
            await asyncio.to_thread(self.client.request, "mobile.biometrics", body, timeout=5)
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("手机心率数据没能送达：%s", exc)

    async def _health(self, phone: Phone, message: dict) -> None:
        if self.client is None:
            return
        try:
            body: dict = {"session": phone.device.dev.hex()}
            if message.get("ts") is not None:
                body["ts"] = float(message["ts"])
            has_section = False
            for key in ("sleep", "activity", "workout", "audio_exposure"):
                section = message.get(key)
                if isinstance(section, dict) and section:
                    body[key] = section
                    has_section = True
            if not has_section:
                return
            await asyncio.to_thread(self.client.request, "mobile.health", body, timeout=5)
            sleep_sec = body.get("sleep")
            if isinstance(sleep_sec, dict) and sleep_sec.get("night_key"):
                phone.send({"type": "health_ack", "night_key": str(sleep_sec["night_key"]), "ok": True})
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("手机健康作息数据没能送达：%s", exc)

    @staticmethod
    def _parse_positive_int(value) -> int | None:
        if isinstance(value, bool):
            return None
        if isinstance(value, (int, float)):
            if not math.isfinite(value):
                return None
            iv = int(round(value))
            return iv if iv > 0 else None
        return None

    @staticmethod
    def _sanitize_life_section(key: str, section: dict) -> dict:
        clean = dict(section)
        if key == "head" and "micro_motion" in clean:
            val = clean["micro_motion"]
            if isinstance(val, str) and val.strip():
                clean["micro_motion"] = val.strip()
            else:
                clean.pop("micro_motion", None)
        elif key == "device":
            for bkey in ("dark_room_screen", "single_earbud_off", "phone_above_face"):
                if bkey in clean and not isinstance(clean[bkey], bool):
                    clean.pop(bkey, None)
            if "charger_event" in clean:
                val = clean["charger_event"]
                if isinstance(val, str) and val.strip():
                    clean["charger_event"] = val.strip()
                else:
                    clean.pop("charger_event", None)
        elif key == "motion" and "stairs_climbed_floors" in clean:
            floors = Her._parse_positive_int(clean["stairs_climbed_floors"])
            if floors is not None:
                clean["stairs_climbed_floors"] = floors
            else:
                clean.pop("stairs_climbed_floors", None)
        return clean

    async def _life_state(self, phone: Phone, message: dict) -> None:
        if self.client is None or not isinstance(message, dict):
            return
        try:
            body: dict = {"session": phone.device.dev.hex()}
            raw_ts = message.get("ts")
            if raw_ts is not None and not isinstance(raw_ts, bool):
                try:
                    ts_val = float(raw_ts)
                    if math.isfinite(ts_val):
                        body["ts"] = ts_val
                except (ValueError, TypeError):
                    pass
            has_section = False
            for key in ("network", "motion", "head", "device"):
                section = message.get(key)
                if isinstance(section, dict) and section:
                    cleaned = self._sanitize_life_section(key, section)
                    if cleaned:
                        body[key] = cleaned
                        has_section = True
            if "moving_away" in message and message["moving_away"] is not None:
                ma = message["moving_away"]
                if isinstance(ma, (bool, int, float, dict)):
                    body["moving_away"] = ma
                    has_section = True
            for ev_key in ("earbud_connected", "late_night_wake",
                           "dark_room_screen", "single_earbud_off", "phone_above_face"):
                if message.get(ev_key) is True:
                    body[ev_key] = True
                    has_section = True
            for str_key in ("micro_motion", "charger_event"):
                val = message.get(str_key)
                if isinstance(val, str) and val.strip():
                    body[str_key] = val.strip()
                    has_section = True
            if "stairs_climbed_floors" in message:
                floors = self._parse_positive_int(message.get("stairs_climbed_floors"))
                if floors is not None:
                    body["stairs_climbed_floors"] = floors
                    has_section = True
            br = message.get("ble_returned_room")
            if isinstance(br, dict):
                away_m = self._parse_positive_int(br.get("away_minutes"))
                if away_m is not None:
                    body["ble_returned_room"] = {"away_minutes": away_m}
                    has_section = True
            if not has_section:
                return
            await asyncio.to_thread(self.client.request, "mobile.life_state", body, timeout=5)
        except (WifeError, OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("手机生活状态数据没能送达：%s", exc)

    # ── 实时通话：手机即他的麦克风与她的扬声器 ──
    def _start_call(self, phone: Phone, near: bool) -> None:
        call = self.call = Call(phone, near, VoiceOut(phone.session.audio, self._played, channels=2 if phone.sleep else 1))
        call.tasks = [asyncio.create_task(call.voice.run()), asyncio.create_task(self._microphone(call))]
        logger.info("%s 开始通话（%s）", phone.device.name, "在电脑旁" if near else "不在电脑前")

    def _end_call(self) -> None:
        call, self.call = self.call, None
        if call is None:
            return
        if self.bed is not None and self.bed.phone is call.phone:
            self._drop_bed()
        for task in call.tasks:
            task.cancel()
        for stream_id in list(call.voice.pending):
            self._finished(stream_id, False)
        logger.info("%s 的通话结束", call.phone.device.name)

    def _audio(self, phone: Phone, seq: int, frame: bytes) -> None:
        call = self.call
        if call is not None and call.phone is phone:
            pcm = call.mic.frame(seq, frame)
            if pcm and not call.heard.full():
                call.heard.put_nowait(pcm)

    async def _microphone(self, call: Call) -> None:
        stream_id = (int(time.time() * 1000) & 0x7FFF_FFFF) or 1
        sent_any = False
        try:
            while self.call is call:
                pcm = await call.heard.get()
                client = self.client
                if client is None:
                    await asyncio.sleep(0.5)
                    continue
                try:
                    await asyncio.to_thread(client.send_uplink_audio, stream_id, pcm)
                    sent_any = True
                except (OSError, WifeError, TimeoutError) as exc:
                    logger.debug("通话音频上行失败：%s", exc)
                    await asyncio.sleep(1)
        finally:
            if sent_any and self.client is not None:
                try:
                    await asyncio.to_thread(self.client.send_uplink_audio, stream_id, b"")
                except Exception:
                    pass

    # ── 与电脑宿主 Wife 同步 ──
    def _request_state(self, phone):
        if self._connection is None:
            self._send_state(phone)
            return
        self._waiting_state[phone.device.dev] = phone
        self._refresh()

    def _send_state(self, phone):
        phone.send(self._state())
        self._send_avatar(phone)

    def _send_avatar(self, phone):
        if self.avatar and phone.avatar_id not in (None, self.avatar_id) and phone.send(self.avatar):
            phone.avatar_id = self.avatar_id

    def _refresh(self):
        if self._poll is None or self._poll.done():
            self._poll = asyncio.create_task(self._poll_health())
        return self._poll

    async def _connect(self) -> None:
        while True:
            await self._refresh()
            await asyncio.sleep(10)

    async def _poll_health(self):
        before = self._state()
        try:
            health = await asyncio.to_thread(self._subscribe if self.client is None else self.client.health)
        except Exception as exc:
            if self.awake is not False:
                self._drop_bed(stop_source=False)
                logger.info("Wife 没有醒着（%s），过一会儿再试", exc)
                self.awake = False
                self.gates = None
            self._publish_state(before)
        else:
            self._sync_health(health, before)
            if not before["awake"] and self.awake and self.phones:
                asyncio.create_task(self._refresh_voiceprints())

    def _publish_state(self, before):
        targets = self.phones if self._state() != before else self._waiting_state
        for phone in targets.values():
            self._send_state(phone)
        self._waiting_state.clear()

    def _sync_health(self, health: dict, before: dict) -> None:
        self.name = health.get("name") or ""
        self.character = str(health.get("character") or "")
        self.sleep_supported = bool(health.get("mobile_sleep"))
        raw = health.get("sensory_gates")
        self.gates = {key: raw.get(key) is True for key in self._DEFAULT_DENY_GATES} if isinstance(raw, dict) else None
        self.awake = health.get("awake", True) is True
        avatar_id = str(health.get("avatar_id") or "")
        local = None
        if not avatar_id and self.store:
            local = self.store.settings.get("avatars", {}).get(self.character or self.name)
            if local:
                avatar_id = local["id"]
        if avatar_id != self.avatar_id:
            if self._avatar_task:
                self._avatar_task.cancel()
                self._avatar_task = None
            self.avatar_id, self.avatar, self._avatar_retry = avatar_id, local, 0.
        self._publish_state(before)
        if (avatar_id and not self.avatar and self.loop.time() >= self._avatar_retry
                and (self._avatar_task is None or self._avatar_task.done())):
            self._avatar_task = asyncio.create_task(self._fetch_avatar(avatar_id))

    async def _fetch_avatar(self, avatar_id):
        try:
            image = await asyncio.to_thread(self.client.request, "avatar", {}, timeout=5)
            if isinstance(image, dict) and str(image.get("avatar_id")) == avatar_id and image.get("jpeg"):
                jpeg = base64.b64decode(image["jpeg"], validate=True)
                self.avatar = {"type": "avatar", "id": avatar_id, "jpeg": b64(jpeg)}
                for phone in self.phones.values():
                    if phone.device.dev not in self._waiting_state:
                        self._send_avatar(phone)
        except WifeError as exc:
            if exc.status == 404:
                self._avatar_retry = self.loop.time() + 30
            else:
                logger.debug("头像暂时取不到：%s", exc)
        except (OSError, TimeoutError, ValueError, TypeError) as exc:
            logger.debug("头像暂时取不到：%s", exc)

    def set_avatar(self, role, jpeg):
        avatars = dict(self.store.settings.get("avatars", {}))
        if jpeg:
            avatars[role] = {"type": "avatar", "id": "mobile-" + item_id(), "jpeg": b64(jpeg)}
        else:
            avatars.pop(role, None)
        self.store.set(avatars=avatars)
        self._refresh()

    def _subscribe(self) -> dict:
        client = Client(ADDON_ID, timeout=10)
        later = self.loop.call_soon_threadsafe
        client.on("audio.start", lambda b: later(self._audio_start, b))
        client.on("audio.chunk", lambda b: later(self._audio_chunk, b["stream_id"], b["data"]))
        client.on("audio.end", lambda b: later(self._audio_end, b["stream_id"], True))
        client.on("audio.cancel", lambda b: later(self._audio_end, b["stream_id"], False))
        if self.relay is not None:
            client.on("relay.script", lambda b: later(self.relay.script, b))
        client.on("reply.delta", lambda b: later(self._reply, b, False))
        client.on("reply.final", lambda b: later(self._reply, b, True))
        client.on("reply.cancel", lambda b: later(self._cancel_reply, b.get("turn_id")))
        client.on("reply.audio_done", lambda b: later(self._speech_done, b.get("turn_id")))
        client.on("presence", lambda b: later(self._presence, bool(b.get("away"))))
        client.on("share", lambda b: later(self._share, b))
        client.on("message", lambda b: later(self._written, b))
        client.on("mobile.haptic", lambda b: later(self._haptic, b))
        try:
            health = client.health()
            self.sleep_supported = bool(health.get("mobile_sleep"))
            client.subscribe(**self._subscription())
        except Exception:
            client.close()
            raise
        self.client = client
        return health

    async def _refresh_voiceprints(self) -> None:
        previous = self.voiceprints
        try:
            count = await asyncio.to_thread(self._voiceprint, "count")
            if self.voiceprints == previous and count != previous:
                self.voiceprints = count
                if self.awake:
                    self._tell_all(self._state())
        except (WifeError, OSError, ValueError) as exc:
            logger.info("暂时查不到手机声纹数量：%s", exc)

    def _subscription(self) -> dict:
        call, using = self.call, any(p.connected and p.app == "open" for p in self.phones.values())
        context = (None if call.near else OUT) if call else OUT if self.away and using else \
            REACHABLE if self.away else ON_PHONE if using else None
        audio = call is not None or self.bed is not None or self.away
        record_at_desk = not audio and any(p.connected and p.app == "open" and p.voice_replies
                                           for p in self.phones.values())
        return {"topics": TOPICS, "audio": audio or record_at_desk, "audio_owner": audio, "context": context,
                "desktop_audio": record_at_desk, "mobile_call": call.phone.device.dev.hex() if call else ""}

    async def _resubscribe(self):
        async with self._subscription_lock:
            if self.client is not None:
                try:
                    await asyncio.to_thread(self.client.subscribe, **self._subscription())
                except (WifeError, OSError, TimeoutError) as exc:
                    logger.debug("还没能更新手机声音去向：%s", exc)

    def _listen(self) -> None:
        if self.client is not None:
            asyncio.create_task(self._resubscribe())

    def _presence(self, away: bool) -> None:
        if away != self.away:
            self.away = away
            logger.info("他%s电脑", "离开了" if away else "回到了")
            self._listen()
            if away and self.here is not None:
                # 离开电脑瞬间向仅连着蓝牙/USB 的手机推送最新 IPv6/DHT 地址，方便手机在走出房间前立即拉起无线外网会话
                self.here_changed(self.here())
            self._tell_all(self._state())

    def _reply(self, body: dict, final: bool) -> None:
        live = {"type": "reply", "turn": body.get("turn_id"), "text": body.get("text", ""), "final": final}
        if final and body.get("voiced"):
            live["voiced"] = True
        if body.get("source") == ADDON_ID:
            if self._asking is not None:
                self._asking.send(live)
            elif self.call is not None:
                self.call.phone.send(live)
                if final and live["text"]:
                    self._her([self.call.phone], live["text"])
            return
        phones = [p for p in self.phones.values() if self.away or p.app == "open" and p.connected or
                  self.call is not None and self.call.phone is p]
        for phone in phones:
            phone.send(live)
        if final and phones and live["text"]:
            item = self._her(phones, live["text"])
            wants_voice = [p for p in phones if self.away or p.voice_replies]
            turn, emotion = body.get("turn_id"), body.get("emotion")
            if self.call is not None or not wants_voice:
                self._cancel_turn_voice(turn)
                return
            if (entry := self._turns.get(turn)) is not None and entry.item is None:
                entry.item, entry.phones = item, wants_voice
                if entry.audio_done and not self._recording(turn):
                    self._finish_turn_voice(turn)
                elif entry.received_audio and not self._recording(turn):
                    self._schedule_turn_flush(turn, entry, TURN_VOICE_TAIL_SECONDS)
            elif self._recording(turn) or body.get("voiced", self.away):
                self._cancel_turn_voice(turn)
                entry = _TurnVoice(item=item, phones=wants_voice)
                entry.missing_handle = self.loop.call_later(
                    MISSING_VOICE_SECONDS, self._missing_voice, turn, emotion
                )
                self._turns[turn] = entry
            else:
                self._spawn_voice(item, wants_voice, emotion)

    def _recording(self, turn):
        return any("pcm" in stream and stream["turn"] == turn for stream in self._streams.values())

    def _cancel_turn_voice(self, turn) -> None:
        entry = self._turns.pop(turn, None)
        if entry is None:
            return
        if entry.missing_handle is not None:
            entry.missing_handle.cancel()
            entry.missing_handle = None
        if entry.flush_handle is not None:
            entry.flush_handle.cancel()
            entry.flush_handle = None

    def _schedule_turn_flush(self, turn, entry: _TurnVoice, delay: float) -> None:
        if entry.flush_handle is not None:
            entry.flush_handle.cancel()
        entry.flush_handle = self.loop.call_later(delay, self._finish_turn_voice, turn, True)

    @staticmethod
    def _append_turn_pcm(entry: _TurnVoice, pcm: bytearray | bytes, rate: int, channels: int) -> None:
        if not entry.pcm:
            entry.rate, entry.channels = rate, channels
            entry.pcm += pcm
            return
        if rate == entry.rate and channels == entry.channels:
            entry.pcm += pcm
            return
        if entry.channels == 1 and channels == 2:
            prev = np.frombuffer(bytes(entry.pcm), dtype=np.int16)
            entry.pcm = bytearray(np.repeat(prev, 2).tobytes())
            entry.channels = 2
        samples = np.frombuffer(bytes(pcm), dtype=np.int16)
        if channels == 2 and entry.channels == 2:
            samples = samples[:len(samples) // 2 * 2].reshape(-1, 2)
            if rate != entry.rate:
                samples = soxr.resample(samples, rate, entry.rate).astype(np.int16)
        else:
            if channels > 1:
                samples = samples[:len(samples) // channels * channels].reshape(-1, channels).mean(axis=1).astype(np.int16)
            if rate != entry.rate:
                samples = soxr.resample(samples, rate, entry.rate).astype(np.int16)
            if entry.channels > 1:
                samples = np.repeat(samples, entry.channels)
        entry.pcm += samples.tobytes()

    def _finish_turn_voice(self, turn, from_timer: bool = False) -> None:
        entry = self._turns.get(turn)
        if entry is None:
            return
        if from_timer:
            entry.flush_handle = None
            if self._recording(turn):
                return
        if entry.item is None:
            if from_timer:
                self._cancel_turn_voice(turn)
            else:
                entry.audio_done = True
                self._schedule_turn_flush(turn, entry, TURN_VOICE_TAIL_SECONDS)
            return
        if not from_timer and self._recording(turn):
            entry.audio_done = True
            return
        if not entry.pcm:
            if from_timer:
                self._cancel_turn_voice(turn)
            return
        self._cancel_turn_voice(turn)
        if self.call is not None:
            return
        item = entry.item
        item["opus"], item["ms"] = encode_her(
            np.frombuffer(bytes(entry.pcm), dtype=np.int16), entry.rate, entry.channels
        )
        item["rev"] = int(item.get("rev", 1)) + 1
        self._keep(item, entry.phones, relay_phone=entry.relay_phone, stream_id=entry.last_stream_id)

    def _missing_voice(self, turn, emotion):
        entry = self._turns.get(turn)
        if entry is None or entry.item is None:
            return
        entry.missing_handle = None
        if entry.received_audio or self._recording(turn):
            return
        self._cancel_turn_voice(turn)
        self._spawn_voice(entry.item, entry.phones, emotion)

    def _cancel_reply(self, turn):
        self._cancel_turn_voice(turn)
        self._tell_all({"type": "cancel", "turn": turn})

    def _written(self, body: dict) -> None:
        if body.get("text"):
            item = {"type": "her", "id": item_id(), "t": now_ms(), "text": str(body["text"])}
            if body.get("url"):
                item["link"] = str(body["url"])
            self._keep(item, list(self.phones.values()))

    def _share(self, body: dict) -> None:
        phones = [p for p in self.phones.values() if self.away or p.app == "open" and p.connected or
                  self.call is not None and self.call.phone is p]
        if phones and body.get("url"):
            self._keep({"type": "her", "id": item_id(), "t": now_ms(), "text": f"《{body.get('title', '')}》",
                        "link": str(body["url"])}, phones)

    def _haptic(self, body: dict) -> None:
        pattern = str(body.get("pattern") or "").strip()
        if not pattern:
            return
        message: dict = {"type": "haptic", "pattern": pattern}
        for key in ("intensity", "sharpness", "bpm", "duration_ms", "turn_id"):
            if key in body and body[key] is not None:
                message[key] = body[key]
        target = body.get("session")
        if target:
            phone = next((p for p in self.phones.values() if p.device.dev.hex() == target and p.connected), None)
            if phone is not None:
                phone.send(message)
            return
        self._tell_all(message)

    def _audio_start(self, body: dict) -> None:
        sid, rate, channels = body["stream_id"], int(body.get("sample_rate", 32000)), int(body.get("channels", 1))
        relay = body.get("kind") in ("relay", "relay-bed")
        relay_phone = None
        if relay:
            path = self.relay.audio_start(body) if self.relay is not None else None
            if body["kind"] == "relay-bed":
                return
            if path is not None:
                relay_phone = path.wire.device.dev
        if body.get("kind") == "sleep":
            phone = next((p for p in self.phones.values() if p.device.dev.hex() == body.get("session")
                          and p.wireless and p.sleep), None)
            if (phone is not None and (self.bed is None or self.bed.phone is phone)
                    and (self.call is None or self.call.phone is phone)):
                bed = self._bed_for(phone)
                bed.stream = sid
                bed.voice.start_bed(sid, rate, channels, float(body["share"]))
            elif self.client is not None:
                self.loop.run_in_executor(None, self.client.request, "mobile.sleep",
                                          {"session": body["session"], "on": False})
            return
        output = self.call or self.bed
        voice = output.voice if output is not None and not relay else None
        stream = self._streams[sid] = {"turn": body.get("turn_id")}
        if voice is not None:
            voice.start(sid, rate, channels)
            stream["live"] = voice
            if self.call is not None and stream["turn"] is not None:
                self.call.ended_turn = None
                self.call.phone.send({"type": "speech", "turn": stream["turn"], "on": True})
        if self.call is None or relay:
            stream.update(rate=rate, channels=channels, pcm=bytearray(), relay=relay,
                          relay_phone=relay_phone)
            if (turn := stream["turn"]) is not None and (entry := self._turns.get(turn)) is not None:
                if entry.flush_handle is not None:
                    entry.flush_handle.cancel()
                    entry.flush_handle = None

    def _audio_chunk(self, stream_id: int, data: bytes) -> None:
        if self.relay is not None and stream_id in self.relay.streams:
            self.relay.audio_chunk(stream_id, data)
        elif self.bed is not None and self.bed.stream == stream_id:
            self.bed.voice.chunk(stream_id, data)
        if (stream := self._streams.get(stream_id)) is not None:
            if "live" in stream:
                stream["live"].chunk(stream_id, data)
            if "pcm" in stream:
                stream["pcm"] += data

    def _audio_end(self, stream_id: int, whole: bool) -> None:
        if self.relay is not None and stream_id in self.relay.streams:
            self.relay.audio_end(stream_id, whole)
        if self.bed is not None and self.bed.stream == stream_id:
            bed = self.bed
            remaining = bed.voice.end_bed(stream_id)
            bed.stream = None
            bed.tail_until = self.loop.time() + remaining + TAIL
            self._bed_idle(bed)
            return
        stream = self._streams.pop(stream_id, None)
        if stream is None:
            return
        turn_id = stream.get("turn")
        if (voice := stream.get("live")) is not None:
            if whole and turn_id is not None:
                self._stream_turns[stream_id] = turn_id
            (voice.end if whole else voice.cancel)(stream_id)
            if not whole:
                self._stream_turns.pop(stream_id, None)
                self._call_speech_done(turn_id)
                self._finished(stream_id, False, turn_id=turn_id)
                if self.bed is not None:
                    self._bed_idle(self.bed)
        elif not stream.get("relay"):
            self._finished(stream_id, whole, turn_id=turn_id)
        if "pcm" not in stream or not whole or not stream["pcm"] or self.call is not None:
            return
        entry = self._turns.get(turn_id)
        if entry is None:
            if turn_id is None:
                return
            entry = self._turns[turn_id] = _TurnVoice(item=None, phones=[])
        self._append_turn_pcm(entry, stream["pcm"], stream["rate"], stream["channels"])
        entry.received_audio = True
        entry.last_stream_id = stream_id
        if stream["relay_phone"] is not None:
            entry.relay_phone = stream["relay_phone"]
        if entry.missing_handle is not None:
            entry.missing_handle.cancel()
            entry.missing_handle = None
        if entry.audio_done and entry.item is not None and not self._recording(turn_id):
            self._finish_turn_voice(turn_id)
        elif not self._recording(turn_id):
            delay = TURN_VOICE_TAIL_SECONDS if entry.item is not None else MISSING_VOICE_SECONDS
            self._schedule_turn_flush(turn_id, entry, delay)

    def _call_speech_done(self, turn) -> None:
        call = self.call
        if call is not None and turn is not None and turn != call.ended_turn and not call.voice.pending:
            call.ended_turn = turn
            call.phone.send({"type": "speech", "turn": turn, "on": False})

    def _speech_done(self, turn) -> None:
        self._call_speech_done(turn)
        if turn is not None:
            self._finish_turn_voice(turn)

    def _played(self, stream_id: int) -> None:
        turn_id = self._stream_turns.pop(stream_id, None)
        self._call_speech_done(turn_id)
        self._finished(stream_id, True, turn_id=turn_id)
        if self.bed is not None:
            self._bed_idle(self.bed)

    def _finished(self, stream_id: int, played: bool, *, turn_id=None) -> None:
        if self.client is not None:
            opts = {"turn_id": turn_id} if turn_id is not None else {}
            self.loop.run_in_executor(None, lambda: self.client.playback_finished(stream_id, played, **opts))

    async def _relay_request(self, method, body):
        if self.client is None:
            raise OSError("先让电脑上的 Wife 醒着")
        return await asyncio.to_thread(self.client.request, method, body, timeout=2)

    def _relay_result(self, stream_id, whole, sample, *, final=True):
        if self.client is not None:
            asyncio.create_task(self._report_relay_result(stream_id, whole, sample, final))

    async def _report_relay_result(self, sid, whole, sample, final):
        try:
            await self._relay_request("audio-result", {"id": sid, "played": whole, "samples": sample, "final": final})
        except (OSError, TimeoutError, WifeError) as exc:
            logger.debug("手机播放进度没能送达：%s", exc)
