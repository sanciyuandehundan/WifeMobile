"""有界 WifeLink 媒体与消息帧协议：共用于 UDP 会话、配对 USB 专线与 BLE GATT 链路。"""
from __future__ import annotations

import asyncio
from collections import deque
import json
import struct

import av
import numpy as np
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey

from .crypto import hk, open_sealed, unb64, x25519_pair

CONTROL, MEDIA, WIFE, BED, SCRIPT, WIFE_STEREO, MESSAGE = range(7)
HEADER = struct.Struct("!BQQQ")  # track, route generation, stream ID, first 48 kHz output sample
LENGTH = struct.Struct("!I")
SEQ = struct.Struct("!Q")
BLE_OVERHEAD = SEQ.size + 16
BLE_MEDIA_20MS_SIZE = HEADER.size + BLE_OVERHEAD + 160  # 20 ms at 64 kbps CBR
MAX_RECORD = 16384
MAX_MESSAGE = 4 * 1024 * 1024
MESSAGE_PIECE = 512  # 留出小 MTU 下穿插实时音频的余量
USB_HELLO = b"WMR1"
BLE_HELLO = b"WMB1"


def record(track, route, stream=0, sample=0, payload=b""):
    return HEADER.pack(track, route, stream, sample) + payload


def fields(data):
    return (*HEADER.unpack_from(data), data[HEADER.size:])


