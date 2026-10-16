"""下载已锁定的官方 Flutter SDK，校验后解压到项目隔离目录。"""

import hashlib
import json
from pathlib import Path
import time
import urllib.request
import zipfile


ROOT = Path(__file__).resolve().parents[1]
VERSION = "3.47.7"
SHA256 = "c2c875da25a1a1448d18ee4e8f398b2f6fce888b4775d8f9130538e16d826cb4"
URL = f"https://storage.googleapis.com/flutter_infra_release/releases/stable/windows/flutter_windows_{VERSION}-stable.zip"


def main():
    cache = ROOT / ".cache" / "sdk"
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / f"flutter_windows_{VERSION}-stable.zip"
    part = archive.with_suffix(".zip.part")
    if not archive.exists():
        with urllib.request.urlopen(urllib.request.Request(URL, method="HEAD"), timeout=30) as metadata:
            total = int(metadata.headers["Content-Length"])
            etag = metadata.headers["ETag"]
        size = part.stat().st_size if part.exists() else 0
        if size >= total:
            raise RuntimeError("已有下载件达到预期长度，停止重写，需单独核对摘要")
        request = urllib.request.Request(URL, headers={
            "Range": f"bytes={size}-", "If-Range": etag,
        } if size else {})
        with urllib.request.urlopen(request, timeout=30) as response:
            if size and (response.status != 206 or
                         not response.headers.get("Content-Range", "").startswith(f"bytes {size}-")):
                raise RuntimeError("服务端不满足安全断点条件，保留下载件，不重复整包下载")
            output = part.open("ab" if size else "wb")
            last = time.monotonic()
            print(f"下载官方 Flutter {VERSION}，总字节 {total}", flush=True)
            with output:
                while block := response.read(1024 * 1024):
                    output.write(block)
                    size += len(block)
                    if time.monotonic() - last >= 30:
                        print(f"已下载 {size} 字节", flush=True)
                        last = time.monotonic()
        if size != total:
            raise RuntimeError(f"响应提前结束，实收 {size}，预期 {total}，保留断点")
        with part.open("rb") as source:
            actual = hashlib.file_digest(source, "sha256").hexdigest()
        if actual != SHA256:
            raise RuntimeError(f"校验失败，保留下载件，实际 SHA256 为 {actual}")
        part.rename(archive)
    with archive.open("rb") as source:
        actual = hashlib.file_digest(source, "sha256").hexdigest()
    if actual != SHA256:
        raise RuntimeError("已有下载件的校验值不符，停止执行")
    sdk = cache / "flutter"
    if sdk.exists():
        raise RuntimeError("SDK 目录已存在，保留现状，不覆盖或重复解压")
    with zipfile.ZipFile(archive) as bundle:
        for item in bundle.infolist():
            target = (cache / item.filename).resolve()
            if not target.is_relative_to(cache.resolve()):
                raise RuntimeError("压缩包包含越界路径")
        print("校验通过，开始解压", flush=True)
        bundle.extractall(cache)
    evidence = ROOT / "DocuN" / "evidence" / "STEP-008"
    evidence.mkdir(parents=True, exist_ok=True)
    (evidence / "flutter-sdk.json").write_text(json.dumps({
        "version": VERSION, "source": URL, "sha256": actual,
        "sdk_path": str(sdk), "global_install": False,
    }, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"SDK 已保存至 {sdk}", flush=True)


if __name__ == "__main__":
    main()
