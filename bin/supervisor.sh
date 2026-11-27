#!/system/bin/sh
# supervisor.sh —— 守护进程看门狗：崩了就拉起，模块停用就退出

MODDIR=${0%/*}
MODDIR=${MODDIR%/bin}
. "$MODDIR/bin/common.sh"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null
psg_log "supervisor 启动"

while :; do
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        psg_log "模块已停用，supervisor 退出"
        exit 0
    fi
    sh "$MODDIR/bin/daemon.sh"
    sleep 5
done
