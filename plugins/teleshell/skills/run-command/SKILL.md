---
name: run-command
description: 需要使用者執行 shell 指令時使用，包括正要寫「請輸入 ! …」「請在終端機執行 …」的時候。常見情況：在 worktree 裡不能對主 repo 執行 git pull、登入工具（wrangler login、gh auth login）、依規則要使用者決定的動作。送到 teleshell，使用者在手機上同意後執行，輸出回到這裡。sudo 指令不適用。
---

# run-command：請使用者同意並執行指令

使用者常用手機的 Claude app 操作 session，那裡不能用 `! <指令>`。所以不要請使用者貼指令，改用這個 skill 送出。

## 先確認該不該送

- 你自己能執行，而且不需要使用者決定 → 直接執行，不要送。
- 指令要 `sudo` → teleshell 不支援。請使用者在電腦前執行。
- 指令會印出 token、密碼、私鑰 → 不要送，輸出會進這個對話。需要機密值時用 `telecipher:request-secret`。
- 登入指令會導回 `localhost` → 手機上無法完成。工具有裝置碼選項就一定要加（wrangler 是 `--device`）；沒有就請使用者在電腦前執行。

## 流程

1. 用 Bash 的 `run_in_background: true` 執行：
   ```bash
   bash ${CLAUDE_SKILL_DIR}/scripts/run.sh --cwd /Users/me/dev/app --reason "刪表前要先更新主 repo；worktree session 不能對主 repo 執行 git" -- git pull --ff-only
   ```
   - `--cwd`：執行目錄，寫絕對路徑。要在主 repo 執行時用 `--cwd <主 repo>`，不用 `git -C`。
   - `--reason`：一句話說明為什麼需要。指令被規則擋下時，寫明被什麼擋下。需要使用者開網址、輸入文字時也寫在這裡，例：「同意後要開網址按允許」。
   - `--` 之後是指令。多行、有引號或有 `$` 的指令，先用 Write 工具寫到 scratchpad 的檔案，再用 `--file <檔案>` 取代 `-- <指令>`。
   - 指令由 zsh 執行，不是 bash：`[ a == b ]` 會出錯（用 `=`），沒加引號的 `$x` 不會拆成多個字。需要 bash 時寫成腳本檔，用 `bash <檔案>` 執行。
   - alias 以及和外部程式同名的 shell 函式都不生效。所以 `conda activate` 這類靠函式的指令不能用，改用完整路徑的程式。
   - 指令結束時，它留在背景的程序也會被結束。不要用它啟動常駐服務。
   - 選用：`--session <名稱>`（預設 tmux session 名）、`--expires-minutes`（預設 120，1–1440）、`--timeout-minutes`（執行時限，預設 30，1–240）。
2. 背景輸出的第一行是 `REGISTERED <id> <網址>`。讀到後立刻告訴使用者：指令、目錄、為什麼需要，並附上那個網址。
3. 繼續做不依賴結果的工作。
4. 背景工作結束後，看最後一行：

| 最後一行 | exit code | 怎麼做 |
|--|--|--|
| `DONE <id> exit=<n>` | 0 | 指令跑完了。`exit=0` 是成功，其他是失敗，看上面的輸出 |
| `DENIED <id>` | 5 | 使用者拒絕。不要重送，也不要換方法做同一件事，問使用者怎麼做 |
| `EXPIRED <id>` | 6 | 沒有在期限內同意。告訴使用者，需要時再送 |
| `CANCELLED <id>` | 8 | 需求已取消。仍然需要時再送一次 |
| `STOPPED <id>` | 9 | 執行到一半停止。先檢查做到哪裡 |
| `INTERRUPTED <id>` | 10 | 結果不明。先檢查實際狀態，不要直接重送 |
| `DETACHED <id>` | 11 | 等待被中斷，但使用者已經同意，指令仍在執行或已經結束。**不要重送**，用 `run.sh --wait <id>` 拿結果 |
| 沒有上面任何一行 | 2／3／4／7 | 看 stderr：token 問題／登錄被拒／連不上 teleshell／參數錯。照說明修正，或告訴使用者 |

輸出只附最後 200 行。要看完整輸出：`run.sh --output <id>`。等待的程序被中斷、沒有印出最後一行時：先用 `run.sh --wait <id>` 接回，不要直接重送。沒有人等超過 3 分鐘，待同意的需求會自動取消。

## 規則

- 一筆只做一件事。不要把不相關的動作串在一起。
- 不要在指令裡隱藏動作。執行腳本檔時，在 `--reason` 說明腳本做什麼。送出後不要再改那個腳本。
- 不要讀寫 teleshell 的資料檔，不要用瀏覽器工具開 teleshell 頁面，不要替使用者登入或同意。
