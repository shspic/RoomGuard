"""Java TLS 下载受限时，使用系统 HTTPS 下载同一官方 Flutter 引擎并校验传输摘要。"""
import base64
import hashlib
import json
from pathlib import Path
import urllib.request
import zipfile

root = Path(__file__).resolve().parents[1]
version = '1.0.0-deb287481e3ce9468f3434937ced4240a70539ca'
artifact = 'arm64_v8a_debug'
base = 'https://storage.googleapis.com/download.flutter.io/io/flutter/' + artifact + '/' + version + '/'
target = root / '.cache' / 'flutter-maven' / 'io' / 'flutter' / artifact / version
target.mkdir(parents=True, exist_ok=True)
name = artifact + '-' + version
jar = target / (name + '.jar')
receipt = target / 'verified.json'
if not receipt.exists() or not jar.exists():
    temporary = jar.with_suffix('.part')
    with urllib.request.urlopen(urllib.request.Request(base + name + '.jar', method='HEAD'), timeout=30) as response:
        hashes = ','.join(response.headers.get_all('x-goog-hash') or [])
        expected_md5 = next((item.strip()[4:] for item in hashes.split(',') if item.strip().startswith('md5=')), None)
        expected_bytes = int(response.headers['Content-Length'])
    complete = temporary.exists() and temporary.stat().st_size == expected_bytes
    if not complete:
        with urllib.request.urlopen(base + name + '.jar', timeout=60) as response, temporary.open('wb') as output:
            while block := response.read(1024 * 1024): output.write(block)
    data_md5 = hashlib.file_digest(temporary.open('rb'), 'md5').digest()
    if temporary.stat().st_size != expected_bytes or not expected_md5 or data_md5 != base64.b64decode(expected_md5):
        raise RuntimeError('官方传输长度或 GCS MD5 不符，保留未采用文件')
    with zipfile.ZipFile(temporary) as archive:
        if archive.testzip() is not None or not any(n.endswith('libflutter.so') for n in archive.namelist()):
            raise RuntimeError('不是完整 Flutter 原生引擎容器')
    temporary.replace(jar)
    with urllib.request.urlopen(base + name + '.pom', timeout=30) as response:
        (target / (name + '.pom')).write_bytes(response.read())
    receipt.write_text(json.dumps({'origin': base + name + '.jar', 'engine': version,
        'bytes': expected_bytes, 'gcs_md5_verified': True,
        'sha256_local': hashlib.file_digest(jar.open('rb'), 'sha256').hexdigest(),
        'published_sha256_available': False, 'tls_validation_disabled': False}, indent=2), encoding='utf-8')
else:
    expected = json.loads(receipt.read_text())['sha256_local']
    if hashlib.file_digest(jar.open('rb'), 'sha256').hexdigest() != expected:
        raise RuntimeError('本机引擎缓存摘要变化')
print(receipt.read_text(), flush=True)
