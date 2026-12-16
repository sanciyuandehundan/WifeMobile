"""Her side with a fake Wife and fake sessions: what he sends goes to her once, her words reach the right phone and
wait there until it has them, her voice comes along when it should."""
import asyncio
import io
import wave
from types import SimpleNamespace as NS

import av
import numpy as np
import pytest
from wife_addon import Client, WifeError
from wife_addon.protocol import split_binary

from mobile.her import ADDON_ID, OUT, REACHABLE, Her
from mobile.store import Device
from mobile.voice import encode_her


def clip(seconds: float = 0.5, rate: int = 32000) -> bytes:
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes((3000 * np.sin(np.arange(int(rate * seconds)) / 4)).astype(np.int16).tobytes())
    return buffer.getvalue()


class Wife:
    def __init__(self) -> None:
        self.asked, self.uploads, self.subscribed, self.finished, self.master = [], [], [], [], True
        self.sleeping = False
        self.heard = "我到家了"

    def request(self, method, body=None, *, upload=None, timeout=None):
        self.asked.append((method, body))
        if upload is not None:
            self.uploads.append((method, upload))
        if method == "input":
            return {"accepted": True, "reply": "欢迎回来", "emotion": "happy"}
        if method == "stt":
            return {"text": self.heard, "master": self.master}
        if method == "mobile.sleep":
            before = self.sleeping
            self.sleeping = body.get("on", body.get("text") == "哄我睡")
            return {"active": self.sleeping, "was_active": before, "enabled": True}
        if method in ("mobile.camera", "mobile.touch", "mobile.biometrics", "mobile.health", "mobile.life_state"):
            return {"ok": True}
        if method == "tts":
            return NS(data=clip())
        if method == "see":
            return {"text": "一碗拉面"}
        raise AssertionError(method)

    def subscribe(self, **options):
        self.subscribed.append(options)

    def playback_finished(self, stream_id, played, **opts):
        self.finished.append((stream_id, played, opts))


def session():
    sent = []
    return NS(closed=False, sent=sent, message=sent.append, ping_every=5, audio=lambda frame: None)


@pytest.fixture
async def her(tmp_path):
    her = Her(tmp_path / "chat")
    her.client, her.awake = Wife(), True
    yield her


def kinds(sent):
    return [m["type"] for m in sent]


async def settle():
    for _ in range(20):
        await asyncio.sleep(0.01)


async def test_health_tracks_role_changes_and_optional_avatar_endpoint(her):
    link = session()
    phone = Device(b"device06", "phone", bytes(32), 0)
    her.connected(link, phone)
    calls = []

    def no_avatar(method, body, **kwargs):
        calls.append(method)
        raise WifeError("not found", status=404)

    her.client.request = no_avatar
    her._sync_health({"name": "旧角色"}, her._state())
    assert calls == []
    her._sync_health({"name": "新角色", "avatar_id": "image"}, her._state())
    await her._avatar_task
    her._sync_health({"name": "新角色", "avatar_id": "image"}, her._state())
    assert calls == ["avatar"]
    assert link.sent[-1]["name"] == "新角色" and link.sent[-1]["awake"]
    assert link.sent[-1]["character"] == ""
    assert "avatar" not in kinds(link.sent)


async def test_reconnect_pull_and_message_refresh_the_role_before_input(her):
    health = {"awake": False, "character": "a", "name": "甲"}
    her.client.health = health.copy
    her.client.close = lambda: None
    her._voiceprint = lambda action: 0
    her.start()
    try:
        link = session()
        dev = Device(b"refresh1", "phone", bytes(32), 0)
        her.connected(link, dev)
        link.on_message({"type": "hello"})
        await her._poll
        assert link.sent[-1]["awake"] is False
        health.update(awake=True, character="b", name="乙")
        link.on_message({"type": "state"})
        await her._poll
        assert link.sent[-1]["awake"] and link.sent[-1]["name"] == "乙"
        health.update(character="c", name="丙")
        link.on_message({"type": "say", "id": "a", "character": "b", "text": "旧消息"})
        link.on_message({"type": "say", "id": "b", "character": "c", "text": "新消息"})
        await settle()
        assert [b["text"] for m, b in her.client.asked if m == "input"] == ["新消息"]
        assert link.sent[-1]["character"] == "c"
        health.update(name="丁")
        again = session()
        her.connected(again, dev)
        await her._poll
        assert again.sent[0]["name"] == "丁"
    finally:
        her.stop()


async def test_avatar_cache_switch_and_real_jpeg_fallback(her):
    from PySide6.QtGui import QImage
    from mobile.window import avatar_jpeg
    from mobile.crypto import unb64
    import base64

    image = QImage(320, 200, QImage.Format.Format_RGB32)
    image.fill(0xff337799)
    jpeg = avatar_jpeg(image)
    assert jpeg.startswith(b"\xff\xd8")
    health = {"character": "a", "name": "甲", "awake": True}
    her.store = NS(settings={})
    her.store.set = her.store.settings.update
    her.client.health = health.copy
    link = session()
    her.connected(link, Device(b"avatar01", "phone", bytes(32), 0))
    link.on_message({"type": "hello"})
    her.set_avatar("a", jpeg)
    await her._poll
    local = link.sent[-1]
    assert local["type"] == "avatar" and local["id"] == link.sent[-2]["avatar_id"]
    assert QImage.fromData(unb64(local["jpeg"])).size().toTuple() == (160, 160)
    health.update(avatar_id="host")
    her.client.request = lambda *a, **kw: {"avatar_id": "host", "jpeg": base64.b64encode(jpeg).decode()}
    await her._refresh()
    await her._avatar_task
    assert link.sent[-1] == {**local, "id": "host"}
    link.on_message({"type": "hello", "avatar_id": "host"})
    assert link.sent[-1]["type"] == "state"
    link.on_message({"type": "state", "avatar_id": ""})
    assert link.sent[-1]["id"] == "host"
    health.update(avatar_id="", character="b", name="乙")
    await her._refresh()
    assert link.sent[-1]["avatar_id"] == "" and her.avatar is None
    health.update(character="a", name="甲")
    await her._refresh()
    assert link.sent[-1] == local
    her.set_avatar("a", None)
    await her._poll
    assert link.sent[-1]["avatar_id"] == ""


