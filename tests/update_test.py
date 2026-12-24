"""Offline loopback tests for cooloo upgrade self-updater."""
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import threading

CLIENT = Path(__file__).resolve().parents[1]
CLI = CLIENT / "cooloo-cli"


class MockServer:
    def __init__(self):
        self.routes = {}
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                item = outer.routes.get(self.path)
                if item is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                code, ctype, body = item
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):
                pass

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base_url(self):
        return f"http://127.0.0.1:{self.port}"

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


def run_upgrade(args, env):
    return subprocess.run(
        [str(CLI), *args],
        env=env,
        input="",
        capture_output=True,
        text=True,
        timeout=20,
    )


def main():
    srv = MockServer()
    try:
        asset_name = "cooloo-cli-test-bin"
        new_binary = b"#!/bin/sh\necho upgraded-cooloo\n"
        new_sha = hashlib.sha256(new_binary).hexdigest()

        with tempfile.TemporaryDirectory(prefix="cooloo-upgrade-test-") as tmp:
            base = Path(tmp)
            target = base / "cooloo-bin"
            original = b"old-binary-content"
            target.write_bytes(original)
            target.chmod(0o644)

            base_env = dict(
                os.environ,
                COOLOO_CONFIG=str(base / "cfg"),
                COOLOO_UPDATE_API=f"{srv.base_url}/latest",
                COOLOO_UPDATE_ASSET=asset_name,
                COOLOO_UPDATE_TARGET=str(target),
            )

            ver_res = run_upgrade(["--json", "version"], base_env)
            assert ver_res.returncode == 0, ver_res
            current_version = json.loads(ver_res.stdout)["binary_version"]
            parts = [int(x) for x in current_version.split(".")]
            parts[-1] += 1
            next_version = ".".join(str(x) for x in parts)

            # 1. Up-to-date check (human + --json)
            srv.routes["/latest"] = (
                200,
                "application/json",
                json.dumps({
                    "draft": False,
                    "tag_name": f"v{current_version}",
                    "html_url": f"{srv.base_url}/releases/v{current_version}",
                    "assets": [],
                }).encode(),
            )
            res = run_upgrade(["upgrade", "--check"], base_env)
            assert res.returncode == 0, res
            assert "up to date" in res.stdout, res.stdout

            res = run_upgrade(["--json", "upgrade", "--check"], base_env)
            assert res.returncode == 0, res
            ev = json.loads(res.stdout)
            assert ev["type"] == "result"
            assert ev["update_available"] is False
            assert ev["updated"] is False

            # 2. Update available (--check only leaves target untouched)
            srv.routes["/latest"] = (
                200,
                "application/json",
                json.dumps({
                    "draft": False,
                    "tag_name": f"v{next_version}",
                    "html_url": f"{srv.base_url}/releases/v{next_version}",
                    "assets": [
                        {"name": asset_name, "browser_download_url": f"{srv.base_url}/dl/{asset_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }).encode(),
            )
            srv.routes[f"/dl/{asset_name}"] = (200, "application/octet-stream", new_binary)
            srv.routes["/dl/SHA256SUMS"] = (200, "text/plain", f"{new_sha}  {asset_name}\n".encode())

            res = run_upgrade(["--json", "upgrade", "--check"], base_env)
            assert res.returncode == 0, res
            ev = json.loads(res.stdout)
            assert ev["update_available"] is True
            assert ev["updated"] is False
            assert ev["latest_version"] == next_version
            assert target.read_bytes() == original

            # 3. SHA-256 mismatch aborts and leaves target unchanged
            srv.routes["/dl/SHA256SUMS"] = (200, "text/plain", f"{'0' * 64}  {asset_name}\n".encode())
            res = run_upgrade(["--json", "upgrade"], base_env)
            assert res.returncode != 0
            ev = json.loads(res.stdout)
            assert ev["type"] == "error" and ev["code"] == "checksum-mismatch", ev
            assert target.read_bytes() == original
            assert not (base / "cooloo-bin.upgrade.part").exists()

            # 4. Missing asset in SHA256SUMS aborts
            srv.routes["/dl/SHA256SUMS"] = (200, "text/plain", f"{new_sha}  other-file\n".encode())
            res = run_upgrade(["--json", "upgrade"], base_env)
            assert res.returncode != 0
            ev = json.loads(res.stdout)
            assert ev["type"] == "error" and ev["code"] == "checksum-missing", ev
            assert target.read_bytes() == original

            # 5. Non-HTTPS rejection for non-loopback API or asset URL
            bad_api_env = dict(base_env, COOLOO_UPDATE_API="http://example.com/latest")
            res = run_upgrade(["--json", "upgrade", "--check"], bad_api_env)
            assert res.returncode != 0
            ev = json.loads(res.stdout)
            assert ev["code"] == "invalid-url", ev

            srv.routes["/latest"] = (
                200,
                "application/json",
                json.dumps({
                    "draft": False,
                    "tag_name": f"v{next_version}",
                    "html_url": f"https://github.com/cooloo-app/client/releases/tag/v{next_version}",
                    "assets": [
                        {"name": asset_name, "browser_download_url": f"http://example.com/{asset_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }).encode(),
            )
            res = run_upgrade(["--json", "upgrade"], base_env)
            assert res.returncode != 0
            ev = json.loads(res.stdout)
            assert ev["code"] == "invalid-url", ev

            # 6. Restore valid metadata + SHA256SUMS and test happy-path replacement
            srv.routes["/latest"] = (
                200,
                "application/json",
                json.dumps({
                    "draft": False,
                    "tag_name": f"v{next_version}",
                    "html_url": f"{srv.base_url}/releases/v{next_version}",
                    "assets": [
                        {"name": asset_name, "browser_download_url": f"{srv.base_url}/dl/{asset_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }).encode(),
            )
            srv.routes["/dl/SHA256SUMS"] = (200, "text/plain", f"{new_sha}  {asset_name}\n".encode())
            res = run_upgrade(["--json", "upgrade"], base_env)
            assert res.returncode == 0, res
            ev = json.loads(res.stdout)
            assert ev["update_available"] is True and ev["updated"] is True
            assert target.read_bytes() == new_binary
            assert (stat.S_IMODE(target.stat().st_mode) & 0o755) == 0o755
            assert not (base / "cooloo-bin.upgrade.part").exists()

            # 7. Pip/pipx _bin/manifest.json guard blocks without --force, succeeds with --force
            pip_bin_dir = base / "site-packages/cooloo/_bin"
            pip_bin_dir.mkdir(parents=True)
            pip_target = pip_bin_dir / "cooloo"
            pip_target.write_bytes(original)
            (pip_bin_dir / "manifest.json").write_text("{}")
            pip_env = dict(base_env, COOLOO_UPDATE_TARGET=str(pip_target))

            res = run_upgrade(["--json", "upgrade"], pip_env)
            assert res.returncode != 0
            ev = json.loads(res.stdout)
            assert ev["code"] == "managed-by-python", ev
            assert pip_target.read_bytes() == original

            res = run_upgrade(["--json", "upgrade", "--force"], pip_env)
            assert res.returncode == 0, res
            ev = json.loads(res.stdout)
            assert ev["updated"] is True
            assert pip_target.read_bytes() == new_binary

            assert not (base / "cfg").exists(), "upgrade must not create identity/config files"
    finally:
        srv.close()

    print("PASS: cooloo upgrade offline loopback tests")


if __name__ == "__main__":
    main()
