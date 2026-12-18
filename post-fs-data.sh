#!/system/bin/sh
# 开机早期：只清理深睡上一轮的运行时残留（pid / 事件管道 / 运行锁）。
# 快照与账本不在这里动：它们要等守护启动时按账本还原，删了就还原不了。
DATA=/data/adb/deep_sleep
rm -f "$DATA/run/dsleep.pid" "$DATA/run/ds_event.tmp" "$DATA/run/ds_event.fifo" 2>/dev/null
rm -rf "$DATA/run/dsleep.lock.d" 2>/dev/null
exit 0