async def test_slow_avatar_cannot_block_chat_or_replace_a_new_role(her):
    import threading

    health = {"name": "甲", "character": "a", "avatar_id": "old"}
    started, release = asyncio.Event(), threading.Event()
    request = her.client.request

    def host(method, *args, **kwargs):
        if method != "avatar":
            return request(method, *args, **kwargs)
        if health["avatar_id"] == "old":
            her.loop.call_soon_threadsafe(started.set)
            release.wait(3)
            return {"avatar_id": "old", "jpeg": "+/8="}
        return {"avatar_id": "new", "jpeg": "AA=="}

    her.client.request, her.client.health, her.client.close = host, health.copy, lambda: None
    her.start()
    try:
        link = session()
        her.connected(link, Device(b"slowjpeg", "phone", bytes(32), 0))
        link.on_message({"type": "hello"})
        await asyncio.wait_for(started.wait(), 1)
        link.on_message({"type": "say", "character": "a", "id": "1", "text": "你好"})
        await settle()
        assert "got" in kinds(link.sent)
        health.update(name="乙", character="b", avatar_id="new")
        link.on_message({"type": "state"})
        await her._poll
        release.set()
        await her._avatar_task
        assert [m["id"] for m in link.sent if m["type"] == "avatar"] == ["new"]
        assert link.sent[-2]["avatar_id"] == "new"
    finally:
        release.set()
        her.stop()


async def test_hotspot_toggle_only_requests_desktop_change(her):
    requests = []
    her.set_pan = requests.append
    link = session()
    her.connected(link, Device(b"protect1", "phone", bytes(32), 0))
    link.on_message({"type": "bt-pan", "on": True})
    her.bt_pan_protected = False
    link.on_message({"type": "bt-pan", "on": True})
    assert requests == [True] and her._state()["bt_pan_protected"] is False


async def test_role_switch_only_sends_state_and_keeps_waiting_messages(her):
    phone, link = Device(b"device07", "phone", bytes(32), 0), session()
    her.paired(phone)
    her._sync_health({"name": "角色甲", "character": "first"}, her._state())
    her._written({"text": "还没送到的话"})
    outbox = her.phones[phone.dev].outbox
    outbox.put({"type": "her", "id": "legacy", "t": 1, "text": "没有角色标记的旧消息"})

    her.connected(link, phone)
    her._sync_health({"name": "角色甲", "character": "second"}, her._state())
    link.on_message({"type": "hello", "app": "open"})
    assert [(m["type"], m["character"]) for m in link.sent[:-2]] == [
        ("state", "first"), ("state", "second"), ("state", "second")]
    legacy, waiting = link.sent[-2:]
    assert legacy["id"] == "legacy" and legacy["her"] == ""
    assert waiting["her"] == "角色甲" and waiting["character"] == "first"


def test_sdk_call_uplink_and_playback(monkeypatch):
    packets = []
    client = Client(ADDON_ID)
    try:
        monkeypatch.setattr(client, "_ensure", lambda: NS(send=packets.append))
        client.send_uplink_audio(123, b"pcm")
        client.send_uplink_audio(123, b"")
        assert [split_binary(p) for p in packets] == [(123, b"pcm"), (123, b"")]
        monkeypatch.setattr(client, "request", lambda method, body, **_: (method, body))
        assert client.playback_finished(123, True, turn_id=5) == (
            "audio-result", {"id": 123, "played": True, "turn_id": 5})
    finally:
        client.close()


async def test_start_only_polls_health(her):
    her.client.health = lambda: {"name": "她"}
    her.client.close = lambda: None
    her.start()
    try:
        await settle()
        assert her.name == "她" and her.client.asked == []
    finally:
        her.stop()


async def test_call_caption_follows_playback_queue(her):
    link = session()
    her.connected(link, Device(b"calltest", "phone", bytes(32), 0))
    link.on_message({"type": "call", "on": True})
    try:
        assert her._subscription()["mobile_call"] == b"calltest".hex()
        assert not her._subscription()["desktop_audio"]
        her._reply({"turn_id": 8, "text": "在呀", "source": ADDON_ID, "voiced": True}, True)
        assert link.sent[-2]["voiced"]
        assert link.sent[-1]["type"] == "her" and link.sent[-1]["text"] == "在呀"
        her._audio_start({"stream_id": 7, "turn_id": 8})
        her._audio_end(7, True)
        her._speech_done(8)
        assert link.sent[-1] == {"type": "speech", "turn": 8, "on": True}
        her.call.voice._finished(7)
        her._speech_done(8)
        assert link.sent.count({"type": "speech", "turn": 8, "on": False}) == 1
    finally:
        her._end_call()


async def test_pending_message_cannot_go_to_a_different_character(her):
    phone, link = Device(b"device08", "phone", bytes(32), 0), session()
    her.connected(link, phone)
    item = {"type": "say", "id": "a1", "t": 1, "text": "留给第一位", "her": "角色甲", "character": "first"}
    her._sync_health({"name": "角色甲", "character": "second"}, her._state())
    link.on_message(item)
    await asyncio.sleep(0)
    assert her.client.asked == []
    her._sync_health({"name": "角色甲", "character": "first"}, her._state())
    link.on_message(item)
    await settle()
    assert {"type": "got", "ids": ["a1"], "her": "角色甲", "character": "first"} in link.sent


