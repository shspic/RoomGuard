"""在 Windows 回环地址预览同一份 Flutter 手机页面。"""
import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
from urllib.parse import urlsplit
import webbrowser

ROOT = Path(__file__).resolve().parent / 'build' / 'web'
FONTS = Path(os.environ.get('SystemRoot', 'C:/Windows')) / 'Fonts'
FONT = FONTS / 'NotoSansSC-VF.ttf'


class Preview(SimpleHTTPRequestHandler):
    extensions_map = {**SimpleHTTPRequestHandler.extensions_map,
                      '.wasm': 'application/wasm', '.js': 'text/javascript'}

    def end_headers(self):
        self.send_header('Content-Security-Policy',
                         "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' blob:; "
                         "connect-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; "
                         "img-src 'self' data: blob:; worker-src 'self' blob:; "
                         "font-src 'self' data:; frame-ancestors 'none'; object-src 'none'")
        self.send_header('Permissions-Policy', 'microphone=(), camera=()')
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()

    def send_head(self):
        if self.headers.get('Host') != '127.0.0.1:' + str(self.server.server_port):
            return self.send_error(403)
        if urlsplit(self.path).path == '/assets/preview-cn.ttf':
            self.send_response(200)
            self.send_header('Content-Type', 'font/ttf')
            self.send_header('Content-Length', str(FONT.stat().st_size))
            self.end_headers()
            return FONT.open('rb')
        target = Path(self.translate_path(self.path)).resolve()
        if not target.is_relative_to(ROOT.resolve()) or (target.is_dir() and target != ROOT):
            return self.send_error(404)
        return super().send_head()

    def list_directory(self, path):
        return self.send_error(404)

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--no-browser', action='store_true')
    parser.add_argument('--port', type=int, default=0)
    args = parser.parse_args()
    if not (ROOT / 'index.html').is_file():
        raise SystemExit('请先按 mobile/README.md 构建网页预览。')
    if not FONT.is_file():
        raise SystemExit('缺少 Windows 本机中文字体 NotoSansSC-VF.ttf，请使用 Android 演示包。')
    handler = partial(Preview, directory=str(ROOT))
    with ThreadingHTTPServer(('127.0.0.1', args.port), handler) as server:
        url = 'http://127.0.0.1:' + str(server.server_port) + '/'
        print('本机演示地址', url, '   按 Ctrl+C 停止预览。', flush=True)
        if not args.no_browser:
            webbrowser.open(url)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            print('已停止预览。')


if __name__ == '__main__':
    main()
