"""只向用户自己的邮箱追加加密地址，不用 SMTP。"""
from __future__ import annotations

import imaplib
import re
import ssl
from email import policy
from email.message import EmailMessage
from email.parser import BytesParser

from cryptography.exceptions import InvalidTag

from .crypto import b64, now_ms, open_sealed, seal, unb64

PRESETS = {"Gmail": "imap.gmail.com", "iCloud Mail": "imap.mail.me.com",
           "Outlook": "outlook.office365.com", "QQ 邮箱": "imap.qq.com",
           "163 邮箱": "imap.163.com", "自定义 IMAP": ""}


def _payload(key, dev, here, context):
    body = {k: here[k] for k in ("name", "find", "lan", "away")}
    body["t"] = here.get("t", now_ms())
    return b64(seal(key, body, context + dev))


def _decode(key, dev, text, prefix, context):
    text = text.strip()
    if not text.startswith(prefix):
        raise ValueError("地址暗号不属于这部手机")
    payload = text[len(prefix):]
    data = unb64(payload)
    if len(data) < 28 or b64(data) != payload:
        raise ValueError("地址暗号格式不对")
    return open_sealed(key, data, context + dev)


def encode_mail_beacon(key, dev, here):
    return f"WME1:{b64(dev)}:" + _payload(key, dev, here, b"wife-mail/1")


def decode_mail_beacon(key, dev, text):
    return _decode(key, dev, text, f"WME1:{b64(dev)}:", b"wife-mail/1")


def encode_here_uri(key, dev, here):
    return f"wife://here?v=1&d={b64(dev)}&p=" + _payload(key, dev, here, b"wife-here/1")


def decode_here_uri(key, dev, uri):
    return _decode(key, dev, uri, f"wife://here?v=1&d={b64(dev)}&p=", b"wife-here/1")


def _quoted(value):
    if any(c in value for c in "\r\n\0"):
        raise ValueError("IMAP 参数含换行")
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def drafts(rows):
    fallback = None
    for row in rows:
        if isinstance(row, tuple):
            header, literal = row
            row = header.rsplit(b" ", 1)[0] + b" " + _quoted(literal.decode("ascii")).encode()
        if not isinstance(row, bytes):
            continue
        m = re.fullmatch(rb'\(([^)]*)\) (?:NIL|"[^"]*") (.+)', row)
        if not m or b"\\noselect" in m[1].lower().split():
            continue
        name = m[2].decode("ascii").strip('"').replace('\\"', '"').replace("\\\\", "\\")
        if b"\\drafts" in m[1].lower().split():
            return name
        if name.lower() in ("drafts", "[gmail]/drafts"):
            fallback = name
    return fallback or "INBOX"


def _ok(result):
    status, data = result
    if status != "OK":
        raise imaplib.IMAP4.error("IMAP 操作失败")
    return data


class MailBeaconClient:
    def __init__(self, host, user, password, port=993):
        self.host, self.port = host, port
        self.user, self.password = user, password

    def publish(self, devices, here):
        """同一次登录更新各手机。仅清理主题完全匹配且能验真的旧暗号。"""
        with imaplib.IMAP4_SSL(self.host, self.port, ssl_context=ssl.create_default_context(), timeout=12) as box:
            _quoted(self.password)
            _ok(box.login(_quoted(self.user), self.password))
            folder = drafts(_ok(box.list()))
            mailbox = _quoted(folder)
            _ok(box.select(mailbox))
            for device in devices:
                subject = "[WifeLink] " + b64(device.dev)
                ids = _ok(box.uid("SEARCH", None, "UNDELETED", "SUBJECT", _quoted(subject)))[0].split()
                msg = EmailMessage(policy=policy.SMTP.clone(max_line_length=998))
                msg["Subject"] = subject
                msg.set_content(encode_mail_beacon(device.key, device.dev, here), charset="us-ascii", cte="7bit")
                _ok(box.append(mailbox, r"(\Draft \Seen)", None, msg.as_bytes()))
                for uid in ids:
                    rows = _ok(box.uid("FETCH", uid, "(BODY.PEEK[]<0.8192>)"))
                    raw = next((r[1] for r in rows if isinstance(r, tuple)), None)
                    if not raw:
                        continue
                    old = BytesParser(policy=policy.default).parsebytes(raw)
                    if old["Subject"] != subject or old.get_content_type() != "text/plain":
                        continue
                    try:
                        decode_mail_beacon(device.key, device.dev, old.get_content())
                    except (ValueError, InvalidTag, LookupError):
                        continue
                    _ok(box.uid("STORE", uid, "+FLAGS.SILENT", r"(\Deleted)"))
                    # 无 UIDPLUS 时留给服务器清理，普通 EXPUNGE 会连别的邮件一起删。
                    if b"UIDPLUS" in box.capabilities:
                        _ok(box.uid("EXPUNGE", uid))
            return folder
