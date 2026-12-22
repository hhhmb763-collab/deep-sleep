#!/system/bin/sh
# cli.sh —— WebUI 调用的命令接口。写入参数一律白名单/正则校验，杜绝注入。
# 性能：printf 在 Android 上不是内建（~16ms/次），这里统一用 echo + 全局变量。

MODDIR=${0%/*}
MODDIR=${MODDIR%/bin}
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/detect.sh"
. "$MODDIR/bin/powerctl.sh"

psg_pkgs_load
psg_cfg_load

set_kv() {  # $1 key $2 value（调用前已白名单校验）
    _psg_tmp="$CONF_FILE.tmp.$$"
    grep -v "^$1=" "$CONF_FILE" > "$_psg_tmp" 2>/dev/null
    echo "$1=$2" >> "$_psg_tmp"
    chmod 600 "$_psg_tmp" 2>/dev/null
    mv -f "$_psg_tmp" "$CONF_FILE" 2>/dev/null
}

# -> 全局 DAEMON_PID，找到存活守护返回 0
daemon_alive() {
    DAEMON_PID=""
    [ -f "$PID_FILE" ] || return 1
    read -r DAEMON_PID < "$PID_FILE" 2>/dev/null
    # 验明正身：pid 被回收给无关进程时不能算守护活着，更不能去 kill 它。
    psg_pid_is "$DAEMON_PID" daemon.sh || { DAEMON_PID=""; return 1; }
    return 0
}

supervisor_alive() {
    SUP_PID=""
    [ -f "$SUP_PID_FILE" ] || return 1
    read -r SUP_PID < "$SUP_PID_FILE" 2>/dev/null
    psg_pid_is "$SUP_PID" supervisor.sh || { SUP_PID=""; return 1; }
    return 0
}

# 当前场景是“我们关掉了省电模式”吗？是则交回系统开启。
psg_saver_hand_back() {
    _scene=""
    [ -f "$RUNTIME_FILE" ] || return 0
    while IFS= read -r _l; do
        case "$_l" in scene=*) _scene=${_l#scene=} ;; esac
    done < "$RUNTIME_FILE"
    case "$_scene" in
        running|charging) psg_saver_set 1 >/dev/null 2>&1 ;;
    esac
    return 0
}

# 停止守护链：先 supervisor 再 daemon，否则看门狗会立刻把 daemon 拉回来。
# 省电模式最后交回：先交回再停的话，daemon 下一轮评估又会把它关掉。
psg_stop_all() {
    if supervisor_alive && [ "$SUP_PID" != "$$" ]; then
        kill "$SUP_PID" 2>/dev/null
    fi
    if daemon_alive; then
        kill "$DAEMON_PID" 2>/dev/null
        _i=0
        while [ "$_i" -lt 15 ] && psg_pid_is "$DAEMON_PID" daemon.sh; do
            sleep 0.2
            _i=$(( _i + 1 ))
        done
        if psg_pid_is "$DAEMON_PID" daemon.sh; then
            kill -9 "$DAEMON_PID" 2>/dev/null
            _i=0
            while [ "$_i" -lt 10 ] && psg_pid_is "$DAEMON_PID" daemon.sh; do
                sleep 0.2
                _i=$(( _i + 1 ))
            done
        fi
    fi
    rm -f "$PID_FILE" "$SUP_PID_FILE" 2>/dev/null
    psg_saver_hand_back
    # 停没停干净要验，还活着就报失败，不假报已关闭。
    if daemon_alive || supervisor_alive; then
        return 1
    fi
    return 0
}

# 拉起守护链：supervisor 会自己看护 daemon。
psg_start_all() {
    daemon_alive && return 0
    supervisor_alive && return 0
    mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null
    chmod 700 "$DATA_DIR" 2>/dev/null
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$MODDIR/bin/supervisor.sh" >/dev/null 2>&1 < /dev/null &
    else
        nohup sh "$MODDIR/bin/supervisor.sh" >/dev/null 2>&1 < /dev/null &
    fi
    _i=0
    while [ "$_i" -lt 20 ] && ! daemon_alive; do
        sleep 0.2
        _i=$(( _i + 1 ))
    done
    daemon_alive
}

cmd_status() {
    _daemon=0
    _pid=""
    if daemon_alive; then
        _daemon=1
        _pid=$DAEMON_PID
    fi

    _r_scene=""
    _r_pkg=""
    _r_since=0
    _r_mode=poll
    _r_updated=0
    _r_saver=""
    if [ -f "$RUNTIME_FILE" ]; then
        while IFS= read -r _l; do
            case "$_l" in
                scene=*)   _r_scene=${_l#scene=} ;;
                pkg=*)     _r_pkg=${_l#pkg=} ;;
                since=*)   _r_since=${_l#since=} ;;
                mode=*)    _r_mode=${_l#mode=} ;;
                updated=*) _r_updated=${_l#updated=} ;;
                saver=*)   _r_saver=${_l#saver=} ;;
            esac
        done < "$RUNTIME_FILE"
    fi
    [ -z "$_r_scene" ] && _r_scene=unknown

    _cnt=0
    _list=""
    for _t in $TARGETS; do
        _cnt=$(( _cnt + 1 ))
        _list="${_list:+$_list,}$_t"
    done

    _chg=0
    psg_is_charging && _chg=1

    # 守护在跑时 runtime 里的 saver 就是我们设过的真实值；守护没跑才现场读
    if [ "$_daemon" = "1" ] && psg_is_int "$_r_saver"; then
        _saver=$_r_saver
    else
        psg_saver_get
        _saver=$SAVER_NOW
    fi
    psg_version

    echo "daemon=$_daemon"
    echo "daemon_pid=$_pid"
    echo "scene=$_r_scene"
    echo "scene_pkg=$_r_pkg"
    echo "scene_since=$_r_since"
    echo "saver=$_saver"
    echo "targets=$_cnt"
    echo "target_list=$_list"
    echo "enable=$PSG_ENABLED"
    echo "charge_off=$CHARGE_OFF"
    echo "list_detect=$LIST_DETECT"
    echo "charging=$_chg"
    echo "mode=$_r_mode"
    echo "updated=$_r_updated"
    echo "ver=$PSG_VER"
    return 0
}

cmd_pkgs() {
    [ -n "$TARGETS" ] || return 0
    psg_scan
    psg_hit_pkgs
    for _p in $TARGETS; do
        case " $HIT_PKGS " in
            *" $_p "*) echo "$_p running" ;;
            *)         echo "$_p stopped" ;;
        esac
    done
    return 0
}

cmd_add() {
    _p=$1
    case "$_p" in
        ''|*[!A-Za-z0-9._]*|.*|*.|*..*) echo "err=bad_pkg"; return 2 ;;
        *.*) ;;
        *) echo "err=bad_pkg"; return 2 ;;
    esac
    case "$_p" in
        [A-Za-z]*) ;;
        *) echo "err=bad_pkg"; return 2 ;;
    esac
    if grep -qxF "$_p" "$PKG_FILE" 2>/dev/null; then
        echo "ok=exists"
        return 0
    fi
    # 末行没换行时直接追加会和末行粘成一条，两个包名同时失效。
    if [ -s "$PKG_FILE" ] && [ -n "$(tail -c 1 "$PKG_FILE" 2>/dev/null | tr -d '\n')" ]; then
        echo "" >> "$PKG_FILE"
    fi
    echo "$_p" >> "$PKG_FILE"
    chmod 600 "$PKG_FILE" 2>/dev/null
    psg_kick
    echo "ok=added"
    return 0
}

cmd_del() {
    _p=$1
    case "$_p" in
        ''|*[!A-Za-z0-9._]*|.*|*.|*..*) echo "err=bad_pkg"; return 2 ;;
    esac
    _tmp="$PKG_FILE.tmp.$$"
    grep -vxF "$_p" "$PKG_FILE" > "$_tmp" 2>/dev/null
    mv -f "$_tmp" "$PKG_FILE" 2>/dev/null
    chmod 600 "$PKG_FILE" 2>/dev/null
    psg_kick
    echo "ok=deleted"
    return 0
}

cmd_set() {
    case "$1" in
        enable)
            case "$2" in
                0|1) ;;
                *) echo "err=bad_value"; return 2 ;;
            esac
            set_kv enable "$2"
            psg_cfg_load
            if [ "$PSG_ENABLED" = "1" ]; then
                psg_kick
                if psg_start_all; then echo "ok=set"; else echo "err=start_failed"; return 1; fi
            else
                psg_kick
                if psg_stop_all; then echo "ok=set"; else echo "err=stop_failed"; return 1; fi
            fi
            return 0
            ;;
        charge_off|list_detect)
            case "$2" in
                0|1) ;;
                *) echo "err=bad_value"; return 2 ;;
            esac
            set_kv "$1" "$2"
            psg_kick
            echo "ok=set"
            return 0
            ;;
        *)
            echo "err=bad_key"
            return 2
            ;;
    esac
}

case "$1" in
    status) cmd_status ;;
    pkgs)   cmd_pkgs ;;
    add)    cmd_add "$2" ;;
    del)    cmd_del "$2" ;;
    set)    cmd_set "$2" "$3" ;;
    log)
        _n=${2:-120}
        psg_is_int "$_n" || _n=120
        [ "${#_n}" -gt 3 ] && _n=500
        [ "$_n" -gt 500 ] && _n=500
        tail -n "$_n" "$LOG_FILE" 2>/dev/null
        ;;
    *)
        echo "err=unknown_cmd"
        exit 2
        ;;
esac
