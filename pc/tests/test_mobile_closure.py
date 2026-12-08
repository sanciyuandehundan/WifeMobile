"""WifeMobile 收尾单测：蓝牙热点防偷流（含 IPv6 RA 与网卡剥离）、手机声纹 eres2netv2-phone 落盘闭环、
USB > Wi-Fi/蓝牙PAN > BLE 全通道优先级、离席地址推送、DHT 零节点补发及 audit-1117 边界防护。"""
from __future__ import annotations

import asyncio
import json
import socket
from pathlib import Path
from types import SimpleNamespace

import av
import numpy as np
import pytest

from mobile import bencode, bt_pan, net
from mobile.crypto import b64, seal, x25519_pair
from mobile.her import Her
from mobile.link import Link
from mobile.relay import Relay, Wireless
from mobile.relay_wire import (
    BLE, CONTROL, MESSAGE, USB, fields, frame, metadata, read_record, record, usb_keys,
)
from mobile.session import MAX_EARLY, MAX_JOINED, MESSAGE as SESS_MSG, Session
from mobile.store import Device, Store
from tests.test_her import Wife, session as fake_session
from tests.test_relay import FakeBLEConnection


def _encode_phone_opus(seconds: float = 1.8, amp: float = 4000.0) -> str:
    """生成手机端 protocol.md 规范的 16 kHz 20 ms 分帧 Opus 录音（2 字节大端长度前缀）。"""
    encoder = av.CodecContext.create("libopus", "w")
    encoder.sample_rate, encoder.layout, encoder.format = 16000, "mono", "s16"
    encoder.bit_rate = 24000
    encoder.open()
    total = int(16000 * seconds)
    t = np.arange(total, dtype=np.float32)
    pcm = (amp * np.sin(2 * np.pi * 220.0 * t / 16000.0)).astype(np.int16)
    out = bytearray()
    for start in range(0, total - 319, 320):
        af = av.AudioFrame.from_ndarray(pcm[start:start + 320].reshape(1, -1), format="s16", layout="mono")
        af.sample_rate = 16000
        for pkt in encoder.encode(af):
            raw = bytes(pkt)
            out += len(raw).to_bytes(2, "big") + raw
    return b64(bytes(out))


def test_bt_pan_ipv6_ra_guard_and_chinese_adapter_filter_and_auto_sync():
    assert "个人区域网" in bt_pan._QUERY_SCRIPT and "BTH\\MS_BTHPAN*" in bt_pan._QUERY_SCRIPT
    assert "-RouterDiscovery Disabled" in bt_pan._APPLY_TEMPLATE

    # IPv4 虽开启 IgnoreDefaultRoutes，但 IPv6 RouterDiscovery 仍为 Enabled 时，必须判定为未受保护（防 RA 注入 ::/0）
    half_open = json.dumps([
        {"index": 9, "alias": "蓝牙网络连接", "family": "IPv4", "ignore": "Enabled", "router_discovery": "Disabled", "state": "Connected"},
        {"index": 9, "alias": "蓝牙网络连接", "family": "IPv6", "ignore": "Enabled", "router_discovery": "Enabled", "state": "Connected"},
    ])
    assert bt_pan.parse_status(half_open) == bt_pan.PanStatus(True, False, True, 1)

    state = {"ignore": "Disabled", "rd": "Enabled"}

    def runner(script: str) -> str:
        if "ConvertTo-Json" in script:
            return json.dumps([
                {"index": 9, "alias": "蓝牙网络连接", "family": "IPv4", "ignore": state["ignore"], "router_discovery": "Disabled", "state": "Connected"},
                {"index": 9, "alias": "蓝牙网络连接", "family": "IPv6", "ignore": state["ignore"], "router_discovery": state["rd"], "state": "Connected"},
            ])
        if "$mode = 'Enabled'" in script:
            state["ignore"], state["rd"] = "Enabled", "Disabled"
        else:
            state["ignore"], state["rd"] = "Disabled", "ControlledByDHCP"
        return ""

    synced = bt_pan.sync_preference(True, runner=runner, admin_check=lambda: True)
    assert synced.available and synced.protected


