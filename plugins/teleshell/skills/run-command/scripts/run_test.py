"""python3 run_test.py。用假的 teleshell，不碰正式服務。"""
import json
import os
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
RID = "abcdefghijkl"
TOKEN = "tok-" + os.urandom(8).hex()  # 隨機，才不會誤中別的程序的參數


class Fake:
    def __init__(self, waits=(), post=(201, {"id": RID, "url": "https://x.test/requests/" + RID}), output="", output_status=200, delete="cancelled", cut_output=False):
        self.calls, waits = [], list(waits)
        fake = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def handle_any(self):
                n = int(self.headers.get("content-length") or 0)
                body = json.loads(self.rfile.read(n)) if n else None
                fake.calls.append((self.command, self.path, body, self.headers.get("x-teleshell-token")))
                if self.command == "POST":
                    code, res = post
                elif self.path.endswith("/output"):
                    code, res = output_status, {"text": output, "truncated": False}
                elif "/wait" in self.path:
                    item = waits.pop(0) if waits else "hang"
                    if item == "hang":
                        time.sleep(3)
                        item = {"status": "pending"}
                    code, res = item if isinstance(item, tuple) else (200, item)
                else:
                    code, res = 200, {"status": delete}
                data = json.dumps(res).encode()
                try:
                    self.send_response(code)
                    self.send_header("content-length", str(len(data) + (50 if cut_output and self.path.endswith("/output") else 0)))
                    self.end_headers()
                    self.wfile.write(data)
                except OSError:
                    pass
            do_GET = do_POST = do_DELETE = handle_any

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"


class RunTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.token = os.path.join(self.dir, "token")
        with open(self.token, "w") as f:
            f.write(TOKEN + "\n")

    def env(self, url, **extra):
        return {**os.environ, "TELESHELL_URL": url, "TELESHELL_TOKEN_FILE": self.token, "http_proxy": "http://127.0.0.1:1", **extra}

    def run_cli(self, fake, *args, **extra):
        url = fake.url if isinstance(fake, Fake) else fake
        return subprocess.run(["bash", os.path.join(HERE, "run.sh"), *args], env=self.env(url, **extra), capture_output=True, text=True, timeout=30, cwd=self.dir)

    def submit(self, fake, *cmd, **extra):
        return self.run_cli(fake, "--cwd", "/tmp", "--reason", "原因", "--session", "s", "--", *cmd, **extra)

    def test_done(self):
        f = Fake([{"status": "pending"}, {"status": "running"}, {"status": "done", "exitCode": 3}], output="hi\n沒換行")
        r = self.submit(f, "git", "pull", "--ff-only")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, f"REGISTERED {RID} https://x.test/requests/{RID}\nhi\n沒換行\nDONE {RID} exit=3\n")
        self.assertEqual(f.calls[0], ("POST", "/api/requests", {"session": "s", "cwd": "/tmp", "command": "git pull --ff-only", "reason": "原因"}, TOKEN))

    def test_endings(self):
        for state, (word, code) in {"denied": ("DENIED", 5), "expired": ("EXPIRED", 6), "cancelled": ("CANCELLED", 8), "stopped": ("STOPPED", 9), "interrupted": ("INTERRUPTED", 10)}.items():
            r = self.submit(Fake([{"status": state, "note": "為什麼"}]), "ls")
            self.assertEqual((r.returncode, r.stdout.splitlines()[-2:]), (code, ["說明：為什麼", f"{word} {RID}"]), state)

    def test_quoting(self):
        for argv, want in [(["echo a | wc"], "echo a | wc"), (["echo", "a b", "$HOME", "*.txt"], "echo 'a b' '$HOME' '*.txt'"), (["git", "log", "--", "x"], "git log -- x")]:
            f = Fake([{"status": "denied"}])
            self.submit(f, *argv)
            self.assertEqual(f.calls[0][2]["command"], want)

    def test_file(self):
        text = "echo \"$x\" 'y'\r\n\techo 中文\n"
        path = os.path.join(self.dir, "cmd")
        with open(path, "w", newline="") as fh:
            fh.write(text + "\n")
        f = Fake([{"status": "denied"}])
        self.run_cli(f, "--cwd", ".", "--reason", "r", "--file", path, "--expires-minutes", "5", "--timeout-minutes", "6")
        body = f.calls[0][2]
        self.assertEqual((body["command"], body["cwd"], body["expiresInMinutes"], body["timeoutMinutes"]), (text, os.path.realpath(self.dir), 5, 6))

    def test_bad_args(self):
        for args in [[], ["--cwd", "/tmp", "--reason", "r"], ["--cwd", "/tmp", "--", "ls"], ["--cwd", "/tmp", "--reason", "r", "--file", "/nope"], ["--wait", "../x"], ["--cwd", "/tmp", "--reason", "r", "--expires-minutes", "x", "--", "ls"], ["--cwd", "/tmp", "--reason", "r", "--bogus", "1", "--", "ls"], ["--cwd", "/tmp", "--reason", "r", "--"]]:
            f = Fake()
            r = self.run_cli(f, *args)
            self.assertEqual((r.returncode, f.calls), (7, []), args)

    def test_errors(self):
        r = self.submit(Fake(post=(400, {"data": {"reason": "teleshell 不支援 sudo"}})), "sudo ls")
        self.assertEqual(r.returncode, 3); self.assertIn("不支援 sudo", r.stderr)
        self.assertEqual(self.submit(Fake(post=(401, {})), "ls").returncode, 2)
        self.assertEqual(self.submit("http://127.0.0.1:1", "ls").returncode, 4)
        self.assertEqual(self.submit(Fake([(404, {})]), "ls").returncode, 3)
        self.assertEqual(self.submit(Fake([(502, {})] * 50), "ls", TELESHELL_UNREACHABLE_SECONDS="0.2").returncode, 4)
        self.token = "/nonexistent"
        self.assertEqual(self.submit(Fake(), "ls").returncode, 2)

    def test_temporary_outage_recovers(self):
        r = self.submit(Fake([(502, {}), {"status": "done", "exitCode": 0}]), "ls")
        self.assertEqual(r.returncode, 0)

    def test_truncation_and_full_output(self):
        full = "".join(f"line {i}\n" for i in range(5000))
        r = self.submit(Fake([{"status": "done", "exitCode": 0}], output=full), "ls")
        out = r.stdout.splitlines()
        self.assertEqual(len(out), 203); self.assertIn("已截斷", out[1]); self.assertEqual(out[-2], "line 4999")
        r = self.submit(Fake([{"status": "done", "exitCode": 0}], output="中" * 50_000), "ls")
        self.assertLess(len(r.stdout.encode()), 31_000)
        self.assertEqual(self.run_cli(Fake(output=full), "--output", RID).stdout, full)

    def test_wait_reattach(self):
        r = self.run_cli(Fake([{"status": "done", "exitCode": 0}], output="x\n"), "--wait", RID)
        self.assertEqual((r.returncode, r.stdout), (0, f"x\nDONE {RID} exit=0\n"))

    def test_abort_cancels_and_token_not_in_ps(self):
        for sig in (signal.SIGTERM, signal.SIGHUP):
            f = Fake()
            p = subprocess.Popen(["bash", os.path.join(HERE, "run.sh"), "--cwd", "/tmp", "--reason", "r", "--", "ls"], env=self.env(f.url), stdout=subprocess.PIPE, text=True)
            self.addCleanup(p.kill)
            self.assertTrue(p.stdout.readline().startswith("REGISTERED"))
            self.assertNotIn(TOKEN, subprocess.run(["ps", "-axo", "args"], capture_output=True, text=True).stdout)
            p.send_signal(sig)
            self.assertEqual(p.wait(5), 8)
            self.assertEqual(p.stdout.read(), f"CANCELLED {RID}\n")
            p.stdout.close()
            self.assertIn(("DELETE", f"/api/requests/{RID}", None, TOKEN), f.calls)

    def test_abort_after_approval_is_not_cancelled(self):
        for args in (["--cwd", "/tmp", "--reason", "r", "--", "ls"], ["--wait", RID]):
            f = Fake(delete="running")
            p = subprocess.Popen(["bash", os.path.join(HERE, "run.sh"), *args], env=self.env(f.url), stdout=subprocess.PIPE, text=True)
            self.addCleanup(p.kill)
            deadline = time.monotonic() + 5
            while not any("/wait" in c[1] for c in f.calls) and time.monotonic() < deadline:
                time.sleep(0.02)
            p.send_signal(signal.SIGTERM)
            self.assertEqual(p.wait(5), 11)
            self.assertEqual(p.stdout.read().splitlines()[-1], f"DETACHED {RID}")
            p.stdout.close()

    def test_unreadable_output_is_reported(self):
        done = {"status": "done", "exitCode": 0}
        for kw in ({"output_status": 500}, {"cut_output": True}):
            r = self.submit(Fake([done], **kw), "ls")
            self.assertEqual((r.returncode, r.stdout.splitlines()[-1]), (0, f"DONE {RID} exit=0"), r.stderr)
            self.assertIn("讀不到輸出", r.stdout)
            self.assertEqual(self.run_cli(Fake(**kw), "--output", RID).returncode, 4)
        self.assertEqual(self.run_cli(Fake(output_status=404), "--output", RID).returncode, 3)


if __name__ == "__main__":
    unittest.main()
