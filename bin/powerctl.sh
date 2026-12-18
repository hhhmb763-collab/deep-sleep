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
psg_saver_set() {
    _psg_want=$1
    psg_saver_get
    [ "$SAVER_NOW" = "$_psg_want" ] && return 0

    cmd power set-mode "$_psg_want" >/dev/null 2>&1
    psg_saver_get
    [ "$SAVER_NOW" = "$_psg_want" ] && return 0

    settings put global low_power "$_psg_want" >/dev/null 2>&1
    psg_saver_get
    if [ "$SAVER_NOW" != "$_psg_want" ]; then
        psg_log "警告：切换省电模式到 $_psg_want 失败"
        return 1
    fi
    return 0
}
