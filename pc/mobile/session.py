"""单条会话封包处理（protocol.md「会话」）：会话密钥加密、心跳保活、Opus 实时帧与有序分片可靠消息。"""
from __future__ import annotations

import asyncio
import json
import time
from collections import deque

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from .crypto import b64, hk

PING, PONG, AUDIO, MESSAGE, ACK, BYE = 1, 2, 3, 4, 5, 6
RELAY = 7
DEAD, RESEND, PIECE, WINDOW = 20.0, 0.3, 1000, 32
MAX_EARLY = 256
MAX_JOINED = 8 * 1024 * 1024


def session_keys(private: X25519PrivateKey, peer: bytes, link: bytes, sid: bytes, e_phone: bytes,
                 e_pc: bytes) -> tuple[bytes, bytes]:
    """(phone→computer, computer→phone)."""
    keys = hk(private.exchange(X25519PublicKey.from_public_bytes(peer)) + link, b"call" + sid + e_phone + e_pc, 64)
    return keys[:32], keys[32:]


class Session:
    def __init__(self, send, sid: bytes, send_key: bytes, recv_key: bytes, addr, *, ping: float = 5.0,
                 on_message=lambda m: None, on_audio=lambda seq, frame: None, on_closed=lambda: None) -> None:
        self._send, self.sid, self.addr = send, sid, addr
        self._out, self._in = ChaCha20Poly1305(send_key), ChaCha20Poly1305(recv_key)
        self.on_message, self.on_audio, self.on_closed = on_message, on_audio, on_closed
        self.on_relay = lambda data: None
        self.rtt_ms: int | None = None
        self.on_rtt = lambda ms: None
        self.ping_every = ping              # 手机端心跳间隔（前台 5 秒，后台常驻 45 秒）
        self._n = 0
        self._top, self._recent = 0, set()
        self._next_out, self._unacked, self._waiting = 0, {}, deque()
        self._next_in, self._early, self._joined = 1, {}, bytearray()
        self._audio = 0
        self.heard = time.monotonic()
        self.got = {"包": 0, "声音": 0, "消息": 0}
        self.closed = False

    @property
    def dead_after(self) -> float:
        return max(DEAD, 4 * self.ping_every)

    # ── sending ──
    def _packet(self, kind: int, body: bytes = b"") -> None:
        if self.closed:
            return
        self._n += 1
        header = b"WC" + self.sid + self._n.to_bytes(8, "big")
        self._send(header + self._out.encrypt(b"\0\0\0\0" + header[6:], bytes([kind]) + body, header), self.addr)

    def ping(self) -> None:
        self._packet(PING, int(time.time() * 1000).to_bytes(8, "big"))

    def audio(self, frame: bytes) -> None:
        self._audio = (self._audio + 1) & 0xFFFF
        self._packet(AUDIO, self._audio.to_bytes(2, "big") + frame)

    def relay_audio(self, data: bytes) -> bool:
        if self.closed or len(data) > 1169:
            return False
        self._packet(RELAY, data)
        return True

    def relay_message(self, data: bytes) -> bool:
        # 轨道 0 的邀请和错误只发一次，聊天大包排队时也要送达。
        if self.closed or len(data) > 16368 or (len(self._waiting) > 64 and data[:1] != b"\0"):
            return False
        self.message({"type": "relay-record", "data": b64(data)})
        return True

    def message(self, message: dict) -> None:
        """可靠有序分片发送：每片 1000 字节防移动网络 IP 分片丢包，最多 32 片未确认在途。"""
        data = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode()
        pieces = [data[i:i + PIECE] for i in range(0, len(data), PIECE)] or [b""]
        for i, piece in enumerate(pieces):
            self._next_out += 1
            self._waiting.append(self._next_out.to_bytes(4, "big") + bytes([i < len(pieces) - 1]) + piece)
        self._flush()

    def _flush(self) -> None:
        while self._waiting and len(self._unacked) < WINDOW:
            body = self._waiting.popleft()
            self._unacked[int.from_bytes(body[:4], "big")] = [body, time.monotonic()]
            self._packet(MESSAGE, body)

    def hang_up(self) -> None:
        self._packet(BYE)
        self.close()

    def close(self) -> None:
        if not self.closed:
            self.closed = True
            self.on_closed()

    # ── receiving ──
    def _fresh(self, n: int) -> bool:
        if n <= 0:
            return False
        if n > self._top:
            return True
        return self._top - n < 64 and n not in self._recent

    def received(self, data: bytes, addr) -> None:
        if len(data) < 31 or self.closed:
            return
        header, n = data[:14], int.from_bytes(data[6:14], "big")
        if not self._fresh(n):
            return
        try:
            plain = self._in.decrypt(b"\0\0\0\0" + header[6:], data[14:], header)
        except InvalidTag:
            return
        self._top = max(self._top, n)
        self._recent = {m for m in self._recent if self._top - m < 64} | {n}
        self.addr, self.heard = addr, time.monotonic()      # 手机切网（Wi-Fi ↔ 4G/5G）后自动跟随新源地址漫游
        kind, body = plain[0], plain[1:]
        self.got["包"] += 1
        self.got["声音" if kind == AUDIO else "消息"] += kind in (AUDIO, MESSAGE)
        if kind == PING:
            self._packet(PONG, body)
        elif kind == PONG and len(body) >= 8:
            sent_ms = int.from_bytes(body[:8], "big")
            rtt = int(time.time() * 1000) - sent_ms
            if 0 <= rtt <= 60000:
                self.rtt_ms = rtt
                self.on_rtt(rtt)
        elif kind == AUDIO and len(body) >= 2:
            self.on_audio(int.from_bytes(body[:2], "big"), body[2:])
        elif kind == RELAY and len(body) <= 1169:
            self.on_relay(body)
        elif kind == MESSAGE and len(body) >= 5:
            self._deliver(int.from_bytes(body[:4], "big"), body[4:])
        elif kind == ACK and len(body) >= 4:
            upto = int.from_bytes(body[:4], "big")
            self._unacked = {s: v for s, v in self._unacked.items() if s > upto}
            self._flush()
        elif kind == BYE:
            self.close()

    def _deliver(self, seq: int, data: bytes) -> None:
        if seq >= self._next_in and (seq in self._early or len(self._early) < MAX_EARLY):
            self._early[seq] = data
        while self._next_in in self._early:
            piece = self._early.pop(self._next_in)
            self._next_in += 1
            if len(self._joined) + len(piece) - 1 > MAX_JOINED:
                self._joined.clear()
                self.close()
                return
            self._joined += piece[1:]
            if piece[0] == 0:
                joined, self._joined = bytes(self._joined), bytearray()
                try:
                    parsed = json.loads(joined)
                except ValueError:
                    continue
                if isinstance(parsed, dict):
                    self.on_message(parsed)
        self._packet(ACK, (self._next_in - 1).to_bytes(4, "big"))

    async def run(self) -> None:
        """重传未确认分片、按手机节拍发心跳维持 NAT 映射，静默超过 4 个周期关闭会话。"""
        last_ping = 0.0
        while not self.closed:
            await asyncio.sleep(0.1)
            now = time.monotonic()
            if now - self.heard > self.dead_after:
                self.close()
                return
            for entry in self._unacked.values():
                if now - entry[1] > RESEND:
                    entry[1] = now
                    self._packet(MESSAGE, entry[0])
            if now - last_ping > self.ping_every:
                last_ping = now
                self.ping()
