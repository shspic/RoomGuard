"""在服务电脑上配置验证码通道。按 Windows 用户、私网来源和通道分开保护。"""

import argparse
import getpass
import hashlib
import json
import os
import re
import sys
from pathlib import Path
from uuid import uuid4

from .analysis.vault import transform
from .auth.delivery import Delivery
from .auth.schemas import Target
from .auth.security import Rejected, Settings

LABELS = {"phone": "阿里云短信认证", "email": "Gmail 邮件"}


def location(origin: str, channel: str) -> tuple[Path, str]:
    root = os.environ.get("LOCALAPPDATA")
    if os.name != "nt" or not root or not Path(root).is_absolute() or channel not in LABELS:
        raise ValueError("需要服务电脑当前 Windows 用户")
    folder = Path(root) / "RoomGuard" / "Delivery"
    if any(p.is_symlink() or p.is_junction() for p in (folder.parent, folder)):
        raise ValueError("请核对验证码配置目录")
    scope = f"RoomGuard:delivery:{origin}:{channel}"
    return folder / (hashlib.sha256(scope.encode()).hexdigest() + ".bin"), scope


def validate(channel: str, name: str, secret: str) -> tuple[str, str]:
    name, secret = name.strip(), secret.strip()
    if channel == "email":
        name = Target(channel="email", address=name).address
        secret = secret.replace(" ", "")
        if not re.fullmatch(r"[A-Za-z0-9]{16}", secret):
            raise ValueError()
    elif not re.fullmatch(r"[A-Za-z0-9]+", name) or not re.fullmatch(r"[!-~]+", secret):
        raise ValueError()
    return name, secret


def _write_checked(stream, blob: bytes):
    stream.seek(0)
    stream.write(blob)
    stream.truncate()
    stream.flush()
    os.fsync(stream.fileno())
    stream.seek(0)
    if stream.read() != blob:
        raise OSError("配置写入校验失败")


def _replace_in_place(path: Path, blob: bytes):
    # 部分 Windows 目录即使在同一目录内重命名也会报 17。只锁定当前配置文件。
    import msvcrt

    if path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1:
        raise OSError("请核对配置文件类型")
    with path.open("r+b") as out:
        msvcrt.locking(out.fileno(), msvcrt.LK_NBLCK, 1)
        previous = out.read()
        try:
            _write_checked(out, blob)
        except OSError:
            _write_checked(out, previous)
            raise


def save(origin: str, channel: str, pair: tuple[str, str] | None):
    path, scope = location(origin, channel)
    record = validate(channel, *pair) if pair is not None else None
    blob = transform(json.dumps(record).encode(), scope)
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists():
        with path.open("x+b") as out:
            _write_checked(out, blob)
        return
    pending = path.with_suffix(f".{uuid4().hex}.tmp")
    with pending.open("x+b") as out:
        _write_checked(out, blob)
    try:
        pending.replace(path)
    except OSError as exc:
        if getattr(exc, "winerror", None) != 17:
            raise
        _replace_in_place(path, blob)
        pending.unlink()


def load_delivery(origin: str) -> Delivery:
    profiles = {}
    status = {}
    for channel in LABELS:
        status[channel] = "unconfigured"
        try:
            path, scope = location(origin, channel)
            if not path.exists():
                continue
            record = json.loads(transform(path.read_bytes(), scope, decrypt=True))
            if record is not None:
                profiles[channel] = validate(channel, *record)
                status[channel] = "configured"
        except (OSError, Rejected, ValueError, TypeError):
            status[channel] = "unavailable"
    return Delivery(profiles, status)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("channel", choices=["status", *LABELS])
    parser.add_argument("--disable", action="store_true", help="停用并清空该通道的本地凭据")
    args = parser.parse_args()
    try:
        origin = Settings.from_env("").origin
        print(f"RoomGuard  ·  {origin}")
        if args.channel == "status":
            for key, value in load_delivery(origin).status.items():
                print(LABELS[key], value)
            return
        if not sys.stdin.isatty() or not sys.stderr.isatty():
            raise SystemExit("请在本机交互终端中操作。")
        pair = None
        if not args.disable:
            prompts = ("AccessKey ID", "AccessKey Secret") if args.channel == "phone" else (
                "Gmail 发信邮箱", "Google 应用专用密码")
            pair = tuple(getpass.getpass(f"{prompt}（输入隐藏）  ") for prompt in prompts)
        action = "停用并清空" if args.disable else "保存并启用"
        if input(f"确认{action}{LABELS[args.channel]}，覆盖此来源的原配置？输入 YES  ") != "YES":
            raise SystemExit("未修改。")
        save(origin, args.channel, pair)
        print("已更新，请重启后端。本次操作未发送验证码。")
    except (OSError, RuntimeError, Rejected, ValueError, TypeError):
        raise SystemExit("未完成配置。请检查服务环境变量、Windows 用户、目录和输入格式。") from None
    except (EOFError, KeyboardInterrupt):
        raise SystemExit("操作已取消，请使用 status 核对。") from None


if __name__ == "__main__":
    main()
