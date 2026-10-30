"""下载到项目内并校验安卓构建工具；接受 SDK 许可须有本人授权。"""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import subprocess
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SDK = ROOT / '.cache' / 'sdk'
PACKAGES = {
    'jdk17': {
        'url': 'https://cdn.azul.com/zulu/bin/zulu17.70.113-ca-jdk17.0.21.0.3-win_x64.zip',
        'sha256': '612efab667042036ad2e4da138cf690680e3cb99b5731c3b27ca00ffb0128230',
        'strip': 'zulu17.70.113-ca-jdk17.0.21-win_x64/',
        'target': SDK / 'jdk17',
    },
    'android-tools': {
        'url': 'https://dl.google.com/android/repository/commandlinetools-win-15859902_latest.zip',
        'sha256': '90ae805d20434428bffcb699c290860f19bb5f66a67e6b330067e3de801fb04a',
        'strip': 'cmdline-tools/',
        'target': SDK / 'android' / 'cmdline-tools' / 'latest',
    },
}


def prepare(name, spec):
    archive = SDK / (name + '.zip')
    SDK.mkdir(parents=True, exist_ok=True)
    if not archive.exists():
        temporary = archive.with_suffix('.part')
        print('download ' + name, flush=True)
        with urllib.request.urlopen(spec['url'], timeout=60) as response, temporary.open('wb') as out:
            while block := response.read(1024 * 1024):
                out.write(block)
        temporary.replace(archive)
    actual = hashlib.file_digest(archive.open('rb'), 'sha256').hexdigest()
    if actual != spec['sha256']:
        raise RuntimeError(name + ' SHA256 mismatch; archive retained for diagnosis')
    target = spec['target'].resolve()
    if not (target / '.roomguard-verified').exists():
        print('extract ' + name, flush=True)
        with zipfile.ZipFile(archive) as source:
            names = source.namelist()
            prefix = spec['strip']
            if name == 'jdk17':
                roots = {n.split('/')[0] for n in names if '/' in n}
                if len(roots) != 1:
                    raise RuntimeError('Unexpected JDK archive root')
                prefix = next(iter(roots)) + '/'
            for entry in source.infolist():
                if not entry.filename.startswith(prefix):
                    raise RuntimeError('Unexpected archive member')
                relative = entry.filename[len(prefix):]
                if not relative:
                    continue
                destination = (target / relative).resolve()
                if not destination.is_relative_to(target):
                    raise RuntimeError('Archive path escaped target')
                if entry.is_dir():
                    destination.mkdir(parents=True, exist_ok=True)
                else:
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    with source.open(entry) as stream, destination.open('wb') as out:
                        while block := stream.read(1024 * 1024):
                            out.write(block)
        (target / '.roomguard-verified').write_text(actual, encoding='utf-8')
    print('verified ' + name, flush=True)
    return {'name': name, 'sha256': actual, 'url': spec['url'], 'path': str(target)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--accept-sdk-licenses', action='store_true')
    args = parser.parse_args()
    if not args.accept_sdk_licenses:
        parser.error('须本人明确接受 Google SDK 许可后再传 --accept-sdk-licenses')
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
        packages = list(executor.map(lambda item: prepare(*item), PACKAGES.items()))
    env = os.environ.copy()
    env.update(JAVA_HOME=str(SDK / 'jdk17'), ANDROID_HOME=str(SDK / 'android'),
               ANDROID_SDK_ROOT=str(SDK / 'android'),
               ANDROID_USER_HOME=str(ROOT / '.cache' / 'android-user'),
               GRADLE_USER_HOME=str(ROOT / '.cache' / 'gradle'))
    env['PATH'] = str(SDK / 'jdk17' / 'bin') + os.pathsep + env['PATH']
    manager = str(SDK / 'android' / 'cmdline-tools' / 'latest' / 'bin' / 'sdkmanager.bat')
    command = [manager, '--sdk_root=' + str(SDK / 'android')]
    subprocess.run(command + ['--licenses'], input='y\n' * 30, text=True, env=env, check=True)
    subprocess.run(command + ['platform-tools', 'platforms;android-36', 'build-tools;36.0.0'],
                   input='y\n' * 30, text=True, env=env, check=True)
    (SDK / 'android-toolchain.json').write_text(json.dumps({
        'packages': packages, 'sdk_packages': ['platform-tools', 'platforms;android-36',
                                             'build-tools;36.0.0'],
        'sdk_license_acceptance': '用户于 2026-10-30 明确授权，脚本仅在显式参数下执行',
    }, ensure_ascii=False, indent=2), encoding='utf-8')
    print('Android toolchain ready', flush=True)


if __name__ == '__main__':
    main()
