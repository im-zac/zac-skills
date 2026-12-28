#!/usr/bin/env bash
# sm.sh：session-manager 的 shell 操作。只做確定性的事：檢查、啟動、等待、結束，以及讀寫 sessions.jsonl。
# 相容 macOS 內建 bash 3.2。
# 退出碼：0 成功｜1 用法錯誤｜2 repo 未接受信任｜3 tmux 名稱已被使用｜4 逾時｜5 目錄不存在｜6 找不到活著的 session｜7 session 還在執行
#   8 同名的活著 session 不只一個｜9 worktree 不符合刪除條件｜10 名稱在 sessions.jsonl 裡還沒 close｜11 狀態不符，什麼都沒做｜12 sessions.jsonl 裡沒有這個名稱｜13 gh 查詢失敗
set -u

SESSIONS_DIR="${SM_SESSIONS_DIR:-$HOME/.claude/sessions}"
CLAUDE_JSON="${SM_CLAUDE_JSON:-$HOME/.claude.json}"
CLAUDE_BIN="${SM_CLAUDE_BIN:-$(command -v claude)}"
PROJECTS_DIR="${SM_PROJECTS_DIR:-$HOME/.claude/projects}"
STATE_DIR="${SM_STATE_DIR:-$HOME/.claude/session-manager}"
JSONL="$STATE_DIR/sessions.jsonl"
MANAGER="${SM_MANAGER_NAME:-session-manager}"
WAIT_SECS="${SM_WAIT_SECS:-30}"
PASS_ENV="${SM_PASS_ENV:-}"
UNSET_ENV="${SM_UNSET_ENV:-}"
NODE_BIN="${SM_NODE_BIN:-}"
NVM_ROOT="${NVM_DIR:-$HOME/.nvm}"
GH_BIN="${SM_GH_BIN:-$(command -v gh)}"

die() { echo "sm: $2" >&2; exit "$1"; }

# state_dirs：建立狀態目錄，只有本人能讀寫（launch 腳本可能帶 SM_PASS_ENV 的值，sessions.jsonl 有交接內容）。
state_dirs() { mkdir -p "$STATE_DIR/launch" && chmod 700 "$STATE_DIR" "$STATE_DIR/launch"; }

valid_name() {
  case "$1" in
    ''|-*|*[!a-z0-9-]*) return 1 ;;
  esac
  return 0
}

cmd_uuid() { uuidgen | tr 'A-Z' 'a-z'; }

cmd_trust() {
  local repo="$1" root v
  if ! git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then echo "not-git"; return 0; fi
  root=$(git -C "$repo" rev-parse --show-toplevel)
  v=$(jq -r --arg p "$root" '.projects[$p].hasTrustDialogAccepted // false' "$CLAUDE_JSON" 2>/dev/null)
  if [ "$v" = "true" ]; then echo "trusted"; return 0; fi
  echo "untrusted"
  return 2
}

# squeeze：把連續空白縮成一個，去掉頭尾空白（ps 會在個位數日期前補空白、行尾留空白）。
squeeze() { tr -s ' ' | sed 's/^ //; s/ $//'; }

# is_live <registry 檔>：pid 還活著，而且有 procStart 時要和該 pid 的啟動時間相同（pid 可能被別的 process 重用）。
is_live() {
  local pid want got
  pid=$(jq -r '.pid' "$1")
  kill -0 "$pid" 2>/dev/null || return 1
  want=$(jq -r '.procStart // empty' "$1" | squeeze)
  [ -z "$want" ] && return 0
  got=$(LC_ALL=C TZ=UTC ps -o lstart= -p "$pid" 2>/dev/null | squeeze)
  [ "$want" = "$got" ]
}

# live_entries <欄位> <值>：每行印出一筆欄位相符、而且還活著的 registry 項目。
live_entries() {
  local field="$1" value="$2" f
  for f in "$SESSIONS_DIR"/*.json; do
    [ -e "$f" ] || continue
    jq -e --arg k "$field" --arg v "$value" '.[$k] == $v' "$f" >/dev/null 2>&1 || continue
    is_live "$f" && jq -c '{pid, sessionId, name, cwd, status, statusUpdatedAt}' "$f"
  done
  return 0
}

# find_live <欄位> <值>：印出第一筆相符而且還活著的項目；沒有就回 6。
find_live() {
  local j
  j=$(live_entries "$1" "$2" | head -n 1)
  [ -n "$j" ] || return 6
  printf '%s\n' "$j"
}

# find_unique <欄位> <值>：同 find_live，但有兩筆以上時回 8。
find_unique() {
  local j n
  j=$(live_entries "$1" "$2")
  n=$(printf '%s' "$j" | grep -c .)
  [ "$n" -eq 0 ] && return 6
  [ "$n" -gt 1 ] && die 8 "有 ${n} 個活著的 session 叫 $2：$(printf '%s' "$j" | jq -r '.sessionId' | tr '\n' ' ')"
  printf '%s\n' "$j"
}

# wait_live <sessionId>：最多等 WAIT_SECS 秒，直到 registry 出現活著的項目。
wait_live() {
  local i=0
  while [ "$i" -lt $((WAIT_SECS * 2)) ]; do
    find_live sessionId "$1" && return 0
    sleep 0.5
    i=$((i + 1))
  done
  return 4
}

# node_bin：子 session 用的 Node bin 目錄。依序：SM_NODE_BIN、nvm default 指到的已安裝版本、nvm 已安裝的最高版本。
node_bin() {
  local root="$NVM_ROOT/versions/node" a="default" i=0 all v
  [ -n "$NODE_BIN" ] && { echo "$NODE_BIN"; return 0; }
  while [ "$i" -lt 5 ] && [ -f "$NVM_ROOT/alias/$a" ]; do
    a=$(head -n 1 "$NVM_ROOT/alias/$a")
    i=$((i + 1))
  done
  all=$(ls "$root" 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | sort -t. -k1,1n -k2,2n -k3,3n)
  [ -n "$all" ] || return 1
  v=$(printf '%s\n' "$all" | awk -v w="${a#v}" '$0 == w || index($0, w ".") == 1' | tail -n 1)
  [ -n "$v" ] || v=$(printf '%s\n' "$all" | tail -n 1)
  echo "$root/v$v/bin"
}

# fixed_path：把 PATH 裡 nvm 的 Node 換成 node_bin 的版本（manager 開著時換過 Node，PATH 還是舊的）。
# PATH 沒有 nvm 的 Node、也沒設 SM_NODE_BIN 時回 1，不改 PATH。
fixed_path() {
  local nb p out="" put="" found="" old_ifs="$IFS"
  nb=$(node_bin) || return 1
  IFS=:
  for p in $PATH; do
    case "$p" in
      "$NVM_ROOT"/versions/node/*/bin)
        found=1
        [ -n "$put" ] && continue
        p="$nb"; put=1 ;;
    esac
    out="${out:+$out:}$p"
  done
  IFS="$old_ifs"
  [ -n "$found" ] || [ -n "$NODE_BIN" ] || return 1
  [ -n "$put" ] || out="$nb${out:+:$out}"
  echo "$out"
}

