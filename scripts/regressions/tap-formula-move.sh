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
    keg_old = [("old/tap", "1.0", None)]

    def refused(*needles):
        out = run(*upgrade, ok=False)
        for needle in needles:
            assert needle in out, (needle, out, seen)
        assert installed() == keg_old and (old / "bin/tool").read_text() == "old", (out, installed())
        return out

    routes[manifest] = (200, '{"tool":"old/tap"}')
    refused("refers back")
    for core, hint in (("homebrew/core", "malt install tool"), ("homebrew/cask", "malt install --cask tool")):
        routes[manifest] = (200, json.dumps({"tool": core}))
        assert "malt tap" not in refused("malt uninstall tool", hint)
    # Only a 404 means the tap declares no move.
    for status in (403, 503):
        routes[manifest] = (status, "")
        refused("tap_migrations.json")
    routes[manifest] = (200, "<html>")
    refused("tap_migrations.json")
    routes[manifest] = (404, "")
    assert "tap_migrations.json" not in refused()
    routes[manifest] = (200, '{"tool":"new/tap"}')

    # A cask-side keg never moves. A row with no recorded side does, but only
    # once every layout has answered 404.
    db.execute("UPDATE kegs SET tap_rb_subtree='cask' WHERE name='tool'")
    db.commit()
    run(*upgrade, ok=False)
    assert manifest not in seen, seen
    db.execute("UPDATE kegs SET tap_rb_subtree=NULL WHERE name='tool'")
    db.commit()
    routes[source + "/Casks/tool.rb"] = (403, "")
    run(*upgrade, ok=False)
    assert manifest not in seen, seen
    del routes[source + "/Casks/tool.rb"]
    run(*upgrade, ok=False)
    assert target in seen, seen
    run(*upgrade, "--allow-unpinned", ok=False)
    assert target in seen, seen

    db.execute("UPDATE taps SET commit_sha=NULL WHERE name='new/tap'")
    db.commit()
    refused("malt tap --refresh new/tap")
    db.execute("UPDATE taps SET commit_sha=? WHERE name='new/tap'", (pin,))
    db.commit()

    for status in (403, 200):
        routes[source + "/Formula/tool.rb"] = (status, "unreadable")
        run(*upgrade, ok=False)
        assert manifest not in seen and target not in seen, seen
    del routes[source + "/Formula/tool.rb"]
    refused("malt tap --refresh new/tap")
    assert target in seen, seen
    routes[target] = (403, "")
    assert "--refresh" not in refused("Could not read")
    cask_target = f"/new/tap/raw/{pin}/Casks/tool.rb"
    del routes[target]
    routes[cask_target] = (200, "cask")
    refused("is a cask")
    del routes[cask_target]

    routes[target] = (200, 'version "2.0"\nurl "https://example.invalid/tool.tar.gz"\nsha256 :no_check\n')
    refused("--allow-unpinned")
    # A bulk run skips an opted-out destination, and only that.
    out = run("upgrade", "--formula", "--output-format=ndjson")
    assert '"unsupported"' in out and installed() == keg_old, out
    routes[target] = (200, 'version "2.0"\nurl "https://example.invalid/tool.tar.gz"\nsha256 "junk"\n')
    run("upgrade", "--formula", ok=False)
    assert installed() == keg_old

    pinned_rb = lambda version, url, sha: (200, f'version "{version}"\nurl "{url}"\nsha256 "{sha}"\n')
    archive = "https://example.invalid/tool.tar.gz"
    routes[target] = pinned_rb("0.9", archive, "a" * 64)
    refused("older", "0.9")
    routes[target] = pinned_rb("2.0", "https://example.invalid/tool.dmg", "a" * 64)
    refused("cask-type download")
    assert db.execute("SELECT count(*) FROM casks").fetchone() == (0,)

    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w:gz") as tar:
        info = tarfile.TarInfo("tool")
        info.mode, info.size = 0o755, 3
        tar.addfile(info, io.BytesIO(b"new"))
    digest = hashlib.sha256(data.getvalue()).hexdigest()
    (cache / (digest + ".tar.gz")).write_bytes(data.getvalue())
    # A download that fails, then a verified archive that cannot be extracted.
    routes[target] = pinned_rb("2.0", archive, "b" * 64)
    refused("Failed to install new/tap/tool")
    junk = b"not an archive"
    junk_sha = hashlib.sha256(junk).hexdigest()
    (cache / (junk_sha + ".tar.gz")).write_bytes(junk)
    routes[target] = pinned_rb("2.0", archive, junk_sha)
    refused("Failed to install new/tap/tool")

    routes[target] = pinned_rb("2.0", archive, digest)
    # A move cannot warm the outdated snapshot, so the whole run must not.
    snapshot = base / "cache/outdated.json"
    snapshot.unlink(missing_ok=True)
    out = run("upgrade", "--dry-run", "--output-format=ndjson")
    assert '"would_install"' in out and not snapshot.exists(), out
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
