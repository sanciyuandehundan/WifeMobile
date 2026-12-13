"""手机端与电脑 Wife 的唯一桥接（Add-on API）：收发消息、实时通话与哄睡音频、感官上行、手机声纹（eres2netv2-phone）落盘注册及通道优先级仲裁。"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import math
import os
import time
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import websockets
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
ASR_URL = "ws://127.0.0.1:9881/v1/mic/remote?name=%E6%89%8B%E6%9C%BA"     # name=手机
ASR_PHONE_SPEAKER_URL = "http://127.0.0.1:9881/v1/speaker/phone"
TOPICS = ["reply.delta", "reply.final", "reply.cancel", "presence", "share", "message", "mobile.haptic"]
TURN_SECONDS = 130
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
    app: str = "standby"                      # hello: open（前台）、standby（后台常驻）、fetch（iOS 唤醒拉取）
    talked: list = field(default_factory=list)
    sleep: bool = False
    voice_replies: bool = False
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


class Her:
    def __init__(self, binding: Path, folder: Path, devices=(), *, store=None, here=None, changed=lambda: None) -> None:
        """启动时为每部已配对手机初始化发件箱，离线期间她说的话会留在发件箱等手机连上（代码检查-1117）。"""
        self.binding, self.folder = binding, folder
        self.loop = asyncio.get_running_loop()
        self.client: Client | None = None
        self.name, self.awake, self.away, self.voiceprints = "", None, False, 0
        self.character = ""
        self.avatar_id = ""
        self.avatar: dict | None = None
        self._avatar_unavailable = False
        self.here, self.changed = here, changed
        self.card: dict | None = None
        self._card_changed = asyncio.Event()
        self.phones: dict[bytes, Phone] = {}
        self.call: Call | None = None
        self.bed: Bed | None = None
        self.sleep_supported = False
        self.gates: dict[str, bool] | None = None
        self.bt_pan_protected: bool | None = None
        self._asking: Phone | None = None
        self._streams: dict[int, dict] = {}
        self._stream_turns: dict[int, int] = {}
        self._turns: dict[int, tuple[dict, list[Phone]]] = {}
        self._tasks: list[asyncio.Task] = []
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

    def start(self) -> None:
        self._tasks = [asyncio.create_task(self._connect()), asyncio.create_task(self._fetch_card())]
        if self.relay is not None:
            self.relay.start()

    def stop(self) -> None:
        self._drop_bed(stop_source=False)
        self._end_call()
        for task in self._tasks:
            task.cancel()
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
        session.message(self._state())
        if self.card:
            session.message(self.card)

    def _now(self) -> float:
        return time.time()

    def _usb(self, wire: USB, on: bool) -> None:
        if on:
            phone = self._phone(wire.device)
            phone.usb = wire
            phone.ble_waiting = None
            phone.ble_disconnected_at = None
            wire.message(self._state())
            if self.here is not None:
                wire.message(self.here())
            if self.card:
                wire.message(self.card)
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
            if not phone.usb_connected and disconnected_at is not None:
                elapsed_s = now - disconnected_at
                if (elapsed_s >= BLE_RETURN_AWAY_SECONDS
                        and now - phone.ble_return_reported_at >= BLE_RETURN_COOLDOWN_SECONDS):
                    phone.ble_return_reported_at = now
                    away_minutes = max(1, round(elapsed_s / 60.0))
                    asyncio.create_task(self._emit_ble_returned_room(phone, away_minutes, ts=now))
            if not phone.usb_connected and not phone.wireless:
                wire.message(self._state())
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
        return self.phones[device.dev]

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
    def _message(self, phone: Phone, message: dict, *, usb: bool = False, bluetooth: bool = False) -> None:
        kind = message.get("type")
        if bluetooth and kind in ("relay", "relay-record", "pace", "call"):
            if kind == "call" and message.get("on"):
                phone.send({"type": "call", "note": "实时通话需要无线连接，蓝牙可以发语音消息"})
            return
        if usb and kind in ("pace", "call") and not phone.wireless:
            if kind == "call" and message.get("on"):
                phone.send({"type": "call", "note": "实时通话需要无线会话，USB 可发语音消息和无损音频中转"})
            return
        if self.relay is not None and kind == "relay":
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
            phone.app = str(message.get("app") or "open")
            phone.sleep = bool(message.get("sleep"))
            phone.voice_replies = message.get("voice_replies") is True
            phone.send(self._state())
            if self.avatar and message.get("avatar_id") != self.avatar_id:
                phone.send(self.avatar)
            if (bluetooth or usb) and self.card:
                phone.send(self.card)
            self._send_waiting(phone)
            self._listen()
        elif kind == "prefs":
            phone.voice_replies = message.get("voice_replies") is True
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
                if self.client is not None and phone.outbox.seen(item["id"]):
                    self._got(phone, item)
                elif self.client is not None and self._matches_role(item):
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
        sleep = await self._sleep(phone, text=text) if kind != "photo" and phone.sleep and self.sleep_supported else {}
        bed = self.bed if self.bed is not None and self.bed.phone is phone else None
        live = bool(bed is not None and (sleep.get("active") or sleep.get("was_active")))
        voiced = live and bool(sleep.get("active") or kind == "voice" or item.get("voice"))
        if live:
            bed.answers += 1
            await self._resubscribe()
        self._asking = phone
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
        self._got(phone, item)
        reply = str(result.get("reply") or "").strip()
        if not result.get("accepted") or not reply:
            return
        mine = self._her([phone], reply, **role)
        if not live and (kind == "voice" or item.get("voice")):
            await self._voice(mine, [phone], result.get("emotion"))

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
                phone.send({"type": "sleep", "on": False, "note": "仅用蓝牙时，请先开启电脑音频中转再哄睡"})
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

    # ── 手机端声纹录入上行与 eres2netv2-phone 模板同步 ──
    def _bound_wife_root(self) -> Path | None:
        try:
            raw = json.loads(self.binding.read_text(encoding="utf-8-sig")).get("wife_root", "")
        except (OSError, ValueError):
            return None
        if not raw:
            return None
        root = Path(raw)
        return root if root.is_dir() else None

    def _phone_templates_dir(self) -> Path | None:
        root = self._bound_wife_root()
        if root is None:
            return None
        engine_dir = root / "engines" / "asr_engine"
        if not engine_dir.is_dir():
            return None
        return engine_dir / "speakers" / "master" / "eres2netv2-phone"

    @staticmethod
    def _count_npy(folder: Path | None) -> int | None:
        if folder is None:
            return None
        return len(list(folder.glob("*.npy"))) if folder.is_dir() else 0

    @staticmethod
    def _http_phone_voiceprint(method: str, upload: bytes | None = None, *, url: str = ASR_PHONE_SPEAKER_URL) -> int | None:
        """直连本机 asr_daemon 的 /v1/speaker/phone，实时更新内存声纹并落盘 eres2netv2-phone/*.npy。"""
        req = urllib.request.Request(url, data=upload, method=method)
        if upload is not None:
            req.add_header("Content-Type", "audio/wav")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read().decode("utf-8"))
                return int(body["count"])
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            try:
                detail = json.loads(detail).get("detail") or detail
            except ValueError:
                pass
            raise ValueError(detail or f"声纹服务拒绝（HTTP {exc.code}）") from exc
        except (OSError, ValueError):
            return None

    def _direct_enroll_wife_root(self, *, clear: bool, upload: bytes | None) -> int | None:
        """当宿主 addon_api 尚未落盘且 :9881 未开启时，调用绑定的 WifeBody 声纹引擎直接写入/清空 eres2netv2-phone。"""
        root = self._bound_wife_root()
        folder = self._phone_templates_dir()
        if root is None or folder is None:
            return None
        if clear:
            for npy in folder.glob("*.npy"):
                npy.unlink(missing_ok=True)
            return 0
        script_dir = root / "scripts"
        if not (script_dir / "speaker_recognition.py").is_file() or upload is None:
            return None
        venv_py = root / "engines" / "asr_venv" / "Scripts" / "python.exe"
        python_bin = str(venv_py) if venv_py.is_file() else sys.executable
        fd, raw_wav = tempfile.mkstemp(prefix="wife-phone-vp-", suffix=".wav")
        wav_path = Path(raw_wav)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(upload)
            code = (
                "import json, sys; "
                f"sys.path.insert(0, {str(script_dir)!r}); "
                "from speaker_recognition import SpeakerRecognizer; "
                "r = SpeakerRecognizer(); "
                f"r.enroll([{str(wav_path)!r}], phone=True); "
                "print(json.dumps({'count': r.phone_templates()}))"
            )
            proc = subprocess.run(
                [python_bin, "-c", code],
                capture_output=True, text=True, encoding="utf-8", errors="replace",
                timeout=60, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            if proc.returncode != 0:
                err = (proc.stderr or proc.stdout).strip().splitlines()
                raise ValueError(err[-1] if err else "手机声纹特征提取失败")
            last = proc.stdout.strip().splitlines()[-1]
            return int(json.loads(last)["count"])
        finally:
            wav_path.unlink(missing_ok=True)

    def _sync_voiceprint_Operation(self, *, action: str, upload: bytes | None = None) -> int:
        folder = self._phone_templates_dir()
        before_disk = self._count_npy(folder)
        addon_count: int | None = None
        addon_err: Exception | None = None
        if self.client is not None:
            try:
                body = {"action": action}
                addon_count = int(self.client.request("voiceprint", body, upload=upload, timeout=60)["count"])
            except Exception as exc:
                addon_err = exc
                if action != "count" and folder is None:
                    raise

        after_disk = self._count_npy(folder)
        if action == "count":
            if after_disk is not None and after_disk > 0:
                return after_disk
            http_count = self._http_phone_voiceprint("GET") if folder is not None else None
            if http_count is not None:
                return http_count
            if after_disk is not None:
                return after_disk
            return addon_count or 0

        clear = action == "clear"
        # 若绑定目录下 eres2netv2-phone 已由宿主完成落盘/清空，直接采用真实模板数
        if folder is not None:
            disk_updated = (after_disk == 0) if clear else (before_disk is not None and after_disk is not None and after_disk > before_disk)
            if not disk_updated:
                http_count = self._http_phone_voiceprint("DELETE" if clear else "POST", None if clear else upload)
                if http_count is not None:
                    return http_count
                direct_count = self._direct_enroll_wife_root(clear=clear, upload=upload)
                if direct_count is not None:
                    return direct_count
                if addon_err is not None:
                    raise addon_err
            final_disk = self._count_npy(folder)
            if final_disk is not None:
                return final_disk

        if addon_count is not None:
            return addon_count
        if addon_err is not None:
            raise addon_err
        raise OSError("电脑上的 Wife 还没有准备好声纹服务")

    async def _enroll(self, phone: Phone, message: dict) -> None:
        try:
            previous = self.voiceprints
            if message.get("clear"):
                count = await asyncio.to_thread(self._sync_voiceprint_Operation, action="clear")
            else:
                if not isinstance(message.get("opus"), str) or not message["opus"]:
                    raise ValueError("没有收到录音数据")
                pcm = his_recording(message["opus"])
                samples = np.frombuffer(pcm, dtype="<i2")
                if samples.size < 16000:
                    raise ValueError("录音太短（至少读满 1.5 秒），请按住按钮再读一次")
                rms = float(np.sqrt(np.mean(samples.astype(np.float32) ** 2)))
                if rms < 40.0:
                    raise ValueError("几乎没有录到人声，请靠近麦克风再读一次")
                count = await asyncio.to_thread(self._sync_voiceprint_Operation, action="add", upload=wav(pcm))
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
    async def _connect(self) -> None:
        while True:
            try:
                before = self._state()
                if self.client is None:
                    health = await asyncio.to_thread(self._subscribe)
                else:
                    health = await asyncio.to_thread(self.client.health)
                await self._sync_health(health, before)
            except Exception as exc:
                if self.awake is not False:
                    self._drop_bed(stop_source=False)
                    logger.info("Wife 没有醒着（%s），过一会儿再试", exc)
                    self.awake = False
                    self.gates = None
                    self._tell_all(self._state())
            await asyncio.sleep(10)

    async def _sync_health(self, health: dict, before: dict) -> None:
        role = (health.get("name") or "", health.get("character") or "")
        if role != (self.name, self.character):
            self.name, self.character = role
            self.card = None
            self._card_changed.set()
        self.sleep_supported = bool(health.get("mobile_sleep"))
        if isinstance(raw_gates := health.get("sensory_gates"), dict):
            self.gates = {str(k): bool(v) for k, v in raw_gates.items() if isinstance(v, bool)}
        self.awake = True
        avatar_id = health.get("avatar_id") or ""
        if avatar_id != self.avatar_id:
            self.avatar_id, self.avatar, self._avatar_unavailable = avatar_id, None, False
        if self._state() != before:
            self._tell_all(self._state())
        if not avatar_id or self.avatar or self._avatar_unavailable:
            return
        try:
            image = await asyncio.to_thread(self.client.request, "avatar", {}, timeout=5)
            if image.get("avatar_id") == avatar_id and image.get("jpeg"):
                self.avatar = {"type": "avatar", "id": avatar_id, "jpeg": b64(base64.b64decode(image["jpeg"], validate=True))}
                self._tell_all(self.avatar)
        except WifeError as exc:
            if exc.status == 404:
                self._avatar_unavailable = True
            else:
                logger.debug("头像暂时取不到：%s", exc)
        except (OSError, TimeoutError, ValueError) as exc:
            logger.debug("头像暂时取不到：%s", exc)

    def _subscribe(self) -> dict:
        client = Client.from_binding(ADDON_ID, self.binding, timeout=10)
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
        client.on("presence", lambda b: later(self._presence, bool(b.get("away"))))
        client.on("share", lambda b: later(self._share, b))
        client.on("message", lambda b: later(self._written, b))
        client.on("mobile.haptic", lambda b: later(self._haptic, b))
        health = client.health()
        self.sleep_supported = bool(health.get("mobile_sleep"))
        if isinstance(raw_gates := health.get("sensory_gates"), dict):
            self.gates = {str(k): bool(v) for k, v in raw_gates.items() if isinstance(v, bool)}
        self.client = client
        try:
            self.voiceprints = self._sync_voiceprint_Operation(action="count")
        except (WifeError, OSError, ValueError):
            self.voiceprints = 0
        client.subscribe(**self._subscription())
        return health

    def _subscription(self) -> dict:
        call, using = self.call, any(p.connected and p.app == "open" for p in self.phones.values())
        context = (None if call.near else OUT) if call else OUT if self.away and using else \
            REACHABLE if self.away else ON_PHONE if using else None
        audio = call is not None or self.bed is not None or self.away
        record_at_desk = not audio and any(p.connected and p.app == "open" and p.voice_replies
                                           for p in self.phones.values())
        return {"topics": TOPICS, "audio": audio or record_at_desk, "audio_owner": audio, "context": context,
                **({"desktop_audio": True} if record_at_desk else {}),
                **({"mobile_call": call.phone.device.dev.hex()} if call and call.phone.sleep else
                   {"mobile_call": ""} if self.sleep_supported else {})}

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
        if body.get("source") == ADDON_ID:
            if self._asking is not None:
                self._asking.send(live)
            return
        phones = [p for p in self.phones.values() if self.away or p.app == "open" and p.connected or
                  self.call is not None and self.call.phone is p]
        for phone in phones:
            phone.send(live)
        if final and phones and live["text"]:
            item = self._her(phones, live["text"])
            wants_voice = [p for p in phones if self.away or p.voice_replies]
            if self.call is not None or not wants_voice:
                return
            turn, emotion = body.get("turn_id"), body.get("emotion")
            if self._recording(turn) or body.get("voiced", self.away):
                self._turns[turn] = (item, wants_voice)
                self.loop.call_later(10, self._missing_voice, turn, emotion)
            else:
                asyncio.create_task(self._voice(item, wants_voice, emotion))

    def _recording(self, turn):
        return any("pcm" in stream and stream["turn"] == turn for stream in self._streams.values())

    def _missing_voice(self, turn, emotion):
        if not self._recording(turn) and (entry := self._turns.pop(turn, None)) is not None:
            asyncio.create_task(self._voice(*entry, emotion=emotion))

    def _cancel_reply(self, turn):
        self._turns.pop(turn, None)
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
        if self.call is None or relay:
            stream.update(rate=rate, channels=channels, pcm=bytearray(), relay=relay,
                          relay_phone=relay_phone)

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
                self._finished(stream_id, False, turn_id=turn_id)
                if self.bed is not None:
                    self._bed_idle(self.bed)
        elif not stream.get("relay"):
            self._finished(stream_id, whole, turn_id=turn_id)
        if "pcm" not in stream:
            return
        entry = self._turns.pop(turn_id, None)
        if whole and entry is not None and stream["pcm"] and self.call is None:
            item, phones = entry
            item["opus"], item["ms"] = encode_her(np.frombuffer(bytes(stream["pcm"]), dtype=np.int16), stream["rate"],
                                                  stream["channels"])
            item["rev"] = int(item.get("rev", 1)) + 1
            self._keep(item, phones, relay_phone=stream["relay_phone"], stream_id=stream_id)

    def _played(self, stream_id: int) -> None:
        turn_id = self._stream_turns.pop(stream_id, None)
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

    async def _fetch_card(self) -> None:
        while True:
            self._card_changed.clear()
            name, character = self.name, self.character
            if self.client is not None and name:
                try:
                    card = await asyncio.to_thread(self.client.request, "offline")
                    if (name, character) == (self.name, self.character) and card.get("name", name) == name:
                        self.card = {**card, "type": "card", "name": name, "character": character}
                        self._tell_all(self.card)
                except Exception as exc:
                    logger.info("没拿到角色资料：%s", exc)
            try:
                await asyncio.wait_for(self._card_changed.wait(), timeout=600 if self.card else 10)
            except asyncio.TimeoutError:
                pass