def test_net_keeps_bt_pan_local_ipv4_but_strips_cellular_public_ipv6(monkeypatch):
    monkeypatch.setattr(net.psutil, "net_if_stats", lambda: {
        "WLAN": SimpleNamespace(isup=True),
        "蓝牙网络连接": SimpleNamespace(isup=True),
        "Ethernet 2": SimpleNamespace(isup=True),  # 英文名热点网卡但带 172.20.10.x 地址
    })
    monkeypatch.setattr(net.psutil, "net_if_addrs", lambda: {
        "WLAN": [
            SimpleNamespace(family=socket.AF_INET, address="192.168.31.15"),
            SimpleNamespace(family=socket.AF_INET6, address="240e:3a1:100::15"),
        ],
        "蓝牙网络连接": [
            SimpleNamespace(family=socket.AF_INET, address="172.20.10.2"),
            SimpleNamespace(family=socket.AF_INET6, address="2408:8409:dead::2%13"),
        ],
        "Ethernet 2": [
            SimpleNamespace(family=socket.AF_INET, address="172.20.10.3"),
            SimpleNamespace(family=socket.AF_INET6, address="2409:8900:beef::3"),
        ],
    })
    assert net.lan_ipv4() == ["172.20.10.2", "172.20.10.3", "192.168.31.15"]
    assert net.global_ipv6(exclude_bt_pan=True) == ["240e:3a1:100::15"]
    assert "2408:8409:dead::2" in net.global_ipv6(exclude_bt_pan=False)


def test_relay_network_kind_reports_bt_pan_and_cellular_accurately():
    dev = Device(b"devnet01", "iphone", bytes(32), 0)
    relay = Relay(lambda: {dev.dev: dev}, {}, lambda *_: None, lambda *_: None)

    def make_wireless(ip: str):
        sess = SimpleNamespace(addr=(ip, 18766), closed=False)
        wire = Wireless(SimpleNamespace(device=dev, session=sess), lambda: True)
        return relay._new_path(wire, "wireless")

    assert relay._network_kind(make_wireless("172.20.10.1")) == "bt_pan"
    assert relay._network_kind(make_wireless("192.168.1.8")) == "wifi"
    assert relay._network_kind(make_wireless("2409:8900:1234::9")) == "cellular"


async def test_phone_voiceprint_enrollment_bridges_stub_addon_to_eres2netv2_phone_templates(tmp_path, monkeypatch):
    wife_root = tmp_path / "WifeBody"
    phone_dir = wife_root / "engines" / "asr_engine" / "speakers" / "master" / "eres2netv2-phone"
    (wife_root / "engines" / "asr_engine").mkdir(parents=True)
    binding = tmp_path / "wife-binding.json"
    binding.write_text(json.dumps({"wife_root": str(wife_root), "addon_port": 18765}), encoding="utf-8")

    device = Device(b"vpphone1", "iPhone", bytes(range(32)), 0)
    her = Her(binding, tmp_path / "chat", [device])

    # 模拟现役 Rust addon_api.rs 仅返回内存计数而不写 eres2netv2-phone/*.npy 的桩行为
    class StubVoiceprintWife(Wife):
        def __init__(self):
            super().__init__()
            self.stub_count = 0

        def request(self, method, body=None, *, upload=None, timeout=None):
            if method == "voiceprint":
                if body["action"] == "add":
                    self.stub_count += 1
                elif body["action"] == "clear":
                    self.stub_count = 0
                return {"count": self.stub_count}
            return super().request(method, body, upload=upload, timeout=timeout)

    def fake_http(method: str, upload: bytes | None = None, **_):
        if method == "POST":
            assert upload is not None and upload[:4] == b"RIFF"
            phone_dir.mkdir(parents=True, exist_ok=True)
            idx = len(list(phone_dir.glob("*.npy")))
            np.save(phone_dir / f"tpl_{idx}.npy", np.ones(192, dtype=np.float32))
            return idx + 1
        if method == "DELETE":
            for p in phone_dir.glob("*.npy"):
                p.unlink()
            return 0
        return len(list(phone_dir.glob("*.npy"))) if phone_dir.is_dir() else 0

    monkeypatch.setattr(Her, "_http_phone_voiceprint", staticmethod(fake_http))
    her.client, her.awake = StubVoiceprintWife(), True
    sess = fake_session()
    her.connected(sess, device)
    phone = her.phones[device.dev]

    # 1. 过短或静音录音被拦截，不推进计数
    await her._enroll(phone, {"type": "enroll", "opus": _encode_phone_opus(seconds=0.4)})
    assert "太短" in sess.sent[-1]["error"] and her.voiceprints == 0
    await her._enroll(phone, {"type": "enroll", "opus": _encode_phone_opus(seconds=1.8, amp=0.0)})
    assert "人声" in sess.sent[-1]["error"] and her.voiceprints == 0

    # 2. 正常语音补齐落盘至 eres2netv2-phone/*.npy 并同步状态
    await her._enroll(phone, {"type": "enroll", "opus": _encode_phone_opus(seconds=1.8, amp=4500.0)})
    assert her.voiceprints == 1 and len(list(phone_dir.glob("*.npy"))) == 1
    assert {"type": "voiceprint", "count": 1} in sess.sent

    # 3. 清空声纹同步清理磁盘模板
    await her._enroll(phone, {"type": "enroll", "clear": True})
    assert her.voiceprints == 0 and len(list(phone_dir.glob("*.npy"))) == 0


