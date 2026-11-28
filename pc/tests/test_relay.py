import asyncio
import plistlib
import socket
from types import SimpleNamespace

import av
import numpy as np
import pytest
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from mobile import relay_capture, usbmux
from mobile.crypto import b64, seal, x25519_pair
from mobile.relay import Relay, Wireless
from mobile.relay_wire import CONTROL, MEDIA as PC_MEDIA, SCRIPT, WIFE, Opus, USB, fields, frame, record, read_record, usb_keys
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