async def test_what_he_types_reaches_her_once_and_her_answer_waits_until_his_phone_has_it(her):
    phone, link = Device(b"1" * 8, "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    link.on_message({"type": "hello", "app": "open"})
    said = {"type": "say", "id": "a1", "t": 1, "text": "我到家了"}
    link.on_message(said)
    await settle()
    answer = next(m for m in link.sent if m["type"] == "her")
    assert answer["text"] == "欢迎回来" and "opus" not in answer                 # typed: she types back
    link.on_message({"type": "say", "id": "a2", "t": 2, "text": "说给我听", "voice": True})
    await settle()
    assert [m for m in link.sent if m["type"] == "her"][-1]["ms"] == 500        # unless he asked for her voice
    assert {"type": "got", "ids": ["a1"]} in link.sent
    link.on_message(said)                                                       # sent again: only confirmed
    await settle()
    assert [m for m, _ in her.client.asked].count("input") == 2
    her.ended(link, phone)                                                      # gone before it said `got`
    again = session()
    her.connected(again, phone)
    again.on_message({"type": "hello", "app": "open"})
    assert answer in again.sent
    again.on_message({"type": "got", "ids": [m["id"] for m in again.sent if m["type"] == "her"]})
    assert her.phones[phone.dev].outbox.waiting() == []


async def test_his_voice_message_is_answered_with_her_voice_but_not_if_it_is_not_his_voice(her):
    phone, link = Device(b"2" * 8, "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    recording = encode_her(np.zeros(16000, dtype=np.int16), 16000)[0]
    link.on_message({"type": "voice", "id": "v1", "t": 1, "ms": 1000, "opus": recording})
    await settle()
    heard = next(m for m in link.sent if m["type"] == "heard")
    assert heard == {"type": "heard", "id": "v1", "text": "我到家了", "ok": True}
    assert ("input", {"text": "我到家了", "msg_id": "v1", "input_type": "voice", "present": False, "voice": False, "wait": True}) \
        in her.client.asked
    answers = [m for m in link.sent if m["type"] == "her"]
    assert answers[0]["text"] == "欢迎回来" and answers[-1]["id"] == answers[0]["id"] and answers[-1]["ms"] == 500
    assert ("tts", {"text": "欢迎回来", "emotion": "happy"}) in her.client.asked
    her.client.master = False                                                   # someone else's voice
    link.on_message({"type": "voice", "id": "v2", "t": 2, "ms": 1000, "opus": recording})
    await settle()
    assert {"type": "heard", "id": "v2", "text": "我到家了", "ok": False} in link.sent
    assert {"type": "got", "ids": ["v2"]} in link.sent and [m for m, _ in her.client.asked].count("input") == 1


async def test_a_photo_is_described_to_her(her):
    phone, link = Device(b"3" * 8, "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    link.on_message({"type": "photo", "id": "p1", "t": 1, "jpeg": "AAAA", "text": "我的晚饭"})
    await settle()
    # the data-flow check, 2026-11-09 (误17): what she saw is her perception, not part of his words
    assert her.client.asked[-1][1]["text"] == "[照片]我的晚饭"
    assert her.client.asked[-1][1]["seen"] == ["他从手机发来一张照片：一碗拉面"]


async def test_while_he_is_away_what_she_says_goes_to_every_phone_with_her_voice(her):
    here, there = Device(b"4" * 8, "小米", b"k" * 32, 0), Device(b"5" * 8, "iPhone", b"k" * 32, 0)
    link = session()
    her.connected(link, here)
    her._phone(there)                                                            # paired, not connected now
    her._reply({"turn_id": 7, "text": "你在干嘛", "source": "desktop"}, True)
    assert "her" not in kinds(link.sent)                                         # he is at the computer
    her._presence(True)
    await settle()
    assert her.client.subscribed[-1] == {"topics": her._subscription()["topics"], "audio": True, "audio_owner": True,
                                         "context": REACHABLE, "desktop_audio": False, "mobile_call": ""}
    her._reply({"turn_id": 8, "text": "你去哪了呀", "source": "auto"}, True)
    her._audio_start({"stream_id": 3, "turn_id": 8, "sample_rate": 32000, "channels": 1})
    her._audio_chunk(3, (np.ones(16000, dtype=np.int16) * 100).tobytes())
    her._audio_end(3, True)
    her._speech_done(8)
    mine = [m for m in link.sent if m["type"] == "her"]
    assert [m["text"] for m in mine] == ["你去哪了呀", "你去哪了呀"] and mine[1]["ms"] == 500
    later = her.phones[there.dev].outbox.waiting()
    assert len(later) == 1 and later[0]["opus"] == mine[1]["opus"]               # for the iPhone when it comes
    link.on_message({"type": "hello", "app": "open"})
    await settle()
    assert her.client.subscribed[-1]["context"] == OUT


async def test_her_answer_as_she_writes_it_goes_to_the_phone_that_asked(her):
    phone, link = Device(b"6" * 8, "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    her._asking = her.phones[phone.dev]
    her._reply({"turn_id": 9, "text": "欢迎", "source": ADDON_ID}, False)
    assert link.sent[-1] == {"type": "reply", "turn": 9, "text": "欢迎", "final": False}


async def test_voice_preference_applies_to_spontaneous_replies_without_queueing_on_bluetooth(her):
    device, link = Device(b"voiceone", "phone", b"k" * 32, 0), session()
    her.connected(link, device)
    ble_sent = []
    her.phones[device.dev].bluetooth = NS(closed=False, message=ble_sent.append)
    link.on_message({"type": "hello", "app": "open", "voice_replies": True})
    assert her._subscription()["desktop_audio"] and not her._subscription()["audio_owner"]
    her._reply({"turn_id": 10, "text": "你回来啦", "source": "auto", "voiced": False}, True)
    await settle()
    text, voice = [m for m in link.sent if m["type"] == "her"]
    assert text["id"] == voice["id"] and "opus" not in text and voice["opus"] and voice["ms"] == 500
    assert [name for name, _ in her.client.asked] == ["tts"]
    assert not ble_sent

    link.on_message({"type": "prefs", "voice_replies": False})
    her._reply({"turn_id": 11, "text": "在这里呢", "source": "auto"}, True)
    assert link.sent[-1]["text"] == "在这里呢" and "opus" not in link.sent[-1]

    link.on_message({"type": "prefs", "voice_replies": True})
    her.call = NS(phone=her.phones[device.dev], near=True)
    her._reply({"turn_id": 12, "text": "听到了", "source": "auto", "voiced": False}, True)
    await settle()
    assert link.sent[-1]["text"] == "听到了" and "opus" not in link.sent[-1]
    assert [name for name, _ in her.client.asked] == ["tts"]


async def test_spontaneous_voice_reuses_relay_audio_and_marks_only_the_listening_phone(her):
    devices = [Device(id, "phone", b"k" * 32, 0) for id in (b"listen01", b"listen02")]
    links = [session(), session()]
    for device, link in zip(devices, links):
        her.connected(link, device)
        link.on_message({"type": "hello", "app": "open", "voice_replies": True})
    path = NS(wire=NS(device=devices[0]))
    her.relay = NS(audio_start=lambda _: path, streams={12: path}, audio_chunk=lambda *_: None,
                   audio_end=lambda sid, _: her.relay.streams.pop(sid))
    her._reply({"turn_id": 10, "text": "听我说", "voiced": True}, True)
    her._audio_start({"stream_id": 12, "turn_id": 10, "kind": "relay"})
    her._missing_voice(10, None)
    her._audio_chunk(12, np.full(16000, 100, dtype=np.int16).tobytes())
    her._audio_end(12, True)
    her._missing_voice(10, None)
    her._speech_done(10)
    await asyncio.sleep(0)
    assert not her.client.asked
    first, second = [link.sent[-1] for link in links]
    assert first["opus"] == second["opus"] and first["ms"] == 500
    assert first["relay_stream"] == 12 and "relay_stream" not in second


@pytest.mark.parametrize("kind", ["say", "voice", "sleep"])
async def test_bedtime_goes_to_one_phone_as_stereo_then_drains(her, kind):
    device = Device(b"s" * 8, "iPhone", b"k" * 32, 0)
    other = Device(b"o" * 8, "另一台", b"k" * 32, 0)
    link, elsewhere = session(), session()
    packets = []
    started, answered, played, stopped = (asyncio.Event() for _ in range(4))

    def message(item):
        link.sent.append(item)
        if item["type"] == "sleep":
            (started if item["on"] else stopped).set()
        if item["type"] == "got":
            answered.set()

    def audio(packet):
        packets.append(packet)
        if len(packets) >= 5:
            played.set()

    link.message, link.audio = message, audio
    her.sleep_supported = True
    her.connected(link, device)
    her.connected(elsewhere, other)
    link.on_message({"type": "hello", "app": "open", "sleep": True})
    her.client.heard = "哄我睡"
    item = {"type": kind, "id": "user", "t": 1}
    if kind == "say":
        item["text"] = "哄我睡"
    elif kind == "voice":
        item["opus"] = encode_her(np.zeros(16000, dtype=np.int16), 16000)[0]
    else:
        item["on"] = True
    link.on_message(item)
    await asyncio.wait_for(started.wait(), 5)
    assert {"type": "sleep", "on": True} in link.sent
    assert "sleep" not in kinds(elsewhere.sent)
    assert her._subscription()["audio_owner"]
    if kind != "sleep":
        await asyncio.wait_for(answered.wait(), 5)
        assert any(method == "input" and body["voice"] and body["present"]
                   for method, body in her.client.asked)
        assert not any(method == "tts" for method, _ in her.client.asked)
    her._audio_start({"stream_id": 31, "session": device.dev.hex(), "kind": "sleep",
                      "sample_rate": 48000, "channels": 2, "share": .14})
    bed = np.zeros((960, 2), dtype="<i2")
    bed[:, 0] = 1000 * np.sin(np.arange(960) * np.pi / 40)
    for _ in range(10):
        her._audio_chunk(31, bed.tobytes())
    await asyncio.wait_for(played.wait(), 5)
    decoder = av.CodecContext.create("libopus", "r")
    decoder.sample_rate, decoder.layout = 48000, "stereo"
    pcm = np.concatenate([frame.to_ndarray().T if frame.format.is_planar else frame.to_ndarray().reshape(-1, 2)
                          for packet in packets for frame in decoder.decode(av.Packet(packet))])
    left, right = np.max(np.abs(pcm.astype(float)), axis=0)
    assert left > 0 and left > 5 * right
    link.on_message({"type": "sleep", "on": False})
    her._audio_end(31, True)
    await asyncio.wait_for(stopped.wait(), 5)
    assert link.sent[-1] == {"type": "sleep", "on": False}
    assert her.bed is None


async def test_away_a_message_she_wrote_for_his_phone_goes_to_every_phone_as_written(her):
    # WifeBody message_phone (the user, 2026-11-08: a message reads differently from what she says aloud)
    here, there = Device(b"4" * 8, "小米", b"k" * 32, 0), Device(b"5" * 8, "iPhone", b"k" * 32, 0)
    link = session()
    her.connected(link, here)
    her._phone(there)
    her._written({"text": "刷到个西湖的视频，你回来一起看嘛", "title": "西湖一日游",
                  "url": "https://www.bilibili.com/video/BV1xx411c7mD"})
    [mine] = [m for m in link.sent if m["type"] == "her"]
    assert mine["text"] == "刷到个西湖的视频，你回来一起看嘛" and mine["link"].endswith("BV1xx411c7mD")
    assert "opus" not in mine and len(her.phones[there.dev].outbox.waiting()) == 1


async def test_after_a_restart_what_she_writes_waits_for_a_phone_not_yet_connected(tmp_path):
    """代码检查-1117: her phones were known only once one dialled; restarted while his phone was away, what she wrote
    for it went nowhere."""
    phone = Device(b"6" * 8, "小米", b"k" * 32, 0)
    her = Her(tmp_path / "chat", [phone])
    her.client, her.awake = Wife(), True
    her._written({"text": "你到家了没呀"})
    assert [m["text"] for m in her.phones[phone.dev].outbox.waiting()] == ["你到家了没呀"]


async def test_mobile_sensory_uplinks_forward_camera_touch_and_biometrics(her):
    phone, link = Device(b"sense001", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)

    raw_jpeg = b"\xff\xd8\xff\xe0fake-jpeg-bytes\xff\xd9"
    from mobile.crypto import b64
    link.on_message({
        "type": "camera_frame",
        "ts": 1733580000123,
        "trigger": "speech",
        "facing": "front",
        "jpeg": b64(raw_jpeg),
    })
    link.on_message({
        "type": "touch",
        "gesture": "pet",
        "intensity": 0.7,
        "duration_ms": 500,
    })
    link.on_message({
        "type": "biometrics",
        "source": "airpods_healthkit",
        "bpm": 78.5,
        "baseline_bpm": 70.0,
        "delta_bpm": 8.5,
        "trend": "rising",
        "quality": "good",
        "ts_ms": 1733580001234,
    })
    await settle()

    assert ("mobile.camera", {
        "session": phone.dev.hex(),
        "ts": 1733580000.123,
        "timestamp": 1733580000.123,
        "trigger": "speech",
        "facing": "front",
    }) in her.client.asked
    assert ("mobile.camera", raw_jpeg) in her.client.uploads
    assert ("mobile.touch", {
        "session": phone.dev.hex(),
        "gesture": "pet",
        "intensity": 0.7,
        "duration_ms": 500,
    }) in her.client.asked
    assert ("mobile.biometrics", {
        "session": phone.dev.hex(),
        "source": "airpods_healthkit",
        "bpm": 78.5,
        "baseline_bpm": 70.0,
        "delta_bpm": 8.5,
        "trend": "rising",
        "quality": "good",
        "ts_ms": 1733580001234,
        "timestamp": 1733580001.234,
    }) in her.client.asked


async def test_mobile_health_and_life_state_forward_non_empty_sections(her):
    phone, link = Device(b"life0001", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)

    link.on_message({
        "type": "health",
        "ts": 1733600000.5,
        "sleep": {"night_key": "2026-12-08", "in_bed_min": 420},
        "activity": {"steps": 5200, "distance_m": 3800},
        "workout": {},
    })
    link.on_message({"type": "health", "ts": 1733600001.0})
    link.on_message({
        "type": "life_state",
        "ts": 1733600002.25,
        "motion": {"activity": "walking", "confidence": "high", "since_ts": 1733599950.0},
        "head": {"gesture": "nod"},
        "device": {"battery_pct": 14, "low_battery": True, "charging": False, "locked": False},
    })
    link.on_message({"type": "life_state", "ts": 1733600003.0, "device": {}})
    await settle()

    assert her.client.asked == [
        ("mobile.health", {
            "session": phone.dev.hex(),
            "ts": 1733600000.5,
            "sleep": {"night_key": "2026-12-08", "in_bed_min": 420},
            "activity": {"steps": 5200, "distance_m": 3800},
        }),
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "ts": 1733600002.25,
            "motion": {"activity": "walking", "confidence": "high", "since_ts": 1733599950.0},
            "head": {"gesture": "nod"},
            "device": {"battery_pct": 14, "low_battery": True, "charging": False, "locked": False},
        }),
    ]


async def test_sync_health_forwards_sensory_gates_to_phone_state(her):
    phone, link = Device(b"gates001", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    assert link.sent[-1]["gates"] == Her._DEFAULT_DENY_GATES

    gates = {
        "camera": False,
        "heart_rate": True,
        "health_sleep": True,
        "motion_activity": False,
        "device_state": True,
        "haptics": True,
    }
    her._sync_health({"name": "她", "sensory_gates": gates}, her._state())
    assert link.sent[-1]["type"] == "state"
    assert link.sent[-1]["gates"] == gates

    count = len(link.sent)
    her._sync_health({"name": "她", "sensory_gates": gates}, her._state())
    assert len(link.sent) == count

    updated = {**gates, "health_sleep": False, "motion_activity": True}
    her._sync_health({"name": "她", "sensory_gates": updated}, her._state())
    assert link.sent[-1]["gates"] == updated
    her._sync_health({"name": "她"}, her._state())
    assert link.sent[-1]["gates"] == Her._DEFAULT_DENY_GATES
    her._sync_health({"name": "她", "awake": False, "sensory_gates": gates}, her._state())
    assert not link.sent[-1]["awake"] and link.sent[-1]["gates"] == Her._DEFAULT_DENY_GATES


async def test_mobile_haptic_downlink_forwards_to_targeted_or_all_connected_phones(her):
    first, second = Device(b"haptic01", "iPhone", b"k" * 32, 0), Device(b"haptic02", "另一台", b"k" * 32, 0)
    link1, link2 = session(), session()
    her.connected(link1, first)
    her.connected(link2, second)

    assert "mobile.haptic" in her._subscription()["topics"]

    her._haptic({
        "pattern": "heartbeat",
        "intensity": 0.65,
        "sharpness": 0.2,
        "bpm": 84,
        "duration_ms": 2400,
        "turn_id": 42,
    })
    expected = {
        "type": "haptic",
        "pattern": "heartbeat",
        "intensity": 0.65,
        "sharpness": 0.2,
        "bpm": 84,
        "duration_ms": 2400,
        "turn_id": 42,
    }
    assert link1.sent[-1] == expected and link2.sent[-1] == expected

    her._haptic({"pattern": "caress", "intensity": 0.5, "duration_ms": 1800, "session": first.dev.hex()})
    assert link1.sent[-1] == {"type": "haptic", "pattern": "caress", "intensity": 0.5, "duration_ms": 1800}
    assert link2.sent[-1] == expected

    her._haptic({"pattern": ""})
    assert link1.sent[-1]["pattern"] == "caress"


async def test_mobile_life_state_forwards_moving_away_and_micro_presence(her):
    phone, link = Device(b"life0002", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)

    link.on_message({
        "type": "life_state",
        "ts": 1733601000.0,
        "motion": {"moving_away": True, "distance_m": 2.4},
        "device": {"earbud_connected": True, "late_night_wake": True},
    })
    link.on_message({
        "type": "life_state",
        "ts": 1733601005.0,
        "moving_away": {"distance_m": 3.1},
        "earbud_connected": True,
    })
    await settle()

    assert her.client.asked == [
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "ts": 1733601000.0,
            "motion": {"moving_away": True, "distance_m": 2.4},
            "device": {"earbud_connected": True, "late_night_wake": True},
        }),
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "ts": 1733601005.0,
            "moving_away": {"distance_m": 3.1},
            "earbud_connected": True,
        }),
    ]