async def test_channel_priority_usb_over_wireless_over_ble_and_away_pushes_here(tmp_path):
    device = Device(b"prio0001", "iPhone", bytes(range(32)), 0)
    here_payload = {"type": "here", "name": "PC", "find": "dht", "lan": ["192.168.1.2:18766"], "away": ["[240e::1]:18766"]}
    her = Her(tmp_path / "binding.json", tmp_path / "chat", [device], here=lambda: here_payload)
    her.client, her.awake = Wife(), True

    # 建立真实加密 USB 内存流、无线会话与 BLE 链路
    usb_received = []

    async def fake_iphone_usb(reader, writer):
        hello = await read_record(reader)
        priv, pub = x25519_pair()
        keys = usb_keys(priv, hello[4:], device.key, hello, pub)
        from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
        inc = ChaCha20Poly1305(keys[:32])
        writer.write(frame(device.dev + seal(device.key, {"e": b64(pub), "messages": True}, hello + device.dev)))
        await writer.drain()
        parts = USB(reader, writer, keys, device).messages
        got_n = 0
        try:
            while True:
                enc = await read_record(reader)
                got_n += 1
                plain = inc.decrypt(got_n.to_bytes(12, "big"), enc, b"WMR1")
                t, r, s, smp, pay = fields(plain)
                if t == MESSAGE:
                    msg = parts.feed(r, s, smp, pay)
                    if msg is not None:
                        usb_received.append(msg)
        except (EOFError, asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()

    srv = await asyncio.start_server(fake_iphone_usb, "127.0.0.1", 0)
    async with srv:
        host, port = srv.sockets[0].getsockname()[:2]
        r, w = await asyncio.open_connection(host, port)
        usb_wire = await USB.authenticate(r, w, {device.dev: device})
        ble_conn = FakeBLEConnection(device, max_ctrl_size=180, messages=True)
        ble_wire = await BLE.authenticate(ble_conn, {device.dev: device})
        wifi = fake_session()
        try:
            her._bluetooth(ble_wire, True)
            her.connected(wifi, device)
            her._usb(usb_wire, True)
            await asyncio.sleep(0.05)

            # 1. 三路并存时，优先走 USB
            usb_count_before = len(usb_received)
            wifi_count_before = len(wifi.sent)
            her._tell_all({"type": "reply", "text": "优先走USB", "final": False})
            await asyncio.sleep(0.05)
            assert any(m.get("text") == "优先走USB" for m in usb_received[usb_count_before:])
            assert len(wifi.sent) == wifi_count_before

            # 2. 拔掉 USB 后自动降级走 Wi-Fi/蓝牙PAN 无线会话
            usb_wire.close()
            her._usb(usb_wire, False)
            her._tell_all({"type": "reply", "text": "降级走无线", "final": False})
            assert wifi.sent[-1]["text"] == "降级走无线"

            # 3. 无线断开后自动降级走 BLE，且离开电脑（_presence(True)）立即通过 BLE 推送最新外网 here 地址
            wifi.closed = True
            her.ended(wifi, device)
            ble_conn.received_messages.clear()
            her._presence(True)
            await ble_conn.until(lambda: here_payload in ble_conn.received_messages)
            assert any(m.get("type") == "state" and m.get("away") is True for m in ble_conn.received_messages)
        finally:
            usb_wire.close()
            await ble_wire.aclose()


async def test_dht_publish_retries_when_zero_nodes_took_and_audit1117_bounds(tmp_path):
    store = Store(tmp_path)
    store.add(b"devdht01", "iPhone", bytes(range(32)))
    link = Link(store, port=0, local=True, bootstrap=())
    calls = [0]

    class FakeDht:
        def external(self):
            return None

        def good(self):
            return []

        async def put(self, *_args):
            calls[0] += 1
            return 0 if calls[0] == 1 else 3

    link.dht = FakeDht()
    await link.publish()
    assert link._published == 0.0  # 0 个节点收下时不锁定 1 小时冷却
    await link.publish()
    assert link._published > 0.0

    # Bencode 深层嵌套与未闭合字典抛 ValueError 而非栈溢出
    with pytest.raises(ValueError):
        bencode.decode(b"l" * 40 + b"e" * 40)
    with pytest.raises(ValueError):
        bencode.decode(b"d1:ai1e")

    # Session 乱序窗口与单条消息最大重组上限保护
    s = Session(lambda *_: None, b"sid1", b"a" * 32, b"b" * 32, ("127.0.0.1", 9))
    for seq in range(2, MAX_EARLY + 20):
        s._deliver(seq, b"\x01chunk")
    assert len(s._early) == MAX_EARLY
    s2 = Session(lambda *_: None, b"sid2", b"a" * 32, b"b" * 32, ("127.0.0.1", 9))
    s2._joined = bytearray(MAX_JOINED - 2)
    s2._deliver(1, b"\x01abcd")
    assert s2.closed
