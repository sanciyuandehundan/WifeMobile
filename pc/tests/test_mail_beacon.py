import imaplib
import json
import ssl
from email import policy
from email.parser import BytesParser
from types import SimpleNamespace
from unittest.mock import MagicMock

import pytest
from cryptography.exceptions import InvalidTag

from mobile import bt_pan, mail_beacon as mail
from mobile.crypto import b64
from mobile.her import Her
from mobile.link import Link
from mobile.store import Device, Store

DEV = Device(bytes(range(8)), "测试", bytes(range(32)), 0)
HERE = dict(name="家", find="mail", lan=["192.168.1.2:18766"], away=["[2001:db8::1]:18766"], t=123)
CONFIG = dict(host="imap.invalid", port=993, user="test@example.invalid", password="dummy-only")


def test_device_and_channel_binding():
    key, dev = DEV.key, DEV.dev
    text = mail.encode_mail_beacon(key, dev, dict(HERE, type="here", nodes=["test"]))
    uri = mail.encode_here_uri(key, dev, HERE)
    assert mail.decode_mail_beacon(key, dev, text + "\r\n") == HERE
    assert mail.decode_here_uri(key, dev, uri) == HERE
    assert text.startswith(f"WME1:{b64(dev)}:") and uri.startswith(f"wife://here?v=1&d={b64(dev)}&p=")
    assert "家" not in text and "192.168" not in text and b64(key) not in uri
    with pytest.raises(InvalidTag):
        mail.decode_here_uri(key, dev, uri.split("&p=")[0] + "&p=" + text.split(":")[-1])
    with pytest.raises(ValueError):
        mail.decode_here_uri(key, bytes(8), uri)
    with pytest.raises(InvalidTag):
        mail.decode_mail_beacon(bytes(32), dev, text)
    with pytest.raises(ValueError):
        mail.decode_here_uri(key, dev, uri + "!")


@pytest.mark.parametrize("rows,folder", [
    ([b'(\\Drafts \\HasNoChildren) "/" "My Drafts"'], "My Drafts"),
    ([b'() "/" "[Gmail]/Drafts"'], "[Gmail]/Drafts"),
    ([b'() "/" Drafts'], "Drafts"),
    ([(b'(\\Drafts) "/" {9}', b'My Drafts')], "My Drafts"),
    ([b'(\\Noselect \\Drafts) "/" Drafts'], "INBOX"),
])
def test_verified_tls_append_then_targeted_cleanup(monkeypatch, rows, folder):
    factory = MagicMock()
    monkeypatch.setattr(imaplib, "IMAP4_SSL", factory)
    box = factory.return_value.__enter__.return_value
    box.capabilities = (b"UIDPLUS",)
    box.login.return_value = box.select.return_value = box.append.return_value = ("OK", [])
    box.list.return_value = ("OK", rows)
    subject = "[WifeLink] " + b64(DEV.dev)
    old = ("Subject: " + subject + "\r\n\r\n" + mail.encode_mail_beacon(DEV.key, DEV.dev, HERE)).encode()

    def uid(command, *args):
        if command == "SEARCH":
            assert args[-1] == f'"{subject}"'
            return "OK", [b"3 7"]
        if command == "FETCH":
            assert box.append.called
            return "OK", [(b"message", old if args[0] == b"7" else old + b"!")]
        assert args[0] == b"7"
        return "OK", []

    box.uid.side_effect = uid
    assert mail.MailBeaconClient(**CONFIG).publish([DEV], HERE) == folder
    context = factory.call_args.kwargs["ssl_context"]
    assert context.check_hostname and context.verify_mode == ssl.CERT_REQUIRED
    box.select.assert_called_with(f'"{folder}"')
    mailbox, flags, _, raw = box.append.call_args.args
    assert mailbox == f'"{folder}"' and "\\Draft" in flags
    msg = BytesParser(policy=policy.default).parsebytes(raw)
    assert msg["Subject"] == subject and not msg["To"]
    assert mail.decode_mail_beacon(DEV.key, DEV.dev, msg.get_content()) == HERE
    assert [c.args[0] for c in box.uid.call_args_list] == ["SEARCH", "FETCH", "FETCH", "STORE", "EXPUNGE"]
    box.expunge.assert_not_called()
    box.append.return_value = "NO", []
    box.uid.reset_mock()
    with pytest.raises(imaplib.IMAP4.error):
        mail.MailBeaconClient(**CONFIG).publish([DEV], HERE)
    assert box.uid.call_count == 1


async def test_mail_schedule_dpapi_and_session(tmp_path, monkeypatch):
    store = Store(tmp_path)
    store.add(DEV.dev, DEV.name, DEV.key)
    store.set(find="mail")
    notes = []
    link = Link(store, on_mail=notes.append)
    here = HERE.copy()
    monkeypatch.setattr(link, "here", lambda **kwargs: here.copy())
    publish = MagicMock(return_value="INBOX")
    monkeypatch.setattr(mail.MailBeaconClient, "publish", publish)
    assert await link.publish_mail(CONFIG)
    assert "INBOX" in notes[-1]
    assert Store(tmp_path).mail_config == CONFIG
    saved = (tmp_path / "settings.json").read_text(encoding="utf-8")
    assert all(value not in saved for value in (CONFIG["password"], CONFIG["user"], CONFIG["host"]))
    restarted = Link(Store(tmp_path))
    monkeypatch.setattr(restarted, "here", lambda **kwargs: here.copy())
    assert not await restarted.publish_mail()
    here["lan"] = []
    assert not await link.publish_mail()
    assert publish.call_count == 1
    here["away"] = ["[2001:db8::2]:18766"]
    assert await link.publish_mail()
    link._mail_due -= 6 * 3600
    assert await link.publish_mail()
    assert publish.call_count == 3
    her = Her(tmp_path / "chat", [DEV])
    her.store = store
    phone = her.phones[DEV.dev]
    sent = []
    phone.session = SimpleNamespace(closed=False, message=sent.append)
    monkeypatch.setattr(her, "_listen", lambda: None)
    her._message(phone, {"type": "hello"})
    assert not her.sync_mail() and all(m["type"] != "mail_cfg" for m in sent)
    her._message(phone, {"type": "hello", "need_mail": True})
    assert {"type": "mail_cfg", **CONFIG, "force": False} in sent
    assert her.sync_mail() == 1 and sent[-1]["force"]
    store.set(find="ipv6")
    assert not await link.publish_mail() and not her.sync_mail()


def test_usb_pan_status_checks_actual_routes_and_metric():
    script = bt_pan._APPLY_TEMPLATE.format(mode="Enabled")
    for value in (bt_pan._QUERY_SCRIPT, script):
        assert "Apple Mobile Device Ethernet" in value and "Bluetooth PAN" in value
        assert "0.0.0.0/0" in value and "::/0" in value
    assert script.count("-InterfaceMetric 9999") == script.count("-RouterDiscovery Disabled") == 2
    row = dict(index=1, family="IPv6", ignore="Enabled", metric=9999, defaults=0, router_discovery="Disabled")
    assert bt_pan.parse_status(json.dumps(row)).protected
    for bad in [dict(metric=10), dict(defaults=1), dict(router_discovery="Enabled")]:
        assert not bt_pan.parse_status(json.dumps([row, dict(row, index=2, **bad)])).protected
