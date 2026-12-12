"""Bluetooth Low Energy GATT transport for paired iPhones (Windows WinRT via bleak)."""
from __future__ import annotations

import asyncio
import logging
import time
from typing import Callable

from .relay_wire import LENGTH, MAX_RECORD

try:
    from bleak import BleakClient, BleakError, BleakScanner
except ImportError:  # pragma: no cover - optional when bleak is absent
    BleakClient = BleakScanner = None
    BleakError = OSError

logger = logging.getLogger("mobile.ble")

SERVICE_UUID = "7b5c9f10-3e4a-4b2c-9d61-57494645424c"
CTRL_RX_UUID = "7b5c9f11-3e4a-4b2c-9d61-57494645424c"   # PC -> iPhone reliable framed stream (Write With Response)
CTRL_TX_UUID = "7b5c9f12-3e4a-4b2c-9d61-57494645424c"   # iPhone -> PC framed notifications (Notify)
AUDIO_RX_UUID = "7b5c9f13-3e4a-4b2c-9d61-57494645424c"  # PC -> iPhone audio datagrams (Write Without Response)

DEFAULT_CHUNK = 20
MAX_CTRL_CHUNK = 244
DISCONNECT_TIMEOUT = 3.0
STOP_NOTIFY_TIMEOUT = 1.5


def available() -> bool:
    return BleakScanner is not None and BleakClient is not None


async def devices(*, timeout: float = 2.0, service_uuid: str = SERVICE_UUID):
    if not available():
        return []
    try:
        found = await BleakScanner.discover(timeout=timeout, service_uuids=[service_uuid])
    except (OSError, BleakError, asyncio.TimeoutError) as exc:
        logger.debug("BLE 扫描失败：%s", exc)
        return []
    return list(found)


class FrameBuffer:
    """Reassembles 4-byte big-endian length-prefixed frames from arbitrarily chunked BLE notifications."""

    def __init__(self, *, limit: int = MAX_RECORD):
        self._limit = limit
        self._buf = bytearray()

    def feed(self, chunk: bytes) -> list[bytes]:
        self._buf.extend(chunk)
        frames: list[bytes] = []
        while len(self._buf) >= LENGTH.size:
            size = LENGTH.unpack_from(self._buf)[0]
            if not 1 <= size <= self._limit:
                raise ValueError("invalid BLE frame length")
            total = LENGTH.size + size
            if len(self._buf) < total:
                break
            frames.append(bytes(self._buf[LENGTH.size:total]))
            del self._buf[:total]
        return frames