# check_unset_env：SM_UNSET_ENV 只能是環境變數名稱。
check_unset_env() {
  local v
  for v in $UNSET_ENV; do
    case "$v" in [A-Za-z_]*) ;; *) die 1 "SM_UNSET_ENV 的名稱格式錯誤：$v" ;; esac
    case "$v" in *[!A-Za-z0-9_]*) die 1 "SM_UNSET_ENV 的名稱格式錯誤：$v" ;; esac
  done
}

# launcher <name> <prompt 檔> <claude 參數...>：產生啟動腳本並印出路徑。
# claude 在 30 秒內結束時，腳本保留 pane 10 分鐘，讓 manager 讀得到錯誤訊息。
launcher() {
  local name="$1" pf="$2" f v isset val fp
  shift 2
  state_dirs
  f="$STATE_DIR/launch/$name.sh"
  {
    echo '#!/usr/bin/env bash'
    [ -n "$UNSET_ENV" ] && echo "unset $UNSET_ENV"
    if fp=$(fixed_path); then printf 'export PATH=%q\n' "$fp"; fi
    for v in $PASS_ENV; do
      eval "isset=\${$v+x}"
      if [ -n "$isset" ]; then
        eval "val=\$$v"
        printf 'export %s=%q\n' "$v" "$val"
      fi
    done
    echo 'start=$(date +%s)'
    printf '%q ' "$CLAUDE_BIN" "$@"
    printf '"$(cat %q)"\n' "$pf"
    echo 'rc=$?'
    echo 'if [ $(( $(date +%s) - start )) -lt 30 ]; then echo "[sm] claude exited rc=$rc"; sleep 600; fi'
  } > "$f"
  echo "$f"
}

# model_args <model> <effort>：檢查後設定 MODEL_ARGS（傳給 claude 的 --model、--effort）。空字串表示不指定。
model_args() {
  MODEL_ARGS=()
  case "$1" in
    '') ;;
    *[!a-zA-Z0-9.-]*) die 1 "模型名稱只能用英數、. 與 -：$1" ;;
    *) MODEL_ARGS+=(--model "$1") ;;
  esac
  case "$2" in
    '') ;;
    low|medium|high|xhigh|max) MODEL_ARGS+=(--effort "$2") ;;
    *) die 1 "effort 只能是 low、medium、high、xhigh、max：$2" ;;
  esac
}

pane_tail() { tmux capture-pane -p -t "=$1:" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -5; }
# base_ref <dir>：遠端預設分支（origin/HEAD；沒設時用 origin/main 或 origin/master）。
base_ref() {
  local r
  if r=$(git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null); then echo "$r"; return 0; fi
  for r in origin/main origin/master; do
    if git -C "$1" rev-parse -q --verify "refs/remotes/$r" >/dev/null; then echo "$r"; return 0; fi
  done
  return 1
}