async def test_ble_returned_room_threshold_cooldown_and_usb_exclusion(her, monkeypatch):
    device = Device(b"ble00001", "iPhone", b"k" * 32, 0)
    now = [10000.0]
    monkeypatch.setattr(her, "_now", lambda: now[0])

    def fake_ble():
        sent = []
        return NS(device=device, closed=False, session=True, sent=sent, message=sent.append)

    def fake_usb():
        sent = []
        return NS(device=device, closed=False, session=True, sent=sent, message=sent.append)

    # 1. Initial connect -> disconnect -> reconnect after 899s (< 15m): must NOT trigger
    wire1 = fake_ble()
    her._bluetooth(wire1, True)
    her._message(her.phones[device.dev], {"type": "hello", "device_state": True}, bluetooth=True)
    her.gates = {"device_state": True}
    now[0] += 10.0
    her._bluetooth(wire1, False)
    now[0] += 899.0
    wire2 = fake_ble()
    her._bluetooth(wire2, True)
    await settle()
    assert her.client.asked == []

    # 2. Disconnect -> reconnect after 1200s (20m >= 15m): MUST trigger away_minutes=20
    her._bluetooth(wire2, False)
    now[0] += 1200.0
    wire3 = fake_ble()
    her._bluetooth(wire3, True)
    await settle()
    assert her.client.asked == [
        ("mobile.life_state", {
            "session": device.dev.hex(),
            "ts": now[0],
            "ble_returned_room": {"away_minutes": 20},
        }),
    ]

    # 3. USB stays connected during a 1800s BLE gap: must NOT false-trigger
    her.client.asked.clear()
    usb = fake_usb()
    her._usb(usb, True)
    her._bluetooth(wire3, False)
    now[0] += 1800.0
    wire4 = fake_ble()
    her._bluetooth(wire4, True)
    await settle()
    assert her.client.asked == []

    # 4. USB unplugged, BLE disconnects >= 15m, reconnects after cooldown -> triggers again
    her._usb(usb, False)
    her._bluetooth(wire4, False)
    now[0] += 960.0
    wire5 = fake_ble()
    her._bluetooth(wire5, True)
    await settle()
    assert her.client.asked == [
        ("mobile.life_state", {
            "session": device.dev.hex(),
            "ts": now[0],
            "ble_returned_room": {"away_minutes": 16},
        }),
    ]


