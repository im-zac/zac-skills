#!/bin/bash
# 向 teleshell 送出指令並等結果。邏輯在 run.py，只用 python3 標準函式庫。
exec /usr/bin/env python3 -I "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run.py" "$@"
