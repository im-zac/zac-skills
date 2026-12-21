#!/usr/bin/env bash
# sm.sh 的測試：用假 claude 和真的 tmux，不花 token。執行：bash tests/sm_test.sh
# tmux session 一律用 sm-t- 開頭，cleanup 只關這個前綴。
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
SM="$ROOT/skills/session-manager/scripts/sm.sh"
TMP=$(cd "$(mktemp -d)" && pwd -P)
export SM_SESSIONS_DIR="$TMP/sessions" SM_STATE_DIR="$TMP/state" SM_CLAUDE_JSON="$TMP/claude.json"
export SM_CLAUDE_BIN="$ROOT/tests/fake-claude.sh" FAKE_LOG_DIR="$TMP/log" SM_WAIT_SECS=5
export SM_PASS_ENV="SM_SESSIONS_DIR FAKE_LOG_DIR FAKE_EXIT"
unset SM_NODE_BIN SM_UNSET_ENV SM_GH_BIN SM_NOW SM_MANAGER_NAME
JSONL="$SM_STATE_DIR/sessions.jsonl"
mkdir -p "$SM_SESSIONS_DIR" "$FAKE_LOG_DIR"
echo '{"projects":{}}' > "$SM_CLAUDE_JSON"

REPO="$TMP/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
PLAIN="$TMP/plain"; mkdir -p "$PLAIN"

