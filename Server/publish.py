"""Local SoundOne publisher. Run python3 Server/publish.py to preview and confirm."""
import argparse
import base64
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parent
config_dir = Path.home() / ".config/soundone"
public = "5QcQqyQhNaFh9gFSi68wWKQIfsgXH43swVgSu1yBem0="


def _expand(value):
    return Path(value).expanduser()


def _load_deploy_config():
    candidates = []
    custom = os.environ.get("SOUNDONE_DEPLOY_CONFIG")
    if custom:
        candidates.append(_expand(custom))
    candidates.extend([config_dir / "deploy.json", root / "deploy.local.json"])
    for path in candidates:
        if path.exists():
            if path.stat().st_mode & 0o077:
                raise ValueError(f"部署配置文件权限应为 600: {path}")
            data = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                raise ValueError(f"部署配置格式无效: {path}")
            return data
    return {}


_deploy = _load_deploy_config()
key = _expand(os.environ.get("SOUNDONE_SIGNING_KEY") or _deploy.get("signing_key") or (config_dir / "news.key"))
ssh_key = _expand(os.environ.get("SOUNDONE_SSH_KEY") or _deploy.get("ssh_key") or (Path.home() / ".ssh/id_ed25519"))
ssh_target = (os.environ.get("SOUNDONE_SSH_TARGET") or _deploy.get("ssh_target") or "").strip()
remote_dir = (os.environ.get("SOUNDONE_REMOTE_DIR") or _deploy.get("remote_dir") or "/srv/soundone").strip()
openssl = (
    os.environ.get("SOUNDONE_OPENSSL")
    or _deploy.get("openssl")
    or ("/opt/homebrew/bin/openssl" if Path("/opt/homebrew/bin/openssl").exists() else shutil.which("openssl") or "openssl")
)


def _require_deploy_target():
    if not ssh_target:
        raise ValueError("未配置部署服务器，请设置环境变量 SOUNDONE_SSH_TARGET 或创建 ~/.config/soundone/deploy.json（可参考 Server/deploy.example.json）")
    if ssh_target.startswith("-") or any(c.isspace() for c in ssh_target):
        raise ValueError("部署服务器地址格式无效")
    if not remote_dir.startswith("/") or any(c.isspace() for c in remote_dir):
        raise ValueError("远程部署目录格式无效")
    return ssh_target


def encode(data):
    return base64.b64encode(data).decode("ascii")


def sign(news, previous_revision=0):
    if key.stat().st_mode & 0o077:
        raise ValueError("私钥权限应为 600")
    der = subprocess.check_output([openssl, "pkey", "-in", key, "-pubout", "-outform", "DER"])
    if encode(der[-32:]) != public:
        raise ValueError("签名密钥与 App 不匹配")
    if set(news) != {"schema", "version", "build", "notes", "announcements"} or news["schema"] != 1:
        raise ValueError("公告字段不匹配")
    if type(news["build"]) is not int or not 0 < news["build"] < 2**63 or type(news["schema"]) is not int:
        raise ValueError("无效构建号")
    if not isinstance(news["version"], str) or not news["version"].strip() or not isinstance(news["notes"], str):
        raise ValueError("无效版本信息")
    items = news["announcements"]
    if not isinstance(items, list) or len(items) > 30 or any(
        not isinstance(item, dict) or set(item) != {"id", "title", "body"}
        or not all(isinstance(v, str) and v.strip() for v in item.values()) for item in items
    ) or len({i["id"] for i in items}) != len(items):
        raise ValueError("公告无效或编号重复")
    payload = json.dumps(dict(news, revision=max(int(time.time()), previous_revision + 1)), ensure_ascii=False).encode()
    with tempfile.TemporaryDirectory() as directory:
        file = Path(directory) / "payload"
        file.write_bytes(payload)
        signature = subprocess.check_output([openssl, "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", file])
    # Keep the original fields for older readers. New clients verify the exact bytes.
    body = json.dumps(dict(news, signedPayload=encode(payload), signature=encode(signature)), ensure_ascii=False).encode()
    if len(body) > 65536:
        raise ValueError("公告超过 64 KiB")
    return body


def upload(body, expected=""):
    remote = """set -eu
cd -- "$1"
install -d -m700 history
exec 9>history/lock
flock -n 9
if [ -n "$2" ] && [ "$(sha256sum announcements.json | cut -d" " -f1)" != "$2" ]; then exit 73; fi
tmp=$(mktemp .news.XXXXXXXX)
trap 'rm -f "$tmp"' EXIT
cat > "$tmp"
python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$tmp"
cp -p announcements.json "history/$(date -u +%Y%m%dT%H%M%S%NZ).json"
chmod 644 "$tmp"
mv -T "$tmp" announcements.json
sha256sum announcements.json
logger -t soundone "Published $(sha256sum announcements.json)"
"""
    return ssh(remote, remote_dir, expected, body=body).decode().split()[0]


def ssh(script, *args, body=b""):
    target = _require_deploy_target()
    command = shlex.join(["sudo", "-n", "bash", "-c", script, "soundone", *args])
    return subprocess.run(
        [
            "/usr/bin/ssh", "-T", "-i", str(ssh_key),
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
            "-o", "IdentitiesOnly=yes", target, command,
        ],
        input=body, capture_output=True, timeout=30, check=True,
    ).stdout


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--preview", action="store_true")
    args = parser.parse_args()
    news = json.loads((root / "announcements.json").read_text(encoding="utf-8"))
    body = sign(news)
    print(json.dumps(news, ensure_ascii=False, indent=2))
    if args.preview or input("确认发布至 soundone.cn？输入 publish 继续 ").strip() != "publish":
        return
    upload(body)
    print("发布成功")


if __name__ == "__main__":
    main()
