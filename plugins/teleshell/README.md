# teleshell plugin

搭配 https://github.com/im-zac/teleshell 使用。裝好 teleshell 並跑過 `bun run setup`（產生 `~/.teleshell/token`）後，這個 skill 就能用。

安裝：

```
/plugin install teleshell --marketplace im-zac/zac-skills
```

Skill：`run-command`。agent 需要使用者執行指令時（例如 worktree 裡不能更新主 repo、登入工具），送出指令並在背景等待。使用者在手機頁面看到完整指令，同意後執行，輸出與 exit code 回到 agent。

需要 macOS 內建或 Xcode Command Line Tools 的 `python3`，只用標準函式庫。
