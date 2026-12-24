#!/system/bin/sh
# powerctl.sh —— 系统省电模式的读取与开关（只动这一个开关）
#
# 优先 cmd power set-mode（直接调 PowerManagerService 并回写 low_power），
# 失败回落 settings put global low_power。
# 注意：printf 在 Android 上不是内建（一次约 16ms），这里统一用 echo + 全局变量。

# 读当前状态 -> 全局 SAVER_NOW（0/1）
psg_saver_get() {
    _psg_v=$(cmd settings get global low_power 2>/dev/null)
    case "$_psg_v" in
        ''|*[!0-9]*)
            _psg_v=$(settings get global low_power 2>/dev/null)
            ;;
    esac
    case "$_psg_v" in
        1) SAVER_NOW=1 ;;
        *) SAVER_NOW=0 ;;
    esac
    return 0
}

# $1=1/0，成功返回 0
# 切换失败重试两轮（间隔 1 秒）：停用/退出交回省电时守护马上退出，
# 没有下一轮评估兜底，系统一时没生效就会一直留着关。成功路径不增加开销。
psg_saver_set() {
    _psg_want=$1
    psg_saver_get
    [ "$SAVER_NOW" = "$_psg_want" ] && return 0

    _psg_try=0
    while [ "$_psg_try" -lt 3 ]; do
        [ "$_psg_try" -gt 0 ] && sleep 1
        cmd power set-mode "$_psg_want" >/dev/null 2>&1
        psg_saver_get
        [ "$SAVER_NOW" = "$_psg_want" ] && return 0

        settings put global low_power "$_psg_want" >/dev/null 2>&1
        psg_saver_get
        [ "$SAVER_NOW" = "$_psg_want" ] && return 0
        _psg_try=$(( _psg_try + 1 ))
    done

    psg_log "警告：切换省电模式到 $_psg_want 失败"
    return 1
}
