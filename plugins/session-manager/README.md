# session-manager

Claude Code plugin。用一個 manager session 在 tmux 裡開出、封存（archive）、叫回（resume）、結束其他 Claude Code session。archive 時可以排一個喚醒時間，到時間 manager 會自動叫回那個 session。

取代 [`session-orchestrator`](../session-orchestrator/)。差別：

- 狀態只記在本機 `~/.claude/session-manager/sessions.jsonl`，沒有總表頁。想在頁面上看時，可以請 manager 開一頁 [`worklog`](../worklog/)，內容由 `sessions.jsonl` 產生。叫回不再依賴 artifact 還讀不讀得到。換帳號後 `claude -r` 能不能接回舊 session 還沒實測。
- 子 session 不回報進度。進度與決策記在各自的 [`worklog`](../worklog/)。
- 只有 manager 寫 `sessions.jsonl`。子 session 收到 ARCHIVE 時，用 `SendMessage` 把交接回給 manager。
- manager 可以隨時關掉重開：重開後讀 `sessions.jsonl` 就接得上，過期的喚醒會在啟動時補叫回。

## 前置需求

- macOS（`sm.sh` 相容內建的 bash 3.2）、tmux、jq、git。
- `gh`（選用）：用來確認 PR 已 merge。沒有時，close 不會清 squash merge 的分支與 worktree。
- 要開子 session 的 git repo 已在 Claude Code 接受過資料夾信任：在該 repo 執行一次 `claude` 並接受即可。
- 已安裝 `worklog` plugin（同一個 marketplace）：`/plugin install worklog@zac-skills`。子 session 預設用它開工作紀錄。

`SendMessage`、`ListAgents`、`CronCreate`、`PushNotification` 都是 Claude Code 內建工具。

## 安裝

```
/plugin install session-manager@zac-skills
```

plugin 裡有兩個 skill：

| 指令 | 誰用 |
|--|--|
| `/session-manager:session-manager` | 你，在 manager session 裡輸入 |
| `/session-manager:managed-session` | manager 寫進子 session 的第一行 prompt，你不用自己輸入 |

## 使用

1. 在 tmux 裡用固定名稱開 manager：`claude -n session-manager`，再輸入 `/session-manager:session-manager`。名稱一定要是 `session-manager`，子 session 只接受這個名稱送來的 `ARCHIVE`。
2. 用自然語言下指令：
   - 「開一個 session 處理 <任務>」：new。開之前它會依任務建議模型與 effort，等你確認。
   - 「archive <名稱>」，可以加「到明天 9 點」：到時間自動叫回。
   - 「resume <名稱>」、「close <名稱>」、「list」。
   - 「archive all」：重開機前用。開機後說「resume all」。
   - 「清一下 <repo> 的殘留」：列出已 merge 的分支與 subagent 留下的 worktree，你同意後才刪。
3. 要改檔的任務一開始就開 worktree。分析、審閱、討論開在主 repo，子 session 要改檔時才自己進 worktree。
4. 子 session 手上的事暫時做完時，會建議你讓它 archive 並排程喚醒。你同意後，它自己請 manager 處理。
5. 子 session 發現不屬於手上任務的新任務時，會問你要不要請 manager 開新 session。你同意後，它把背景與完成條件交給 manager；manager 開之前請你確認模型與 effort，也可以選不開。

## 喚醒的限制

喚醒用 `CronCreate`。排程只存在 manager session 裡，所以 manager 沒開著的時候不會叫醒任何 session；下次開 manager 時，過期的會補叫回。cron 沒有年份，11 個月以後的喚醒不排。

## sessions.jsonl

一行一個事件：`spawn`｜`resume`｜`cwd`｜`archive-request`｜`archive`｜`wake`｜`wake-failed`｜`close`。某個 session 的現況是把它的事件依序摺疊的結果（`sm.sh state <name>`）。`sm.sh` 是唯一的寫入者；不要手動改這個檔。

## 從 session-orchestrator 搬過來

1. 用舊的 orchestrator 對所有 running 的 session 做 `archive all`（舊的子 session 只接受 `session-orchestrator` 送的 ARCHIVE）。
2. 用 `db_list`（`as_file`）匯出舊總表的 `sessions` 與 `reports`，再轉成 `archive` 事件並寫入：
   ```
   sm.sh convert-orchestrator <sessions 檔> <reports 檔> > import.jsonl
   sm.sh import import.jsonl
   ```
   只轉 `archived` 與 `lost`；還在 running 的會列在 stderr。交接比最後一次 archive 請求早的，標成「可能過時」，不重啟背景工作。
3. 開 manager，`resume all`。子 session 會改用 `managed-session`。

## 限制

- `sm.sh` 讀 `~/.claude/sessions/*.json` 判斷 session 是否還在，讀 `~/.claude.json` 判斷資料夾信任，讀 `~/.claude/projects/` 的對話紀錄找出子 session 自己進的 worktree 與 subagent 是誰開的。這些是 Claude Code 沒有公開文件的內部格式，Claude Code 更新後可能失效。
- manager 與子 session 的權限模式不同時，`ARCHIVE` 訊息會被擋下等你核准。
- worktree 在 `<repo>/.claude/worktrees/<名稱>`。archive 時保留 worktree；close 時 worktree 乾淨而且分支已 merge 就直接刪，否則問你。這個 session 留下的已 merge 分支與 subagent worktree 也一起刪。
- `sweep` 只比對最近 1000 個已 merge 的 PR（`SM_PR_LIMIT` 可以改），更早的會保留。沒有多出 commit 的分支只清 `worktree-*`，你自己取名的會保留。
- 只在 macOS 上測試過。

## 內容

| 檔案 | 用途 |
|--|--|
| `skills/session-manager/SKILL.md` | manager 的流程 |
| `skills/session-manager/scripts/sm.sh` | 所有 shell 操作與 `sessions.jsonl` 的讀寫。退出碼見檔案開頭 |
| `skills/managed-session/SKILL.md` | 子 session 的協定：開工、resume、請 manager 開新 session、ARCHIVE |
| `tests/` | `sm.sh` 的測試 |

## 測試

在 `plugins/session-manager/` 裡執行 `bash tests/sm_test.sh`。用假的 claude 與真的 tmux，不花 token。`SendMessage`、`CronCreate` 的部分測不到，要實際跑一次。

## 授權

MIT，見 repo 根目錄的 [`LICENSE`](../../LICENSE)。
