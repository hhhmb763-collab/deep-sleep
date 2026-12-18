#!/system/bin/sh
# 开机早期：只清理上一轮残留的 pid / 事件管道 / 运行态。
# 深睡在开机完成后才拉起；快照与账本不在这里动，要等守护启动时按账本还原。
MODDIR=${0%/*}
DATA=/data/adb/deep_sleep
rm -f "$DATA/run/dsleep.pid" "$DATA/run/ds_event.tmp" "$DATA/run/ds_event.fifo" 2>/dev/null
rm -rf "$DATA/run/dsleep.lock.d" 2>/dev/null
[ -f "$MODDIR/bin/common.sh" ] || exit 0
. "$MODDIR/bin/common.sh"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null
chmod 700 "$DATA_DIR" 2>/dev/null
rm -f "$PID_FILE" "$FIFO_FILE" "$RUNTIME_FILE" 2>/dev/null
exit 0
