"""Loopback-only editor. A new random capability is issued at each launch."""
import fcntl
import base64
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import publish

HOST = '127.0.0.1:18463'
ORIGIN = 'http://' + HOST
TOKEN = secrets.token_urlsafe(32)
HOME = publish.key.parent
WEB = publish.root / 'console'
FILES = {'/': ('text/html; charset=utf-8', WEB/'index.html'),
         '/app.js': ('text/javascript; charset=utf-8', WEB/'app.js'),
         '/style.css': ('text/css', WEB/'style.css'),
         '/icon.png': ('image/png', publish.root.parent/'Music/Assets.xcassets/AppIcon.appiconset/SoundOne.png')}
lock = threading.Lock()
history_name = re.compile(r'[0-9]{8}T[0-9]{15}Z\.json')
digest = lambda b: hashlib.sha256(b).hexdigest()


def decode(raw, legacy=False):
    if len(raw) > 65536:
        raise ValueError('记录过大')
    data = json.loads(raw)
    if legacy and set(data) == {'schema','version','build','notes','announcements'}:
        return dict(news=data, revision=None)
    payload = base64.b64decode(data.pop('signedPayload'), validate=True)
    signature = base64.b64decode(data.pop('signature'), validate=True)
    with tempfile.TemporaryDirectory() as temp:
        d = Path(temp)
        (d/'pub').write_bytes(bytes.fromhex('302a300506032b6570032100') + base64.b64decode(publish.public))
        (d/'body').write_bytes(payload)
        (d/'sig').write_bytes(signature)
        result = subprocess.run([publish.openssl, 'pkeyutl', '-verify', '-rawin', '-pubin',
            '-keyform', 'DER', '-inkey', d/'pub', '-in', d/'body', '-sigfile', d/'sig'], capture_output=True)
    signed = json.loads(payload)
    revision = signed.pop('revision')
    if result.returncode or signed != data or type(revision) is not int or revision <= 0:
        raise ValueError('签名验证失败，已停止操作')
    return dict(news=signed, revision=revision, hash=digest(raw))


def current():
    raw = publish.ssh("""set -eu
cd -- "$1"
ls -1r history | grep -E '^[0-9]{8}T[0-9]{15}Z[.]json$' | head -100
echo END
cat announcements.json""", publish.remote_dir)
    names, content = raw.split(b'END\n', 1)
    state = decode(content)
    state['history'] = [x for x in names.decode().splitlines() if history_name.fullmatch(x)]
    return state


def api(path, data):
    if path == '/state':
        return current()
    if path == '/history' and history_name.fullmatch(data['name']):
        return decode(publish.ssh('cat -- "$1/history/$2"', publish.remote_dir, data['name']), legacy=True)
    if path == '/publish' and data.get('confirm') == '发布':
        with lock:
            state = current()
            if data['hash'] != state['hash']:
                raise ValueError('线上内容已变化，请先刷新比对。草稿已保留')
            if data['news'] == state['news']:
                raise ValueError('没有需要发布的更改')
            body = publish.sign(data['news'], state['revision'])
            verified = decode(body)
            if publish.upload(body, state['hash']) != verified['hash']:
                raise ValueError('写入校验未通过，请刷新确认线上状态')
            return verified
    raise ValueError('请求无效')


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, body, mime='application/json; charset=utf-8'):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(status)
        for name, value in [('Content-Type', mime), ('Content-Length', str(len(body))),
            ('Cache-Control', 'no-store'), ('X-Content-Type-Options','nosniff'),
            ('Referrer-Policy','no-referrer'), ('Cross-Origin-Resource-Policy','same-origin'),
            ('Content-Security-Policy', "default-src 'self'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'")]:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.headers.get('Host') != HOST or self.path not in FILES:
            return self.send(404, {})
        mime, file = FILES[self.path]
        self.send(200, file.read_bytes(), mime)

    def do_POST(self):
        if (self.headers.get('Host') != HOST or self.headers.get('Origin') != ORIGIN
                or self.headers.get('Content-Type') != 'application/json'
                or not secrets.compare_digest(self.headers.get('Authorization','').encode(), ('Bearer '+TOKEN).encode())):
            return self.send(403, {})
        try:
            length = int(self.headers.get('Content-Length', 0))
            if not 0 < length <= 131072:
                return self.send(413, {})
            data = json.loads(self.rfile.read(length))
            self.send(200, api(self.path, data))
        except subprocess.CalledProcessError as e:
            msg = '线上内容已变化，请先刷新' if e.returncode == 73 else 'SSH 或签名操作失败，请刷新核对线上状态'
            self.send(409, dict(error=msg))
        except ValueError as e:
            self.send(400, dict(error=str(e)))
        except (OSError, subprocess.TimeoutExpired, TypeError, KeyError, AttributeError):
            self.send(503, dict(error='未能确认操作结果，请检查密钥、连接并刷新'))


if __name__ == '__main__':
    os.umask(0o077)
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    instance = (HOME/'editor.lock').open('a')
    link = HOME/'管理后台.html'
    try:
        fcntl.flock(instance, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        if '--open' in sys.argv and link.exists():
            subprocess.run(['/usr/bin/open', str(link)], check=True)
        sys.exit(0)
    server = ThreadingHTTPServer(('127.0.0.1', 18463), Handler)
    link.write_text(f'<meta charset="utf-8"><meta name="referrer" content="no-referrer"><meta http-equiv="refresh" content="0;url={ORIGIN}/#{TOKEN}">')
    link.chmod(0o600)
    if '--open' in sys.argv:
        print('SoundOne 管理台已启动，保持窗口打开。按 Ctrl+C 退出。')
        subprocess.run(['/usr/bin/open', str(link)], check=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        link.unlink(missing_ok=True)
