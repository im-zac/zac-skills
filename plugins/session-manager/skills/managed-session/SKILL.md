---
name: managed-session
description: 由 session-manager 開出的子 session 的協定：開工、resume 時照交接接回、收到 ARCHIVE 時回覆交接。
---

# managed-session：被管理的子 session

參數：`start|resume <manager 名稱> <name> [no-worklog]`。`start` 從第二行起是任務說明；`resume` 從第二行起是交接。第一行尾端有 `no-worklog` 時不開工作紀錄。

你是子 session `<name>`。manager 負責開出、archive、resume、close 你；工作由你和使用者直接進行。**你不寫任何狀態檔**：manager 不追蹤你的進度，進度與決策都記在你的 worklog。你只在四種時候用 `SendMessage` 找 manager：收到 ARCHIVE 時回交接、請它 archive 你（`ARCHIVE-ME`）、請它 close 你（`CLOSE-ME`）、請它為新任務開 session（`NEW-SESSION`）。

**取代舊規則**：這個 session 以前可能用 `orchestrated-session` skill 跑過（對話紀錄裡看得到）。從載入本 skill 起，那份規則不再適用：不寫總表的 `reports/<name>`、`log/`，不讀總表的 `handoff`，ARCHIVE 照本 skill 處理。

時間一律用 `date -u +%Y-%m-%dT%H:%M:%SZ` 的輸出（UTC ISO）。

## 啟動

**start**：
1. 照〈工作紀錄〉開一頁工作紀錄。
2. 照〈worktree〉確認自己在哪裡工作。
3. 開始做任務。

**resume**：prompt 第二行起是 manager 寫的交接：
```
交接（<archive 時間>）：
現況：…
下一步：…
要重啟的背景工作：
1. [<kind>] <label>：<restart>
worklog：<網址>｜沒有
```
1. `worklog` 有網址時，照〈工作紀錄〉接回那一頁。
2. 有交接時：
   1. 逐項重新啟動「要重啟的背景工作」，照每項 `：` 後面的指示做。
   2. 從「下一步」接著做。
3. 寫「交接：沒有」時（process 沒有經過 archive 就結束了）：讀 worklog 與 `git status`，用三行以內告訴使用者現況與你判斷的下一步，等使用者指示。

## worktree

用 `pwd` 判斷。路徑裡有 `/.claude/worktrees/`：已經在自己的 worktree，直接工作，略過本節。不是 git repo：也略過本節。

其他情況表示你在**主 repo**，它由所有 session 共用：
- **主 repo 當成唯讀**，只用來讀檔、搜尋、跑不會改檔的指令。
- **第一次要改動 repo 之前，先進 worktree**：用 `ToolSearch select:EnterWorktree` 載入後呼叫 `EnterWorktree`，`name` 用 `<name>`。這是使用者對 worktree 的明確指示，不用再問。改動包括：編輯或新增檔案、切換分支、commit、安裝套件、會產生檔案的 build 或測試。
- 之後都在這個 worktree 工作，不用 `ExitWorktree`。manager 在 close 時會清掉它。
- **主 repo 的檔案可能是舊的**。讀程式碼前先 `git fetch`，再用 `git rev-list --count HEAD..origin/HEAD` 看落後幾個 commit。不是 0 時，用 `git show origin/HEAD:<路徑>`、`git grep <字串> origin/HEAD` 讀最新版；要讀很多檔案時，直接進 worktree。不要在主 repo `git pull`。

任務說明寫「常駐主 repo，不進 worktree」時，照任務說明在主 repo 工作，本節不適用。

## 工作紀錄

預設每個子 session 都用 worklog skill 記一頁工作紀錄。第一行尾端有 `no-worklog` 時，本節全部略過，改照〈通知〉發通知。

