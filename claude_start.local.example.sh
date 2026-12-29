# 個人設定範例：複製成 claude_start.local.sh 再改（該檔不進版控，可放自己的 key）
# 最後才載入，所以這裡可以覆寫任何函式、alias 與變數。

# export EXAMPLE_API_KEY="請換成自己的值"
# alias hs='harness status'

# 下列開關在入口執行時就要有值，請寫在 ~/.zshrc 的 source 那行之前，寫在這裡太晚：
# export AI_HARNESS_DISABLE="05-example 10-example"   # 不載入的模組，空白分隔
# export AI_HARNESS_LINK=0                            # 不建立 slash command 連結
# export CC_LOG_DIR="$HOME/example-logs"              # 記錄檔位置