pass=0; fail=0
t() { local name="$1"; shift; if "$@"; then pass=$((pass + 1)); echo "ok   $name"; else fail=$((fail + 1)); echo "FAIL $name"; fi; }
code() { local want="$1"; shift; "$@" >/dev/null 2>&1; [ "$?" -eq "$want" ]; }
cleanup() {
  local s
  for s in $(tmux ls -F '#{session_name}' 2>/dev/null | grep '^sm-t-'); do tmux kill-session -t "=$s"; done
  pkill -f "$ROOT/tests/fake-claude.sh" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
argpair() { awk -v f="$2" -v v="$3" 'prev == f && $0 == v { found = 1 } { prev = $0 } END { exit !found }' "$1"; }
trust_repo() { jq -n --arg p "$REPO" '{projects: {($p): {hasTrustDialogAccepted: true}}}' > "$SM_CLAUDE_JSON"; }
st() { "$SM" state "$1" | jq -r "$2"; }
lines() { grep -c . "$JSONL" 2>/dev/null || echo 0; }
ps_start=$(LC_ALL=C TZ=UTC ps -o lstart= -p $$)

# --- uuid / trust ---
u=$("$SM" uuid)
t "uuid 是小寫 36 字元" [ "$(printf '%s' "$u" | grep -cE '^[0-9a-f-]{36}$')" = 1 ]
t "未信任的 repo 回 2" code 2 "$SM" trust "$REPO"
t "非 git 目錄回 not-git" [ "$("$SM" trust "$PLAIN")" = "not-git" ]
trust_repo
t "已信任的 repo 回 trusted" [ "$("$SM" trust "$REPO")" = "trusted" ]

# --- byname 忽略 pid 已死或被重用的項目 ---
echo '{"pid": 999999, "sessionId": "dead-id", "name": "sm-t-dead", "cwd": "/"}' > "$SM_SESSIONS_DIR/999999.json"
t "byname 找不到 pid 已死的項目" code 6 "$SM" byname sm-t-dead
echo "{\"pid\": $$, \"procStart\": \"Thu Jan  1 00:00:00 2020\", \"sessionId\": \"reused-id\", \"name\": \"sm-t-reused\", \"cwd\": \"/\"}" > "$SM_SESSIONS_DIR/1.json"
t "byname 找不到 procStart 不同的項目" code 6 "$SM" byname sm-t-reused

# --- spawn ---
PROMPT="$TMP/prompt.txt"
printf '/managed-session start session-manager sm-t-a\n任務：修 "引號" 與 $HOME 與 `反引號` 的 bug\n' > "$PROMPT"
t "名稱有大寫或底線回 1" code 1 "$SM" spawn Bad_Name "$REPO" "$PROMPT"
echo '{"projects":{}}' > "$SM_CLAUDE_JSON"
t "未信任的 repo 不能 spawn（回 2）" code 2 "$SM" spawn sm-t-a "$REPO" "$PROMPT"
t "未信任時沒有建立 tmux session" code 1 tmux has-session -t "=sm-t-a"
t "失敗的 spawn 不寫 sessions.jsonl" [ "$(lines)" = 0 ]
trust_repo
out=$("$SM" spawn --task "修 bug" sm-t-a "$REPO" "$PROMPT" sonnet high)
A_ID=$(printf '%s' "$out" | jq -r '.sessionId')
WT="$REPO/.claude/worktrees/sm-t-a"
t "spawn 回傳 worktree 的 cwd" [ "$(printf '%s' "$out" | jq -r '.cwd')" = "$WT" ]
t "spawn 回傳 repo 根目錄" [ "$(printf '%s' "$out" | jq -r '.repo')" = "$REPO" ]
t "tmux session 已建立" tmux has-session -t "=sm-t-a"
t "claude 收到 -w -n --session-id" [ "$(sed -n 1,6p "$FAKE_LOG_DIR/sm-t-a.args" | tr '\n' ' ')" = "-w sm-t-a -n sm-t-a --session-id $A_ID " ]
t "prompt 原樣送達（換行、引號、\$、反引號）" [ "$(cat "$FAKE_LOG_DIR/sm-t-a.prompt")" = "$(cat "$PROMPT")" ]
t "spawn 帶 --model 與 --effort" argpair "$FAKE_LOG_DIR/sm-t-a.args" --model sonnet
t "spawn 的 --effort 值正確" argpair "$FAKE_LOG_DIR/sm-t-a.args" --effort high
t "spawn 寫一行 spawn 事件" [ "$(jq -r '.event' "$JSONL")" = "spawn" ]
t "spawn 事件有 sessionId、cwd、model、effort、task" [ "$(jq -r '[.sessionId, .cwd, .model, .effort, .task] | join("|")' "$JSONL")" = "$A_ID|$WT|sonnet|high|修 bug" ]
t "state 是 running" [ "$(st sm-t-a .state)" = "running" ]
t "byname 找得到" [ "$("$SM" byname sm-t-a | jq -r '.sessionId')" = "$A_ID" ]
jq -n --argjson pid $$ --arg ps "$ps_start" '{pid: $pid, procStart: $ps, sessionId: "dup-id", name: "sm-t-a", cwd: "/"}' > "$SM_SESSIONS_DIR/2.json"
t "兩個活著的同名項目時 byname 回 8" code 8 "$SM" byname sm-t-a
rm -f "$SM_SESSIONS_DIR/2.json"
t "sessions.jsonl 裡還沒 close 的名稱再 spawn 回 10" code 10 "$SM" spawn sm-t-a "$PLAIN" "$PROMPT"
"$SM" spawn sm-t-e "$REPO" "$PROMPT" "" low >/dev/null
t "模型留空時只帶 --effort" [ "$(grep -c '^--model$' "$FAKE_LOG_DIR/sm-t-e.args")" = 0 ] && argpair "$FAKE_LOG_DIR/sm-t-e.args" --effort low
t "模型留空時 spawn 事件不寫 model" [ "$(st sm-t-e '.model // "none"')" = "none" ]
t "effort 值不在清單裡時回 1" code 1 "$SM" spawn sm-t-bad "$REPO" "$PROMPT" sonnet huge
t "模型名稱有空白時回 1" code 1 "$SM" spawn sm-t-bad "$REPO" "$PROMPT" "so net"
t "參數錯誤時沒有建立 tmux session" code 1 tmux has-session -t "=sm-t-bad"
out=$("$SM" spawn sm-t-plain "$PLAIN" "$PROMPT")
t "非 git 目錄不加 -w" [ "$(sed -n 1p "$FAKE_LOG_DIR/sm-t-plain.args")" = "-n" ]
t "非 git 目錄的 cwd 就是該目錄" [ "$(printf '%s' "$out" | jq -r '.cwd')" = "$PLAIN" ]
n=$(lines)
err=$(FAKE_EXIT=1 "$SM" spawn sm-t-early "$REPO" "$PROMPT" 2>&1 >/dev/null); rc=$?
t "claude 立刻結束時回 4" [ "$rc" -eq 4 ]
t "錯誤訊息附上 pane 畫面" [ "$(printf '%s' "$err" | grep -c '\[sm\] claude exited')" -ge 1 ]
t "逾時的 spawn 不寫事件" [ "$(lines)" = "$n" ]
out=$("$SM" spawn --no-worktree sm-t-nw "$REPO" "$PROMPT")
t "--no-worktree 不帶 -w" [ "$(sed -n 1p "$FAKE_LOG_DIR/sm-t-nw.args")" = "-n" ]
t "--no-worktree 的 cwd 是 repo 根目錄" [ "$(printf '%s' "$out" | jq -r '.cwd')" = "$REPO" ]

# --- stop ---
t "stop 回 stopped" [ "$("$SM" stop sm-t-a)" = "stopped" ]
t "stop 後 tmux session 不在" code 1 tmux has-session -t "=sm-t-a"
t "stop 後 worktree 還在" [ -d "$WT" ]
t "stop 不寫事件" [ "$(jq -r '.event' "$JSONL" | grep -c stop)" = 0 ]
t "沒經過 archive 就結束的 session 算 lost" [ "$(st sm-t-a .state)" = "lost" ]
t "對已結束的 session 再 stop 也成功" [ "$("$SM" stop sm-t-a)" = "stopped" ]
"$SM" stop sm-t-early >/dev/null
t "stop 會關掉沒寫進 sessions.jsonl 的 manager tmux session" code 1 tmux has-session -t "=sm-t-early"
tmux new-session -d -s sm-t-foreign
"$SM" stop sm-t-foreign >/dev/null 2>&1
t "stop 不關使用者自己開的同名 tmux session" tmux has-session -t "=sm-t-foreign"
tmux kill-session -t "=sm-t-foreign"

# --- lost 的 session 可以 resume（沒有交接） ---
t "lost 的 resume prompt 說沒有交接" [ "$("$SM" resume sm-t-a --prompt-only | grep -c '交接：沒有')" = 1 ]
out=$("$SM" resume sm-t-a)
t "resume 回傳同一個 sessionId" [ "$(printf '%s' "$out" | jq -r '.sessionId')" = "$A_ID" ]
t "claude 收到 -r <id> -n <name>" [ "$(sed -n 1,4p "$FAKE_LOG_DIR/sm-t-a.args" | tr '\n' ' ')" = "-r $A_ID -n sm-t-a " ]
t "resume 沿用 spawn 的模型" argpair "$FAKE_LOG_DIR/sm-t-a.args" --model sonnet
t "resume 沿用 spawn 的 effort" argpair "$FAKE_LOG_DIR/sm-t-a.args" --effort high
t "resume 寫 resume 事件" [ "$(tail -n 1 "$JSONL" | jq -r '.event')" = "resume" ]
t "還在執行時再 resume 回 7" code 7 "$SM" resume sm-t-a
"$SM" stop sm-t-a >/dev/null
t "resume 後又當掉，仍保有 sessionId、cwd、model" [ "$(st sm-t-a '[.state, .sessionId, .cwd, .model, .effort] | join("|")')" = "lost|$A_ID|$WT|sonnet|high" ]
"$SM" resume sm-t-a >/dev/null

# --- archive ---
t "沒有 archive-request 就交接回 11" code 11 "$SM" record archive sm-t-a --handoff "$PROMPT" --req abcd
t "--req 格式錯誤回 1" code 1 "$SM" record archive-request sm-t-a --req 'A B'
"$SM" record archive-request sm-t-a --req req-1 >/dev/null
t "state 記下 archiveRequest" [ "$(st sm-t-a .archiveRequest.req)" = "req-1" ]
HO="$TMP/handoff.json"
cat > "$HO" <<'EOF'
{"now":"等 PR #12 的 CI，\"引號\" 與 $HOME","next":"CI 綠了就 merge\n第二行","restart":[{"kind":"monitor","label":"PR 12 CI","restart":"Monitor：gh pr checks 12 --watch"}],"worklog":"https://claude.ai/artifact/wl","wake":{"at":"2030-01-02T03:04:05Z","reason":"等 CI"}}
EOF
t "process 還在執行時 record archive 回 7" code 7 "$SM" record archive sm-t-a --handoff "$HO" --req req-1
"$SM" stop sm-t-a >/dev/null
t "req 不符時回 11" code 11 "$SM" record archive sm-t-a --handoff "$HO" --req req-0
echo '{"now": 1}' > "$TMP/bad.json"
t "交接檔缺 now、next 時回 1" code 1 "$SM" record archive sm-t-a --handoff "$TMP/bad.json" --req req-1
"$SM" resume sm-t-a >/dev/null
t "resume 清掉沒完成的 archive-request" [ "$(st sm-t-a '.archiveRequest // "none"')" = "none" ]
"$SM" record archive-request sm-t-a --req req-1 >/dev/null
n=$(lines)
t "--check 在 process 還活著時也能檢查" [ "$("$SM" record archive sm-t-a --handoff "$HO" --req req-1 --check)" = ok ]
t "--check 交接格式錯誤時回 1" code 1 "$SM" record archive sm-t-a --handoff "$TMP/bad.json" --req req-1 --check
t "--check 不寫事件" [ "$(lines)" = "$n" ]
"$SM" stop sm-t-a >/dev/null
"$SM" record archive sm-t-a --handoff "$HO" --req req-1 >/dev/null
t "archive 後 state 是 archived" [ "$(st sm-t-a .state)" = "archived" ]
t "交接的 worklog 寫到頂層" [ "$(st sm-t-a .worklog)" = "https://claude.ai/artifact/wl" ]
t "交接的 wake 寫到頂層" [ "$(st sm-t-a .wake.at)" = "2030-01-02T03:04:05Z" ]
t "archive 清掉 archiveRequest" [ "$(st sm-t-a '.archiveRequest // "none"')" = "none" ]
t "archive 保留 sessionId、model" [ "$(st sm-t-a '[.sessionId, .model] | join("|")')" = "$A_ID|sonnet" ]
RP=$("$SM" resume sm-t-a --prompt-only)
t "resume prompt 第一行是子 skill 指令" [ "$(printf '%s\n' "$RP" | sed -n 1p)" = "$("$SM" child-cmd) resume session-manager sm-t-a" ]
t "狀態目錄只有本人能讀寫" [ "$(stat -f %Lp "$SM_STATE_DIR")" = 700 ] && [ "$(stat -f %Lp "$SM_STATE_DIR/launch")" = 700 ]
t "resume prompt 帶現況（引號、\$ 原樣）" [ "$(printf '%s\n' "$RP" | grep -cF '現況：等 PR #12 的 CI，"引號" 與 $HOME')" = 1 ]
t "resume prompt 帶下一步" [ "$(printf '%s\n' "$RP" | grep -cF '下一步：CI 綠了就 merge')" = 1 ]
t "resume prompt 帶背景工作" [ "$(printf '%s\n' "$RP" | grep -cF '1. [monitor] PR 12 CI：Monitor：gh pr checks 12 --watch')" = 1 ]
t "resume prompt 帶 worklog" [ "$(printf '%s\n' "$RP" | grep -cF 'worklog：https://claude.ai/artifact/wl')" = 1 ]

# --- wake ---
t "wakes 列出喚醒時間" [ "$("$SM" wakes | jq -r 'select(.name == "sm-t-a") | .at')" = "2030-01-02T03:04:05Z" ]
t "還沒到的喚醒 due 是 false" [ "$(SM_NOW=2030-01-01T00:00:00Z "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .due')" = false ]
t "89 秒後就到的喚醒算 due" [ "$(SM_NOW=2030-01-02T03:02:36Z "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .due')" = true ]
t "90 秒後才到的喚醒不算 due" [ "$(SM_NOW=2030-01-02T03:02:35Z "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .due')" = false ]
t "過了的喚醒 due 是 true" [ "$(SM_NOW=2030-01-02T03:04:05Z "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .due')" = true ]
t "cron 是 UTC 轉成本地時區（Asia/Taipei +8）" [ "$(TZ=Asia/Taipei "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .cron')" = "4 11 2 1 *" ]
t "cron 跨日也對（America/Los_Angeles -8）" [ "$(TZ=America/Los_Angeles "$SM" wakes | jq -r 'select(.name == "sm-t-a") | .cron')" = "4 19 1 1 *" ]
t "--if-wake 時間不符時回 11" code 11 "$SM" resume sm-t-a --if-wake 2030-01-02T03:04:06Z
t "時間格式錯誤時回 1" code 1 "$SM" record wake sm-t-a --at "2030-01-02 03:04"
"$SM" record wake sm-t-a --at 2031-05-06T07:08:09Z --reason "改期" >/dev/null
t "record wake 改喚醒時間" [ "$(st sm-t-a '[.wake.at, .wake.reason] | join("|")')" = "2031-05-06T07:08:09Z|改期" ]
"$SM" record wake-failed sm-t-a --reason "cwd 不見了" >/dev/null
t "wake-failed 後仍是 archived" [ "$(st sm-t-a .state)" = "archived" ]
t "wake-failed 不蓋掉交接" [ "$(st sm-t-a .handoff.next | head -n 1)" = "CI 綠了就 merge" ]
t "wake-failed 清掉喚醒時間" [ "$(st sm-t-a '.wake // "none"')" = "none" ]
t "wake-failed 後 wakes 不再列出" [ "$("$SM" wakes | grep -c sm-t-a)" = 0 ]
"$SM" record wake sm-t-a --at 2030-01-02T03:04:05Z >/dev/null
out=$("$SM" resume sm-t-a --if-wake 2030-01-02T03:04:05Z)
t "--if-wake 時間相符時 resume" [ "$(printf '%s' "$out" | jq -r '.sessionId')" = "$A_ID" ]
t "resume 後清掉交接與喚醒" [ "$(st sm-t-a '[(.handoff // "none"), (.wake // "none")] | join("|")')" = "none|none" ]
t "resume 後 worklog 保留" [ "$(st sm-t-a .worklog)" = "https://claude.ai/artifact/wl" ]
t "已 running 時同一個 --if-wake 回 11（不重複叫回）" code 11 "$SM" resume sm-t-a --if-wake 2030-01-02T03:04:05Z
t "running 時不能 record wake" code 11 "$SM" record wake sm-t-a --at 2030-01-02T03:04:05Z

# --- 強制 archive（沒有交接）與 close ---
"$SM" stop sm-t-a >/dev/null
"$SM" record archive sm-t-a --wake 2030-02-02T00:00:00Z >/dev/null
t "沒有交接的 archive 也可以，喚醒時間照記" [ "$(st sm-t-a '[.state, (.handoff // "none"), .wake.at] | join("|")')" = "archived|none|2030-02-02T00:00:00Z" ]
"$SM" record close sm-t-a --reason "任務完成" >/dev/null
t "close 帶 --reason 時記進事件" [ "$(tail -n 1 "$SM_STATE_DIR/sessions.jsonl" | jq -r '[.event, .reason] | join("|")')" = "close|任務完成" ]
t "close 後 state 是 closed" [ "$(st sm-t-a .state)" = "closed" ]
t "close 後 wakes 不列出" [ "$("$SM" wakes | grep -c sm-t-a)" = 0 ]
t "closed 的 session 不能 resume" code 11 "$SM" resume sm-t-a
t "再 close 一次回 11" code 11 "$SM" record close sm-t-a
t "list 預設不列 closed" [ "$("$SM" list --json | jq -r 'select(.name == "sm-t-a") | .name' | grep -c .)" = 0 ]
t "list --all 列出 closed" [ "$("$SM" list --all --json | jq -r 'select(.name == "sm-t-a") | .state')" = "closed" ]
t "list 印表頭" [ "$("$SM" list | sed -n 1p | awk '{print $1, $2}')" = "NAME STATE" ]
rm -rf "$WT"; git -C "$REPO" worktree prune
"$SM" spawn sm-t-a "$PLAIN" "$PROMPT" >/dev/null
t "close 後同名的新 session 不繼承舊欄位" [ "$(st sm-t-a '[.cwd, (.model // "none"), (.worklog // "none")] | join("|")')" = "$PLAIN|none|none" ]
t "close 後同名 spawn 是新的 sessionId" [ "$(st sm-t-a .sessionId)" != "$A_ID" ]
t "還活著時 record close 回 7" code 7 "$SM" record close sm-t-a
t "沒有紀錄的名稱回 12" code 12 "$SM" state sm-t-nope
t "壞掉的行會被略過" bash -c 'echo "not json" >> "$1"; "$2" state sm-t-a >/dev/null' _ "$JSONL" "$SM"

# --- import ---
IMP="$TMP/import.jsonl"
printf '%s\n' '{"at":"2026-12-21T09:00:00Z","event":"archive","name":"sm-t-old","sessionId":"old-id","cwd":"/tmp","model":"opus","effort":"high","handoff":{"now":"n","next":"x","restart":[]},"worklog":"https://claude.ai/artifact/o"}' '{"event":"archive","name":"sm-t-old2","sessionId":"old2","cwd":"/tmp"}' > "$IMP"
printf '%s\n' '{"event":"archive","name":"sm-t-x","cwd":"/tmp"}' > "$TMP/bad-import.jsonl"
n=$(lines)
t "缺 sessionId 的 import 回 1" code 1 "$SM" import "$TMP/bad-import.jsonl"
t "import 失敗時什麼都沒寫" [ "$(lines)" = "$n" ]
t "import 印筆數" [ "$("$SM" import "$IMP")" = "imported 2" ]
t "import 保留原本的 at" [ "$(st sm-t-old .since)" = "2026-12-21T09:00:00Z" ]
t "import 進來的是 archived" [ "$(st sm-t-old2 .state)" = "archived" ]
t "import 進來的交接可以 resume" [ "$("$SM" resume sm-t-old --prompt-only | grep -c '現況：n')" = 1 ]
t "同名再 import 回 10" code 10 "$SM" import "$IMP"

# --- convert-orchestrator：舊總表匯出轉 import 檔 ---
OS="$TMP/old-sessions.txt"; OR="$TMP/old-reports.txt"
cat > "$OS" <<'EOF2'
{"notice":"n","id":"sm-t-fresh","data":{"sessionId":"f-id","cwd":"/tmp","repo":"/tmp","model":"opus","effort":"high","lifecycle":"archived","archiveRequestedAt":"2026-12-01T00:00:00Z","archivedAt":"2026-12-01T00:01:00Z"},"version":3}
{"notice":"n","id":"sm-t-stale","data":{"sessionId":"s-id","cwd":"/tmp","lifecycle":"archived","archiveRequestedAt":"2026-12-02T00:00:00Z","archivedAt":"2026-12-02T00:01:00Z"},"version":3}
{"notice":"n","id":"sm-t-none","data":{"sessionId":"n-id","cwd":"/tmp","lifecycle":"lost","spawnedAt":"2026-12-03T00:00:00Z"},"version":3}
{"notice":"n","id":"sm-t-run","data":{"sessionId":"r-id","cwd":"/tmp","lifecycle":"running"},"version":3}
{"notice":"n","id":"sm-t-closed","data":{"sessionId":"c-id","cwd":"/tmp","lifecycle":"closed"},"version":3}
EOF2
cat > "$OR" <<'EOF2'
{"notice":"n","id":"sm-t-fresh","data":{"status":"active","handoff":{"writtenAt":"2026-12-01T00:00:30Z","now":"在跑 CI","next":"merge","restart":[{"kind":"monitor","label":"CI","restart":"Monitor：gh pr checks 1"}]},"links":[{"label":"PR","url":"https://github.com/x/1"},{"label":"工作紀錄","url":"https://claude.ai/artifact/fresh"}]},"version":5}
{"notice":"n","id":"sm-t-stale","data":{"status":"waiting","handoff":{"writtenAt":"2026-12-01T23:00:00Z","now":"舊現況","next":"舊下一步","restart":[{"kind":"shell","label":"x","restart":"y"}]}},"version":5}
{"notice":"n","id":"sm-t-none","data":{"status":"active","statusText":"做到一半"},"version":5}
EOF2
CV=$("$SM" convert-orchestrator "$OS" "$OR" 2>"$TMP/cv.err")
cv() { printf '%s\n' "$CV" | jq -r --arg n "$1" "select(.name == \$n) | $2"; }
t "convert 只轉 archived 與 lost" [ "$(printf '%s\n' "$CV" | jq -r .name | tr '\n' ' ')" = "sm-t-fresh sm-t-stale sm-t-none " ]
t "convert 在 stderr 列出略過的 running" [ "$(grep -c 'sm-t-run' "$TMP/cv.err")" = 1 ]
t "新的交接原樣沿用，含背景工作" [ "$(cv sm-t-fresh '[.handoff.now, .handoff.next, (.handoff.restart | length)] | join("|")')" = "在跑 CI|merge|1" ]
t "worklog 認舊標籤「工作紀錄」" [ "$(cv sm-t-fresh .worklog)" = "https://claude.ai/artifact/fresh" ]
t "at 用 archivedAt，model、effort 帶過來" [ "$(cv sm-t-fresh '[.at, .model, .effort] | join("|")')" = "2026-12-01T00:01:00Z|opus|high" ]
t "比 archive 請求早的交接標成可能過時" [ "$(cv sm-t-stale '.handoff.now' | grep -c '可能過時')" = 1 ]
t "過時的交接不重啟背景工作" [ "$(cv sm-t-stale '.handoff.restart | length')" = 0 ]
t "沒有交接時寫最後回報" [ "$(cv sm-t-none '.handoff.now' | grep -c '做到一半')" = 1 ]
t "沒有 archivedAt 時 at 用 spawnedAt" [ "$(cv sm-t-none .at)" = "2026-12-03T00:00:00Z" ]
printf '%s\n' "$CV" > "$TMP/cv.jsonl"
t "convert 的輸出可以直接 import" [ "$("$SM" import "$TMP/cv.jsonl")" = "imported 3" ]

# --- child-cmd：依安裝方式印出子 skill 的指令 ---
PL="$TMP/plugins/cache/m/session-manager/1.0.0"
mkdir -p "$PL/.claude-plugin" "$PL/skills/session-manager/scripts"
cp "$SM" "$PL/skills/session-manager/scripts/sm.sh"
echo '{"name": "session-manager"}' > "$PL/.claude-plugin/plugin.json"
t "plugin 安裝時印出 /<plugin>:managed-session" [ "$(bash "$PL/skills/session-manager/scripts/sm.sh" child-cmd)" = "/session-manager:managed-session" ]
t "用相對路徑執行也認得 plugin 安裝" [ "$(cd "$PL" && bash skills/session-manager/scripts/sm.sh child-cmd)" = "/session-manager:managed-session" ]
SK="$TMP/home/.claude/skills"
mkdir -p "$SK"
ln -s "$PL/skills/session-manager" "$SK/session-manager"
t "從 ~/.claude/skills 的 symlink 執行時印出 /managed-session" [ "$(bash "$SK/session-manager/scripts/sm.sh" child-cmd)" = "/managed-session" ]

# --- launcher：Node PATH 與 SM_UNSET_ENV ---
NVM="$TMP/nvm"
mkdir -p "$NVM/versions/node/v1.0.0/bin" "$NVM/versions/node/v2.0.0/bin" "$NVM/versions/node/v10.1.0/bin" "$NVM/alias/lts"
OLD="$NVM/versions/node/v1.0.0/bin"
lpath() { grep '^export PATH=' "$SM_STATE_DIR/launch/$1.sh"; }
PATH="$OLD:$PATH" NVM_DIR="$NVM" "$SM" spawn sm-t-n1 "$PLAIN" "$PROMPT" >/dev/null
t "沒有 nvm default 時換成已安裝的最高版本（10.1.0 比 2.0.0 高）" [ "$(lpath sm-t-n1 | grep -c "$NVM/versions/node/v10.1.0/bin")" = 1 ]
t "舊版 Node 從 PATH 拿掉" [ "$(lpath sm-t-n1 | grep -c "$OLD")" = 0 ]
echo 2 > "$NVM/alias/default"
PATH="$OLD:$PATH" NVM_DIR="$NVM" "$SM" spawn sm-t-n2 "$PLAIN" "$PROMPT" >/dev/null
t "nvm default 寫主版本時用該主版本的最高版" [ "$(lpath sm-t-n2 | grep -c "$NVM/versions/node/v2.0.0/bin")" = 1 ]
PATH="$OLD:$PATH" NVM_DIR="$NVM" SM_NODE_BIN="$TMP/mynode/bin" "$SM" spawn sm-t-n4 "$PLAIN" "$PROMPT" >/dev/null
t "SM_NODE_BIN 優先" [ "$(lpath sm-t-n4 | grep -c "$TMP/mynode/bin")" = 1 ]
NVM_DIR="$TMP/no-nvm" "$SM" spawn sm-t-n5 "$PLAIN" "$PROMPT" >/dev/null
t "PATH 沒有 nvm 的 Node 時不改 PATH" [ "$(grep -c '^export PATH=' "$SM_STATE_DIR/launch/sm-t-n5.sh")" = 0 ]
SM_UNSET_ENV="FOO_A BAR_B" "$SM" spawn sm-t-u "$PLAIN" "$PROMPT" >/dev/null
t "SM_UNSET_ENV 寫成 unset" [ "$(grep -cx 'unset FOO_A BAR_B' "$SM_STATE_DIR/launch/sm-t-u.sh")" = 1 ]
t "SM_UNSET_ENV 名稱格式錯誤時回 1" env SM_UNSET_ENV='X;rm' bash -c '"$0" spawn sm-t-bad "$1" "$2" >/dev/null 2>&1; [ $? -eq 1 ]' "$SM" "$PLAIN" "$PROMPT"

# --- rmwt：close 後清 worktree ---
REMOTE="$TMP/remote.git"
git init -q --bare "$REMOTE"
git -C "$REPO" remote add origin "$REMOTE"
git -C "$REPO" push -q origin HEAD
git -C "$REPO" remote set-head origin "$(git -C "$REPO" symbolic-ref --short HEAD)"
cat > "$TMP/fake-gh.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${FAKE_GH_OUT:-}"
EOF
chmod +x "$TMP/fake-gh.sh"
export SM_GH_BIN="$TMP/fake-gh.sh"
gc() { git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "$2"; }
mkwt() { git -C "$REPO" worktree add -q -b "worktree-$1" "$REPO/.claude/worktrees/$1" origin/HEAD; }
mkwt sm-t-w1
git -C "$REPO" worktree lock "$REPO/.claude/worktrees/sm-t-w1"
t "--dry-run 回 0" code 0 "$SM" rmwt "$REPO/.claude/worktrees/sm-t-w1" --dry-run
t "--dry-run 不刪" [ -d "$REPO/.claude/worktrees/sm-t-w1" ]
out=$("$SM" rmwt "$REPO/.claude/worktrees/sm-t-w1")
t "乾淨又已 merge 的 worktree 被刪掉（含解鎖）" [ ! -d "$REPO/.claude/worktrees/sm-t-w1" ]
t "rmwt 回傳 branchDeleted" [ "$(printf '%s' "$out" | jq -r '.branchDeleted')" = true ]
mkwt sm-t-w2
touch "$REPO/.claude/worktrees/sm-t-w2/new.txt"
t "有未追蹤的檔案時回 9" code 9 "$SM" rmwt "$REPO/.claude/worktrees/sm-t-w2"
gc "$REPO/.claude/worktrees/sm-t-w2" work
"$SM" rmwt "$REPO/.claude/worktrees/sm-t-w2" --force >/dev/null
t "--force 連同未追蹤的檔案一起刪" [ ! -d "$REPO/.claude/worktrees/sm-t-w2" ]
t "--force 時沒 merge 的分支保留" code 0 git -C "$REPO" rev-parse -q --verify refs/heads/worktree-sm-t-w2
mkwt sm-t-w3
gc "$REPO/.claude/worktrees/sm-t-w3" work
t "分支有沒 merge 的 commit 時回 9" code 9 "$SM" rmwt "$REPO/.claude/worktrees/sm-t-w3"
FAKE_GH_OUT="$(git -C "$REPO/.claude/worktrees/sm-t-w3" rev-parse HEAD)" "$SM" rmwt "$REPO/.claude/worktrees/sm-t-w3" >/dev/null
t "squash merge 的 PR head 相同時刪掉" [ ! -d "$REPO/.claude/worktrees/sm-t-w3" ]
mkwt sm-t-w5
WT5=$(cd "$REPO/.claude/worktrees/sm-t-w5" && pwd -P)
jq -n --argjson pid $$ --arg ps "$ps_start" --arg cwd "$WT5/sub" '{pid: $pid, procStart: $ps, sessionId: "w5-sub", name: "sm-t-w5s", cwd: $cwd}' > "$SM_SESSIONS_DIR/3.json"
t "活著的 session 在 worktree 的子目錄時回 9" code 9 "$SM" rmwt "$WT5"
t "有活著的 session 時 --force 也回 9" code 9 "$SM" rmwt "$WT5" --force
rm -f "$SM_SESSIONS_DIR/3.json"
t "不在 .claude/worktrees 底下時回 1" code 1 "$SM" rmwt "$PLAIN"
t "目錄不存在時回 5" code 5 "$SM" rmwt "$REPO/.claude/worktrees/nope"

# --- 結果 ---
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
