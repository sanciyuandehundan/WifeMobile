"""Wave 15E (P0-11): 手机发图看图描述非空拼接与空串无悬空冒号降级兜底单测（零修改既有 test_her.py）。"""
from __future__ import annotations

import asyncio
from types import SimpleNamespace as NS

import pytest
from wife_addon import WifeError

from mobile.her import Her
from mobile.store import Device


class FakeWifeVlm:
    def __init__(self, see_response=None, *, raise_error: bool = False) -> None:
        self.asked: list[tuple[str, dict | None]] = []
        self.uploads: list[tuple[str, bytes]] = []
        self.see_response = {"text": "一碗拉面"} if see_response is None else see_response
        self.raise_error = raise_error

    def request(self, method, body=None, *, upload=None, timeout=None):
        self.asked.append((method, body))
        if upload is not None:
            self.uploads.append((method, upload))
        if method == "see":
            if self.raise_error:
                raise WifeError("vision unavailable", status=503)
            return self.see_response
        if method == "input":
            return {"accepted": True, "reply": "看到啦，很好看~", "emotion": "happy"}
        if method in ("mobile.camera", "mobile.touch", "mobile.biometrics", "mobile.health", "mobile.life_state"):
            return {"ok": True}
        raise AssertionError(f"unexpected method: {method}")

    def subscribe(self, **options):
        pass

    def playback_finished(self, stream_id, played):
        pass


def make_session():
    sent = []
    return NS(closed=False, sent=sent, message=sent.append, ping_every=5, audio=lambda frame: None)


async def wait_settle():
    for _ in range(25):
        await asyncio.sleep(0.01)


def format_photo_seen_sync(text: str | None) -> str:
    """与 Her._answer 内图片描述非空判断完全一致的同步契约断言辅助。"""
    desc = (text or "").strip()
    return f"他从手机发来一张照片：{desc}" if desc else "他从手机发来一张照片"


def test_sync_photo_description_non_empty_and_empty_no_dangling_colon():
    assert format_photo_seen_sync("穿黑丝的二次元少女插画") == "他从手机发来一张照片：穿黑丝的二次元少女插画"
    assert format_photo_seen_sync("  夜宵烤串  \n") == "他从手机发来一张照片：夜宵烤串"
    for empty_val in ("", "   ", "\n\t  ", None):
        line = format_photo_seen_sync(empty_val)
        assert line == "他从手机发来一张照片"
        assert not line.endswith("：") and not line.endswith(":")


async def test_photo_with_non_empty_vlm_description_formats_clean_seen(tmp_path):
    her = Her(tmp_path / "binding.json", tmp_path / "chat")
    her.client = FakeWifeVlm({"text": "  二次元泳装角色立绘  \n"})
    her.awake = True

    phone = Device(b"w15epho1", "iPhone", b"k" * 32, 0)
    link = make_session()
    her.connected(link, phone)
    link.on_message({"type": "photo", "id": "p_non_empty", "t": 1, "jpeg": "AAAA", "text": "好看吗"})
    await wait_settle()

    input_calls = [body for method, body in her.client.asked if method == "input"]
    assert len(input_calls) == 1
    assert input_calls[0]["text"] == "[照片]好看吗"
    assert input_calls[0]["seen"] == ["他从手机发来一张照片：二次元泳装角色立绘"]
    assert not input_calls[0]["seen"][0].endswith("：")


@pytest.mark.parametrize("see_payload", [{"text": ""}, {"text": "   \n\t "}, {"text": None}, {}])
async def test_photo_with_empty_or_sanitized_vlm_return_has_zero_dangling_colon(tmp_path, see_payload):
    her = Her(tmp_path / "binding.json", tmp_path / "chat")
    her.client = FakeWifeVlm(see_payload)
    her.awake = True

    phone = Device(b"w15epho2", "iPhone", b"k" * 32, 0)
    link = make_session()
    her.connected(link, phone)
    link.on_message({"type": "photo", "id": "p_empty", "t": 2, "jpeg": "AAAA", "text": "给你看个图"})
    await wait_settle()

    input_calls = [body for method, body in her.client.asked if method == "input"]
    assert len(input_calls) == 1
    assert input_calls[0]["text"] == "[照片]给你看个图"
    assert input_calls[0]["seen"] == ["他从手机发来一张照片"]
    seen_line = input_calls[0]["seen"][0]
    assert "：" not in seen_line and ":" not in seen_line
    assert not seen_line.endswith("：") and not seen_line.endswith(":")


async def test_photo_when_see_raises_wife_error_preserves_unavailable_fallback_without_dangling_colon(tmp_path):
    her = Her(tmp_path / "binding.json", tmp_path / "chat")
    her.client = FakeWifeVlm(raise_error=True)
    her.awake = True

    phone = Device(b"w15epho3", "iPhone", b"k" * 32, 0)
    link = make_session()
    her.connected(link, phone)
    link.on_message({"type": "photo", "id": "p_err", "t": 3, "jpeg": "AAAA", "text": ""})
    await wait_settle()

    input_calls = [body for method, body in her.client.asked if method == "input"]
    assert len(input_calls) == 1
    assert input_calls[0]["text"] == "[照片]"
    assert input_calls[0]["seen"] == ["他从手机发来一张照片，她现在看不了图片"]
    assert not input_calls[0]["seen"][0].endswith("：")
