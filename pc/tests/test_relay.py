import asyncio
import json
import plistlib
import shutil
import socket
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import av
import numpy as np
import pytest
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from mobile import ble, bt_pan, relay_capture, usbmux
from mobile.crypto import b64, seal, x25519_pair
from mobile.her import ADDON_ID, Her
from mobile.relay import Relay, Wireless
from mobile.relay_wire import (
    BLE, BLE_HELLO, CONTROL, MAX_MESSAGE, MESSAGE, MESSAGE_PIECE, MEDIA as PC_MEDIA, SCRIPT, SEQ, WIFE,
    MessageParts, Opus, ReplayWindow, USB, ble_keys, fields, frame, metadata, record, read_record, usb_keys,
)
from mobile.session import Session
from mobile.store import Device
from tests.test_her import Wife, session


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


@pytest.mark.parametrize("bluetooth", [False, True])
def test_opus_preserves_stereo_frequencies_and_phase(bluetooth):
    t = np.arange(48000)
    omega = 2 * np.pi * np.array([440, 880]) / 48000
    samples = np.sin(t[:, None] * omega) * 12000
    pcm = samples.astype("<i2").reshape(-1, 480, 2)
    encoder, decoder = Opus(2, bluetooth=bluetooth), av.CodecContext.create("opus", "r")
    packets = [encoder.encode(block.tobytes()) for block in pcm]
    if bluetooth:
        assert {len(packet) for packet in packets} == {80}
    output = np.concatenate([frame.to_ndarray() for packet in packets for frame in decoder.decode(av.Packet(packet))], axis=1)
    section = slice(4800, -4800)
    analysis = np.exp(-1j * np.outer(omega, t[section]))
    reference = analysis @ samples[section]
    spectra = analysis @ output[:, section].T
    assert abs(spectra[0, 1] / spectra[1, 1]) < 0.03
    assert abs(spectra[1, 0] / spectra[0, 0]) < 0.03
    phase = np.angle(spectra.diagonal() / reference.diagonal())
    assert abs(np.angle(np.exp(1j * (phase[1] - 2 * phase[0])))) < 0.15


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
    relay.script({"stream_id": 21, "cup_ear": True, "positions": [[0.11, 0, 0]]})
    assert sent[-1][-2] == 0 and json.loads(sent[-1][-1])["cup_ear"] is True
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


