"""向 teleshell 登錄指令，等使用者同意並執行完，印出結果。

用法：
  run.sh --cwd <目錄> --reason "<一句話>" [--session <名稱>] [--expires-minutes 120] [--timeout-minutes 30] -- <指令>
  run.sh --cwd <目錄> --reason "<一句話>" --file <指令檔>
  run.sh --wait <id>      接回等待
  run.sh --output <id>    印出完整輸出

exit code：0 執行完（看 exit=）｜2 token 問題｜3 登錄被拒｜4 連不上｜5 拒絕｜6 過期｜7 參數錯｜8 取消｜9 停止｜10 結果不明｜11 等待中斷，指令仍在執行或已結束
"""
import argparse
import http.client
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("TELESHELL_URL", "http://127.0.0.1:9880").rstrip("/")
TOKEN_FILE = os.environ.get("TELESHELL_TOKEN_FILE") or os.path.expanduser("~/.teleshell/token")
MAX_LINES, MAX_BYTES = 200, 30_000
UNREACHABLE_SECONDS = float(os.environ.get("TELESHELL_UNREACHABLE_SECONDS", "300"))
RETRY_SECONDS = 3
ENDINGS = {"denied": ("DENIED", 5), "expired": ("EXPIRED", 6), "cancelled": ("CANCELLED", 8), "stopped": ("STOPPED", 9), "interrupted": ("INTERRUPTED", 10)}
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # 本機服務，不走 proxy


class Unreachable(Exception):
    pass


def die(code, message):
    print(message, file=sys.stderr, flush=True)
    sys.exit(code)


def token():
    try:
        with open(TOKEN_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        die(2, f"讀不到 {TOKEN_FILE}。請在 teleshell repo 執行 bun run setup。")


def call(method, path, body=None, timeout=15):
    """回 (HTTP 狀態, JSON)。連不上丟 Unreachable。"""
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(URL + path, data=data, method=method, headers={"x-teleshell-token": token(), "content-type": "application/json"})
    try:
        with OPENER.open(req, timeout=timeout) as res:
            status, raw = res.status, res.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (OSError, http.client.HTTPException) as e:  # 後者：回應傳到一半斷線
        raise Unreachable(str(e)) from e
    try:
        parsed = json.loads(raw)
    except ValueError:
        parsed = {}
    if status == 401:
        die(2, f"teleshell 不接受 {TOKEN_FILE} 的 token。服務可能要重啟才會讀到新的 token。")
    return status, parsed if isinstance(parsed, dict) else {}


def reason_of(body):
    return (body.get("data") or {}).get("reason") or "沒有說明"


def tail(text):
    """最後 200 行、30 KB。回 (文字, 是否截斷)。"""
    lines = text.splitlines(keepends=True)
    kept = "".join(lines[-MAX_LINES:])
    raw = kept.encode()
    if len(raw) > MAX_BYTES:
        kept = raw[-MAX_BYTES:].decode(errors="ignore")
    return kept, len(kept) < len(text)


def fetch_output(rid):
    """完整輸出。讀不到丟 Unreachable，不能讓它看起來像「沒有輸出」。"""
    status, body = call("GET", f"/api/requests/{rid}/output", timeout=30)
    if status == 404:
        die(3, f"teleshell 沒有這筆需求：{rid}")
    if status != 200 or "text" not in body:
        raise Unreachable(f"HTTP {status}")
    return body["text"]


def on_abort(rid):
    """等待被中止就沒有人會讀結果，所以取消還沒同意的需求。已經同意的不受影響，要如實回報。"""
    def abort(signum, _frame):
        for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(s, signal.SIG_IGN)
        try:
            state = call("DELETE", f"/api/requests/{rid}", timeout=5)[1].get("status")
        except Unreachable:
            state = None
        line, code = (f"CANCELLED {rid}", 8) if state == "cancelled" else (f"DETACHED {rid}", 11)
        try:
            os.write(1, f"{line}\n".encode())  # 不用 print：可能正好中斷在另一個 print 裡
        except OSError:
            pass
        os._exit(code)

    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, abort)