async def test_ble_return_requires_device_state_on_both_sides(her):
    device = Device(b"ble00002", "iPhone", b"k" * 32, 0)
    phone = her._phone(device)
    for local, remote in [(True, False), (False, True)]:
        phone.device_state = local
        her.gates = {"device_state": remote}
        phone.ble_disconnected_at = her._now() - 1200
        her._bluetooth(NS(device=device, closed=False, message=lambda _: True), True)
        assert phone.ble_return_reported_at == 0


async def test_life_state_forwards_micro_motions_device_cues_stairs_and_tolerates_malformed(her):
    phone, link = Device(b"life0003", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)

    # Full valid micro-motion, device cues, and barometer stairs
    link.on_message({
        "type": "life_state",
        "ts": 1733602000.0,
        "head": {"micro_motion": "chair_lean_back"},
        "device": {
            "dark_room_screen": True,
            "single_earbud_off": True,
            "phone_above_face": True,
            "charger_event": "plugged_bedtime",
        },
        "motion": {"stairs_climbed_floors": 4},
    })
    # Top-level event variants
    link.on_message({
        "type": "life_state",
        "ts": 1733602010.0,
        "micro_motion": "rhythmic_bob",
        "single_earbud_off": True,
        "charger_event": "unplugged_morning",
        "stairs_climbed_floors": 3,
    })
    # Mixed valid + malformed fields: invalid fields stripped, valid ones still forwarded
    link.on_message({
        "type": "life_state",
        "ts": "not-a-timestamp",
        "head": {"micro_motion": "bed_tossing"},
        "device": {
            "dark_room_screen": "yes",
            "single_earbud_off": 1,
            "phone_above_face": True,
            "charger_event": "",
        },
        "motion": {"stairs_climbed_floors": "bad"},
    })
    # Entirely malformed payload: safely ignored without error
    link.on_message({
        "type": "life_state",
        "head": {"micro_motion": 123},
        "device": {"dark_room_screen": "nope", "charger_event": None},
        "motion": {"stairs_climbed_floors": True},
    })
    await settle()

    assert her.client.asked == [
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "ts": 1733602000.0,
            "head": {"micro_motion": "chair_lean_back"},
            "device": {
                "dark_room_screen": True,
                "single_earbud_off": True,
                "phone_above_face": True,
                "charger_event": "plugged_bedtime",
            },
            "motion": {"stairs_climbed_floors": 4},
        }),
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "ts": 1733602010.0,
            "single_earbud_off": True,
            "micro_motion": "rhythmic_bob",
            "charger_event": "unplugged_morning",
            "stairs_climbed_floors": 3,
        }),
        ("mobile.life_state", {
            "session": phone.dev.hex(),
            "head": {"micro_motion": "bed_tossing"},
            "device": {"phone_above_face": True},
        }),
    ]


