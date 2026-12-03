import asyncio
import plistlib
import socket
from types import SimpleNamespace

import av
import numpy as np
import pytest
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from mobile import ble, relay_capture, usbmux
from mobile.crypto import b64, seal, x25519_pair
from mobile.relay import Relay, Wireless
from mobile.relay_wire import (
    BLE, BLE_HELLO, CONTROL, MEDIA as PC_MEDIA, SCRIPT, SEQ, WIFE,
    Opus, ReplayWindow, USB, ble_keys, fields, frame, record, read_record, usb_keys,
)
from mobile.session import Session
from mobile.store import Device


@pytest.mark.asyncio
async def test_usbmux_frames_and_paired_usb_media_exchange():
    device = Device(b"device00", "test", bytes(range(32)), 0)
    request_types = []
    received = asyncio.get_running_loop().create_future()

    async def mux(reader, writer):
        size, version, kind, tag = usbmux.HEADER.unpack(await reader.readexactly(16))
        request = plistlib.loads(await reader.readexactly(size - 16))
        assert (version, kind, tag) == (1, 8, 1)
        request_types.append(request["MessageType"])
        if request["MessageType"] == "ListDevices":
            answer = {"DeviceList": [
                {"DeviceID": 12, "Properties": {"ConnectionType": "USB"}},
                {"DeviceID": 20, "Properties": {"ConnectionType": "Network"}}]}
        else:
            assert request["DeviceID"] == 12 and request["PortNumber"] == socket.htons(usbmux.PHONE_PORT)
            answer = {"Number": 0}
        body = plistlib.dumps(answer)
        writer.write(usbmux.HEADER.pack(16 + len(body), 1, 8, 1) + body)
        await writer.drain()
        if answer == {"Number": 0}:
            hello = await read_record(reader)
            private, public = x25519_pair()
            keys = usb_keys(private, hello[4:], device.key, hello, public)
            proof = frame(device.dev + seal(device.key, {"e": b64(public)}, hello + device.dev))
            writer.write(proof[:5])
            await writer.drain()
            writer.write(proof[5:])
            data = await read_record(reader)
            plain = ChaCha20Poly1305(keys[:32]).decrypt((1).to_bytes(12, "big"), data, b"WMR1")
            received.set_result(fields(plain))
            body = record(CONTROL, 42, payload=b'{"action":"ready"}')
            writer.write(frame(ChaCha20Poly1305(keys[32:]).encrypt((1).to_bytes(12, "big"), body, b"WMR1")))
            await writer.drain()
        writer.close()

    server = await asyncio.start_server(mux, "127.0.0.1", 0)
    async with server:
        address = server.sockets[0].getsockname()[:2]
        assert await usbmux.devices(address) == [12]
        reader, writer = await usbmux.connect(12, address)
        try:
            usb = await USB.authenticate(reader, writer, {device.dev: device})
            pcm = b"\x32\x01" * 960
            assert usb.send(record(PC_MEDIA, 42, sample=480, payload=pcm))
            assert await asyncio.wait_for(received, 1) == (PC_MEDIA, 42, 0, 480, pcm)
            assert fields(await usb.receive())[:4] == (CONTROL, 42, 0, 0)
            assert request_types == ["ListDevices", "Connect"]
        finally:
            writer.close()


def test_wifi_opus_is_stereo_10ms_and_uses_separate_authenticated_packet():
    frame_n = 480
    pcm = np.column_stack((np.linspace(-10000, 10000, frame_n), np.linspace(8000, -8000, frame_n))).astype("<i2")
    opus = Opus(2).encode(pcm.tobytes())
    decoder = av.CodecContext.create("opus", "r")
    [decoded] = decoder.decode(av.Packet(opus))
    assert decoded.samples == frame_n
    assert not np.allclose(*decoded.to_ndarray())
    datagrams, got, old_audio = [], [], []
    send = Session(lambda data, _: datagrams.append(data), b"sid0", b"a"*32, b"b"*32, ("127.0.0.1", 1))
    recv = Session(lambda *_: None, b"sid0", b"b"*32, b"a"*32, ("127.0.0.1", 1),
                   on_audio=lambda *args: old_audio.append(args))
    recv.on_relay = got.append
    media = record(PC_MEDIA, 4, sample=480, payload=opus)
    assert send.relay_audio(media)
    assert len(datagrams[0]) <= 1200
    recv.received(datagrams[0], ("127.0.0.1", 1))
    recv.received(datagrams[0], ("127.0.0.1", 1))
    assert got == [media] and not old_audio


