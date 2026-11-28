"""Bounded WifeLink media records, used inside the UDP session or the paired USB stream."""
from __future__ import annotations

import asyncio
import json
import struct

import av
import numpy as np
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey

from .crypto import hk, open_sealed, unb64, x25519_pair

CONTROL, MEDIA, WIFE, BED, SCRIPT, WIFE_STEREO = range(6)
HEADER = struct.Struct("!BQQQ")  # track, route generation, stream ID, first 48 kHz output sample
LENGTH = struct.Struct("!I")
MAX_RECORD = 16384
USB_HELLO = b"WMR1"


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