async def test_state_always_sends_default_deny_gates_when_asleep_or_gates_none(her):
    # 1. awake=True but gates=None -> fail-closed default deny gates
    her.awake = True
    her.gates = None
    state = her._state()
    assert state["gates"] == Her._DEFAULT_DENY_GATES
    assert state["gates"] is not Her._DEFAULT_DENY_GATES

    # 2. awake=False with gates previously populated -> still fail-closed default deny gates
    her.gates = {k: True for k in Her._DEFAULT_DENY_GATES}
    her.awake = False
    asleep_state = her._state()
    assert asleep_state["awake"] is False
    assert asleep_state["gates"] == Her._DEFAULT_DENY_GATES

    # 3. awake=False and gates=None (disconnect path) -> still includes default deny gates
    her.gates = None
    dropped_state = her._state()
    assert dropped_state["gates"] == Her._DEFAULT_DENY_GATES


async def test_audio_end_cancel_does_not_leak_stream_turns(her):
    cancelled = []
    ended = []
    fake_voice = NS(end=ended.append, cancel=cancelled.append)

    her._streams[101] = {"turn": 501, "live": fake_voice}
    her._audio_end(101, False)
    await settle()

    assert cancelled == [101]
    assert ended == []
    assert 101 not in her._stream_turns
    assert (101, False, {"turn_id": 501}) in her.client.finished

    # Contrast: whole=True records stream_turns until _played pops it
    her._streams[102] = {"turn": 502, "live": fake_voice}
    her._audio_end(102, True)
    assert ended == [102]
    assert her._stream_turns.get(102) == 502
    her._played(102)
    await settle()
    assert 102 not in her._stream_turns
    assert (102, True, {"turn_id": 502}) in her.client.finished


