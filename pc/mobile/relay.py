"""iPhone 播放与有线/蓝牙消息路由仲裁：严格执行优先级 USB > Wi-Fi/蓝牙PAN > BLE。"""
from __future__ import annotations

import asyncio
import ipaddress
import itertools
import json
import logging
import secrets
from dataclasses import dataclass

import numpy as np
import soxr
from cryptography.exceptions import InvalidTag
from wife_addon import WifeError

from . import ble, relay_capture, usbmux
from .net import BT_PAN_IPV4
from .relay_wire import (BED, BLE_MEDIA_20MS_SIZE, CONTROL, HEADER, MEDIA, MESSAGE, SCRIPT, WIFE, WIFE_STEREO,
                         BLE, Opus, USB, fields, metadata, record)

logger = logging.getLogger("mobile.relay")
PRIORITIES = {"usb": 2, "wireless": 1, "bluetooth": 0}


class Wireless:
    def __init__(self, phone, remote):
        self.device, self.session, self.remote = phone.device, phone.session, remote

    def allowed(self):
        if self.session.closed:
            return False
        ip = ipaddress.ip_address(self.session.addr[0].split("%")[0])
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return (ip.version == 4 and (ip.is_private or ip.is_loopback) or ip.is_link_local
                or ip.version == 6 and ip.is_global and self.remote())

    def send(self, data, *, reliable=False):
        if not self.allowed():
            return False
        if reliable:
            return self.session.relay_message(data)
        return self.session.relay_audio(data)


@dataclass(eq=False)
class Path:
    wire: USB | BLE | Wireless
    kind: str
    route: int
    ready: float = -100.
    fault: bool = False
    chat: bool = False
    media: int = 0
    media_ms: int = 10

    @property
    def usb(self) -> bool:
        return self.kind == "usb"

    @property
    def bluetooth(self) -> bool:
        return self.kind == "bluetooth"

    @property
    def raw_pcm(self) -> bool:
        return self.kind == "usb"

    @property
    def dedicated(self) -> bool:
        return self.kind in ("usb", "bluetooth")

    @property
    def priority(self) -> int:
        return PRIORITIES[self.kind]

    def send(self, track, stream=0, sample=0, payload=b"", *, reliable=False):
        return self.wire.send(record(track, self.route, stream, sample, payload), reliable=reliable)

    def control(self, action, stream=0, sample=0, **info):
        return self.send(CONTROL, stream, sample, metadata({"action": action, **info}), reliable=True)


class PCM:
    def __init__(self, path, sid, rate, channels, track):
        self.path, self.sid, self.rate, self.channels, self.track = path, sid, rate, channels, track
        self.converter = (soxr.ResampleStream(rate, 48000, channels, dtype="int16") if rate != 48000 else None)
        self.opus = None if path.raw_pcm else Opus(channels, bluetooth=path.bluetooth)
        self.pending = bytearray()
        self.sample = 0
        self.total = 0

    def feed(self, data, *, last=False):
        if self.converter is not None:
            samples = np.frombuffer(data, dtype="<i2").reshape(-1, self.channels)
            data = self.converter.resample_chunk(samples, last=last).astype("<i2", copy=False).tobytes()
        self.total += len(data) // (self.channels * 2)
        self.pending.extend(data)
        step = 480 * self.channels * 2
        if last and self.pending:
            self.pending.extend(bytes(-len(self.pending) % step))
        while len(self.pending) >= step:
            block = bytes(self.pending[:step])
            del self.pending[:step]
            if not self.path.send(self.track, self.sid, self.sample, self.opus.encode(block) if self.opus else block):
                return False
            self.sample += 480
        return True


