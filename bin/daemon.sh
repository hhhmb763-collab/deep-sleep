#!/system/bin/sh
# daemon.sh —— 省电守卫
#
# 规则：
#   名单内任一应用有进程在跑  -> 关闭系统省电模式
#   接着充电器（规则开启时）  -> 关闭系统省电模式（优先级最高）
#   两者都不满足             -> 开启系统省电模式
#
# 检测靠 logcat events 事件驱动（am_proc_start / am_proc_died / am_kill），
# 另有兜底轮询；不杀进程、不改 CPU 频率、不注入、不 Hook。
#
# 性能：热路径只用 shell 内建（read / echo / kill -0 / case），不 fork 外部命令。
#       printf 在 Android 上不是内建（~16ms/次），全文件禁用。

MODDIR=${0%/*}
MODDIR=${MODDIR%/bin}
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/detect.sh"
. "$MODDIR/bin/powerctl.sh"

mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null

# ---- 单实例 ----
if [ -f "$PID_FILE" ]; then
    _psg_old=""
    read -r _psg_old < "$PID_FILE" 2>/dev/null
    if [ "$_psg_old" != "$$" ] && psg_pid_is "$_psg_old" daemon.sh; then
        exit 0
    fi
fi
echo $$ > "$PID_FILE"

SCENE=""
SCENE_PKG=""
SCENE_SINCE=0
GONE_SINCE=0
WATCH_PID=""
WATCH_FAIL=0
LOG_MODE="poll"
CHG_STATE=-1
LAST_EVAL=0
SAVER_CACHE=-1
SAVER_TS=0
SCAN_SKIPS=0
TARGETS=""
HIT_MAP=""
HIT_PIDS=""
HIT_PKGS=""
PSG_NOW=0
SAVER_NOW=0
PSG_VER=""

write_runtime() {
    mkdir -p "$STATE_DIR" 2>/dev/null
    psg_now
    psg_saver_get
    psg_version
    {
        echo "scene=${SCENE:-empty}"
        echo "pkg=${SCENE_PKG:-}"
        echo "since=${SCENE_SINCE:-0}"
        echo "saver=$SAVER_NOW"
        echo "pids=${HIT_PIDS# }"
        echo "mode=$LOG_MODE"
        echo "updated=$PSG_NOW"
        echo "ver=$PSG_VER"
        echo "pid=$$"
    } > "$RUNTIME_FILE.tmp.$$" 2>/dev/null && mv -f "$RUNTIME_FILE.tmp.$$" "$RUNTIME_FILE" 2>/dev/null
}

set_scene() {
    if [ "$SCENE" != "$1" ] || [ "$SCENE_PKG" != "$2" ]; then
        SCENE=$1
        SCENE_PKG=$2
        SCENE_SINCE=$PSG_NOW
        write_runtime
    fi
}

# 省电开关：带状态缓存。
# 每次读真实状态要 spawn 一个 cmd settings（约 26ms），而状态极少被外部改动，
# 所以命中缓存后 SAVER_TTL(60s) 内不再重复读；插拔电源/改配置会让缓存作废。
# 返回值：0 = 这次真的切换了；1 = 本来就是这个状态（不动作、不打日志）
ensure_off() {
    if [ "$SAVER_CACHE" = "0" ] && [ $(( PSG_NOW - SAVER_TS )) -lt "$SAVER_TTL" ]; then
        return 1
    fi
    psg_saver_get
    if [ "$SAVER_NOW" = "0" ]; then
        SAVER_CACHE=0
        SAVER_TS=$PSG_NOW
        return 1
    fi
    if psg_saver_set 0; then
        SAVER_CACHE=0
        SAVER_TS=$PSG_NOW
        write_runtime
        return 0
    fi
    SAVER_CACHE=-1        # 切换失败，下轮重试
    return 1
}

ensure_on() {
    if [ "$SAVER_CACHE" = "1" ] && [ $(( PSG_NOW - SAVER_TS )) -lt "$SAVER_TTL" ]; then
        return 1
    fi
    psg_saver_get
    if [ "$SAVER_NOW" = "1" ]; then
        SAVER_CACHE=1
        SAVER_TS=$PSG_NOW
        return 1
    fi
    if psg_saver_set 1; then
        SAVER_CACHE=1
        SAVER_TS=$PSG_NOW
        write_runtime
        return 0
    fi
    SAVER_CACHE=-1
    return 1
}

cleanup() {
    # 是我们关掉的省电模式，退出前交回系统开启，别留着一直关。
    case "$SCENE" in
        running|charging)
            psg_now
            if ensure_on; then psg_log "守护退出，已恢复省电模式"; fi
            ;;
    esac
    [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
    rm -f "$FIFO_FILE" "$PID_FILE" "$RUNTIME_FILE".tmp* 2>/dev/null
    psg_log "守护退出 (pid=$$)"
    exit 0
}

start_watcher() {
    command -v logcat >/dev/null 2>&1 || return 1
    [ -p "$FIFO_FILE" ] || return 1
    logcat -b events -s am_proc_start am_proc_died am_kill -T 1 > "$FIFO_FILE" 2>/dev/null &
    WATCH_PID=$!
    LOG_MODE="event"
    return 0
}

# 单次评估
evaluate() {
    psg_now
    _now=$PSG_NOW

    # 两条规则都没启用：完全不介入
    if { [ -z "$TARGETS" ] || [ "$LIST_DETECT" != "1" ]; } && [ "$CHARGE_OFF" != "1" ]; then
        if [ "$SCENE" != "empty" ] || [ -n "$SCENE_PKG" ]; then
            # 之前是我们把省电关掉的，现在不接管了 -> 交回开启状态
            case "$SCENE" in
                running|charging)
                    if ensure_on; then psg_log "已开启省电模式"; fi
                    ;;
            esac
            SCENE=empty
            SCENE_PKG=""
            SCENE_SINCE=$_now
            GONE_SINCE=0
            HIT_MAP=""
            HIT_PIDS=""
            HIT_PKGS=""
            psg_log "名单检测关闭或名单为空且充电规则关闭，不介入省电模式"
            write_runtime
        fi
        return 0
    fi

    _hold=""
    _pkg=""

    # 充电优先级最高：接着充电器就保持省电关闭，此时不再看名单
    if [ "$CHARGE_OFF" = "1" ] && psg_is_charging; then
        _hold="charging"
    elif [ "$LIST_DETECT" != "1" ]; then
        : # 名单检测开关关着：不看名单软件，只剩充电规则
    elif psg_pids_alive && [ "$SCAN_SKIPS" -lt 4 ]; then
        # 上次扫到的进程都还活着（kill -0，约 0.6ms），省掉一次 ~45ms 的全量扫描；
        # 最多连续跳过 4 次就强制重扫一次，避免 pid 被复用时误判为仍在运行
        _hold="running"
        _pkg=${HIT_PKGS%% *}
        SCAN_SKIPS=$(( SCAN_SKIPS + 1 ))
    else
        psg_scan
        psg_hit_pkgs
        SCAN_SKIPS=0
        if [ -n "$HIT_PIDS" ]; then
            _hold="running"
            _pkg=${HIT_PKGS%% *}
        fi
    fi

    if [ -n "$_hold" ]; then
        GONE_SINCE=0
        if ensure_off; then
            case "$_hold" in
                running)  psg_log "$_pkg 运行中，已关闭省电模式" ;;
                charging) psg_log "已接上充电器，已关闭省电模式" ;;
            esac
        fi
        set_scene "$_hold" "$_pkg"
    else
        if [ "$GONE_SINCE" = "0" ]; then
            GONE_SINCE=$_now
            case "$SCENE" in
                running)  psg_log "目标进程已全部退出，${EXIT_GRACE}s 后开启省电模式" ;;
                charging) psg_log "已拔掉充电器，${EXIT_GRACE}s 后开启省电模式" ;;
            esac
        fi
        if [ $(( _now - GONE_SINCE )) -ge "$EXIT_GRACE" ]; then
            if ensure_on; then psg_log "已开启省电模式（电量=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%）"; fi
        fi
        set_scene stopped ""
    fi
    return 0
}

# ---------------- 初始化 ----------------
psg_pkgs_load
psg_cfg_load

# 总开关关着就不该有守护在跑：它会把省电模式按名单一直关掉。
if [ "$PSG_ENABLED" != "1" ]; then
    psg_log "省电守卫已关闭，守护不启动"
    rm -f "$PID_FILE" 2>/dev/null
    exit 0
fi

FIFO_OK=0
rm -f "$FIFO_FILE" 2>/dev/null
if mkfifo "$FIFO_FILE" 2>/dev/null; then
    exec 3<>"$FIFO_FILE"
    FIFO_OK=1
    start_watcher
else
    psg_log "事件管道创建失败，仅使用轮询"
fi

trap cleanup TERM INT HUP

psg_log "守护启动 pid=$$ 模式=${LOG_MODE} 目标=${TARGETS:-无} 充电规则=${CHARGE_OFF} 名单检测=${LIST_DETECT} 电量=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)%"
evaluate
write_runtime
psg_now
LAST_EVAL=$PSG_NOW
if [ "$CHARGE_OFF" = "1" ]; then
    CHG_STATE=0
    psg_is_charging && CHG_STATE=1
fi

# ---------------- 主循环 ----------------
# 等待策略：用「到期时刻」而不是 read 超时来计时。手机上 am_proc_start 这类无关事件
# 很频繁，靠 read -t 当定时器会被不断重置，兜底轮询可能几十分钟不触发。
# 充电规则开启时另外每 POLL_CHARGE 秒做一次只含充电判断的快检。
while :; do
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        psg_log "模块已停用，守护退出"
        cleanup
    fi

    # 本轮完整评估的间隔：防抖期间 1s，目标运行中 POLL_RUNNING，其余 POLL_IDLE
    if [ "$GONE_SINCE" != "0" ]; then
        _due=1
    elif [ "$SCENE" = "running" ]; then
        _due=$POLL_RUNNING
    else
        _due=$POLL_IDLE
    fi

    # 醒来的间隔：完整评估的间隔，最多再被充电快检截断
    _wait=$_due
    if [ "$CHARGE_OFF" = "1" ] && [ "$_wait" -gt "$POLL_CHARGE" ]; then
        _wait=$POLL_CHARGE
    fi

    # 睡到「到期」或「出现关心的事件」；无关事件只消耗时间，不重置计时
    _need=0
    _end=$(( PSG_NOW + _wait ))
    if [ "$FIFO_OK" != "1" ]; then
        # 没有事件管道就老实睡满这一轮；直接 read 一个没打开的 fd 会立刻失败，
        # 外层循环空转把 CPU 拉满。
        sleep "$_wait"
    fi
    while [ "$FIFO_OK" = "1" ]; do
        psg_now
        _rem=$(( _end - PSG_NOW ))
        if [ "$_rem" -le 0 ]; then
            break
        fi
        if read -t "$_rem" _line <&3 2>/dev/null; then
            case "$_line" in
                kick*)
                    # WebUI 变更通知：下面常规流程会重新解析并比较
                    psg_log "收到 WebUI 变更通知"
                    _need=1
                    break
                    ;;
            esac
            # 事件里出现目标包名才算数
            for _tgt in $TARGETS; do
                case "$_line" in
                    *"$_tgt"*) _need=1 ;;
                esac
            done
            [ "$_need" = "1" ] && break
        else
            break
        fi
    done

    psg_now
    _now=$PSG_NOW

    # 名单/配置变更：纯内建解析 + 字符串比较（约 1ms，同一秒内改两次也能发现）
    _psg_prev=$TARGETS
    psg_pkgs_load
    if [ "$_psg_prev" != "$TARGETS" ]; then
        psg_log "名单已更新 目标=${TARGETS:-无}"
        _need=1
    fi

    _psg_prev_en=$PSG_ENABLED
    _psg_prev=$CHARGE_OFF
    _psg_prev_ld=$LIST_DETECT
    psg_cfg_load
    # 用户在 WebUI 关掉了总开关：先把手里的省电模式交回系统，再退出。
    if [ "$_psg_prev_en" = "1" ] && [ "$PSG_ENABLED" != "1" ]; then
        case "$SCENE" in
            running|charging)
                if ensure_on; then psg_log "省电守卫已关闭，已恢复省电模式"; fi
                ;;
        esac
        SCENE=disabled
        SCENE_PKG=""
        write_runtime
        psg_log "省电守卫已关闭，守护退出"
        [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
        rm -f "$FIFO_FILE" "$PID_FILE" "$RUNTIME_FILE".tmp* 2>/dev/null
        exit 0
    fi
    if [ "$_psg_prev" != "$CHARGE_OFF" ]; then
        psg_log "配置已更新 充电规则=${CHARGE_OFF}"
        SAVER_CACHE=-1
        _need=1
    fi
    if [ "$_psg_prev_ld" != "$LIST_DETECT" ]; then
        psg_log "配置已更新 名单检测=${LIST_DETECT}"
        SAVER_CACHE=-1
        _need=1
    fi

    # 充电快检（约 0.6ms）
    if [ "$CHARGE_OFF" = "1" ]; then
        _chg=0
        psg_is_charging && _chg=1
        if [ "$_chg" != "$CHG_STATE" ]; then
            CHG_STATE=$_chg
            SAVER_CACHE=-1     # 插拔后系统可能改过省电开关，缓存作废
            _need=1
        fi
    fi

    # 事件监听保活（连续失败 3 次就放弃，退回纯轮询）
    if [ -n "$WATCH_PID" ] && ! kill -0 "$WATCH_PID" 2>/dev/null; then
        WATCH_FAIL=$(( WATCH_FAIL + 1 ))
        if [ "$WATCH_FAIL" -le 3 ]; then
            psg_log "事件监听退出，重新拉起（第 $WATCH_FAIL 次）"
            start_watcher || WATCH_PID=""
        else
            if [ "$WATCH_FAIL" = "4" ]; then
                psg_log "事件监听无法保持，改为纯轮询"
            fi
            WATCH_PID=""
            LOG_MODE="poll"
        fi
    fi

    # 到点也做一次完整评估
    if [ $(( _now - LAST_EVAL )) -ge "$_due" ]; then
        _need=1
    fi

    if [ "$_need" = "1" ]; then
        evaluate
        psg_now
        LAST_EVAL=$PSG_NOW
    fi
done
