#!/system/bin/sh
# 开机早期：只清理省电守卫上一轮残留的 pid / 事件管道 / 运行态。
# 深睡在开机完成后才拉起，不在这里做任何事。
MODDIR=${0%/*}
[ -f "$MODDIR/bin/common.sh" ] || exit 0
. "$MODDIR/bin/common.sh"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null
chmod 700 "$DATA_DIR" 2>/dev/null
rm -f "$PID_FILE" "$FIFO_FILE" "$RUNTIME_FILE" 2>/dev/null
exit 0
