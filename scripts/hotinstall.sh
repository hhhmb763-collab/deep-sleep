#!/system/bin/sh
# KernelSU 热安装后执行（customize.sh 里的 MODULE_HOT_RUN_SCRIPT 指向这里）。
#
# 热安装时 KernelSU 已经用新版本替换了模块目录，但不会执行 service.sh，
# 也不会替我们停掉旧进程。这里只做两件事：
#   1) 让旧的深睡守护自己退出（撤 Doze、还原常量、撤临时白名单）；
#   2) 深睡开关是开的就按新脚本重新拉起。
# 模块处于暂停/停用/安全模式时保持停住，不替用户恢复。

set -u
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || exit 0
DATA=/data/adb/deep_sleep
DS_PID="$DATA/run/dsleep.pid"
DS_SH="$MODDIR/scripts/deep_sleep.sh"
PAUSE="$DATA/pause"

say() { echo "  $*"; }

if [ -f "$MODDIR/remove" ]; then
  say "模块已标记卸载，跳过启动"
  exit 0
fi
if [ -f "$MODDIR/disable" ]; then
  say "模块处于停用状态，跳过启动"
  exit 0
fi
if [ -f "$DATA/safemode" ]; then
  say "模块处于安全模式，跳过启动（删除 $DATA/safemode 后重启恢复）"
  exit 0
fi

# 1) 停旧的深睡守护。TERM 会走 ds_exit（unforce + 还原常量 + 撤临时白名单）；
#    卡住时 4 秒后 kill -9，快照由新脚本启动时还原。
_p=$(cat "$DS_PID" 2>/dev/null)
case "$_p" in
  ''|*[!0-9]*) ;;
  *)
    if [ -d "/proc/$_p" ] && tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'deep_sleep\.sh'; then
      kill "$_p" 2>/dev/null
      _i=0
      while [ "$_i" -lt 20 ] && [ -d "/proc/$_p" ]; do sleep 0.2; _i=$((_i + 1)); done
      [ -d "/proc/$_p" ] && kill -9 "$_p" 2>/dev/null
      say "已停止旧的深睡守护"
    fi
    ;;
esac
# pid 文件只在“里面还是刚被停掉那个进程”时才删。无条件 rm 会踩看护：
# 停旧实例的这几秒里 service.sh 的轮询可能已拉起新实例并重写了 pid 文件。
[ "$(cat "$DS_PID" 2>/dev/null)" = "$_p" ] && rm -f "$DS_PID" 2>/dev/null

# 2) 深睡开关开着就拉起新脚本（之前没在跑也一样）。
if [ -f "$DS_SH" ] && [ ! -f "$PAUSE" ]; then
  _en=$(awk '
    /^[[:space:]]*enable[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v); gsub(/[[:space:]]/, "", v)
      print v; exit
    }' "$DATA/dsleep.conf" 2>/dev/null)
  if [ "$_en" = "1" ]; then
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
    else
      nohup sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
    fi
    say "深睡守护已按新版本启动"
  fi
fi

# 3) 省电守卫：停旧的 supervisor/daemon，按新脚本重新拉起。
PSG_SH="$MODDIR/bin/supervisor.sh"
PSG_DATA=/data/adb/powersave_guard
# 只看省电守卫自己的总开关：深睡暂停/关闭与它无关。
_psg_en=1
if [ -f "$PSG_DATA/config.conf" ]; then
  _psg_en=$(awk '
    /^[[:space:]]*enable[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]]/, "", v); print v; exit
    }' "$PSG_DATA/config.conf" 2>/dev/null)
fi
if [ -f "$PSG_SH" ] && [ "$_psg_en" != "0" ]; then
  mkdir -p "$PSG_DATA/state" "$PSG_DATA/log" 2>/dev/null
  pkill -f "modules/deep_sleep/bin/daemon.sh" 2>/dev/null
  pkill -f "modules/deep_sleep/bin/supervisor.sh" 2>/dev/null
  sleep 1
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox setsid sh "$PSG_SH" >/dev/null 2>&1 &
  else
    ( sh "$PSG_SH" >/dev/null 2>&1 & )
  fi
  say "省电守卫已按新版本启动"
fi

say "热安装完成：WebUI / action.sh 已生效，无需重启"
exit 0
