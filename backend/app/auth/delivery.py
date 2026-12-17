"""仅向已选通道发送本次验证码。供应商响应和请求原文均不写日志。"""

import hashlib
import hmac
import json
import re
import secrets
import smtplib
import ssl
from contextlib import closing
from datetime import UTC, datetime
from email.message import EmailMessage
from email.utils import formatdate
from http.client import HTTPSConnection
from urllib.parse import quote, urlencode
from uuid import uuid4

from .security import DeliveryUnavailable, Rejected

SMS_HOST = "dypnsapi.aliyuncs.com"
SUBJECTS = {"register": "注册验证码", "login": "登录验证码", "reset": "找回密码专用验证码"}


class Pending(Exception):
    """已经尝试投递，无法确认外部是否受理。"""


def send_sms(access_id: str, secret: str, address: str, purpose: str, ref: str) -> str:
    # 号码认证服务 2017-05-25 的 RPC 参数在查询串。避免经由记录完整 URL 的客户端。
    params = {
        "CountryCode": "86", "PhoneNumber": address[3:], "SignName": "恒创联众",
        "TemplateCode": "100003" if purpose == "reset" else "100001",
        "TemplateParam": '{"code":"##code##","min":"5"}',
        "CodeType": "1", "CodeLength": "6", "ValidTime": "300", "Interval": "60",
        "OutId": ref, "ReturnVerifyCode": "true", "AutoRetry": "0",
    }
    query = urlencode(sorted(params.items()), quote_via=quote)
    digest = hashlib.sha256(b"").hexdigest()
    headers = {
        "host": SMS_HOST,
        "x-acs-action": "SendSmsVerifyCode",
        "x-acs-content-sha256": digest,
        "x-acs-date": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "x-acs-signature-nonce": uuid4().hex,
        "x-acs-version": "2017-05-25",
    }
    names = ";".join(sorted(headers))
    canonical_headers = "".join(f"{key}:{headers[key]}\n" for key in sorted(headers))
    canonical = "\n".join(["POST", "/", query, canonical_headers, names, digest])
    algorithm = "ACS3-HMAC-SHA256"
    to_sign = algorithm + "\n" + hashlib.sha256(canonical.encode()).hexdigest()
    signature = hmac.digest(secret.encode(), to_sign.encode(), "sha256").hex()
    headers["Authorization"] = (f"{algorithm} Credential={access_id},"
                                f"SignedHeaders={names},Signature={signature}")
    headers["Accept"] = "application/json"
    with closing(HTTPSConnection(SMS_HOST, timeout=6, context=ssl.create_default_context())) as conn:
        conn.connect()
        try:
            conn.request("POST", "/?" + query, headers=headers)
            result = conn.getresponse()
            if 400 <= result.status < 500:
                raise DeliveryUnavailable()
            if result.status != 200:
                raise Pending()
            data = json.loads(result.read(65536))
            if data.get("Success") is False or data.get("Code") not in (None, "OK"):
                raise DeliveryUnavailable()
            if data.get("Success") is not True or data.get("Code") != "OK":
                raise Pending()
            model = data["Model"]
            code = model["VerifyCode"]
            if model.get("OutId") != ref or not re.fullmatch("[0-9]{6}", code):
                raise Pending()
            return code
        except (Pending, DeliveryUnavailable):
            raise
        except Exception:
            raise Pending() from None


def send_email(sender: str, password: str, address: str, purpose: str, ref: str) -> str:
    code = f"{secrets.randbelow(1_000_000):06d}"
    title = SUBJECTS[purpose]
    message = EmailMessage()
    message["From"] = f"RoomGuard <{sender}>"
    message["To"] = address
    message["Date"] = formatdate(usegmt=True)
    message["Message-ID"] = f"<{ref}@{sender.split('@')[-1]}>"
    message["Subject"] = f"RoomGuard · {title}"
    message.set_content(f"你的 RoomGuard {title}是 {code}，5 分钟内有效。\n"
                        "请勿向任何人透露验证码。如果你没有发起本次操作，请忽略本邮件。")
    # 使用固定 ASCII 地址字面量，避免把 Windows 用户的非 ASCII 电脑名放入 EHLO。
    with closing(smtplib.SMTP_SSL("smtp.gmail.com", 465, local_hostname="[127.0.0.1]", timeout=6,
                                  context=ssl.create_default_context())) as smtp:
        smtp.login(sender, password)
        try:
            refused = smtp.send_message(message, from_addr=sender, to_addrs=[address])
        except (smtplib.SMTPResponseException, smtplib.SMTPRecipientsRefused):
            raise DeliveryUnavailable() from None
        except Exception:
            raise Pending() from None
        if refused:
            raise DeliveryUnavailable()
        return code


class Delivery:
    def __init__(self, profiles: dict[str, tuple[str, str]], status: dict[str, str]):
        self._profiles = profiles
        self.status = status

    def check(self, channel: str, address: str):
        if channel not in self._profiles:
            label = "短信" if channel == "phone" else "邮箱"
            raise Rejected(503, "channel_unavailable", f"{label}验证码通道未配置或不可用，请在服务电脑上检查设置。")
        if channel == "phone" and not re.fullmatch(r"\+861[3-9][0-9]{9}", address):
            raise Rejected(422, "unsupported_number", "当前短信通道仅支持中国大陆 11 位手机号。")

    def send(self, channel: str, address: str, purpose: str, ref: str) -> str:
        self.check(channel, address)
        dispatch = send_sms if channel == "phone" else send_email
        return dispatch(*self._profiles[channel], address, purpose, ref)