def test_capture_only_mirrors_the_selected_output():
    from io import BytesIO
    from contextlib import nullcontext

    samples = np.tile([1.1, -1.1], (480, 1))
    blocks = iter([samples])

    def record(numframes):
        assert numframes == 480
        return next(blocks)

    def recorder(samplerate, channels, blocksize):
        assert (samplerate, channels, blocksize) == (48000, 2, 480)
        return nullcontext(SimpleNamespace(record=record))

    devices = [SimpleNamespace(id="fixed", isloopback=False), SimpleNamespace(id="other", isloopback=True)]
    output = BytesIO()
    with pytest.raises(OSError, match="播放设备"):
        relay_capture._mirror(devices, "fixed", output)
    devices.append(SimpleNamespace(id="fixed", isloopback=True, recorder=recorder))
    with pytest.raises(StopIteration):
        relay_capture._mirror(devices, "fixed", output)
    assert output.getvalue() == b"OK" + b"\xff\x7f\x00\x80" * 480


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

    def __init__(self, device: Device, *, max_ctrl_size: int = 23, max_audio_size: int = 180,
                 messages=False, media_20ms=False):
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
        self.messages = messages
        self.media_20ms = media_20ms
        self.assembled = MessageParts()
        self.received_messages = []
        self.arrived = asyncio.Event()
        self.write_gate: asyncio.Event | None = None
        self.on_ctrl_chunk = lambda: None

    async def until(self, predicate):
        async def wait():
            while not predicate():
                self.arrived.clear()
                await self.arrived.wait()
        await asyncio.wait_for(wait(), 3)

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

    def phone_message(self, message, stream):
        data = metadata(message)
        for index, offset in enumerate(range(0, len(data), MESSAGE_PIECE)):
            end = offset + MESSAGE_PIECE
            self.phone_send_record(record(MESSAGE, 0, stream, 2 * index + (end >= len(data)), data[offset:end]))

    def _phone_decrypt(self, packet: bytes) -> tuple:
        assert self._phone_keys is not None
        seq_bytes = packet[:8]
        seq = SEQ.unpack(seq_bytes)[0]
        assert self._phone_window.fresh(seq)
        plain = ChaCha20Poly1305(self._phone_keys[:32]).decrypt(
            b"\x00\x00\x00\x00" + seq_bytes, packet[8:], BLE_HELLO + seq_bytes)
        self._phone_window.accept(seq)
        return fields(plain)

    async def write_ctrl(self, data: bytes, *, between_chunks=None) -> None:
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
                    proof = self.device.dev + seal(self.device.key, {"e": b64(public), "messages": self.messages,
                                                                     "media_20ms": self.media_20ms},
                                                   packet + self.device.dev)
                    self._phone_push(proof)
                else:
                    entry = self._phone_decrypt(packet)
                    self.received_ctrl.append(entry)
                    if entry[0] == MESSAGE and (message := self.assembled.feed(*entry[1:])) is not None:
                        self.received_messages.append(message)
                    self.arrived.set()
            self.on_ctrl_chunk()
            if between_chunks is not None and offset + self.max_ctrl_size < len(data):
                await between_chunks()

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
        self.arrived.set()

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
async def test_relay_priority_usb_over_wireless_over_bluetooth_and_opus_on_bluetooth(monkeypatch):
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
    assert relay._choose(now) is wifi
    relay._remove(wifi)
    assert relay._choose(now) is bluetooth

    # Bluetooth path uses Opus compression (not raw 960-byte mono PCM).
    await relay._switch(bluetooth)
    relay.audio_start({"stream_id": 5, "kind": "relay", "channels": 1, "sample_rate": 48000})
    relay.audio_chunk(5, np.full(480, 1200, dtype="<i2").tobytes())
    ble_audio = [payload for label, track, _, _, _, payload in sent if label == "ble" and track == WIFE]
    assert len(ble_audio) == 1 and len(ble_audio[0]) < 200

    # Disabling relay_bluetooth stops choosing bluetooth.
    settings["relay_bluetooth"] = False
    assert relay._choose(now) is None
    relay.forget(device)
    assert "ble" in closed
    await relay._switch(None)


def test_bt_pan_status_and_toggle_verification():
    state = {"ignore": "Disabled"}

    def fake_runner(script: str) -> str:
        if "ConvertTo-Json" in script:
            return json.dumps([dict(index=13, alias="BT", family=family, ignore=state["ignore"],
                                    router_discovery="Disabled", metric=9999, defaults=0, state="Connected")
                               for family in ("IPv4", "IPv6")])
        if "$mode = 'Enabled'" in script:
            state["ignore"] = "Enabled"
        elif "$mode = 'Disabled'" in script:
            state["ignore"] = "Disabled"
        return ""

    assert bt_pan.status(runner=fake_runner) == bt_pan.PanStatus(True, False, True, 1)
    ok, st = bt_pan.set_protected(True, runner=fake_runner, admin_check=lambda: True)
    assert ok and st.protected
    # User cancels UAC elevation when not admin: returns False and leaves real state intact.
    ok, st = bt_pan.set_protected(False, runner=fake_runner, admin_check=lambda: False,
                                  elevated_runner=lambda _path: False)
    assert not ok and st.protected
    ok, st = bt_pan.set_protected(False, runner=fake_runner, admin_check=lambda: True)
    assert ok and not st.protected