@pytest.mark.asyncio
async def test_usb_wins_and_switch_clears_old_stream_before_releasing_desktop(monkeypatch):
    device = Device(b"device00", "test", bytes(32), 0)
    actions = []
    sent = []
    results = []

    class Wire:
        def __init__(self, label):
            self.label, self.device = label, device

        def send(self, data, **_):
            sent.append((self.label, *fields(data)))
            return True

        def allowed(self):
            return True

    async def api(_, body):
        actions.append(("lease", body["route"], body["ready"]))
        return {"ready": body["ready"]}

    async def capture(endpoint):
        actions.append(("open", endpoint))
        return SimpleNamespace(stdout=asyncio.StreamReader())

    async def stop(_):
        actions.append(("stop",))

    monkeypatch.setattr(relay_capture, "stop", stop)
    relay = Relay(lambda: {device.dev: device}, {"relay_endpoint": "fixed"}, api,
                  lambda *args, **kwargs: results.append(args), open_capture=capture)
    wifi, usb = relay._new_path(Wire("wifi"), False), relay._new_path(Wire("usb"), True)
    now = asyncio.get_running_loop().time()
    wifi.ready, usb.ready = now, now
    await relay._switch(wifi)
    assert relay._choose(now) is usb
    relay.audio_start({"stream_id": 21, "kind": "relay", "channels": 1, "sample_rate": 48000})
    relay.script({"stream_id": 21, "sample": 0, "positions": [[1, 0, 0]]})
    relay.audio_chunk(21, np.full(480, 2311, dtype="<i2").tobytes())
    await relay._switch(usb)
    assert actions[2:5] == [("stop",), ("lease", str(wifi.route), False), ("lease", str(usb.route), True)]
    assert not relay.streams and results == [(21, False, 0)]
    relay.audio_chunk(21, bytes(960))
    assert [(source, track) for source, track, *_ in sent if track in (SCRIPT, WIFE)] == [
        ("wifi", SCRIPT), ("wifi", WIFE)]
    relay._remove(usb)
    assert relay._choose(now) is wifi
    await relay._switch(None)


@pytest.mark.asyncio
async def test_capture_command_uses_fixed_endpoint_and_no_binary_has_clear_failure(monkeypatch, tmp_path):
    helper = tmp_path / "capture.exe"
    with pytest.raises(OSError, match="缺少"):
        await relay_capture.capture("fixed", helper=helper)
    helper.touch()
    args = []

    async def make(*argv, **kwargs):
        args.append(argv)
        error = asyncio.StreamReader()
        error.feed_data(b'{"event":"capture_ready","sample_rate":48000,"channels":2}\n')
        return SimpleNamespace(stderr=error)

    monkeypatch.setattr(asyncio, "create_subprocess_exec", make)
    await relay_capture.capture("fixed", helper=helper)
    await relay_capture.capture("unused", helper=helper, exclude_pid=42)
    assert [a[1:3] for a in args] == [("--endpoint", "fixed"), ("--exclude-stereo", "42")]


def test_public_wireless_requires_explicit_permission():
    session = SimpleNamespace(addr=("2606:4700::1111", 18766), closed=False)
    allowed = [False]
    wire = Wireless(SimpleNamespace(device=None, session=session), lambda: allowed[0])
    assert not wire.allowed()
    allowed[0] = True
    assert wire.allowed()
    session.addr = ("1.1.1.1", 18766)
    assert not wire.allowed()


