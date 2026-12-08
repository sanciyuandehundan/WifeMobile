"""BitTorrent DHT 使用的 Bencode 编解码（字节串键按字典序排列，带递归深度上限防畸形包栈溢出）。"""
from __future__ import annotations

MAX_DEPTH = 32


def encode(value) -> bytes:
    if isinstance(value, bool):
        raise TypeError("bencode has no booleans")
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, str):
        value = value.encode()
    if isinstance(value, (bytes, bytearray)):
        return b"%d:%s" % (len(value), bytes(value))
    if isinstance(value, (list, tuple)):
        return b"l" + b"".join(encode(v) for v in value) + b"e"
    if isinstance(value, dict):
        items = sorted(((k.encode() if isinstance(k, str) else k), v) for k, v in value.items())
        return b"d" + b"".join(encode(k) + encode(v) for k, v in items) + b"e"
    raise TypeError(f"cannot bencode {type(value).__name__}")


def decode(data: bytes):
    value, end = _decode(data, 0, 0)
    if end != len(data):
        raise ValueError("trailing data after bencoded value")
    return value


def _decode(data: bytes, i: int, depth: int):
    if depth >= MAX_DEPTH or i >= len(data):
        raise ValueError(f"bad bencode at {i}")
    kind = data[i:i + 1]
    if kind == b"i":
        end = data.index(b"e", i)
        return int(data[i + 1:end]), end + 1
    if kind == b"l":
        items, i = [], i + 1
        while i < len(data) and data[i:i + 1] != b"e":
            item, i = _decode(data, i, depth + 1)
            items.append(item)
        if i >= len(data) or data[i:i + 1] != b"e":
            raise ValueError("unclosed bencode list")
        return items, i + 1
    if kind == b"d":
        items, i = {}, i + 1
        while i < len(data) and data[i:i + 1] != b"e":
            key, i = _decode(data, i, depth + 1)
            if not isinstance(key, bytes):
                raise ValueError("bencode dict key must be bytes")
            items[key], i = _decode(data, i, depth + 1)
        if i >= len(data) or data[i:i + 1] != b"e":
            raise ValueError("unclosed bencode dict")
        return items, i + 1
    if kind.isdigit():
        colon = data.index(b":", i)
        length = int(data[i:colon])
        if length < 0:
            raise ValueError("negative string length")
        start = colon + 1
        end = start + length
        if end > len(data):
            raise ValueError("string runs past the end")
        return data[start:end], end
    raise ValueError(f"bad bencode at {i}")
