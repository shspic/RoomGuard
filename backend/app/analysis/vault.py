"""业务库外的个人凭据与按账号、用途分隔的 DPAPI 正文。"""

import ctypes as ct
import json
import os
from pathlib import Path
from uuid import UUID

from ..auth.security import Rejected


class Blob(ct.Structure):
    _fields_ = [("size", ct.c_uint32), ("data", ct.c_void_p)]


def transform(raw: bytes, scope: str, *, decrypt=False) -> bytes:
    if os.name != "nt":
        raise Rejected(503, "windows_required", "需要在本人 Windows 用户下运行分析服务")
    source, salt = ct.create_string_buffer(raw), ct.create_string_buffer(scope.encode())
    incoming = Blob(len(raw), ct.addressof(source))
    entropy = Blob(ct.sizeof(salt) - 1, ct.addressof(salt))
    result = Blob()
    crypt = ct.windll.crypt32
    method = crypt.CryptUnprotectData if decrypt else crypt.CryptProtectData
    # CRYPTPROTECT_UI_FORBIDDEN，不设置 CRYPTPROTECT_LOCAL_MACHINE。
    if not method(ct.byref(incoming), None, ct.byref(entropy), None, None, 1, ct.byref(result)):
        raise Rejected(409, "protected_data", "当前 Windows 用户无法解密。换机或恢复后请重新配置。")
    try:
        return ct.string_at(result.data, result.size)
    finally:
        ct.memset(result.data, 0, result.size)
        ct.windll.kernel32.LocalFree(ct.c_void_p(result.data))


def seal(owner: UUID, purpose: str, data) -> bytes:
    return transform(json.dumps(data, ensure_ascii=False).encode(), f"RoomGuard:{owner}:{purpose}")


def open_sealed(owner: UUID, purpose: str, data: bytes):
    return json.loads(transform(data, f"RoomGuard:{owner}:{purpose}", decrypt=True))


def key_path(version: UUID) -> Path:
    base = os.environ.get("LOCALAPPDATA")
    if not base or os.name != "nt":
        raise Rejected(503, "windows_required", "需要 Windows 当前用户的本机保护区")
    return Path(base) / "RoomGuard" / "Credentials" / (version.hex + ".bin")


def store_key(owner, provider, version, value):
    cipher = seal(owner, f"key:{provider}:{version}", value)
    path = key_path(version)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as stream:
            stream.write(cipher)
    except OSError:
        raise Rejected(503, "vault_unavailable", "本机凭据保存失败，请检查 Windows 用户与空间") from None


def load_key(owner, provider, version):
    try:
        cipher = key_path(version).read_bytes()
        return open_sealed(owner, f"key:{provider}:{version}", cipher)
    except (OSError, Rejected):
        raise Rejected(409, "key_missing", "凭据不可用，恢复或换机后请重新录入并授权") from None


def remove_key(version):
    try:
        key_path(version).unlink(missing_ok=True)
    except OSError:
        raise Rejected(503, "vault_unavailable", "未能移除原凭据，请检查 Windows 用户权限") from None