class BLEConnection:
    def __init__(self, client, ctrl_rx, audio_rx, ctrl_tx, *,
                 on_disconnect: Callable[[float], None] | None = None):
        self._client = client
        self._ctrl_rx = ctrl_rx
        self._audio_rx = audio_rx
        self._ctrl_tx = ctrl_tx
        self._loop = asyncio.get_running_loop()
        self._frames = FrameBuffer()
        self._incoming: asyncio.Queue[bytes | None] = asyncio.Queue(maxsize=512)
        self._closed = False
        self._disconnected = False
        self._on_disconnect_cb = on_disconnect
        self.connected_at: float = time.time()
        self.disconnected_at: float | None = None

    @property
    def max_audio_size(self) -> int:
        return max(DEFAULT_CHUNK, self._audio_rx.max_write_without_response_size)

    @property
    def closed(self) -> bool:
        return self._closed or not getattr(self._client, "is_connected", False)

    def _on_notify(self, _sender, data: bytearray) -> None:
        if self._closed:
            return
        try:
            self._loop.call_soon_threadsafe(self._feed_chunk, bytes(data))
        except RuntimeError:
            pass

    def _feed_chunk(self, chunk: bytes) -> None:
        if self._closed:
            return
        try:
            frames = self._frames.feed(chunk)
        except ValueError:
            self._signal_close()
            return
        for item in frames:
            try:
                self._incoming.put_nowait(item)
            except asyncio.QueueFull:
                self._signal_close()
                return

    def _on_disconnect(self, _client) -> None:
        try:
            self._loop.call_soon_threadsafe(self._signal_close)
        except RuntimeError:
            pass

    def _signal_close(self) -> None:
        if self._closed:
            return
        self._closed = True
        if self.disconnected_at is None:
            self.disconnected_at = time.time()
        cb = self._on_disconnect_cb
        self._on_disconnect_cb = None
        while self._incoming.full():
            try:
                self._incoming.get_nowait()
            except asyncio.QueueEmpty:
                break
        try:
            self._incoming.put_nowait(None)
        except asyncio.QueueFull:
            pass
        if cb is not None:
            try:
                cb(self.disconnected_at)
            except Exception:
                logger.debug("BLE 断连回调异常", exc_info=True)

    async def write_ctrl(self, data: bytes, *, between_chunks=None) -> None:
        if self.closed:
            raise OSError("蓝牙已断开")
        step = min(self.max_audio_size, MAX_CTRL_CHUNK)
        try:
            for offset in range(0, len(data), step):
                await self._client.write_gatt_char(self._ctrl_rx, data[offset:offset + step], response=True)
                if between_chunks is not None and offset + step < len(data):
                    await between_chunks()
        except (OSError, BleakError) as exc:
            self._signal_close()
            raise OSError(str(exc) or "蓝牙写入失败") from exc

    async def write_audio(self, data: bytes) -> None:
        if self.closed:
            raise OSError("蓝牙已断开")
        try:
            await self._client.write_gatt_char(self._audio_rx, data, response=False)
        except (OSError, BleakError) as exc:
            self._signal_close()
            raise OSError(str(exc) or "蓝牙音频写入失败") from exc

    async def read_frame(self) -> bytes:
        item = await self._incoming.get()
        if item is None:
            raise EOFError("蓝牙已断开")
        return item

    async def aclose(self) -> None:
        self._signal_close()
        if self._disconnected:
            return
        self._disconnected = True
        try:
            if getattr(self._client, "is_connected", False):
                try:
                    await asyncio.wait_for(self._client.stop_notify(self._ctrl_tx), timeout=STOP_NOTIFY_TIMEOUT)
                except (OSError, BleakError, TypeError, asyncio.TimeoutError):
                    pass
                await asyncio.wait_for(self._client.disconnect(), timeout=DISCONNECT_TIMEOUT)
        except (OSError, BleakError, TypeError, asyncio.TimeoutError):
            pass

    def close(self) -> None:
        self._signal_close()
        if not self._disconnected and getattr(self._client, "is_connected", False):
            try:
                self._loop.create_task(self.aclose())
            except RuntimeError:
                pass


async def connect(device, *, timeout: float = 6.0,
                  on_disconnect: Callable[[float], None] | None = None) -> BLEConnection:
    if not available():
        raise OSError("未安装蓝牙支持库 bleak")
    conn_ref: list[BLEConnection] = []

    def disconnected(client) -> None:
        if conn_ref:
            conn_ref[0]._on_disconnect(client)

    client = BleakClient(device, disconnected_callback=disconnected, services=[SERVICE_UUID],
                         winrt={"use_cached_services": False}, timeout=timeout)
    try:
        await client.connect()
        ctrl_rx = client.services.get_characteristic(CTRL_RX_UUID)
        ctrl_tx = client.services.get_characteristic(CTRL_TX_UUID)
        audio_rx = client.services.get_characteristic(AUDIO_RX_UUID)
        if ctrl_rx is None or ctrl_tx is None or audio_rx is None:
            raise OSError("设备缺少 Wife 蓝牙音频中转特征")
        conn = BLEConnection(client, ctrl_rx, audio_rx, ctrl_tx, on_disconnect=on_disconnect)
        conn_ref.append(conn)
        await client.start_notify(ctrl_tx, conn._on_notify)
        return conn
    except BaseException:
        try:
            if getattr(client, "is_connected", False):
                await asyncio.wait_for(client.disconnect(), timeout=DISCONNECT_TIMEOUT)
        except (OSError, BleakError, asyncio.TimeoutError):
            pass
        raise