# rmwt <worktree> [--dry-run] [--force]：close 後清掉 worktree 與它的分支。不先 git fetch：遠端資料舊時判成未 merge，不會誤刪。
# 條件都成立才刪：沒有活著的 session 在裡面、沒有未 commit 或未追蹤的檔案、分支已合進預設分支（含 squash merge 的 PR）。
# --force：使用者確認過才用。只檢查有沒有活著的、或還沒 close 的 session 在用，連同未 commit 的檔案一起刪；分支仍然只在已 merge 時刪。
cmd_rmwt() {
  local wt="" dry="" force="" a f root why="" n branch="" head base="" ahead=0 merged="" bd=false
  for a in "$@"; do
    case "$a" in
      --dry-run) dry=1 ;;
      --force) force=1 ;;
      *) [ -z "$wt" ] || die 1 "用法：sm.sh rmwt <worktree> [--dry-run] [--force]"; wt="$a" ;;
    esac
  done
  [ -n "$wt" ] || die 1 "用法：sm.sh rmwt <worktree> [--dry-run] [--force]"
  [ -d "$wt" ] || die 5 "目錄不存在：$wt"
  wt=$(cd "$wt" && pwd -P)
  case "$wt" in */.claude/worktrees/*) ;; *) die 1 "不在 <repo>/.claude/worktrees/ 底下：$wt" ;; esac
  root="${wt%%/.claude/worktrees/*}"
  git -C "$root" worktree list --porcelain 2>/dev/null | grep -qxF "worktree $wt" || die 1 "不是 ${root} 的 worktree：$wt"
  n=0
  for f in "$SESSIONS_DIR"/*.json; do
    [ -e "$f" ] || continue
    case "$(jq -r '.cwd // empty' "$f" 2>/dev/null)" in "$wt"|"$wt"/*) is_live "$f" && n=$((n + 1)) ;; esac
  done
  [ "$n" -gt 0 ] && why="${why}- 有 ${n} 個活著的 session 在裡面
"
  a=$(all_states | jq -r --arg w "$wt" 'select(.cwd == $w and .lifecycle != "closed") | .name' | tr '\n' ' ')
  [ -n "$a" ] && why="${why}- 還沒 close 的 session 記著這個 worktree：${a}
"
  n=$(git -C "$wt" status --porcelain | grep -c .)
  [ "$n" -gt 0 ] && [ -z "$force" ] && why="${why}- ${n} 個未 commit 或未追蹤的檔案：$(git -C "$wt" status --porcelain | head -n 5 | cut -c4- | tr '\n' ' ')
"
  branch=$(git -C "$wt" symbolic-ref -q --short HEAD) || branch=""
  head=$(git -C "$wt" rev-parse HEAD)
  if base=$(base_ref "$wt"); then
    ahead=$(git -C "$wt" rev-list --count "$base..HEAD")
    [ "$ahead" -eq 0 ] && merged=1
  else
    [ -z "$force" ] && why="${why}- 找不到 origin 的預設分支
"
  fi
  if [ -z "$merged" ] && [ -n "$branch" ] && [ -n "$GH_BIN" ]; then
    (cd "$wt" && "$GH_BIN" pr list --head "$branch" --state merged --json headRefOid --jq '.[].headRefOid' 2>/dev/null) | grep -qxF "$head" && merged=1
  fi
  [ -z "$merged" ] && [ -n "$base" ] && [ -z "$force" ] && why="${why}- 分支 ${branch:-（detached）} 有 ${ahead} 個 commit 不在 ${base}，也沒有查到 head 相同的已 merge PR
"
  if [ -n "$why" ]; then printf 'sm: 不刪 %s：\n%s' "$wt" "$why" >&2; exit 9; fi
  if [ -n "$dry" ]; then
    jq -n -c --arg wt "$wt" --arg b "$branch" '{removed: false, dryRun: true, worktree: $wt, branch: $b}'
    return 0
  fi
  git -C "$root" worktree unlock "$wt" >/dev/null 2>&1
  if [ -n "$force" ]; then
    git -C "$root" worktree remove --force "$wt" || die 1 "git worktree remove 失敗：$wt"
  else
    git -C "$root" worktree remove "$wt" || die 1 "git worktree remove 失敗：$wt"
  fi
  if [ -n "$merged" ] && [ -n "$branch" ] && [ "$branch" != "${base#origin/}" ] && git -C "$root" branch -D "$branch" >/dev/null 2>&1; then bd=true; fi
  jq -n -c --arg wt "$wt" --arg b "$branch" --argjson bd "$bd" '{removed: true, worktree: $wt, branch: $b, branchDeleted: $bd}'
}

# sweep (<repo> | --session <name>) [--apply]：清掉已 merge 的殘留。預設只列出，--apply 才刪。
#   分支：最新的 commit 等於某個已 merge PR 的 head，或名稱是 worktree-* 而且 commit 都已在 origin 預設分支裡。
#     兩種都還要沒有 worktree 在用、不是預設分支、也沒當過 PR 的 base。
#   subagent worktree（.claude/worktrees/agent-*）：最新的 commit 等於某個已 merge PR 的 head，而且沒有未 commit 的檔案、開它的 session 查得到而且已經結束。
#   --session：只看這個 session 的 worktree 切過的分支，以及它的 subagent 開的 worktree。要在 rmwt 之前跑，切過的分支記在 worktree 的 reflog。
# stdout 每行：would-remove|removed、branch|worktree、名稱或路徑、commit。誤刪的分支用 git branch <名稱> <commit> 救回。
cmd_sweep() {
  local usage="用法：sm.sh sweep (<repo> | --session <name>) [--apply]" repo="" name="" apply="" st="" id="" cwd="" root base tmp verb="would-remove"
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=1; shift ;;
      --session) [ $# -ge 2 ] || die 1 "$usage"; name="$2"; shift 2 ;;
      -*) die 1 "$usage" ;;
      *) [ -z "$repo" ] || die 1 "$usage"; repo="$1"; shift ;;
    esac
  done
  if [ -n "$name" ]; then
    [ -z "$repo" ] || die 1 "$usage"
    st=$(need_state "$name") || exit $?
    id=$(printf '%s' "$st" | jq -r '.sessionId // empty')
    cwd=$(printf '%s' "$st" | jq -r '.cwd // empty')
    repo=$(printf '%s' "$st" | jq -r '.repo // empty')
    [ -n "$repo" ] || repo="${cwd%%/.claude/worktrees/*}"
    alive_id "$id" && die 7 "$name 還在執行，先 sm.sh stop $name"
  fi
  [ -n "$repo" ] || die 1 "$usage"
  [ -d "$repo" ] || die 5 "目錄不存在：$repo"
  [ "$(cmd_trust "$repo")" != "not-git" ] || { echo "sm: 不是 git repo，沒有東西要清：$repo" >&2; return 0; }
  # 主 checkout 的根目錄（<repo> 可能是某個 worktree）。
  root=$(git -C "$repo" worktree list --porcelain | sed -n '1s/^worktree //p')
  base=$(base_ref "$root") || base=""
  [ -n "$GH_BIN" ] || die 13 "找不到 gh"
  tmp=$(mktemp -d) || die 1 "mktemp 失敗"
  trap "rm -rf $(printf '%q' "$tmp")" EXIT
  (cd "$root" && "$GH_BIN" pr list --state merged --limit "${SM_PR_LIMIT:-1000}" --json headRefOid,baseRefName --jq '.[] | "\(.headRefOid) \(.baseRefName)"') > "$tmp/pr" 2>"$tmp/err" \
    || die 13 "gh 查詢失敗，什麼都沒刪：$(head -n 1 "$tmp/err")"
  [ -n "$apply" ] && verb="removed"

  # 分支要在刪 agent worktree 之前列，agent worktree 的分支才不會列兩次。
  if [ -n "$name" ]; then
    : > "$tmp/scope"
    case "$cwd" in
      "$root"/.claude/worktrees/*) [ -d "$cwd" ] && git -C "$cwd" reflog show --format=%gs HEAD 2>/dev/null \
        | sed -n 's/^checkout: moving from \([^ ]*\) to \([^ ]*\)$/\1 \2/p' | tr ' ' '\n' | sort -u > "$tmp/scope" ;;
    esac
  fi
  : > "$tmp/nocommit"
  [ -n "$base" ] && git -C "$root" for-each-ref 'refs/heads/worktree-*' --merged="$base" --format='%(refname:short)' > "$tmp/nocommit"
  git -C "$root" for-each-ref refs/heads --format='%(objectname) %(refname:short) %(worktreepath)' \
    | awk -v prs="$tmp/pr" -v nocommit="$tmp/nocommit" -v scope="${name:+$tmp/scope}" -v def="${base#origin/}" '
        BEGIN { while ((getline l < prs) > 0) { split(l, a, " "); oid[a[1]] = 1; isbase[a[2]] = 1 }
                while ((getline l < nocommit) > 0) landed[l] = 1
                if (scope != "") while ((getline l < scope) > 0) want[l] = 1 }
        (($1 in oid) || ($2 in landed)) && NF == 2 && $2 != def && !($2 in isbase) && (scope == "" || ($2 in want)) { print $1, $2 }' > "$tmp/branches"

  sweep_agents "$root" "$id" "$name" "$apply" "$tmp" "$verb"
  local oid b
  while read -r oid b; do
    # 帶舊值刪除：列出之後分支又有新 commit 時不刪。
    if [ -n "$apply" ]; then git -C "$root" update-ref -d "refs/heads/$b" "$oid" 2>/dev/null || { echo "保留 ${b}：刪除失敗" >&2; continue; }; fi
    printf '%s\tbranch\t%s\t%s\n' "$verb" "$b" "$oid"
  done < "$tmp/branches"
}

# sweep_agents <root> <sessionId> <name> <apply> <tmp> <verb>：sweep 的 subagent worktree 部分。
sweep_agents() {
  local root="$1" only="$2" name="$3" apply="$4" tmp="$5" verb="$6" wt a head owner branch
  if [ -n "$name" ]; then
    [ -n "$only" ] && find "$PROJECTS_DIR"/*/"$only"/subagents -name 'agent-*.jsonl' 2>/dev/null
  else
    find "$PROJECTS_DIR/$(printf '%s' "$root" | sed 's/[^a-zA-Z0-9]/-/g')"* -path '*/subagents/*' -name 'agent-*.jsonl' 2>/dev/null
  fi | sed -n 's#^.*/\([^/]*\)/subagents/.*\(agent-[^/]*\)\.jsonl$#\2 \1#p' > "$tmp/owners"
  git -C "$root" worktree list --porcelain | sed -n "s#^worktree ##p" | grep "/.claude/worktrees/agent-[^/]*\$" > "$tmp/agents"
  while IFS= read -r wt; do
    a="${wt##*/}"
    [ -d "$wt" ] || continue
    owner=$(awk -v a="$a" '$1 == a { print $2; exit }' "$tmp/owners")
    [ -n "$name" ] && [ -z "$owner" ] && continue
    head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || continue
    grep -q "^$head " "$tmp/pr" || { [ -n "$name" ] && echo "保留 ${a}：沒有 head 相同的已 merge PR" >&2; continue; }
    [ -n "$owner" ] || { echo "保留 ${a}：查不到是哪個 session 開的" >&2; continue; }
    if alive_id "$owner"; then echo "保留 ${a}：開它的 session 還在執行" >&2; continue; fi
    [ -z "$(git -C "$wt" status --porcelain | head -n 1)" ] || { echo "保留 ${a}：有未 commit 的檔案" >&2; continue; }
    branch=$(git -C "$wt" symbolic-ref -q --short HEAD) || branch=""
    if [ -n "$apply" ]; then
      git -C "$root" worktree unlock "$wt" >/dev/null 2>&1
      git -C "$root" worktree remove "$wt" >/dev/null 2>&1 || { echo "保留 ${a}：git worktree remove 失敗" >&2; continue; }
      [ -n "$branch" ] && git -C "$root" update-ref -d "refs/heads/$branch" "$head" 2>/dev/null
    fi
    printf '%s\tworktree\t%s\t%s\n' "$verb" "$wt" "$head"
  done < "$tmp/agents"
}

