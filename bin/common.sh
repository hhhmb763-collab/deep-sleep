#!/system/bin/sh
# common.sh —— 路径 / 小工具 / 名单读取。所有脚本通过 . 引入。
#
# 性能要点（本机实测）：
#   printf 不是内建（/system/bin/printf，一次 ~16ms），echo / read / kill -0 / case 都是内建。
#   所以热路径里一律用 echo + 全局变量，绝不 fork 外部命令。

[ -n "$PSG_COMMON" ] && return 0
PSG_COMMON=1

# 合并进 deep_sleep 模块后的模块 ID；Mount 根同时兼容 KernelSU / APatch / Magisk。
MODULE_ID=deep_sleep
if [ -z "$MODDIR" ]; then
    MODDIR=""
    for _psg_d in /data/adb/modules/$MODULE_ID /data/adb/ap/modules/$MODULE_ID \
                  /data/adb/modules_update/$MODULE_ID /data/adb/ap/modules_update/$MODULE_ID; do
        [ -f "$_psg_d/module.prop" ] && { MODDIR=$_psg_d; break; }
    done
    [ -z "$MODDIR" ] && MODDIR=/data/adb/modules/$MODULE_ID
fi

# 省电守卫保持原有数据目录，不并入深睡目录：老名单与配置升级后照样在。
DATA_DIR="${PSG_DATA_DIR:-/data/adb/powersave_guard}"
CONF_FILE="$DATA_DIR/config.conf"
PKG_FILE="$DATA_DIR/packages.txt"
STATE_DIR="$DATA_DIR/state"
LOG_DIR="$DATA_DIR/log"
LOG_FILE="$LOG_DIR/daemon.log"
RUNTIME_FILE="$STATE_DIR/runtime"
PID_FILE="$STATE_DIR/daemon.pid"
SUP_PID_FILE="$STATE_DIR/supervisor.pid"
FIFO_FILE="$STATE_DIR/events.fifo"

PROC="${PROC:-/proc}"
POWER_SUPPLY="${POWER_SUPPLY:-/sys/class/power_supply}"

# 进程全没后等待几秒再开省电（防抖，避免刚退出又启动导致来回切）
EXIT_GRACE=5
# 兜底轮询间隔（秒）：日常靠 logcat 事件驱动，这只是事件丢失时的保险
POLL_IDLE=20
POLL_RUNNING=15
# 充电状态快检间隔（秒）：插拔充电器没有系统事件，只能靠采样
POLL_CHARGE=5
# 省电开关状态缓存时长（秒）：省掉每次都 spawn 一个 cmd settings
SAVER_TTL=60

PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/system_ext/bin:$PATH"
export PATH

psg_is_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

psg_int_range() {
    psg_is_int "$1" || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# pid 是不是我们自己的某个脚本进程。只 kill -0 不够：pid 会被回收，
# 残留 pid 文件可能指向无关进程，停守护时会误杀，判活也会误判。
psg_pid_is() {  # $1 pid $2 脚本名（daemon.sh / supervisor.sh）
    psg_is_int "$1" || return 1
    [ -r "$PROC/$1/cmdline" ] || return 1
    _psg_c=$(tr '\0' ' ' < "$PROC/$1/cmdline" 2>/dev/null)
    case "$_psg_c" in *"bin/$2"*) return 0 ;; esac
    return 1
}

# 单调时钟（秒）-> 全局 PSG_NOW；不输出、不 fork
psg_now() {
    _psg_u=""
    read -r _psg_u _psg_x < "$PROC/uptime" 2>/dev/null
    _psg_u=${_psg_u%%.*}
    psg_is_int "$_psg_u" || _psg_u=0
    PSG_NOW=$_psg_u
}

# 写日志（只在状态切换时调用；date 无法避免，一次 ~16ms）
psg_log() {
    mkdir -p "$LOG_DIR" 2>/dev/null
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG_FILE" 2>/dev/null
    _psg_sz=$(wc -c < "$LOG_FILE" 2>/dev/null)
    if psg_is_int "$_psg_sz" && [ "$_psg_sz" -gt 131072 ]; then
        tail -n 300 "$LOG_FILE" > "$LOG_FILE.tmp.$$" 2>/dev/null && mv -f "$LOG_FILE.tmp.$$" "$LOG_FILE"
    fi
}

# 版本号 -> 全局 PSG_VER
psg_version() {
    PSG_VER=""
    [ -f "$MODDIR/module.prop" ] || return 0
    while IFS= read -r _psg_l; do
        case "$_psg_l" in
            version=*) PSG_VER=${_psg_l#version=} ; break ;;
        esac
    done < "$MODDIR/module.prop"
}

# 唤醒守护（写入事件管道；守护不在时最多阻塞 1 秒）
psg_kick() {
    [ -p "$FIFO_FILE" ] || return 0
    timeout 1 sh -c "echo kick >> '$FIFO_FILE'" >/dev/null 2>&1
}

# 读取配置：总开关 enable 与充电规则 charge_off；纯内建解析
# 没有配置文件时按默认（启用 + 充电时关闭省电）处理，老用户升级后行为不变。
psg_cfg_load() {
    PSG_ENABLED=1
    CHARGE_OFF=1
    LIST_DETECT=1
    [ -f "$CONF_FILE" ] || return 0
    while IFS= read -r _psg_l; do
        # 容忍键和等号周围的空白：手改成 enable = 0 也必须真的关掉。
        _psg_k=${_psg_l%%=*}
        while case "$_psg_k" in ' '*) true ;; *) false ;; esac; do _psg_k=${_psg_k# }; done
        while case "$_psg_k" in *' ') true ;; *) false ;; esac; do _psg_k=${_psg_k% }; done
        _psg_v=${_psg_l#*=}
        while case "$_psg_v" in ' '*) true ;; *) false ;; esac; do _psg_v=${_psg_v# }; done
        _psg_v=${_psg_v%%[!0-9]*}
        case "$_psg_k" in
            enable)     case "$_psg_v" in 0|1) PSG_ENABLED=$_psg_v ;; esac ;;
            charge_off) case "$_psg_v" in 0|1) CHARGE_OFF=$_psg_v ;; esac ;;
            list_detect) case "$_psg_v" in 0|1) LIST_DETECT=$_psg_v ;; esac ;;
        esac
    done < "$CONF_FILE"
    return 0
}

# 名单 -> TARGETS（空格分隔，已校验去重）；纯内建解析
psg_pkgs_load() {
    TARGETS=""
    [ -f "$PKG_FILE" ] || return 0
    while IFS= read -r _psg_p; do
        while case "$_psg_p" in ' '*) true ;; *) false ;; esac; do _psg_p=${_psg_p# }; done
        _psg_p=${_psg_p%%[!A-Za-z0-9._]*}    # 只保留合法前缀
        case "$_psg_p" in ''|'#'*) continue ;; esac
        case "$_psg_p" in *.*) ;; *) continue ;; esac
        case " $TARGETS " in *" $_psg_p "*) continue ;; esac
        TARGETS="${TARGETS:+$TARGETS }$_psg_p"
    done < "$PKG_FILE"
    return 0
}