def wait(rid):
    down_since = None
    while True:
        try:
            status, body = call("GET", f"/api/requests/{rid}/wait?timeout=50", timeout=65)
        except Unreachable:
            status, body = 0, {}
        if status == 404:
            die(3, f"teleshell 沒有這筆需求：{rid}")
        if status != 200:
            down_since = down_since or time.monotonic()
            if time.monotonic() - down_since >= UNREACHABLE_SECONDS:
                die(4, f"連不上 teleshell（{URL}）。恢復後用 --wait {rid} 接回等待。")
            time.sleep(min(RETRY_SECONDS, UNREACHABLE_SECONDS))
            continue
        down_since = None
        state = body.get("status")
        if state in ("pending", "running"):
            continue
        return finish(rid, state, body)


def finish(rid, state, body):
    if state in ("done", "stopped", "interrupted"):
        try:
            text, cut = tail(fetch_output(rid))
        except Unreachable:
            text, cut = f"（讀不到輸出，用 --output {rid} 再讀一次）\n", False
        if cut:
            print(f"（輸出已截斷，完整內容用 --output {rid}）")
        sys.stdout.write(text if not text or text.endswith("\n") else text + "\n")
    if body.get("note"):
        print(f"說明：{body['note']}")
    if state == "done":
        print(f"DONE {rid} exit={body.get('exitCode')}", flush=True)
        return 0
    word, code = ENDINGS.get(state, ("INTERRUPTED", 10))
    print(f"{word} {rid}", flush=True)
    return code


def session_name():
    try:
        out = subprocess.run(["tmux", "display-message", "-p", "#S"], capture_output=True, text=True, timeout=5)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()[:80]
    except (OSError, subprocess.SubprocessError):
        pass
    return (os.path.basename(os.getcwd()) or "claude")[:80]


class Parser(argparse.ArgumentParser):
    def error(self, message):
        die(7, f"參數錯：{message}\n{__doc__}")


def parse(argv):
    command = None
    if "--" in argv:
        i = argv.index("--")
        argv, command = argv[:i], argv[i + 1:]
    p = Parser(add_help=False, allow_abbrev=False)
    for name in ("--cwd", "--reason", "--session", "--file", "--wait", "--output"):
        p.add_argument(name)
    p.add_argument("--expires-minutes", type=int)
    p.add_argument("--timeout-minutes", type=int)
    a = p.parse_args(argv)
    for rid in (a.wait, a.output):
        if rid is not None and not re.fullmatch(r"[a-z2-7]{12}", rid):
            p.error(f"id 不正確：{rid}")
    if a.wait or a.output:
        return a, None
    if not a.cwd or not a.reason:
        p.error("需要 --cwd 與 --reason")
    if (a.file is None) == (not command):
        p.error("指令用 `-- <指令>` 或 `--file <檔案>` 擇一")
    if a.file is not None:
        try:
            with open(a.file, encoding="utf-8", newline="") as f:
                text = f.read()
        except (OSError, UnicodeDecodeError) as e:
            p.error(f"讀不到指令檔：{e}")
        return a, text[:-1] if text.endswith("\n") else text
    # 一個參數：原樣當指令。多個參數：逐一加引號，意思才不會變。
    return a, command[0] if len(command) == 1 else shlex.join(command)


def main():
    a, command = parse(sys.argv[1:])
    try:
        if a.output:
            sys.stdout.write(fetch_output(a.output))
            return 0
        if a.wait:
            on_abort(a.wait)
            return wait(a.wait)
        body = {"session": a.session or session_name(), "cwd": os.path.abspath(os.path.expanduser(a.cwd)), "command": command, "reason": a.reason}
        if a.expires_minutes is not None:
            body["expiresInMinutes"] = a.expires_minutes
        if a.timeout_minutes is not None:
            body["timeoutMinutes"] = a.timeout_minutes
        status, res = call("POST", "/api/requests", body)
    except Unreachable:
        die(4, f"連不上 teleshell（{URL}）。請使用者確認服務有在執行。")
    if status != 201:
        die(3, f"登錄被拒（HTTP {status}）：{reason_of(res)}")
    rid = res["id"]
    on_abort(rid)
    print(f"REGISTERED {rid} {res.get('url') or URL + '/requests/' + rid}", flush=True)
    return wait(rid)


if __name__ == "__main__":
    sys.exit(main())