def test_session_pong_updates_rtt_and_ignores_invalid_timestamps(monkeypatch):
    from mobile.session import PONG, Session

    fixed_ms = 1_700_000_000_000
    monkeypatch.setattr("mobile.session.time.time", lambda: fixed_ms / 1000.0)
    k1, k2 = b"\x11" * 32, b"\x22" * 32
    seen = []
    client = Session(lambda data, addr: server.received(data, ("127.0.0.1", 1)), b"sid1", k1, k2, ("127.0.0.1", 2))
    server = Session(lambda data, addr: client.received(data, ("127.0.0.1", 2)), b"sid1", k2, k1, ("127.0.0.1", 1))
    client.on_rtt = seen.append

    # 真实 PING -> PONG 往返
    client.ping()
    assert client.rtt_ms == 0 and seen == [0]

    # 合法 42ms PONG 更新 rtt_ms 并回调 on_rtt
    server._packet(PONG, (fixed_ms - 42).to_bytes(8, "big"))
    assert client.rtt_ms == 42 and seen == [0, 42]

    # 未来时间戳、超过 60s 的旧时间戳及短包均被忽略
    server._packet(PONG, (fixed_ms + 500).to_bytes(8, "big"))
    server._packet(PONG, (fixed_ms - 60001).to_bytes(8, "big"))
    server._packet(PONG, b"\x01\x02")
    assert client.rtt_ms == 42 and seen == [0, 42]


async def test_regular_message_skips_mobile_sleep_rpc(her):
    phone, link = Device(b"nosleep1", "iPhone", b"k" * 32, 0), session()
    her.sleep_supported = True
    her.connected(link, phone)
    link.on_message({"type": "hello", "app": "open", "sleep": True})
    link.on_message({"type": "say", "id": "r1", "t": 1, "text": "今天吃什么"})
    await settle()
    assert not any(method == "mobile.sleep" for method, _ in her.client.asked)
    assert any(method == "input" and body["text"] == "今天吃什么" for method, body in her.client.asked)

    link.on_message({"type": "say", "id": "r2", "t": 2, "text": "哄我睡"})
    await settle()
    try:
        assert ("mobile.sleep", {"session": phone.dev.hex(), "text": "哄我睡"}) in her.client.asked
    finally:
        her._drop_bed(stop_source=False)