class FakeBLEConnection:
    """In-memory mock of BLEConnection verifying MTU chunking and separate reliable/audio paths."""

    def __init__(self, device: Device, *, max_ctrl_size: int = 23, max_audio_size: int = 180):
        self.device = device
        self.max_ctrl_size = max_ctrl_size
        self.max_audio_size = max_audio_size
        self.closed = False
        self.ctrl_writes: list[bytes] = []
        self.audio_writes: list[bytes] = []
        self._rx_frames = ble.FrameBuffer()
        self._tx_frames = ble.FrameBuffer()
        self._incoming: asyncio.Queue[bytes | None] = asyncio.Queue()
        self._phone_keys = None
        self._phone_sent = 0
        self._phone_window = ReplayWindow()
        self.received_ctrl: list[tuple] = []
        self.received_audio: list[tuple] = []
        self.drop_next_audio = False
        self.write_gate: asyncio.Event | None = None

    def _phone_push(self, payload: bytes) -> None:
        framed = frame(payload)
        for offset in range(0, len(framed), 19):
            for item in self._tx_frames.feed(framed[offset:offset + 19]):
                self._incoming.put_nowait(item)

    def phone_send_record(self, plain_record: bytes, *, seq: int | None = None) -> None:
        assert self._phone_keys is not None
        if seq is None:
            self._phone_sent += 1
            seq = self._phone_sent
        seq_bytes = SEQ.pack(seq)
        box = ChaCha20Poly1305(self._phone_keys[32:]).encrypt(
            b"\x00\x00\x00\x00" + seq_bytes, plain_record, BLE_HELLO + seq_bytes)
        self._phone_push(seq_bytes + box)

    def _phone_decrypt(self, packet: bytes) -> tuple:
        assert self._phone_keys is not None
        seq_bytes = packet[:8]
        seq = SEQ.unpack(seq_bytes)[0]
        assert self._phone_window.fresh(seq)
        plain = ChaCha20Poly1305(self._phone_keys[:32]).decrypt(
            b"\x00\x00\x00\x00" + seq_bytes, packet[8:], BLE_HELLO + seq_bytes)
        self._phone_window.accept(seq)
        return fields(plain)

    async def write_ctrl(self, data: bytes) -> None:
        if self.write_gate is not None:
            await self.write_gate.wait()
        if self.closed:
            raise OSError("closed")
        for offset in range(0, len(data), self.max_ctrl_size):
            chunk = data[offset:offset + self.max_ctrl_size]
            assert len(chunk) <= self.max_ctrl_size
            self.ctrl_writes.append(chunk)
            for packet in self._rx_frames.feed(chunk):
                if self._phone_keys is None:
                    assert packet.startswith(BLE_HELLO) and len(packet) == 36
                    private, public = x25519_pair()
                    self._phone_keys = ble_keys(private, packet[4:], self.device.key, packet, public)
                    proof = self.device.dev + seal(self.device.key, {"e": b64(public)}, packet + self.device.dev)
                    self._phone_push(proof)
                else:
                    self.received_ctrl.append(self._phone_decrypt(packet))

    async def write_audio(self, data: bytes) -> None:
        if self.write_gate is not None:
            await self.write_gate.wait()
        if self.closed:
            raise OSError("closed")
        assert len(data) <= self.max_audio_size
        self.audio_writes.append(data)
        if self.drop_next_audio:
            self.drop_next_audio = False
            return
        self.received_audio.append(self._phone_decrypt(data))

    async def read_frame(self) -> bytes:
        item = await self._incoming.get()
        if item is None:
            raise EOFError("closed")
        return item

    def close(self) -> None:
        if not self.closed:
            self.closed = True
            self._incoming.put_nowait(None)

    async def aclose(self) -> None:
        self.close()