@pytest.mark.asyncio
async def test_ble_backpressure_drops_stale_audio_and_prioritizes_control():
    device = Device(b"device03", "iphone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, max_ctrl_size=180, max_audio_size=180)
    wire = await BLE.authenticate(conn, {device.dev: device})
    try:
        conn.write_gate = asyncio.Event()
        # Only the latest 80 ms of audio is useful when writes stall.
        for i in range(30):
            assert wire.send(record(PC_MEDIA, 9, sample=i * 480, payload=b"x" * 60), reliable=False)
        assert wire.send(record(CONTROL, 9, payload=b'{"action":"cancel"}'), reliable=True)
        conn.write_gate.set()
        await asyncio.sleep(0.05)
        assert not conn.closed
        assert len(conn.received_ctrl) == 1
        assert len(conn.received_audio) == 8
        assert conn.received_audio[0][3] == 22 * 480
    finally:
        await wire.aclose()


@pytest.mark.asyncio
async def test_ble_checks_audio_between_mtu_writes_even_during_large_reliable_records():
    device = Device(b"audioint", "phone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, max_ctrl_size=180, max_audio_size=524, messages=True)
    wire = await BLE.authenticate(conn, {device.dev: device})
    received = []

    def ack():
        received.append(len(conn.received_audio))
        assert wire.send(record(PC_MEDIA, 7, sample=len(received) * 480, payload=b"frame"))

    conn.on_ctrl_chunk = ack
    message = {"type": "her", "opus": "a" * (24 * 1024)}
    try:
        assert wire.send(record(SCRIPT, 7, payload=b"x" * 2048), reliable=True)
        assert wire.message(message)
        await conn.until(lambda: conn.received_messages == [message] and len(conn.received_audio) == len(received))
        assert received == list(range(len(received)))
    finally:
        await wire.aclose()


@pytest.mark.parametrize("supports_20ms,mtu,frames", [(True, 524, 960), (False, 524, 480), (True, 180, 480)])
async def test_ble_media_packet_duration_and_quiet_capture(supports_20ms, mtu, frames, monkeypatch):
    device = Device(b"mediafmt", "phone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, max_audio_size=mtu, media_20ms=supports_20ms)
    wire = await BLE.authenticate(conn, {device.dev: device})
    stdout = asyncio.StreamReader()

    async def capture(_):
        return SimpleNamespace(stdout=stdout)

    async def stop(_):
        pass

    async def request(_, body):
        return {"ready": body["ready"]}

    monkeypatch.setattr(relay_capture, "stop", stop)
    relay = Relay(lambda: {device.dev: device}, {"relay_endpoint": "fixed"}, request, lambda *_: None,
                  open_capture=capture)
    path = relay._new_path(wire, "bluetooth")
    try:
        await relay._switch(path)
        await conn.until(lambda: bool(conn.received_ctrl))
        assert json.loads(conn.received_ctrl[0][4]) == {"action": "active", "media_ms": frames // 48}
        assert not path.fault and not relay.capture_task.done()
        stdout.feed_data(bytes(frames * 4 * 2))
        await conn.until(lambda: len(conn.received_audio) == 2)
        assert [r[3] for r in conn.received_audio] == [0, frames]
        decoder = av.CodecContext.create("opus", "r")
        assert all(decoder.decode(av.Packet(r[4]))[0].samples == frames for r in conn.received_audio)
        assert not path.fault and not relay.capture_task.done()
        stdout.feed_eof()
        await relay.capture_task
        assert path.fault
    finally:
        await relay._switch(None)
        await wire.aclose()


def test_native_audio_ring_short_underrun_and_stereo(tmp_path):
    compiler = shutil.which("clang") or shutil.which("gcc") or shutil.which("cl")
    if compiler is None:
        pytest.skip("native C compiler not available")
    root = Path(__file__).resolve().parents[2] / "ios" / "WifeLink"
    source = root / "Sources" / "AudioRing"
    test = root / "Tests" / "NativeAudioRing" / "AudioRingTests.c"
    binary = tmp_path / ("ring.exe" if sys.platform == "win32" else "ring")
    if Path(compiler).stem.lower() == "cl":
        flags = ["/nologo", "/utf-8", "/std:c11", "/experimental:c11atomics", "/I", source / "include", f"/Fe:{binary}"]
        libs = []
    else:
        flags = ["-std=c11", "-I", source / "include", "-o", binary]
        libs = [] if sys.platform == "win32" else ["-lm"]
    subprocess.run([compiler, *flags, source / "AudioRing.c", test, *libs], cwd=tmp_path, check=True)
    subprocess.run([binary], check=True)


@pytest.mark.asyncio
async def test_ble_messages_are_bounded_and_reassembled_in_both_directions():
    device = Device(b"device04", "phone", bytes(range(32)), 0)
    conn = FakeBLEConnection(device, messages=True)
    wire = await BLE.authenticate(conn, {device.dev: device})
    small = {"type": "say", "text": "你好"}
    large = {"type": "photo", "jpeg": "a" * (40 * 1024)}
    try:
        assert wire.session
        assert not wire.message({"type": "photo", "jpeg": "a" * MAX_MESSAGE})
        assert wire.message(small)
        assert wire.message(large)
        await conn.until(lambda: len(conn.received_messages) == 2)
        assert conn.received_messages == [small, large]
        assert conn.received_ctrl[0][:4] == (MESSAGE, 0, 1, 1)
        assert conn.received_ctrl[1][:4] == (MESSAGE, 0, 2, 0)

        for stream, msg in enumerate([small, large], 1):
            conn.phone_message(msg, stream)
            done = None
            while done is None:
                data = await asyncio.wait_for(wire.receive(), 1)
                track, *part = fields(data)
                assert track == MESSAGE
                done = wire.messages.feed(*part)
            assert done == msg
        assert not wire.closed
    finally:
        await wire.aclose()


@pytest.mark.asyncio
async def test_ble_chat_without_playback_endpoint_and_then_reuses_the_same_audio_link(tmp_path, monkeypatch):
    device = Device(b"device05", "phone", bytes(range(32)), 0)
    store = SimpleNamespace(devices={device.dev: device}, settings={})
    her = Her(tmp_path / "chat", [device], store=store, here=lambda: {"type": "here"})
    conn = FakeBLEConnection(device, max_ctrl_size=180, messages=True)
    relay = her.relay

    class Addon(Wife):
        def request(self, method, body=None, **kwargs):
            if method == "avatar":
                return {"avatar_id": "image", "jpeg": "+/8="}
            if method == "input":
                her.loop.call_soon_threadsafe(her._reply, {"source": ADDON_ID, "text": "欢迎"}, False)
            if method == "mobile.relay":
                return {"ready": body["ready"]}
            return super().request(method, body, **kwargs)

    async def scan(**_):
        return [device]

    connected = []

    async def connect(found):
        connected.append(found)
        return conn

    capture_stream = asyncio.StreamReader()

    async def capture(endpoint):
        assert endpoint == "test-output"
        return SimpleNamespace(stdout=capture_stream)

    async def stop(_):
        pass

    async def no_usb():
        return []

    monkeypatch.setattr(ble, "available", lambda: True)
    monkeypatch.setattr(ble, "devices", scan)
    monkeypatch.setattr(ble, "connect", connect)
    monkeypatch.setattr(usbmux, "devices", no_usb)
    monkeypatch.setattr(relay_capture, "stop", stop)
    relay.open_capture = capture
    her.client = Addon()
    her._sync_health({"name": "新角色", "avatar_id": "image"}, her._state())
    await her._avatar_task
    pending = {"type": "her", "id": "saved", "t": 1, "text": "留给你的话"}
    her._keep(pending, list(her.phones.values()))
    phone = her.phones[device.dev]
    rows = SimpleNamespace(her=her, run=lambda fn: fn())

    def check_rows(expected):
        if sys.platform == "win32":
            from mobile.bridge import Bridge
            assert Bridge.phones(rows) == expected

    relay.start()
    try:
        await conn.until(lambda: {"type": "here"} in conn.received_messages)
        assert not phone.wireless and phone.connected
        check_rows([("phone", "蓝牙连着")])
        assert relay.active is None
        conn.phone_message({"type": "hello", "app": "open"}, 1)
        await conn.until(lambda: pending in conn.received_messages)
        assert conn.received_messages[0] == {"type": "state", "name": "新角色", "character": "", "avatar_id": "image",
                                              "awake": True, "away": False, "voiceprint": 0, "sleep": False,
                                              "gates": dict(Her._DEFAULT_DENY_GATES)}
        assert {"type": "avatar", "id": "image", "jpeg": "-_8"} in conn.received_messages

        conn.phone_message({"type": "got", "ids": [pending["id"]]}, 2)
        conn.phone_message({"type": "say", "id": "say", "t": 2, "text": "我到家了"}, 3)
        await conn.until(lambda: any(m.get("text") == "欢迎回来" for m in conn.received_messages))
        assert any(m["type"] == "reply" and m["text"] == "欢迎" for m in conn.received_messages)
        assert {"type": "got", "ids": ["say"]} in conn.received_messages
        assert pending not in phone.outbox.waiting()

        route = relay.paths[0].route
        store.settings["relay_endpoint"] = "test-output"
        conn.phone_send_record(record(CONTROL, route, payload=metadata({"action": "ready", "on": True})))
        await conn.until(lambda: any(t == CONTROL and json.loads(p)["action"] == "active" for t, _, _, _, p in conn.received_ctrl))
        check_rows([("phone", "蓝牙连着，蓝牙音频中转中")])
        capture_stream.feed_data(bytes(relay_capture.BYTES))
        before = len(conn.received_messages)
        conn.phone_message({"type": "hello", "app": "open", "avatar_id": "image"}, 4)
        await conn.until(lambda: bool(conn.received_audio) and any(m["type"] == "state" for m in conn.received_messages[before:]))
        assert conn.received_audio[0][0] == PC_MEDIA
        assert sum(m["type"] == "avatar" for m in conn.received_messages) == 1
        assert connected == [device]

        wifi = session()
        her.connected(wifi, device)
        check_rows([("phone", "无线与蓝牙连着，蓝牙音频中转中")])
        her._tell_all({"type": "reply", "text": "现在走无线"})
        assert wifi.sent[-1]["text"] == "现在走无线"
        wifi.closed = True
        her.ended(wifi, device)
        her._tell_all({"type": "reply", "text": "蓝牙还连着"})
        await conn.until(lambda: {"type": "reply", "text": "蓝牙还连着"} in conn.received_messages)
    finally:
        await relay.stop()
    check_rows([])


async def test_capture_failure_stays_idle_across_ready_and_listen_until_retry(caplog):
    device = Device(b"faultusb", "phone", bytes(32), 0)
    events, opens, leases = [], [], []

    async def lease(_, body):
        leases.append(body["ready"])
        return {"ready": body["ready"]}

    async def capture(endpoint):
        opens.append(endpoint)
        raise OSError("没能听到电脑的声音，请重新选择播放设备")

    def send(data, **kwargs):
        events.append(json.loads(fields(data)[-1])["action"])
        return True

    relay = Relay(lambda: {device.dev: device}, {"relay_endpoint": "broken"}, lease, None, open_capture=capture)
    phone = SimpleNamespace(device=device, wireless=True, session=SimpleNamespace(
        addr=("192.168.1.2", 1), closed=False, relay_message=send))
    relay.listen(phone, True)
    wifi = relay.paths[0]
    usb = relay._new_path(SimpleNamespace(device=device, send=send), "usb")
    usb.chat = True
    now = asyncio.get_running_loop().time()
    wifi.ready = usb.ready = now
    await relay._switch(usb)
    for _ in range(6):
        relay.listen(phone, True)
        for path in relay.paths:
            relay._receive(path, record(CONTROL, path.route, payload=metadata({"action": "ready", "on": True})))
        assert relay._choose(now) is None
    assert relay.paths == [wifi, usb] and usb.chat and relay.active is None
    assert opens == ["broken"] and leases == [True, False]
    assert events == ["offer", "error"] and caplog.text.count("电脑音频中转停止") == 1
    relay.retry()
    assert relay._choose(now) is usb
    await relay._switch(wifi)
    relay.listen(phone, True)
    assert relay.paths[0] is wifi and relay._choose(now) is None


def test_usb_audio_backpressure_preserves_chat():
    sent = []
    writer = SimpleNamespace(is_closing=lambda: False, write=sent.append,
                             transport=SimpleNamespace(get_write_buffer_size=lambda: 9000))
    wire = USB(None, writer, bytes(64), None)
    wire.session = True
    assert wire.send(record(PC_MEDIA, 1)) and not sent
    assert wire.message({"type": "state"}) and len(sent) == 1 and not wire.closed


def test_wireless_offer_survives_large_chat_backlog():
    link = Session(lambda *_: None, bytes(4), bytes(32), bytes(32), ("192.168.1.2", 18766))
    link.message({"type": "her", "opus": "a" * 110000})
    assert len(link._waiting) > 64
    assert not link.relay_message(record(SCRIPT, 1))
    assert link.relay_message(record(CONTROL, 1, payload=metadata({"action": "offer"})))