async def test_voice_synthesis_runs_in_background_without_blocking_next_message(her):
    import threading

    phone, link = Device(b"fasttts1", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    tts_started = asyncio.Event()
    tts_release = threading.Event()
    second_got = asyncio.Event()
    original_request = her.client.request

    def slow_tts(method, body=None, **kwargs):
        if method == "tts":
            her.loop.call_soon_threadsafe(tts_started.set)
            tts_release.wait(5)
        return original_request(method, body, **kwargs)

    def capture(msg):
        link.sent.append(msg)
        if msg.get("type") == "got" and "q2" in (msg.get("ids") or []):
            second_got.set()

    her.client.request = slow_tts
    link.message = capture

    link.on_message({"type": "say", "id": "q1", "t": 1, "text": "第一句", "voice": True})
    link.on_message({"type": "say", "id": "q2", "t": 2, "text": "第二句"})
    try:
        await asyncio.wait_for(tts_started.wait(), 3)
        await asyncio.wait_for(second_got.wait(), 3)
        # 第二条消息在第一条 TTS 尚未完成时已经拿到回复并确认
        assert [b["text"] for m, b in her.client.asked if m == "input"] == ["第一句", "第二句"]
        assert not tts_release.is_set()
        assert len(her._voice_tasks) == 1
    finally:
        tts_release.set()

    await asyncio.gather(*list(her._voice_tasks))
    assert not her._voice_tasks
    voiced = [m for m in link.sent if m["type"] == "her" and "opus" in m]
    assert len(voiced) == 1 and voiced[0]["ms"] == 500


async def test_multi_segment_turn_audio_merges_until_speech_done_and_cancels_missing_voice(her):
    phone, link = Device(b"multi001", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    link.on_message({"type": "hello", "app": "open", "voice_replies": True})

    her._reply({"turn_id": 42, "text": "第一句，第二句，第三句", "source": "auto", "voiced": True}, True)
    entry = her._turns[42]
    missing_handle = entry.missing_handle
    assert missing_handle is not None and not missing_handle.cancelled()

    for sid, samples in ((101, 12800), (102, 19200), (103, 16000)):  # 0.4s + 0.6s + 0.5s @ 32kHz = 1.5s
        her._audio_start({"stream_id": sid, "turn_id": 42, "sample_rate": 32000, "channels": 1})
        her._audio_chunk(sid, np.full(samples, 200, dtype=np.int16).tobytes())
        her._audio_end(sid, True)
        if sid == 101:
            assert missing_handle.cancelled()
            her._missing_voice(42, "happy")
            await asyncio.sleep(0)
            assert not her.client.asked
        assert [m for m in link.sent if m["type"] == "her" and "opus" in m] == []

    her._speech_done(42)
    await asyncio.sleep(0)
    voiced = [m for m in link.sent if m["type"] == "her" and "opus" in m]
    assert len(voiced) == 1
    assert voiced[0]["rev"] == 2 and voiced[0]["ms"] == 1500
    assert 42 not in her._turns
    assert not any(method == "tts" for method, _ in her.client.asked)


async def test_turn_voice_tail_timer_flushes_without_speech_done_and_keeps_early_segment(her, monkeypatch):
    monkeypatch.setattr("mobile.her.TURN_VOICE_TAIL_SECONDS", 0.05)
    phone, link = Device(b"tail0001", "iPhone", b"k" * 32, 0), session()
    her.connected(link, phone)
    link.on_message({"type": "hello", "app": "open", "voice_replies": True})

    # 1. 不发 reply.audio_done 时，尾定时器自动合并多段后封包，且第二段开始会重置尾定时器不提前截断
    her._reply({"turn_id": 51, "text": "自动封包", "source": "auto", "voiced": True}, True)
    her._audio_start({"stream_id": 201, "turn_id": 51, "sample_rate": 32000, "channels": 1})
    her._audio_chunk(201, np.full(9600, 150, dtype=np.int16).tobytes())   # 0.3s
    her._audio_end(201, True)
    her._audio_start({"stream_id": 202, "turn_id": 51, "sample_rate": 32000, "channels": 1})
    await asyncio.sleep(0.08)                                              # 超过 0.05s，但 202 仍在录制中
    assert [m for m in link.sent if m["type"] == "her" and "opus" in m] == []
    her._audio_chunk(202, np.full(16000, 150, dtype=np.int16).tobytes())  # 0.5s
    her._audio_end(202, True)
    await asyncio.sleep(0.1)
    voiced = [m for m in link.sent if m["type"] == "her" and "opus" in m]
    assert len(voiced) == 1 and voiced[0]["ms"] == 800
    assert 51 not in her._turns

    # 2. 首段音频早于 reply.final 到达，后续段与 reply.audio_done 在 reply.final 之后到达，仍完整合拢
    her._audio_start({"stream_id": 301, "turn_id": 52, "sample_rate": 32000, "channels": 1})
    her._audio_chunk(301, np.full(16000, 120, dtype=np.int16).tobytes())  # 0.5s
    her._audio_end(301, True)
    her._reply({"turn_id": 52, "text": "早到分句不丢", "source": "auto", "voiced": True}, True)
    her._audio_start({"stream_id": 302, "turn_id": 52, "sample_rate": 32000, "channels": 1})
    her._audio_chunk(302, np.full(16000, 120, dtype=np.int16).tobytes())  # 0.5s
    her._audio_end(302, True)
    her._speech_done(52)
    voiced = [m for m in link.sent if m["type"] == "her" and "opus" in m]
    assert len(voiced) == 2 and voiced[-1]["text"] == "早到分句不丢" and voiced[-1]["ms"] == 1000
    assert 52 not in her._turns
    assert not any(method == "tts" for method, _ in her.client.asked)

