"""拒绝模拟器构建，包装 iphoneos App，并记录未签名产物的真实摘要。"""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile


def ios_platform(executable: Path) -> str:
    return subprocess.check_output(
        ["xcrun", "vtool", "-show-build", str(executable)], text=True
    )


def version_tuple(value: str) -> tuple[int, ...]:
    if not re.fullmatch(r"\d+(\.\d+){0,2}", value):
        raise ValueError("MinimumOSVersion 无效")
    parts = tuple(int(part) for part in value.split("."))
    return parts + (0,) * (3 - len(parts))


def validate_bundle(app: Path, platform_check=ios_platform) -> dict:
    if app.suffix != ".app" or not app.is_dir():
        raise ValueError("缺少真实 App 目录")
    with (app / "Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"] or info.get("DTPlatformName") != "iphoneos":
        raise ValueError("仅允许 iphoneos 真机包，拒绝模拟器或未知平台")
    if version_tuple(info.get("MinimumOSVersion", "")) > (18, 1, 0):
        raise ValueError("最低系统版本高于目标 iOS 18.1")
    if info.get("CFBundleIdentifier") != "com.roomguard.roomguard":
        raise ValueError("App 标识与已选原型不一致")
    if not info.get("NSMicrophoneUsageDescription") or "audio" not in info.get("UIBackgroundModes", []):
        raise ValueError("缺少麦克风用途说明或后台音频声明")
    executable = info.get("CFBundleExecutable", "")
    if not executable or Path(executable).name != executable or not (app / executable).is_file():
        raise ValueError("缺少或无效的 App 可执行文件")
    report = platform_check(app / executable)
    if "IOSSIMULATOR" in report or not re.search(r"platform\s+IOS\s*(?:\n|$)", report):
        raise ValueError("Mach-O 不是 iOS 设备平台")
    return {"bundle_id": info["CFBundleIdentifier"], "minimum_os": info["MinimumOSVersion"],
            "version": info.get("CFBundleShortVersionString"), "platform_report": report}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--source-commit", required=True)
    parser.add_argument("--sdk-commit", required=True)
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
    info = validate_bundle(app)
    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        raise FileExistsError("保留已有产物，不覆盖")
    with tempfile.TemporaryDirectory(prefix="roomguard-ipa-") as temporary:
        payload = Path(temporary) / "Payload"
        payload.mkdir()
        shutil.copytree(app, payload / app.name, symlinks=True)
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(payload), str(output)], check=True)
    with output.open("rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    info.update({"sha256": digest, "bytes": output.stat().st_size, "file": output.name,
                 "source_commit": args.source_commit, "flutter_commit": args.sdk_commit,
                 "signed_for_installation": False, "device_installation_verified": False,
                 "device_recording_verified": False})
    output.with_suffix(".json").write_text(json.dumps(info, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(info, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