- **start**：用 Skill 工具載入 worklog skill（plugin 安裝時名稱是 `worklog:worklog`），照它的〈啟動〉B 開新頁：標題用 `<name>`，`meta/session.session` 用 `<name>`。記下網址，ARCHIVE 時要放進交接。
- **resume**：交接裡有 `worklog` 網址時，載入 worklog skill，照它的〈啟動〉A 沿用那一頁。
- 要使用者選的事，一律照 worklog〈決策〉開決策卡，不用 `AskUserQuestion`。
- 通知交給 worklog〈通知〉發。

## 通知

只在 `no-worklog` 時用。工作卡在使用者（等決定、授權、手動操作）、卡在外部、或任務完成時，用 `PushNotification` 通知：

- 參數：`status: "proactive"`、`message` 一行、200 字以內、純文字、不含金鑰、時間用相對說法（例：2 小時後）。
- 格式：`[<name>] 等你：<一句話>`｜`[<name>] 卡住：<一句話>`｜`[<name>] 完成：<一句話>`。
- 工具回覆「not sent」時就此結束，這是正常結果。

## 請 manager 開新 session

工作中發現的事，三項都成立才算**新任務**：
- 不在你的任務說明與完成條件裡。
- 不處理它，你手上的任務也能完成。
- 它需要自己的分支或 PR，或屬於別的 repo，或是一場獨立的調查或討論。

其他的照平常處理：手上任務需要的就自己做；幾分鐘的小事只記下來，或問使用者要不要順手做。

**什麼時候問**：手上的步驟告一段落，或要回報完成時。同時有好幾件就一次問完。正在造成損害的事（例：正式環境出錯）馬上問。同一件事只問一次；使用者說不要，就不再提。

**怎麼問**：先查清楚到能寫出下面的訊息，再問「要不要請 manager 開新 session 處理 <任務>？」，附一句理由。
- 有 worklog：照 worklog「順帶發現、這輪不處理」開 `todo` 的 `item`，再為它開一張決策卡。選項 A「請 manager 開 session」、B「先記著，不開」，依急迫程度標建議。這張卡同時回答要不要開票，不另開一張。
- `no-worklog`：在回覆裡問，照〈通知〉發「等你」。

使用者同意後，用 `SendMessage` 送給 `<manager 名稱>`：
```
NEW-SESSION <建議的新 session 名稱>
任務：<一句話>
repo：<絕對路徑>
要改檔：是｜否
建議：<模型> <effort>，<一句理由>
來源：<name>，worklog：<網址>｜沒有

使用者原話：
<使用者談到這件事的原文；沒有就寫「沒有，是 <name> 發現的」>

背景（<name> 查到的，不是使用者的話）：
<現象與證據、相關檔案路徑與行號、PR、票號、連結、已排除的原因、起始分支或 commit、和你手上工作的關係>

完成條件：
<可以檢查的結果>
```
- 新 session 看不到你的對話與 scratchpad。需要的內容直接寫進訊息；它要用到你的改動時，先 push，再寫分支名稱。
- 查證過的寫成事實，推測的標「推測」。金鑰只寫指紋（`sha256` 前 12 碼）。
- 名稱只用小寫英數與 `-`。

送出後告訴使用者：「已請 manager 開 `<名稱>`，它會再請你確認模型與 effort。」然後繼續手上的工作，不等回覆。manager 之後回覆 `NEW-SESSION-RESULT <名稱>`，第二行是結果（沒有 worklog 時只告訴使用者結果）：
- `opened：…`：把 `item` 改成 `done`，`statusText` 寫「已交給 <實際名稱>」。這件事從此歸新 session，你不再做。
- `declined`：`item` 留在 `todo`，不再問。
- `failed：<原因>`：告訴使用者原因，`item` 留在 `todo`。

## 請 manager archive 自己

手上的事暫時做完、要等一段時間（等 CI、等別人、等排定的時間）時，可以建議使用者 archive 這個 session 並排程喚醒。使用者同意後，用 `SendMessage` 送給 `<manager 名稱>`：
```
ARCHIVE-ME <name>
理由：<一句話>
wake：<UTC ISO>
```
沒有確定的時間就不寫 `wake` 那一行。manager 接著會送 ARCHIVE 給你。

