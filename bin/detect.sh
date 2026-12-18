#!/system/bin/sh
# detect.sh —— 只读检测：名单内应用是否有进程在跑 + 是否接着充电器
# 只用 /proc/<pid>/cmdline 与 /sys/class/power_supply；不注入、不 ptrace、不读进程内存。

# 扫描 TARGETS，结果写入 HIT_MAP="pkg:pid ..." 与 HIT_PIDS="pid ..."
# 约 33ms，只在「上次扫到的进程已经不在了」时才需要调用
psg_scan() {
    HIT_MAP=""
    HIT_PIDS=""
    [ -n "$TARGETS" ] || return 0

    _psg_args=""
    for _psg_t in $TARGETS; do
        _psg_args="$_psg_args -e $_psg_t"
    done

    # 通配交给 grep 自己展开（少一次全量 stat），只把命中路径交给循环
    _psg_hits=$(grep -laF $_psg_args "$PROC"/[0-9]*/cmdline 2>/dev/null)
    [ -n "$_psg_hits" ] || return 0

    set -f
    for _psg_f in $_psg_hits; do
        _psg_pid=${_psg_f#"$PROC"/}
        _psg_pid=${_psg_pid%/cmdline}
        psg_is_int "$_psg_pid" || continue
        [ -r "$_psg_f" ] || continue
        # cmdline 是 NUL 分隔，取首个字段（进程名，可能是 com.x.y:remote）
        _psg_n=$( (tr '\0' '\n' < "$_psg_f") 2>/dev/null | sed -n 1p )
        _psg_n=${_psg_n%%:*}
        case " $TARGETS " in
            *" $_psg_n "*) ;;
            *) continue ;;
        esac
        HIT_PIDS="$HIT_PIDS $_psg_pid"
        HIT_MAP="$HIT_MAP $_psg_n:$_psg_pid"
    done
    set +f
    return 0
}

# 上次扫到的进程是否都还活着（kill -0 是内建，约 0.7ms）
psg_pids_alive() {
    [ -n "$HIT_PIDS" ] || return 1
    for _psg_pp in $HIT_PIDS; do
        kill -0 "$_psg_pp" 2>/dev/null || return 1
    done
    return 0
}

# 命中的包名去重后写入全局 HIT_PKGS（不用 $(...) 取输出，省一次 fork）
psg_hit_pkgs() {
    HIT_PKGS=""
    for _psg_m in $HIT_MAP; do
        _psg_p=${_psg_m%%:*}
        case " $HIT_PKGS " in
            *" $_psg_p "*) continue ;;
        esac
        HIT_PKGS="${HIT_PKGS:+$HIT_PKGS }$_psg_p"
    done
    return 0
}

# 是否接着充电器（插着就算，含已充满/暂停充电）
# 优先 sysfs（内建 read，约 0.3ms），实在拿不到才回落 dumpsys battery（约 40ms）
psg_is_charging() {
    for _psg_f in "$POWER_SUPPLY"/*/online; do
        case "$_psg_f" in */battery/online) continue ;; esac
        [ -r "$_psg_f" ] || continue
        _psg_v=""
        read -r _psg_v < "$_psg_f" 2>/dev/null
        [ "$_psg_v" = "1" ] && return 0
    done
    _psg_st=""
    read -r _psg_st < "$POWER_SUPPLY/battery/status" 2>/dev/null
    case "$_psg_st" in
        Charging|Full)
            return 0
            ;;
        '')
            dumpsys battery 2>/dev/null \
                | grep -qE 'AC powered: true|USB powered: true|Wireless powered: true' && return 0
            ;;
    esac
    return 1
}