@pytest.mark.asyncio
async def test_ble_handshake_fragmentation_audio_datagrams_and_replay_window():
    device = Device(b"device01", "iphone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, max_ctrl_size=23, max_audio_size=180)
    wire = await BLE.authenticate(conn, {device.dev: device})
    try:
        # Audio datagram fits in WriteWithoutResponse and survives a dropped packet without losing sync.
        opus = Opus(2).encode(np.zeros((480, 2), dtype="<i2").tobytes())
        conn.drop_next_audio = True
        assert wire.send(record(PC_MEDIA, 7, sample=0, payload=opus), reliable=False)
        assert wire.send(record(PC_MEDIA, 7, sample=480, payload=opus), reliable=False)
        # Large reliable script automatically fragments over CTRL_RX.
        big_script = b'{"positions":[' + b"[0,0,0]," * 40 + b"[0,0,0]}"
        assert wire.send(record(SCRIPT, 7, stream=3, sample=0, payload=big_script), reliable=True)
        await asyncio.sleep(0.05)
        assert len(conn.audio_writes) == 2
        assert [r[3] for r in conn.received_audio] == [480]
        assert conn.received_ctrl == [(SCRIPT, 7, 3, 0, big_script)]

        # Incoming notifications handle out-of-order delivery and reject duplicates.
        conn.phone_send_record(record(CONTROL, 7, payload=b'{"action":"ready","on":true}'), seq=2)
        conn.phone_send_record(record(CONTROL, 7, payload=b'{"action":"ready","on":true}'), seq=2)  # duplicate
        conn.phone_send_record(record(CONTROL, 7, payload=b'{"action":"progress"}'), seq=1)        # late in window
        first = fields(await asyncio.wait_for(wire.receive(), 1))
        second = fields(await asyncio.wait_for(wire.receive(), 1))
        assert first[4] == b'{"action":"ready","on":true}'
        assert second[4] == b'{"action":"progress"}'
    finally:
        await wire.aclose()


@pytest.mark.asyncio
async def test_relay_priority_usb_over_bluetooth_over_wireless_and_opus_on_bluetooth(monkeypatch):
    device = Device(b"device02", "iphone", bytes(range(32)), 0)
    sent = []
    closed = []

    class Wire:
        def __init__(self, label):
            self.label, self.device = label, device

        def send(self, data, **_):
            sent.append((self.label, *fields(data)))
            return True

        def allowed(self):
            return True

        def close(self):
            closed.append(self.label)

    async def api(_, body):
        return {"ready": body["ready"]}

    async def capture(endpoint):
        return SimpleNamespace(stdout=asyncio.StreamReader())

    async def stop(_):
        pass

    monkeypatch.setattr(relay_capture, "stop", stop)
    settings = {"relay_endpoint": "fixed", "relay_bluetooth": True}
    relay = Relay(lambda: {device.dev: device}, settings, api, lambda *args, **kwargs: None, open_capture=capture)
    wifi = relay._new_path(Wire("wifi"), "wireless")
    bluetooth = relay._new_path(Wire("ble"), "bluetooth")
    usb = relay._new_path(Wire("usb"), "usb")
    now = asyncio.get_running_loop().time()
    wifi.ready = bluetooth.ready = usb.ready = now

    assert relay._choose(now) is usb
    relay._remove(usb)
    assert relay._choose(now) is bluetooth

    # Bluetooth path uses Opus compression (not raw 960-byte mono PCM).
    await relay._switch(bluetooth)
    relay.audio_start({"stream_id": 5, "kind": "relay", "channels": 1, "sample_rate": 48000})
    relay.audio_chunk(5, np.full(480, 1200, dtype="<i2").tobytes())
    ble_audio = [payload for label, track, _, _, _, payload in sent if label == "ble" and track == WIFE]
    assert len(ble_audio) == 1 and len(ble_audio[0]) < 200

    # Disabling relay_bluetooth falls back to wireless.
    settings["relay_bluetooth"] = False
    assert relay._choose(now) is wifi
    relay.forget(device)
    assert "ble" in closed
    await relay._switch(None)


@pytest.mark.asyncio
async def test_ble_backpressure_drops_stale_audio_and_prioritizes_control():
    device = Device(b"device03", "iphone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, max_ctrl_size=180, max_audio_size=180)
    wire = await BLE.authenticate(conn, {device.dev: device})
    try:
        conn.write_gate = asyncio.Event()
        # Flood 30 audio packets while writer is blocked: queue caps at 24, keeps connection alive.
        for i in range(30):
            assert wire.send(record(PC_MEDIA, 9, sample=i * 480, payload=b"x" * 60), reliable=False)
        assert wire.send(record(CONTROL, 9, payload=b'{"action":"cancel"}'), reliable=True)
        conn.write_gate.set()
        await asyncio.sleep(0.05)
        assert not conn.closed
        assert len(conn.received_ctrl) == 1
        assert len(conn.received_audio) == 24
        assert conn.received_audio[0][3] == 6 * 480
    finally:
        await wire.aclose()
