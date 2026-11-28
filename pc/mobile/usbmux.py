"""Apple Mobile Device Service, adapted from USBPhoneSpeaker (MIT; see ios/App/THIRD_PARTY_NOTICES.txt)."""
from __future__ import annotations

import asyncio
import plistlib
import socket
import struct

SERVICE = ("127.0.0.1", 27015)
PHONE_PORT = 24680
HEADER = struct.Struct("<IIII")


async def exchange(reader, writer, command, **fields):
    body = plistlib.dumps({"MessageType": command, "ClientVersionString": "WifeMobile",
                           "ProgName": "WifeMobile", "kLibUSBMuxVersion": 3, **fields})
    writer.write(HEADER.pack(HEADER.size + len(body), 1, 8, 1) + body)
    await writer.drain()
    size, version, kind, tag = HEADER.unpack(await reader.readexactly(HEADER.size))
    if not HEADER.size < size <= 1024 * 1024 or (version, kind, tag) != (1, 8, 1):
        raise OSError("Apple USB 服务返回了无效数据")
    try:
        return plistlib.loads(await reader.readexactly(size - HEADER.size))
    except plistlib.InvalidFileException as exc:
        raise OSError("Apple USB 服务返回了无效的 plist") from exc


async def devices(address=SERVICE):
    reader, writer = await asyncio.open_connection(*address)
    try:
        reply = await exchange(reader, writer, "ListDevices")
        return [item["DeviceID"] for item in reply.get("DeviceList", [])
                if item.get("Properties", {}).get("ConnectionType") == "USB"]
    finally:
        writer.close()


async def connect(device, address=SERVICE, port=PHONE_PORT):
    reader, writer = await asyncio.open_connection(*address)
    try:
        reply = await exchange(reader, writer, "Connect", DeviceID=device, PortNumber=socket.htons(port))
        if reply.get("Number") != 0:
            raise OSError(f"连不上 iPhone（Apple USB 错误 {reply.get('Number')}）")
        writer.get_extra_info("socket").setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 8192)
        writer.transport.set_write_buffer_limits(high=8192, low=2048)
        return reader, writer
    except (OSError, asyncio.IncompleteReadError, asyncio.CancelledError):
        writer.close()
        raise
