#!/bin/zsh
# 知轻本地微服务后台守护进程
# 生命周期与 QQMatrix 插件完全绑定：单例运行，平稳自愈，退出时清理干净
export PATH="$HOME/.local/bin:$HOME/.local/node-v22.11.0-darwin-arm64/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.gemini/bin:$PATH"

SERVER_DIR="/Library/Code-Res/plan-maker-manager-flutter/server"
PID_FILE="/tmp/zhiqing_daemon.pid"
LOG_FILE="/tmp/zhiqing_daemon.log"
MAX_LOG_BYTES=10485760
MY_PID=$$

rotate_log_if_needed() {
    if [ -f "$LOG_FILE" ]; then
        local size
        size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$size" -gt "$MAX_LOG_BYTES" ]; then
            mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
        fi
    fi
}

log_msg() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [Zhiqing-Daemon] $1" | tee -a "$LOG_FILE"
}

# 1. 单例进程锁保护：严禁多开守护脚本，防止互相踩踏
if [ -f "$PID_FILE" ]; then
    OLD_PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        if ps -p "$OLD_PID" -o command= 2>/dev/null | grep -q "daemon.sh"; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [Zhiqing-Daemon] ℹ️ 已有守护进程在运行 (PID: $OLD_PID)，跳过重复启动。"
            exit 0
        fi
    fi
fi
echo "$MY_PID" > "$PID_FILE"

log_msg "⚡️ 正在启动知轻微服务守护 (PID: $MY_PID)..."

# 2. 启动或复用本地 Node.js 微服务 (端口 3000)
if lsof -i :3000 >/dev/null 2>&1 && pgrep -f "server/src/server.js" >/dev/null 2>&1; then
    SERVER_PID=$(pgrep -f "server/src/server.js" | head -n 1)
    log_msg "✅ 本地 Node 微服务已在运行 (PID: $SERVER_PID)"
else
    # 清理残留死锁
    pkill -9 -f "server/src/server.js" 2>/dev/null
    rotate_log_if_needed
    cd "$SERVER_DIR"
    node "$SERVER_DIR/src/server.js" >> "$LOG_FILE" 2>&1 &
    SERVER_PID=$!
    log_msg "✅ 本地 Node 微服务已启动 (PID: $SERVER_PID)，日志: $LOG_FILE"
fi

# 3. 退出清理：当 QQMatrix 关闭插件或退出时，清理 PID 锁和知轻专属 Node 微服务
cleanup() {
    log_msg "🛑 收到退出信号，安全退出知轻本地微服务..."
    rm -f "$PID_FILE" 2>/dev/null
    kill -9 "$SERVER_PID" 2>/dev/null
    pkill -9 -P "$MY_PID" 2>/dev/null
    pkill -9 -f "server/src/server.js" 2>/dev/null
    exit 0
}
trap cleanup INT TERM HUP EXIT

# 4. 后台平稳健康巡检循环
while true; do
    sleep 5

    # [检测 1] 本地 Node 服务存活保障
    if ! kill -0 "$SERVER_PID" 2>/dev/null || ! lsof -i :3000 >/dev/null 2>&1; then
        log_msg "⚠️ Node 微服务未运行，正在拉起..."
        rotate_log_if_needed
        cd "$SERVER_DIR"
        node "$SERVER_DIR/src/server.js" >> "$LOG_FILE" 2>&1 &
        SERVER_PID=$!
    fi
done