# ---------- sessions.jsonl ----------
# 一行一個事件，只追加不改寫。只有 manager（經由本腳本）寫入。
# 事件：spawn｜resume｜cwd｜archive-request｜archive｜wake｜wake-failed｜close。
# cwd：子 session 後來自己進了 worktree，stop 時補記。
# 每個名稱的現況＝把它的事件依序摺疊（FOLD）。spawn 會從頭開始，所以 close 之後同名的新 session 不會繼承舊欄位。

FOLD='
def keep: with_entries(select(.value != null));
def base: {name, sessionId, cwd, repo, tmux, model, effort, task, worklog} | keep;
reduce .[] as $e (null;
  if $e.event == "spawn" then ($e | base) + {lifecycle: "running", since: $e.at}
  else ((. // {}) + ($e | base)) as $s
  | if $e.event == "resume" then $s | del(.handoff, .wake, .archiveRequest, .wakeFailed) + {lifecycle: "running", since: $e.at}
    elif $e.event == "archive-request" then $s + {archiveRequest: {req: $e.req, at: $e.at}}
    elif $e.event == "archive" then $s | del(.handoff, .wake, .archiveRequest, .wakeFailed) + {lifecycle: "archived", since: $e.at} + ($e | {handoff, wake} | keep)
    elif $e.event == "wake" then $s | del(.wake, .wakeFailed) + ($e | {wake} | keep)
    elif $e.event == "wake-failed" then $s | del(.wake) + {wakeFailed: {at: $e.at, reason: $e.reason}}
    elif $e.event == "close" then $s | del(.wake, .archiveRequest) + {lifecycle: "closed", since: $e.at}
    else $s end
  end)'

now_iso() { echo "${SM_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"; }

# to_epoch <UTC ISO>：印出 epoch 秒；格式不對回 1。
to_epoch() {
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
    *) return 1 ;;
  esac
  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null
}

# local_fmt <epoch> <格式>：本地時區。
local_fmt() { date -r "$1" "$2" 2>/dev/null || date -d "@$1" "$2"; }

# cron_of <epoch>：CronCreate 用的一次性 cron（本地時區，分 時 日 月 *）。
cron_of() {
  local m h d mo
  set -- $(local_fmt "$1" '+%M %H %d %m')
  m=$((10#$1)); h=$((10#$2)); d=$((10#$3)); mo=$((10#$4))
  echo "$m $h $d $mo *"
}

# events：印出所有能解析的事件（壞掉的行略過）。
events() {
  [ -s "$JSONL" ] || { echo '[]'; return 0; }
  jq -R -n -c '[inputs | fromjson? | select(type == "object" and (.name | type) == "string")]' "$JSONL"
}

# state_of <name>：印出摺疊後的現況；沒有紀錄時印 null。
state_of() { events | jq -c --arg n "$1" "[.[] | select(.name == \$n)] | $FOLD"; }

# all_states：每行一個名稱的現況，依名稱排序。
all_states() { events | jq -c "group_by(.name)[] | $FOLD"; }

# alive_id <sessionId>：registry 裡有活著的這個 sessionId。
alive_id() { [ -n "$1" ] && find_live sessionId "$1" >/dev/null; }

# with_state <現況 JSON>：加上 state 欄位：running｜lost｜archived｜closed。
with_state() {
  local j="$1" lc id
  lc=$(printf '%s' "$j" | jq -r '.lifecycle')
  if [ "$lc" = "running" ]; then
    id=$(printf '%s' "$j" | jq -r '.sessionId // empty')
    alive_id "$id" || lc="lost"
  fi
  printf '%s' "$j" | jq -c --arg s "$lc" '. + {state: $s}'
}

# append <事件 JSON>：加上 at 後追加一行。用 mkdir 當鎖，避免兩個寫入交錯。
append() {
  local line i=0
  line=$(printf '%s' "$1" | jq -c --arg at "$(now_iso)" '{at: $at} + .') || die 1 "事件不是 JSON"
  state_dirs
  while ! mkdir "$JSONL.lock" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 50 ] || die 4 "拿不到鎖：$JSONL.lock（沒有其他 sm.sh 在跑的話，手動刪掉這個資料夾）"
    sleep 0.1
  done
  printf '%s\n' "$line" >> "$JSONL"
  rmdir "$JSONL.lock"
  printf '%s\n' "$line"
}

need_state() {
  local j
  valid_name "$1" || die 1 "名稱格式錯誤：$1"
  j=$(state_of "$1")
  [ "$j" = "null" ] && die 12 "sessions.jsonl 裡沒有 $1"
  printf '%s' "$j"
}

# note_worktree <name> <現況 JSON>：子 session 自己進過 worktree 時，把 cwd 改記成最後進的那一個，close 才清得到。
# 來源是對話紀錄的 worktree-state，不用 registry 的 cwd：session 可能只是暫時 cd 到別人的 worktree，而且當掉後 registry 就沒了。
note_worktree() {
  local id repo old f wt
  id=$(printf '%s' "$2" | jq -r '.sessionId // empty')
  old=$(printf '%s' "$2" | jq -r '.cwd // empty')
  repo=$(printf '%s' "$2" | jq -r '.repo // empty')
  [ -n "$id" ] || return 0
  [ -n "$repo" ] || repo="${old%%/.claude/worktrees/*}"
  for f in "$PROJECTS_DIR"/*/"$id.jsonl"; do
    [ -f "$f" ] || continue
    wt=$(grep -F '"type":"worktree-state"' "$f" | jq -R -r 'fromjson? | .worktreeSession.worktreePath // empty' | tail -n 1)
    case "$wt" in "$repo"/.claude/worktrees/*) ;; *) continue ;; esac
    [ "$wt" != "$old" ] && [ -d "$wt" ] || continue
    append "$(jq -n -c --arg n "$1" --arg c "$wt" '{event: "cwd", name: $n, cwd: $c}')" >/dev/null
    return 0
  done
  return 0
}

cmd_state() {
  [ $# -eq 1 ] || die 1 "用法：sm.sh state <name>"
  local j; j=$(need_state "$1") || exit $?; with_state "$j"
  echo
}

# list [--all] [--json]：預設不列 closed。
cmd_list() {
  local all="" json="" a j s wk at e
  for a in "$@"; do
    case "$a" in --all) all=1 ;; --json) json=1 ;; *) die 1 "用法：sm.sh list [--all] [--json]" ;; esac
  done
  [ -n "$json" ] || printf '%-30s %-9s %-12s %-14s %s\n' NAME STATE WAKE MODEL CWD
  all_states | while IFS= read -r j; do
    j=$(with_state "$j")
    s=$(printf '%s' "$j" | jq -r '.state')
    [ "$s" = "closed" ] && [ -z "$all" ] && continue
    if [ -n "$json" ]; then printf '%s\n' "$j"; continue; fi
    wk="-"
    at=$(printf '%s' "$j" | jq -r '.wake.at // empty')
    if [ -n "$at" ] && e=$(to_epoch "$at"); then wk=$(local_fmt "$e" '+%m-%d %H:%M'); fi
    printf '%-30s %-9s %-12s %-14s %s\n' "$(printf '%s' "$j" | jq -r '.name')" "$s" "$wk" \
      "$(printf '%s' "$j" | jq -r '[.model // "-", .effort // "-"] | join("/")')" "$(printf '%s' "$j" | jq -r '.cwd // "-"')"
  done
}

# wakes：archived 而且有喚醒時間的 session，每行 {name, at, reason, due, cron}。cron 是本地時區。
cmd_wakes() {
  local now j at e
  now=$(to_epoch "$(now_iso)") || die 1 "SM_NOW 格式錯誤"
  all_states | while IFS= read -r j; do
    [ "$(printf '%s' "$j" | jq -r '.lifecycle')" = "archived" ] || continue
    at=$(printf '%s' "$j" | jq -r '.wake.at // empty')
    [ -n "$at" ] || continue
    e=$(to_epoch "$at") || continue
    # 90 秒內就到的算 due：cron 只到分鐘，這一分鐘已經開始時一次性排程會等到明年。
    printf '%s' "$j" | jq -c --argjson due "$([ "$((e - now))" -lt 90 ] && echo true || echo false)" --arg cron "$(cron_of "$e")" \
      '{name, at: .wake.at, reason: (.wake.reason // ""), due: $due, cron: $cron}'
  done
}

# board：印出 manager worklog 頁要寫的內容 {slug, ops}，由現況整份產生，直接當 db_write 的參數。沒設定 worklog 時不印。
# board --set <https 網址>：設定 manager 的 worklog 頁。
cmd_board() {
  local url="" now
  if [ "${1:-}" = "--set" ]; then
    [ $# -eq 2 ] || die 1 "用法：sm.sh board [--set <https 網址>]"
    case "$2" in https://*) ;; *) die 1 "網址要用 https:// 開頭：$2" ;; esac
    state_dirs
    printf '%s\n' "$2" > "$STATE_DIR/worklog-url"
    return 0
  fi
  [ $# -eq 0 ] || die 1 "用法：sm.sh board [--set <https 網址>]"
  [ -s "$STATE_DIR/worklog-url" ] || return 0
  url=$(head -n 1 "$STATE_DIR/worklog-url")
  now=$(now_iso)
  cmd_list --json | jq -s -c --arg url "$url" --arg now "$now" '
    def chip($text): {label: $text} + (if .worklog then {url: .worklog} else {} end);
    def named: .name + (if .task then "：" + .task else "" end);
    (map(select(.state == "running"))) as $run | (map(select(.state == "lost"))) as $lost
    | (map(select(.state == "archived")) | sort_by(.wake.at // "9999", .name)) as $arc
    | ($arc | map(select(.wake.at)) | first) as $next
    | ("執行中 \($run | length)，沒有正常結束 \($lost | length)，已 archive \($arc | length)"
       + (if $next then "。下一個喚醒：\($next.name) \($next.wake.at)" else "" end)) as $sum
    | {slug: $url, ops: [
        {op: "set", path: "items/sessions-running", data: {area: "sessions", title: "執行中的 session", status: "active", updatedAt: $now,
          statusText: "執行中 \($run | length)，沒有正常結束 \($lost | length)",
          links: (($lost | map(chip("沒有正常結束：" + named))) + ($run | map(chip(named))))}},
        {op: "set", path: "items/sessions-archived", data: {area: "sessions", title: "已 archive 的 session", status: "active", updatedAt: $now,
          statusText: "共 \($arc | length)，其中 \($arc | map(select(.wake.at)) | length) 個排了喚醒",
          links: ($arc | map(chip((if .wake.at then .wake.at + " 叫醒：" else "" end) + named)))}},
        {op: "update", path: "meta/session", data: {focus: $sum, updatedAt: $now}}]}'
}

# record <event> <name> [選項]：manager 寫入 spawn、resume、cwd 以外的事件。
#   archive-request --req <id>
#   archive [--handoff <檔>] [--req <id>] [--wake <UTC ISO>] [--wake-reason <文字>] [--check]
#     --check：只檢查交接與 req，不寫入、不管 process 在不在（stop 之前先跑）
#   wake (--at <UTC ISO> [--reason <文字>] | --clear)
#   wake-failed --reason <文字>
#   close [--reason <文字>]
cmd_record() {
  [ $# -ge 2 ] || die 1 "用法：sm.sh record <event> <name> [選項]"
  local ev="$1" name="$2" st lc id req="" hf="" wake="" wreason="" clear="" reason="" ho="null" worklog="" wj="null" check=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --req|--handoff|--wake|--wake-reason|--at|--reason)
        [ $# -ge 2 ] || die 1 "$1 缺值"
        case "$1" in
          --req) req="$2" ;; --handoff) hf="$2" ;; --wake|--at) wake="$2" ;;
          --wake-reason) wreason="$2" ;; --reason) reason="$2"; wreason="$2" ;;
        esac
        shift 2 ;;
      --clear) clear=1; shift ;;
      --check) check=1; shift ;;
      *) die 1 "不認得的選項：$1" ;;
    esac
  done
  st=$(need_state "$name") || exit $?
  lc=$(printf '%s' "$st" | jq -r '.lifecycle')
  id=$(printf '%s' "$st" | jq -r '.sessionId // empty')
  [ -z "$wake" ] || to_epoch "$wake" >/dev/null || die 1 "時間要寫成 UTC ISO（例：2026-12-22T00:20:00Z）：$wake"
  case "$ev" in
    archive-request)
      [ "$lc" = "running" ] || die 11 "$name 是 ${lc}，不能 archive"
      case "$req" in ''|*[!a-z0-9-]*) die 1 "--req 只能用小寫英數與 -" ;; esac
      append "$(jq -n -c --arg n "$name" --arg r "$req" '{event: "archive-request", name: $n, req: $r}')" ;;
    archive)
      [ "$lc" = "running" ] || die 11 "$name 是 ${lc}，不能 archive"
      if [ -n "$hf" ]; then
        [ -f "$hf" ] || die 1 "交接檔不存在：$hf"
        [ "$(printf '%s' "$st" | jq -r '.archiveRequest.req // empty')" = "$req" ] && [ -n "$req" ] \
          || die 11 "交接的 req（${req:-沒給}）和最後一次 archive-request 不同"
        ho=$(jq -c 'select(type == "object" and (.now | type) == "string" and (.next | type) == "string")
          | {now, next, restart: [(.restart // [])[] | select(type == "object") | {kind: (.kind // ""), label: (.label // ""), restart: (.restart // "")}]}
            + (if (.worklog | type) == "string" and (.worklog | startswith("https://")) then {worklog} else {} end)
            + (if (.wake.at | type) == "string" then {wake: {at: .wake.at, reason: (.wake.reason // "")}} else {} end)' "$hf" 2>/dev/null)
        [ -n "$ho" ] || die 1 "交接檔要是 JSON 物件，至少有字串 now、next：$hf"
        worklog=$(printf '%s' "$ho" | jq -r '.worklog // empty')
        if [ -z "$wake" ]; then
          wake=$(printf '%s' "$ho" | jq -r '.wake.at // empty')
          wreason=$(printf '%s' "$ho" | jq -r '.wake.reason // empty')
          [ -z "$wake" ] || to_epoch "$wake" >/dev/null || die 1 "交接裡的 wake.at 格式錯誤：$wake"
        fi
        ho=$(printf '%s' "$ho" | jq -c 'del(.worklog, .wake)')
      fi
      if [ -n "$check" ]; then echo "ok"; return 0; fi
      alive_id "$id" && die 7 "$name 還在執行，先 sm.sh stop $name"
      [ -n "$wake" ] && wj=$(jq -n -c --arg a "$wake" --arg r "$wreason" '{at: $a, reason: $r}')
      append "$(jq -n -c --arg n "$name" --argjson h "$ho" --argjson w "$wj" --arg wl "$worklog" \
        '{event: "archive", name: $n, handoff: $h, wake: $w} + (if $wl == "" then {} else {worklog: $wl} end) | with_entries(select(.value != null))')" ;;
    wake)
      [ "$lc" = "archived" ] || die 11 "$name 是 ${lc}，只有 archived 能設喚醒"
      if [ -n "$clear" ]; then
        append "$(jq -n -c --arg n "$name" '{event: "wake", name: $n}')"
      else
        [ -n "$wake" ] || die 1 "要給 --at 或 --clear"
        append "$(jq -n -c --arg n "$name" --arg a "$wake" --arg r "$reason" '{event: "wake", name: $n, wake: {at: $a, reason: $r}}')"
      fi ;;
    wake-failed)
      [ "$lc" = "archived" ] || die 11 "$name 是 ${lc}"
      [ -n "$reason" ] || die 1 "要給 --reason"
      append "$(jq -n -c --arg n "$name" --arg r "$reason" '{event: "wake-failed", name: $n, reason: $r}')" ;;
    close)
      [ "$lc" = "closed" ] && die 11 "$name 已經 close"
      alive_id "$id" && die 7 "$name 還在執行，先 sm.sh stop $name"
      append "$(jq -n -c --arg n "$name" --arg r "$reason" '{event: "close", name: $n} + (if $r == "" then {} else {reason: $r} end)')" ;;
    *) die 1 "不認得的事件：${ev}（可用 archive-request、archive、wake、wake-failed、close）" ;;
  esac
}

# import <jsonl 檔>：搬移舊資料用。每行一個 archive 事件，要有 name、sessionId、cwd。全部檢查過才寫入。
cmd_import() {
  [ $# -eq 1 ] || die 1 "用法：sm.sh import <jsonl 檔>"
  [ -f "$1" ] || die 1 "檔案不存在：$1"
  local bad names n line
  bad=$(jq -R -n -r '[inputs] | to_entries[] | select(.value | test("\\S")) | .key as $k | (.value | fromjson? // null) as $o
    | select($o == null or ($o | type) != "object" or $o.event != "archive" or ($o.name | type) != "string" or ($o.name | test("^[a-z0-9][a-z0-9-]*$") | not)
        or ($o.sessionId | type) != "string" or ($o.cwd | type) != "string" or ($o.at != null and ($o.at | type) != "string"))
    | "第 \($k + 1) 行"' "$1")
  [ -z "$bad" ] || die 1 "格式錯誤，什麼都沒寫入：$(printf '%s' "$bad" | tr '\n' ' ')"
  names=$(jq -R -r 'fromjson? | .name' "$1")
  n=$(printf '%s\n' "$names" | sort | uniq -d | head -n 1)
  [ -z "$n" ] || die 1 "名稱重複：$n"
  for n in $names; do
    [ "$(state_of "$n")" = "null" ] || die 10 "sessions.jsonl 已有 ${n}，什麼都沒寫入"
  done
  jq -R -c 'fromjson? | select(type == "object")' "$1" | while IFS= read -r line; do append "$line" >/dev/null; done
  printf '%s\n' "$names" | grep -c . | sed 's/^/imported /'
}

# convert-orchestrator <sessions 檔> <reports 檔>：把舊 session-orchestrator 總表的匯出（db_list as_file，一行一份文件）
# 轉成 import 用的 archive 事件，印到 stdout。只轉 lifecycle 是 archived 或 lost 的；running 的列在 stderr（要先用舊 orchestrator archive）。
# 交接在 handoff.writtenAt 不早於 archiveRequestedAt 時原樣沿用（舊規則）；比較早的標成「可能過時」、不重啟背景工作；沒有交接就寫最後回報。
cmd_convert_orchestrator() {
  [ $# -eq 2 ] || die 1 "用法：sm.sh convert-orchestrator <sessions 檔> <reports 檔>"
  [ -f "$1" ] && [ -f "$2" ] || die 1 "檔案不存在"
  local skipped
  skipped=$(jq -r 'select(.data.lifecycle == "running") | .id' "$1" | tr '\n' ' ')
  [ -z "$skipped" ] || echo "sm: 略過 running（先用舊 orchestrator archive）：$skipped" >&2
  jq -n -c --slurpfile s "$1" --slurpfile r "$2" '
    ($r | map({key: .id, value: .data}) | from_entries) as $rep
    | $s[] | select(.data.lifecycle == "archived" or .data.lifecycle == "lost")
    | .id as $n | .data as $d | ($rep[$n] // {}) as $p
    | (($p.handoff // null) | if . != null and (.now | type) == "string" and (.next | type) == "string" then . else null end) as $h
    | ($h != null and (($h.writtenAt // "") >= ($d.archiveRequestedAt // ""))) as $fresh
    | ([$p.links[]? | select(.label == "worklog" or .label == "工作紀錄") | .url | select(type == "string" and startswith("https://"))] | last) as $wl
    | {at: ($d.archivedAt // $d.spawnedAt), event: "archive", name: $n, sessionId: $d.sessionId, cwd: $d.cwd,
       repo: $d.repo, tmux: $d.tmux, model: $d.model, effort: $d.effort, task: $d.task, worklog: $wl,
       handoff: (if $fresh then {now: $h.now, next: $h.next,
                   restart: [($h.restart // [])[] | select(type == "object") | {kind: (.kind // ""), label: (.label // ""), restart: (.restart // "")}]}
                 elif $h then {now: ("（舊交接寫於 " + ($h.writtenAt // "?") + "，早於最後一次 archive 請求，可能過時）" + $h.now),
                       next: ("先讀 worklog 與 git 狀態確認現況，再問使用者。舊交接的下一步：" + $h.next), restart: []}
                 else {now: ("舊總表沒有交接（" + ($d.lifecycle) + "）。最後回報：" + ($p.statusText // $p.focus // "沒有")),
                       next: "先讀 worklog 與 git 狀態，再問使用者下一步", restart: []} end)}
    | with_entries(select(.value != null and .value != ""))'
}

# resume_prompt <現況 JSON>：子 session 的 resume prompt，交接直接寫在裡面。
resume_prompt() {
  printf '%s' "$1" | jq -r --arg cmd "$(cmd_child_cmd)" --arg mgr "$MANAGER" '
    "\($cmd) resume \($mgr) \(.name)",
    (if .handoff then
       "交接（\(.since)）：",
       "現況：\(.handoff.now)",
       "下一步：\(.handoff.next)",
       (if (.handoff.restart | length) > 0
        then "要重啟的背景工作：", (.handoff.restart | to_entries[] | "\(.key + 1). [\(.value.kind)] \(.value.label)：\(.value.restart)")
        else "要重啟的背景工作：沒有" end)
     else "交接：沒有（process 沒有經過 archive 就結束了）" end),
    "worklog：\(.worklog // "沒有")"'
}

# ---------- lifecycle ----------

# spawn [--no-worktree] [--task <一句話>] <name> <repo> <prompt 檔> [<model>] [<effort>]：成功後追加 spawn 事件。
cmd_spawn() {
  local nowt="" task="" wflag=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-worktree) nowt=1; shift ;;
      --task) [ $# -ge 2 ] || die 1 "--task 缺值"; task="$2"; shift 2 ;;
      *) break ;;
    esac
  done
  [ $# -ge 3 ] && [ $# -le 5 ] || die 1 "用法：sm.sh spawn [--no-worktree] [--task <一句話>] <name> <repo> <prompt 檔> [<model>] [<effort>]"
  local name="$1" repo="$2" pf="$3" model="${4:-}" effort="${5:-}" trust dir uuid lf j st
  valid_name "$name" || die 1 "名稱只能用小寫英數與 -，而且不能以 - 開頭：$name"
  model_args "$model" "$effort"
  check_unset_env
  [ -d "$repo" ] || die 5 "目錄不存在：$repo"
  [ -f "$pf" ] || die 1 "prompt 檔不存在：$pf"
  [ -n "$CLAUDE_BIN" ] || die 1 "找不到 claude 執行檔"
  st=$(state_of "$name")
  [ "$st" = "null" ] || [ "$(printf '%s' "$st" | jq -r '.lifecycle')" = "closed" ] || die 10 "sessions.jsonl 裡的 $name 還沒 close，換一個名稱"
  if tmux has-session -t "=$name" 2>/dev/null; then die 3 "tmux session 已存在：$name"; fi
  trust=$(cmd_trust "$repo")
  [ "$trust" = "untrusted" ] && die 2 "repo 還沒接受資料夾信任：$repo"
  uuid=$(cmd_uuid)
  state_dirs
  cp "$pf" "$STATE_DIR/launch/$name.prompt"
  if [ "$trust" = "trusted" ]; then
    dir=$(git -C "$repo" rev-parse --show-toplevel)
    [ -z "$nowt" ] && wflag=(-w "$name")
  else
    dir=$(cd "$repo" && pwd -P)
  fi
  lf=$(launcher "$name" "$STATE_DIR/launch/$name.prompt" ${wflag[@]+"${wflag[@]}"} -n "$name" --session-id "$uuid" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"})
  tmux new-session -d -s "$name" -c "$dir" "bash $(printf '%q' "$lf")" || die 1 "tmux new-session 失敗：$name"
  j=$(wait_live "$uuid") || die 4 "${WAIT_SECS} 秒內沒有在 registry 看到 ${uuid}（tmux session ${name} 保留著，沒有寫進 sessions.jsonl）。pane 最後幾行：$(pane_tail "$name")"
  j=$(printf '%s' "$j" | jq -c --arg repo "$dir" --arg tmux "$name" '. + {repo: $repo, tmux: $tmux}')
  append "$(printf '%s' "$j" | jq -c --arg m "$model" --arg e "$effort" --arg t "$task" \
    '{event: "spawn", name, sessionId, cwd, repo, tmux, model: $m, effort: $e, task: $t} | with_entries(select(.value != ""))')" >/dev/null
  printf '%s\n' "$j"
}

# stop <name>：結束 process 與 manager 開的 tmux session。archive、close 由 record 記，這裡只在子 session 換過 worktree 時補記 cwd。
cmd_stop() {
  [ $# -eq 1 ] || die 1 "用法：sm.sh stop <name>"
  local name="$1" st id j pid i=0 did=""
  valid_name "$name" || die 1 "名稱格式錯誤：${name}"
  st=$(state_of "$name")
  id=$(printf '%s' "$st" | jq -r '.sessionId // empty')
  if [ -n "$id" ] && j=$(find_live sessionId "$id"); then
    pid=$(printf '%s' "$j" | jq -r '.pid')
    kill -TERM "$pid" 2>/dev/null
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then die 4 "pid ${pid} 在 10 秒內沒有結束"; fi
  fi
  if tmux has-session -t "=$name" 2>/dev/null; then
    if tmux display-message -p -t "=$name:" '#{pane_start_command}' 2>/dev/null | grep -qF "$STATE_DIR/launch/$name.sh"; then
      tmux kill-session -t "=$name"
      did=1
    else
      echo "sm: tmux session ${name} 不是 manager 開的，保留著" >&2
    fi
  fi
  if [ "$st" = "null" ]; then
    [ -n "$did" ] || die 12 "sessions.jsonl 裡沒有 ${name}，也沒有 manager 開的同名 tmux session，什麼都沒停"
  else
    note_worktree "$name" "$st"
  fi
  echo "stopped"
}

# resume <name> [--if-wake <UTC ISO>] [--prompt-only]：從 sessions.jsonl 讀 sessionId、cwd、model、effort 與交接，叫回 session。
# --if-wake：只在 <name> 還是 archived、而且喚醒時間正好是這個值時才做，否則回 11（排程觸發時用，避免重複叫回）。
# --prompt-only：只印出 resume prompt，不啟動。
cmd_resume() {
  [ $# -ge 1 ] || die 1 "用法：sm.sh resume <name> [--if-wake <UTC ISO>] [--prompt-only]"
  local name="$1" ifwake="" only="" st lc id cwd lf j
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --if-wake) [ $# -ge 2 ] || die 1 "--if-wake 缺值"; ifwake="$2"; shift 2 ;;
      --prompt-only) only=1; shift ;;
      *) die 1 "不認得的選項：$1" ;;
    esac
  done
  st=$(need_state "$name") || exit $?
  lc=$(printf '%s' "$st" | jq -r '.lifecycle')
  id=$(printf '%s' "$st" | jq -r '.sessionId // empty')
  cwd=$(printf '%s' "$st" | jq -r '.cwd // empty')
  if [ -n "$ifwake" ]; then
    [ "$lc" = "archived" ] && [ "$(printf '%s' "$st" | jq -r '.wake.at // empty')" = "$ifwake" ] \
      || die 11 "略過：$name 現在是 ${lc}，喚醒時間 $(printf '%s' "$st" | jq -r '.wake.at // "沒有"')，不是 $ifwake"
  fi
  case "$lc" in
    archived) ;;
    running) alive_id "$id" && die 7 "session 還在執行：$name" ;;
    *) die 11 "$name 是 ${lc}，不能 resume" ;;
  esac
  [ -n "$id" ] || die 11 "$name 沒有 sessionId"
  if [ -n "$only" ]; then resume_prompt "$st"; return 0; fi
  model_args "$(printf '%s' "$st" | jq -r '.model // empty')" "$(printf '%s' "$st" | jq -r '.effort // empty')"
  check_unset_env
  [ -d "$cwd" ] || die 5 "cwd 不存在：${cwd}"
  [ -n "$CLAUDE_BIN" ] || die 1 "找不到 claude 執行檔"
  if tmux has-session -t "=$name" 2>/dev/null; then die 3 "tmux session 已存在：${name}"; fi
  state_dirs
  resume_prompt "$st" > "$STATE_DIR/launch/$name.prompt"
  lf=$(launcher "$name" "$STATE_DIR/launch/$name.prompt" -r "$id" -n "$name" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"})
  tmux new-session -d -s "$name" -c "$cwd" "bash $(printf '%q' "$lf")" || die 1 "tmux new-session 失敗：${name}"
  j=$(wait_live "$id") || die 4 "${WAIT_SECS} 秒內沒有在 registry 看到 ${id}（tmux session ${name} 保留著，沒有寫 resume 事件）。pane 最後幾行：$(pane_tail "$name")"
  append "$(jq -n -c --arg n "$name" --arg t "$name" '{event: "resume", name: $n, tmux: $t}')" >/dev/null
  printf '%s' "$j" | jq -c --arg tmux "$name" '. + {tmux: $tmux}'
}

# child-cmd：印出子 skill 的指令。從 plugin 安裝執行時加上 plugin 名稱前綴。
# 路徑取自 $0 原樣，不解開 symlink：從 ~/.claude/skills/ 的 symlink 執行時算一般安裝。
cmd_child_cmd() {
  local skills_dir root pj plugin
  skills_dir="${0%/*/*/*}"
  case "$skills_dir" in */*) root="${skills_dir%/*}" ;; *) root="." ;; esac
  pj="$root/.claude-plugin/plugin.json"
  if [ "${skills_dir##*/}" = "skills" ] && [ -f "$pj" ]; then
    plugin=$(jq -r '.name // empty' "$pj")
    [ -n "$plugin" ] && { echo "/${plugin}:managed-session"; return 0; }
  fi
  echo "/managed-session"
}

