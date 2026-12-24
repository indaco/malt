#!/usr/bin/env bash
# A moved formula keeps its old keg until its registered destination installs.
# Both taps are served on loopback. The artifact is already in the tap cache.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
export MALT_BIN="${MALT_BIN:-$root/zig-out/bin/malt}"
python3 - <<'PY'
import hashlib, io, json, os, sqlite3, subprocess, tarfile, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

head, pin = "1" * 40, "2" * 40
source = f"/old/tap/raw/{head}"
target = f"/new/tap/raw/{pin}/Formula/tool.rb"
manifest = source + "/tap_migrations.json"
routes = {manifest: (200, '{"tool":"new/tap"}')}
seen = []

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        seen.append(self.path)
        if self.path.startswith("/api/v1/repos/old/tap/commits?"):
            status, body = 200, json.dumps([{"sha": head}])
        else:
            status, body = routes.get(self.path, (404, ""))
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())

with tempfile.TemporaryDirectory(dir="/tmp", prefix="mt.") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = Path(tmp)
    cache = base / "cache/Tap"
    cache.mkdir(parents=True)
    env = dict(os.environ, MALT_PREFIX=tmp, MALT_CACHE=str(cache.parent),
               MALT_APPDIR=tmp + "/Applications", MALT_NO_VERSION_NOTIFIER="1")
    for key in ("MALT_GITEA_TOKEN", "MALT_OFFLINE", "MALT_GITHUB_TOKEN"):
        env.pop(key, None)

    def run(*args, ok=True):
        seen.clear()
        p = subprocess.run([env["MALT_BIN"], *args], env=env, text=True, timeout=30,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert (p.returncode == 0) == ok, (args, p.stdout, seen)
        return p.stdout

    run("tap", "old/tap", "--host", "codeberg.org", "--repo", "old/tap")
    db = sqlite3.connect(base / "db/malt.db")
    host = f"http://127.0.0.1:{server.server_port}"
    db.execute("UPDATE taps SET host=?, forge='gitea' WHERE name='old/tap'", (host,))
    old = base / "Cellar/tool/1.0"
    (old / "bin").mkdir(parents=True)
    (old / "bin/tool").write_text("old")
    db.execute("""INSERT INTO kegs(name,full_name,version,tap,store_sha256,cellar_path,tap_rb_subtree)
                  VALUES ('tool','old/tap/tool','1.0','old/tap','old',?,'formula')""", (str(old),))
    db.commit()

    def installed():
        return db.execute("SELECT tap,version,tap_commit_sha FROM kegs WHERE name='tool'").fetchall()

    upgrade = ("upgrade", "--formula", "tool")
    db.execute("UPDATE kegs SET pinned=1 WHERE name='tool'")
    db.commit()
    run(*upgrade)
    assert not seen, seen
    db.execute("UPDATE kegs SET pinned=0 WHERE name='tool'")
    db.commit()
    out = run(*upgrade, ok=False)
    assert "new/tap" in out and target not in seen, (out, seen)
    assert db.execute("SELECT count(*) FROM taps WHERE name='new/tap'").fetchone() == (0,)
    db.execute("""INSERT INTO taps(name,url,github_owner,github_repo,host,forge,commit_sha)
                  VALUES ('new/tap',?,'new','tap',?,'gitea',?)""", (host + "/new/tap", host, pin))
    db.commit()
    for status in (403, 200):
        routes[source + "/Formula/tool.rb"] = (status, "unreadable")
        run(*upgrade, ok=False)
        assert manifest not in seen and target not in seen, seen
    del routes[source + "/Formula/tool.rb"]
    run(*upgrade, ok=False)
    assert target in seen and (old / "bin/tool").read_text() == "old", seen

    routes[target] = (200, 'version "2.0"\nurl "https://example.invalid/tool.tar.gz"\nsha256 :no_check\n')
    assert "--allow-unpinned" in run(*upgrade, ok=False)
    assert installed() == [("old/tap", "1.0", None)]

    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w:gz") as tar:
        info = tarfile.TarInfo("tool")
        info.mode, info.size = 0o755, 3
        tar.addfile(info, io.BytesIO(b"new"))
    digest = hashlib.sha256(data.getvalue()).hexdigest()
    (cache / (digest + ".tar.gz")).write_bytes(data.getvalue())
    routes[target] = (200, f'version "2.0"\nurl "https://example.invalid/tool.tar.gz"\nsha256 "{digest}"\n')
    out = run(*upgrade, "--dry-run")
    assert "new/tap" in out and "2.0" in out, out
    assert installed() == [("old/tap", "1.0", None)]
    run(*upgrade)
    assert installed() == [("new/tap", "2.0", pin)], installed()
    assert db.execute("SELECT full_name,store_sha256 FROM kegs WHERE name='tool'").fetchone() == ("new/tap/tool", digest)
    assert (base / "bin/tool").read_text() == "new"
    db.close()
    server.shutdown()
print("PASS: only a missing recipe moves to a registered tap and a failed move keeps the old keg")
PY
