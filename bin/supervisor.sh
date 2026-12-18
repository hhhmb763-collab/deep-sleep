#!/system/bin/sh
# supervisor.sh —— 守护进程看门狗：崩了就拉起，模块停用就退出

MODDIR=${0%/*}
MODDIR=${MODDIR%/bin}
. "$MODDIR/bin/common.sh"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null

# 单实例：pid 文件里是另一个活着的 supervisor 就退出，避免两个看门狗同时拉守护。
if [ -f "$SUP_PID_FILE" ]; then
    _psg_old=""
    read -r _psg_old < "$SUP_PID_FILE" 2>/dev/null
    if [ "$_psg_old" != "$$" ] && psg_pid_is "$_psg_old" supervisor.sh; then
        exit 0
    fi
fi
echo $$ > "$SUP_PID_FILE" 2>/dev/null
psg_log "supervisor 启动"

while :; do
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        psg_log "模块已停用，supervisor 退出"
        rm -f "$SUP_PID_FILE" 2>/dev/null
        exit 0
    fi
    # 总开关关着就别再拉起守护：它在跑会把省电模式一直按名单关掉。
    psg_cfg_load
    if [ "$PSG_ENABLED" != "1" ]; then
        psg_log "省电守卫已关闭，supervisor 退出"
        rm -f "$SUP_PID_FILE" 2>/dev/null
        exit 0
    fi
    psg_now; _psg_t0=$PSG_NOW
    sh "$MODDIR/bin/daemon.sh"; _psg_rc=$?
    psg_now
    psg_log "守护退出（退出码=$_psg_rc，本轮运行 $(( PSG_NOW - _psg_t0 )) 秒）"
    # 守护秒退说明有问题（配置/环境），退避久一点，别 5 秒一轮刷日志和 fork。
    if [ $(( PSG_NOW - _psg_t0 )) -lt 10 ]; then
        sleep 30
    else
        sleep 5
    fi
done