sub="${1:-}"
[ $# -gt 0 ] && shift
case "$sub" in
  uuid) cmd_uuid ;;
  trust) [ $# -eq 1 ] || die 1 "用法：sm.sh trust <repo>"; cmd_trust "$1" ;;
  byname) [ $# -eq 1 ] || die 1 "用法：sm.sh byname <name>"; find_unique name "$1" ;;
  spawn) cmd_spawn "$@" ;;
  stop) cmd_stop "$@" ;;
  resume) cmd_resume "$@" ;;
  rmwt) cmd_rmwt "$@" ;;
  sweep) cmd_sweep "$@" ;;
  board) cmd_board "$@" ;;
  record) cmd_record "$@" ;;
  state) cmd_state "$@" ;;
  list) cmd_list "$@" ;;
  wakes) [ $# -eq 0 ] || die 1 "用法：sm.sh wakes"; cmd_wakes ;;
  import) cmd_import "$@" ;;
  convert-orchestrator) cmd_convert_orchestrator "$@" ;;
  child-cmd) cmd_child_cmd ;;
  *) die 1 "用法：sm.sh {uuid|trust|byname|spawn|stop|resume|rmwt|sweep|board|record|state|list|wakes|import|convert-orchestrator|child-cmd} ..." ;;
esac
