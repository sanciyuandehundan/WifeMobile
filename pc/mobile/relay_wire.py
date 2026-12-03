"""Bounded WifeLink media records, used inside the UDP session, paired USB stream, or BLE GATT link."""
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

CONTROL, MEDIA, WIFE, BED, SCRIPT, WIFE_STEREO = range(6)
HEADER = struct.Struct("!BQQQ")  # track, route generation, stream ID, first 48 kHz output sample
LENGTH = struct.Struct("!I")
SEQ = struct.Struct("!Q")
MAX_RECORD = 16384
USB_HELLO = b"WMR1"
BLE_HELLO = b"WMB1"


def record(track, route, stream=0, sample=0, payload=b""):
    return HEADER.pack(track, route, stream, sample) + payload


def fields(data):
    return (*HEADER.unpack_from(data), data[HEADER.size:])


def metadata(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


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
    """64-packet sliding anti-replay window for explicit sequence numbers."""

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
    """Paired BLE GATT relay link: reliable framed writes for control/scripts, WriteWithoutResponse for Opus."""

    def __init__(self, conn, keys, device):
        self.conn, self.device = conn, device
        self.out, self.inc = ChaCha20Poly1305(keys[:32]), ChaCha20Poly1305(keys[32:])
        self.sent = 0
        self.window = ReplayWindow()
        self._ctrl: deque[bytes] = deque()
        self._audio: deque[bytes] = deque()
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
        return cls(conn, ble_keys(private, peer, device.key, hello, peer), device)

    def _seal(self, data: bytes) -> bytes:
        self.sent += 1
        seq = SEQ.pack(self.sent)
        nonce = b"\x00\x00\x00\x00" + seq
        return seq + self.out.encrypt(nonce, data, BLE_HELLO + seq)

    def send(self, data, *, reliable=False):
        if self._closed or self.conn.closed or len(data) + 24 > MAX_RECORD:
            return False
        packet = self._seal(data)
        if reliable:
            if len(self._ctrl) >= 64:
                self.close()
                return False
            self._ctrl.append(packet)
        else:
            if len(self._audio) >= 24:
                self._audio.popleft()
            self._audio.append(packet)
        self._wake.set()
        return True

    async def _drain(self):
        try:
            while not self._closed:
                while self._ctrl:
                    await self.conn.write_ctrl(frame(self._ctrl.popleft()))
                if self._audio:
                    packet = self._audio.popleft()
                    if len(packet) <= self.conn.max_audio_size:
                        await self.conn.write_audio(packet)
                    else:
                        await self.conn.write_ctrl(frame(packet))
                    continue
                self._wake.clear()
                if not self._ctrl and not self._audio:
                    await self._wake.wait()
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
        self._wake.set()
        if not self._writer.done():
            self._writer.cancel()
        self.conn.close()

    async def aclose(self):
        self.close()
        await asyncio.gather(self._writer, return_exceptions=True)
        await self.conn.aclose()


class USB:
    def __init__(self, reader, writer, keys, device):
        self.reader, self.writer, self.device = reader, writer, device
        self.out, self.inc = ChaCha20Poly1305(keys[:32]), ChaCha20Poly1305(keys[32:])
        self.sent = self.got = 0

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
        return cls(reader, writer, usb_keys(private, peer, device.key, hello, peer), device)

    def send(self, data, *, reliable=False):
        if self.writer.is_closing() or len(data) + 16 > MAX_RECORD:
            return False
        if self.writer.transport.get_write_buffer_size() > 8192:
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
        self.writer.close()


class Opus:
    def __init__(self, channels):
        self.layout = "mono" if channels == 1 else "stereo"
        self.encoder = av.CodecContext.create("libopus", "w")
        self.encoder.sample_rate, self.encoder.layout, self.encoder.format = 48000, self.layout, "s16"
        self.encoder.bit_rate = 64000 if channels == 2 else 32000
        self.encoder.options = {"frame_duration": "10", "application": "lowdelay"}
        self.encoder.open()

    def encode(self, pcm):
        audio = av.AudioFrame.from_ndarray(np.frombuffer(pcm, dtype="<i2").reshape(1, -1),
                                           format="s16", layout=self.layout)
        audio.sample_rate = 48000
        [packet] = self.encoder.encode(audio)
        return bytes(packet)