def metadata(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


class MessageParts:
    def __init__(self):
        self.stream = self.index = 0
        self.data = bytearray()

    def feed(self, route, stream, sample, payload):
        index, last = sample >> 1, sample & 1
        if (route != 0 or not stream or not 0 < len(payload) <= MESSAGE_PIECE
                or index != self.index or (stream != self.stream if index else stream <= self.stream)
                or len(self.data) + len(payload) > MAX_MESSAGE):
            raise ValueError("invalid relay message fragment")
        self.stream = stream
        self.data.extend(payload)
        if not last:
            self.index += 1
            return None
        message = json.loads(self.data)
        self.data.clear()
        self.index = 0
        if not isinstance(message, dict):
            raise ValueError("invalid relay message")
        return message


async def read_record(reader):
    size = LENGTH.unpack(await reader.readexactly(LENGTH.size))[0]
    if not 1 <= size <= MAX_RECORD:
        raise ValueError("invalid media record length")
    return await reader.readexactly(size)


def frame(data):
    return LENGTH.pack(len(data)) + data


def usb_keys(private, public, key, hello, phone_public):
    return hk(private.exchange(X25519PublicKey.from_public_bytes(public)) + key,
              b"relay/usb/1" + hello + phone_public, 64)


def ble_keys(private, public, key, hello, phone_public):
    return hk(private.exchange(X25519PublicKey.from_public_bytes(public)) + key,
              b"relay/ble/1" + hello + phone_public, 64)


class ReplayWindow:
    """64 包滑动防重放窗口。"""

    def __init__(self):
        self.highest = 0
        self.mask = 0

    def fresh(self, seq: int) -> bool:
        if seq <= 0:
            return False
        if seq > self.highest:
            return True
        delta = self.highest - seq
        return delta < 64 and not (self.mask & (1 << delta))

    def accept(self, seq: int) -> None:
        if seq > self.highest:
            shift = seq - self.highest
            self.mask = ((self.mask << shift) & ((1 << 64) - 1)) | 1 if shift < 64 else 1
            self.highest = seq
        else:
            self.mask |= 1 << (self.highest - seq)


class BLE:
    """单条配对 BLE GATT 链路：承载可靠会话消息与低码率实时音频。"""

    def __init__(self, conn, keys, device):
        self.conn, self.device = conn, device
        self.out, self.inc = ChaCha20Poly1305(keys[:32]), ChaCha20Poly1305(keys[32:])
        self.sent = 0
        self.window = ReplayWindow()
        self.messages = MessageParts()
        self.session = False
        self.media_20ms = False
        self._ctrl: deque[bytes] = deque()
        self._audio: deque[bytes] = deque()
        self._messages: deque[bytes] = deque()
        self._message_bytes = self._message_offset = self._message_id = 0
        self._wake = asyncio.Event()
        self._closed = False
        self._writer = asyncio.create_task(self._drain())

    @classmethod
    async def authenticate(cls, conn, devices):
        private, public = x25519_pair()
        hello = BLE_HELLO + public
        await conn.write_ctrl(frame(hello))
        answer = await conn.read_frame()
        device = devices.get(answer[:8])
        if device is None:
            raise ValueError("unpaired phone")
        sealed = open_sealed(device.key, answer[8:], hello + device.dev)
        peer = unb64(sealed["e"])
        wire = cls(conn, ble_keys(private, peer, device.key, hello, peer), device)
        wire.session = sealed.get("messages") is True
        wire.media_20ms = sealed.get("media_20ms") is True
        return wire

    @property
    def closed(self):
        return self._closed or self.conn.closed

    def message(self, message):
        if self.closed:
            return False
        data = metadata(message)
        if len(data) > MAX_MESSAGE or self._message_bytes + len(data) > 2 * MAX_MESSAGE:
            return False
        self._messages.append(data)
        self._message_bytes += len(data)
        self._wake.set()
        return True

    def _next_message(self):
        data, offset = self._messages[0], self._message_offset
        if offset == 0:
            self._message_id += 1
        end = offset + MESSAGE_PIECE
        last = end >= len(data)
        part = record(MESSAGE, 0, self._message_id, (offset // MESSAGE_PIECE) * 2 + last, data[offset:end])
        if last:
            self._messages.popleft()
            self._message_bytes -= len(data)
            self._message_offset = 0
        else:
            self._message_offset = end
        return part

    def _seal(self, data: bytes) -> bytes:
        self.sent += 1
        seq = SEQ.pack(self.sent)
        nonce = b"\x00\x00\x00\x00" + seq
        return seq + self.out.encrypt(nonce, data, BLE_HELLO + seq)

    def send(self, data, *, reliable=False):
        if self.closed or len(data) + BLE_OVERHEAD > MAX_RECORD:
            return False
        if reliable:
            if len(self._ctrl) >= 64:
                return False
            self._ctrl.append(data)
        else:
            if len(self._audio) >= 8:
                self._audio.popleft()
            self._audio.append(data)
        self._wake.set()
        return True

    async def _audio_between_chunks(self):
        for _ in range(len(self._audio)):
            if not self._audio or len(self._audio[0]) + BLE_OVERHEAD > self.conn.max_audio_size:
                break
            await self.conn.write_audio(self._seal(self._audio.popleft()))

    async def _drain(self):
        try:
            while not self._closed:
                await self._audio_between_chunks()
                if self._ctrl:
                    data = self._ctrl.popleft()
                elif self._audio and len(self._audio[0]) + BLE_OVERHEAD > self.conn.max_audio_size:
                    data = self._audio.popleft()
                elif self._messages:
                    data = self._next_message()
                elif self._audio:
                    continue
                else:
                    self._wake.clear()
                    await self._wake.wait()
                    continue
                await self.conn.write_ctrl(frame(self._seal(data)), between_chunks=self._audio_between_chunks)
        except (OSError, EOFError, asyncio.CancelledError):
            self.close()

    async def receive(self):
        while True:
            packet = await self.conn.read_frame()
            if len(packet) < SEQ.size + 16:
                raise ValueError("short BLE media record")
            seq_bytes = packet[:SEQ.size]
            seq = SEQ.unpack(seq_bytes)[0]
            if not self.window.fresh(seq):
                continue
            plain = self.inc.decrypt(b"\x00\x00\x00\x00" + seq_bytes, packet[SEQ.size:], BLE_HELLO + seq_bytes)
            self.window.accept(seq)
            return plain

    def close(self):
        if self._closed:
            return
        self._closed = True
        self._ctrl.clear()
        self._audio.clear()
        self._messages.clear()
        self._wake.set()
        if not self._writer.done():
            self._writer.cancel()
        self.conn.close()

    async def aclose(self):
        self.close()
        await asyncio.gather(self._writer, return_exceptions=True)
        await self.conn.aclose()


class USB:
    """配对 USB（usbmux）最高优先级有线通道：同时支持 48 kHz 无损 PCM 音频中转与零流量会话消息收发。"""

    def __init__(self, reader, writer, keys, device):
        self.reader, self.writer, self.device = reader, writer, device
        self.out, self.inc = ChaCha20Poly1305(keys[:32]), ChaCha20Poly1305(keys[32:])
        self.sent = self.got = 0
        self.session = False
        self.messages = MessageParts()
        self._message_id = 0
        self._closed = False

    @classmethod
    async def authenticate(cls, reader, writer, devices):
        private, public = x25519_pair()
        hello = USB_HELLO + public
        writer.write(frame(hello))
        await writer.drain()
        answer = await read_record(reader)
        device = devices.get(answer[:8])
        if device is None:
            raise ValueError("unpaired phone")
        sealed = open_sealed(device.key, answer[8:], hello + device.dev)
        peer = unb64(sealed["e"])
        wire = cls(reader, writer, usb_keys(private, peer, device.key, hello, peer), device)
        wire.session = sealed.get("messages") is True
        return wire

    @property
    def closed(self):
        return self._closed or self.writer.is_closing()

    def message(self, message) -> bool:
        if not self.session or self.closed:
            return False
        data = metadata(message)
        if not data or len(data) > MAX_MESSAGE:
            return False
        self._message_id += 1
        sid = self._message_id
        for offset in range(0, len(data), MESSAGE_PIECE):
            end = offset + MESSAGE_PIECE
            last = end >= len(data)
            part = record(MESSAGE, 0, sid, (offset // MESSAGE_PIECE) * 2 + last, data[offset:end])
            if not self.send(part, reliable=True):
                return False
        return True

    def send(self, data, *, reliable=False):
        if self.closed or len(data) + 16 > MAX_RECORD:
            return False
        buf_limit = 2 * MAX_MESSAGE if reliable else 8192
        transport = getattr(self.writer, "transport", None)
        if transport is not None and transport.get_write_buffer_size() > buf_limit:
            if not reliable:
                return True  # 丢弃过期实时帧，保留同线的聊天和控制消息。
            self.close()
            return False
        self.sent += 1
        nonce = self.sent.to_bytes(12, "big")
        self.writer.write(frame(self.out.encrypt(nonce, data, USB_HELLO)))
        return True

    async def receive(self):
        data = await read_record(self.reader)
        self.got += 1
        return self.inc.decrypt(self.got.to_bytes(12, "big"), data, USB_HELLO)

    def close(self):
        self._closed = True
        self.writer.close()


class Opus:
    def __init__(self, channels, *, bluetooth=False, frame_ms=10):
        self.layout = "mono" if channels == 1 else "stereo"
        self.encoder = av.CodecContext.create("libopus", "w")
        self.encoder.sample_rate, self.encoder.layout, self.encoder.format = 48000, self.layout, "s16"
        self.encoder.bit_rate = 64000 if channels == 2 else 32000
        self.encoder.options = {"frame_duration": str(frame_ms), "application": "lowdelay"}
        if bluetooth:
            self.encoder.options = {**self.encoder.options, "vbr": "off"}
        self.encoder.open()

    def encode(self, pcm):
        audio = av.AudioFrame.from_ndarray(np.frombuffer(pcm, dtype="<i2").reshape(1, -1),
                                           format="s16", layout=self.layout)
        audio.sample_rate = 48000
        [packet] = self.encoder.encode(audio)
        return bytes(packet)