class Relay:
    def __init__(self, devices, settings, request, result, *, open_capture=relay_capture.capture,
                 on_usb=lambda wire, on: None, on_bluetooth=lambda wire, on: None,
                 on_message=lambda wire, message: None):
        self.devices, self.settings, self.request, self.result = devices, settings, request, result
        self.open_capture = open_capture
        self.on_usb, self.on_bluetooth, self.on_message = on_usb, on_bluetooth, on_message
        self.paths = []
        self.active = None
        self.streams = {}
        self.waiting = set()
        self.capture = None
        self.capture_task = None
        self.capture_failed = False
        self.tasks = []
        self.changed = asyncio.Event()

    def start(self):
        self.tasks = [asyncio.create_task(self._usb()), asyncio.create_task(self._bluetooth()),
                      asyncio.create_task(self._watch()), asyncio.create_task(self._pulse())]

    async def stop(self):
        for task in self.tasks:
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        await self._switch(None)

    def _new_path(self, wire, kind):
        if isinstance(kind, bool):
            kind = "usb" if kind else "wireless"
        path = Path(wire, kind, secrets.randbits(52))
        self.paths.append(path)
        return path

    def _remove(self, path):
        if path in self.paths:
            self.paths.remove(path)
            if path.chat:
                if path.usb:
                    self.on_usb(path.wire, False)
                else:
                    self.on_bluetooth(path.wire, False)
            self.changed.set()

    async def _usb(self):
        """插线即探测配对 iPhone：既支持零延迟聊天控制（无需先选播放设备），也可随时零切换开销接管音频中转。"""
        while True:
            if self.devices() and (self.settings.get("relay_endpoint") or self.on_usb is not None):
                try:
                    ids = await asyncio.wait_for(usbmux.devices(), 1)
                except (OSError, EOFError, asyncio.TimeoutError):
                    ids = []
                for device in ids:
                    writer = path = None
                    try:
                        reader, writer = await asyncio.wait_for(usbmux.connect(device), 1)
                        wire = await asyncio.wait_for(USB.authenticate(reader, writer, self.devices()), 2)
                        path = self._new_path(wire, "usb")
                        path.chat = wire.session
                        path.control("offer", **({"messages": True} if wire.session else {}))
                        if wire.session:
                            self.on_usb(wire, True)
                        while path in self.paths:
                            data = await asyncio.wait_for(wire.receive(), 8 if wire.session else 3)
                            self._receive(path, data)
                    except (OSError, EOFError, asyncio.TimeoutError, ValueError, InvalidTag, KeyError):
                        pass
                    finally:
                        if writer is not None:
                            writer.close()
                        if path is not None:
                            self._remove(path)
            await asyncio.sleep(1.5)

    async def _bluetooth(self):
        while True:
            if self.settings.get("relay_bluetooth", True) and self.devices() and ble.available():
                found = await ble.devices(timeout=2.0)
                for device in found:
                    if not self.settings.get("relay_bluetooth", True):
                        break
                    conn = wire = path = None
                    try:
                        conn = await asyncio.wait_for(ble.connect(device), 6)
                        wire = await asyncio.wait_for(BLE.authenticate(conn, self.devices()), 4)
                        path = self._new_path(wire, "bluetooth")
                        path.chat = wire.session
                        path.control("offer", messages=wire.session)
                        if wire.session:
                            self.on_bluetooth(wire, True)
                        while path in self.paths and self.settings.get("relay_bluetooth", True):
                            data = await asyncio.wait_for(wire.receive(), 8 if wire.session else 3)
                            self._receive(path, data)
                    except (OSError, EOFError, asyncio.TimeoutError, ValueError, InvalidTag, KeyError):
                        pass
                    finally:
                        if path is not None:
                            self._remove(path)
                        if wire is not None:
                            await wire.aclose()
                        elif conn is not None:
                            await conn.aclose()
            await asyncio.sleep(2.0)

    def wireless(self, phone, data):
        path = next((p for p in self.paths if p.kind == "wireless" and p.wire.session is phone.session), None)
        if path is not None:
            self._receive(path, data)

    def listen(self, phone, on):
        if not phone.wireless:
            return
        path = next((p for p in self.paths if p.kind == "wireless" and p.wire.session is phone.session), None)
        if not on:
            if path is not None:
                self._remove(path)
            return
        if path is None:
            wire = Wireless(phone, lambda: self.settings.get("relay_remote", False))
            if wire.allowed():
                self._new_path(wire, "wireless").control("offer")
            else:
                phone.send({"type": "relay-status", "note": "当前网络未开启电脑声音转发"})

    def retry(self):
        self.capture_failed = False
        for path in self.paths:
            path.fault = False
        self.changed.set()

    def ended(self, session):
        for path in list(self.paths):
            if path.kind == "wireless" and path.wire.session is session:
                self._remove(path)

    def forget(self, device):
        for path in list(self.paths):
            if path.wire.device is device:
                self._remove(path)
                if path.dedicated:
                    path.wire.close()

    def _receive(self, path, data):
        if len(data) < HEADER.size:
            return
        track, route, sid, sample, payload = fields(data)
        if track == MESSAGE and path.chat:
            message = path.wire.messages.feed(route, sid, sample, payload)
            if message is not None:
                self.on_message(path.wire, message)
            return
        if track != CONTROL or route != path.route or len(data) > 1169:
            return
        try:
            message = json.loads(payload)
        except (UnicodeError, ValueError):
            return
        if not isinstance(message, dict):
            return
        action = message.get("action")
        if action == "ready":
            was = path.ready
            path.ready = asyncio.get_running_loop().time() if message.get("on") is True else -100.
            if was < 0 <= path.ready:
                if not self.settings.get("relay_endpoint"):
                    path.control("error", note="先在电脑上选一个播放设备")
                elif self.capture_failed and not path.fault:
                    path.fault = True
                    path.control("error", note="采集已暂停，请更换播放设备或重开中转")
            if (path is not self.active and path.ready > was + 2) or (path is self.active and path.ready < 0):
                self.changed.set()
        elif action == "bye":
            self._remove(path)
        elif action == "ping" and path.chat:
            return
        elif path is self.active:
            if action == "sleep":
                asyncio.create_task(self._sleep(path, message.get("on") is True))
            elif action in ("played", "progress") and sid in self.waiting:
                if action == "played":
                    self.waiting.remove(sid)
                self.result(sid, message.get("whole") is True, sample, final=action == "played")

    async def _sleep(self, path, on):
        try:
            state = await self.request("mobile.sleep", {"session": path.wire.device.dev.hex(), "on": on})
        except (OSError, TimeoutError, WifeError):
            state = {}
        if path is self.active:
            path.control("sleep", on=bool(state.get("active")))

    def _choose(self, now):
        bt_enabled = self.settings.get("relay_bluetooth", True)
        candidates = [p for p in self.paths if not p.fault and now - p.ready < 2.5
                      and self.devices().get(p.wire.device.dev) is p.wire.device
                      and (p.usb or (p.bluetooth and bt_enabled) or (p.kind == "wireless" and p.wire.allowed()))]
        if self.capture_failed or not self.settings.get("relay_endpoint") or not candidates:
            return None
        best = max(p.priority for p in candidates)
        if self.active in candidates and self.active.priority == best:
            return self.active
        return next(p for p in candidates if p.priority == best)

    async def _pulse(self):
        while True:
            for path in self.paths:
                if path.chat:
                    path.control("pulse")
            await asyncio.sleep(1)

    async def _watch(self):
        endpoint = None
        while True:
            self.changed.clear()
            now = asyncio.get_running_loop().time()
            selected = self.settings.get("relay_endpoint")
            endpoint_changed = endpoint != selected
            endpoint = selected
            if endpoint_changed:
                self.capture_failed = False
                for path in self.paths:
                    path.fault = False
                    if not selected and path.ready >= 0:
                        path.control("error", note="先在电脑上选一个播放设备")
            wanted = self._choose(now)
            if wanted is not self.active or wanted and endpoint_changed:
                await self._switch(wanted)
            elif self.active is not None:
                try:
                    await self._lease(self.active, True)
                    self.active.send(CONTROL, self.active.media,
                                     payload=metadata({"action": "active", "media_ms": self.active.media_ms}))
                except (OSError, TimeoutError, WifeError) as exc:
                    await self._failed(self.active, exc)
            try:
                await asyncio.wait_for(self.changed.wait(), 1)
            except asyncio.TimeoutError:
                pass

    @staticmethod
    def _network_kind(path: Path) -> str:
        if path.usb:
            return "usb"
        if path.bluetooth:
            return "bluetooth"
        session = getattr(path.wire, "session", None)
        addr = getattr(session, "addr", None)
        if isinstance(addr, tuple) and addr:
            try:
                ip = ipaddress.ip_address(str(addr[0]).split("%")[0])
                if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
                    ip = ip.ipv4_mapped
                if ip.version == 4 and ip in BT_PAN_IPV4:
                    return "bt_pan"
                if ip.version == 6 and ip.is_global:
                    return "cellular"
            except ValueError:
                pass
        return "wifi"

    async def _lease(self, path, on):
        network = self._network_kind(path)
        state = await self.request("mobile.relay", {
            "route": str(path.route),
            "phone": path.wire.device.dev.hex(),
            "ready": on,
            "network": "bluetooth" if network == "bt_pan" else network,
            "metered": network == "cellular",
        })
        if on and not state.get("ready"):
            raise OSError("电脑上的 Wife 没能切换输出")

    async def _switch(self, wanted):
        old, self.active = self.active, None
        if self.capture_task is not None:
            self.capture_task.cancel()
            await asyncio.gather(self.capture_task, return_exceptions=True)
            self.capture_task = None
        if self.capture is not None:
            process, self.capture = self.capture, None
            await relay_capture.stop(process)
        if old is not None:
            if not old.fault:
                old.control("inactive")
            for sid in self.waiting:
                self.result(sid, False, 0)
            self.streams.clear()
            self.waiting.clear()
            if wanted is not old:
                try:
                    await self._lease(old, False)
                except (OSError, TimeoutError, WifeError):
                    pass
        if wanted is None:
            return
        self.active = wanted
        try:
            await self._lease(wanted, True)
            try:
                self.capture = await self.open_capture(self.settings["relay_endpoint"])
            except (OSError, EOFError, asyncio.TimeoutError, ValueError) as exc:
                self.capture_failed = True
                await self._failed(wanted, exc)
                return
            wanted.media += 1
            wire = wanted.wire
            wanted.media_ms = (20 if isinstance(wire, BLE) and wire.media_20ms
                               and wire.conn.max_audio_size >= BLE_MEDIA_20MS_SIZE else 10)
            if not wanted.control("active", wanted.media, media_ms=wanted.media_ms):
                raise OSError("手机已经断开")
            self.capture_task = asyncio.create_task(self._media(wanted, self.capture))
        except (OSError, TimeoutError, asyncio.TimeoutError, WifeError, ValueError) as exc:
            await self._failed(wanted, exc)

    async def _failed(self, path, exc):
        path.fault = True
        note = str(exc) or "电脑音频采集没有回应"
        logger.warning("电脑音频中转停止：%s", note)
        path.control("error", note="未抓到电脑播放设备，请重新选择或重开中转" if self.capture_failed else "声音中转暂停，请重开中转")
        await self._switch(None)

    async def _media(self, path, process):
        try:
            blocks = path.media_ms // 10
            opus = None if path.raw_pcm else Opus(2, bluetooth=path.bluetooth, frame_ms=path.media_ms)
            for sample in itertools.count(0, relay_capture.FRAME * blocks):
                pcm = await process.stdout.readexactly(relay_capture.BYTES * blocks)
                if not path.send(MEDIA, path.media, sample=sample, payload=opus.encode(pcm) if opus else pcm):
                    break
        except (OSError, EOFError, ValueError) as exc:
            self.capture_failed = True
            logger.info("播放设备已断开：%s", exc)
            path.control("error", note="播放设备已断开，请重新选择或重开中转")
        path.fault = True
        self.changed.set()

    def audio_start(self, body):
        sid = body["stream_id"]
        path = self.active
        if path is None or self.capture_task is None or len(self.streams) >= 4 or len(self.waiting) >= 8:
            self.result(sid, False, 0)
            return
        channels = int(body["channels"])
        track = BED if body["kind"] == "relay-bed" else WIFE if channels == 1 else WIFE_STEREO
        if path.control("start", sid, track=track):
            self.streams[sid] = PCM(path, sid, int(body["sample_rate"]), channels, track)
            if track == BED:
                path.control("sleep", on=True)
            else:
                self.waiting.add(sid)
            return path
        else:
            self.result(sid, False, 0)

    def script(self, body):
        sid = body["stream_id"]
        if stream := self.streams.get(sid):
            at = round(body.get("sample", 0) * 48000 / stream.rate)
            script = {key: value for key, value in body.items() if key not in ("stream_id", "sample")}
            if not stream.path.send(SCRIPT, sid, at, metadata(script), reliable=True):
                self.audio_end(sid, False)

    def audio_chunk(self, sid, data):
        if (stream := self.streams.get(sid)) and not stream.feed(data):
            self.audio_end(sid, False)

    def audio_end(self, sid, whole):
        stream = self.streams.pop(sid, None)
        if stream is not None and whole and stream.feed(b"", last=True):
            if stream.track == BED:
                stream.path.control("sleep", on=False)
            if stream.path.control("end", sid, stream.total):
                return
        if stream is not None:
            if not stream.path.raw_pcm:
                stream.path.send(CONTROL, sid, payload=metadata({"action": "cancel"}))
            stream.path.control("cancel", sid)
            if stream.track == BED:
                stream.path.control("sleep", on=False)
        if sid in self.waiting:
            self.waiting.discard(sid)
            self.result(sid, False, 0)