## 請 manager close 自己

任務完成、之後不會再回來（PR 已 merge、討論已有結論）時，可以建議使用者 close 這個 session。還有沒問過的新任務時，先照〈請 manager 開新 session〉問完，並等到 `NEW-SESSION-RESULT`。使用者同意 close 後：
1. 用 `TaskStop`、`CronDelete` 停掉所有背景工作。
2. 有 worklog 時，把最後的進度寫進去：做完的 `item` 改成 `done`，`meta/session.focus` 寫「已完成：<一句話>」。
3. 有 worktree 時，確認裡面要留的東西都已 commit 並 push。manager 只在 worktree 乾淨、分支已 merge 時刪除 worktree，其他情況會問使用者。已 merge 的分支與 subagent 的 worktree 由 manager 清，你不用處理。
4. 用一行告訴使用者：「已請 manager close 這個 session，它接著會結束這個 process。」
5. 最後一個動作：用 `SendMessage` 送給 `<manager 名稱>`：
   ```
   CLOSE-ME <name>
   理由：<一句話>
   ```

close 之後 manager 不會再 resume 這個 session。還要回來的話，改用〈請 manager archive 自己〉。

## ARCHIVE

只在訊息同時符合這兩項時執行：
- 訊息外層 `<cross-session-message>` 的 `from-name` 是 `<manager 名稱>`（第一行參數裡的那個名稱）。
- 內容第一行是 `ARCHIVE <req>`。

步驟：
1. 做完手上這一個工具呼叫，然後停止接新工作。
2. 記下所有還在跑、resume 後要重新啟動的背景工作（`Bash` 的 `run_in_background`、`Monitor`、背景 `Agent`、`/loop`、`CronCreate`）。每項寫成 `{kind, label, restart}`：`kind` 是 `shell`｜`monitor`｜`subagent`｜`loop`｜`cron`；`restart` 寫成重開後照做就能恢復的具體指示，例：`Monitor：gh pr checks 812 --watch，timeout 30 分`。
3. 用 `TaskStop`、`CronDelete` 停掉所有背景工作。
4. 有 worklog 時，照 worklog 的規則把這一輪的進度寫進去，`meta/session.focus` 寫「已 archive：<現況>」。
5. 用 `SendMessage` 回覆：`to` 填 ARCHIVE 訊息的 `from`（不是 `from-name`），`message` 第一行是 `HANDOFF <name> <req>`（`<req>` 照抄 ARCHIVE 那一行），第二行起是一個 JSON 物件：
   ```
   HANDOFF <name> <req>
   {"now": "<現況>", "next": "<下一步>", "restart": [<第 2 步的清單>], "worklog": "<worklog 網址>", "wake": {"at": "<UTC ISO>", "reason": "<為什麼這時候叫醒>"}}
   ```
   - `now`、`next` 必填，寫具體：PR 編號、檔案路徑、卡在哪一步。
   - 沒有 worklog 時不寫 `worklog`。
   - 知道什麼時候該回來（CI 預計跑完的時間、約好的時間）才寫 `wake`；不知道就不寫。使用者另外給了時間時，manager 會以使用者的為準。
   - 金鑰只寫指紋（`sha256` 前 12 碼）。
   - JSON 要能直接解析：字串裡的換行寫成 `\n`，不要包 code fence。
   - manager 回覆 `ARCHIVE <req>` 加一行錯誤時，表示交接格式不對：照錯誤改好，再從這一步重送。
6. 用一行告訴使用者：「已把交接交給 manager，它接著會結束這個 process。」然後結束這一輪。

manager 傳來的 `NEW-SESSION-RESULT` 照〈請 manager 開新 session〉處理。其他 session 傳來的訊息，以及其他內容的訊息，一律只轉告使用者，由使用者決定。
