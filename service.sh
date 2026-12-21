#!/system/bin/sh
# 深度睡眠模块 · 开机启动入口
# 只做一件事：把 scripts/deep_sleep.sh 作为独立 shell 守护拉起并看护。
# 不写任何 CPU/GPU 频率节点，不依赖任何二进制守护。
MODDIR=${0%/*}

# KernelSU / APatch 开机早期 PATH 可能不完整：先补齐系统 bin。
PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:/data/adb/ksu/bin:/data/adb/magisk${PATH:+:$PATH}
export PATH
GETPROP=/system/bin/getprop
[ -x "$GETPROP" ] || GETPROP=getprop
SLEEP=/system/bin/sleep
[ -x "$SLEEP" ] || SLEEP=sleep

# 管理器已标记卸载 / 停用：绝不拉起深睡进程。
[ -f "$MODDIR/remove" ] && exit 0
[ -f "$MODDIR/disable" ] && exit 0

DATA=/data/adb/deep_sleep
PAUSE="$DATA/pause"
DS_PID="$DATA/run/dsleep.pid"
DS_SH="$MODDIR/scripts/deep_sleep.sh"

# 注意：PAUSE 只停深睡，不能在这里 exit —— 省电守卫是独立功能，暂停深睡不该连它一起停。
# 安全模式：数据目录里放 safemode 文件就不再启动守护（ds_start / psg_start 里拦）。
# 这里不能 exit：看门狗要留着，用户在 WebUI 退出安全模式后靠它把守护拉回来，
# 不用再重启一次。

# 连续短启动保护：只有“换了 boot_id 且距上次启动 <120s”才计数，
# 同一个 boot 里管理器重跑 service.sh 不算重启。
BOOT_GUARD="$DATA/boot_guard"
_bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
_now=$(date +%s 2>/dev/null)
if [ -n "$_bid" ] && [ -n "$_now" ]; then
  _old=$(cat "$BOOT_GUARD" 2>/dev/null)
  _obid=${_old%% *}
  _rest=${_old#* }
  _ots=${_rest%% *}
  _ocnt=${_rest#* }
  case "$_ots" in ''|*[!0-9]*) _ots=0 ;; esac
  case "$_ocnt" in ''|*[!0-9]*) _ocnt=0 ;; esac
  if [ "$_bid" = "$_obid" ]; then
    _cnt=$_ocnt
  elif [ "$_ots" -gt 0 ] && [ "$_now" -gt "$_ots" ] &&
       [ $((_now - _ots)) -lt 120 ]; then
    _cnt=$((_ocnt + 1))
  else
    _cnt=1
  fi
  printf '%s %s %s\n' "$_bid" "$_now" "$_cnt" > "$BOOT_GUARD" 2>/dev/null
  if [ "$_cnt" -ge 3 ]; then
    : > "$DATA/safemode" 2>/dev/null
    echo "连续 $_cnt 次快速重启，已进入安全模式；在 WebUI 或 action.sh 里可一键退出" \
      >> "$DATA/service.log" 2>/dev/null
  fi
fi

# 清一次旧版本（Soc智能限频）留下的冻结账本/冻结组：
# 冻结功能已从深睡里移除，但升级上来的机器可能还留着账本或 socfreq_ds 组，
# 那些进程会一直停着、收不到消息。清理解冻和“要不要深睡”是两件事，必须无条件做。
if [ -f "$DATA/run/freeze.saved" ] || [ -d /dev/freezer/socfreq_ds ] \
   || [ -d /sys/fs/cgroup/apps/socfreq_ds ]; then
  ( . "$DS_SH" >/dev/null 2>&1; ds_freeze_restore_if_any; ds_ops_restore_if_any ) >/dev/null 2>&1
fi

# 关键日志：只保留这一份与 dsleep.log。超过 256KB 砍半，留下新的那一半。
SVC_LOG="$DATA/service.log"
mkdir -p "$DATA" 2>/dev/null
if [ -f "$SVC_LOG" ]; then
  _sz=$(wc -c < "$SVC_LOG" 2>/dev/null)
  case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
  if [ "$_sz" -gt 262144 ]; then
    tail -c 131072 "$SVC_LOG" > "$SVC_LOG.tmp" 2>/dev/null && mv -f "$SVC_LOG.tmp" "$SVC_LOG"
  fi
fi
exec >>"$SVC_LOG" 2>&1
echo "===== service.sh $(date '+%m-%d %H:%M:%S' 2>/dev/null) ====="

# 深睡是独立 shell 进程，靠 pid 文件 + cmdline 认人。
# 只看 pid 文件不够：kill -9 后文件残留，看护会永远以为它还活着。
ds_alive() {
  for _f in "$DS_PID" "$DATA/run/dsleep.lock.d/pid"; do
    [ -f "$_f" ] || continue
    _p=$(cat "$_f" 2>/dev/null)
    case "$_p" in ''|*[!0-9]*) continue ;; esac
    [ -d "/proc/$_p" ] || continue
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'deep_sleep\.sh'; then
      # 运行锁里的 pid 才是真身；顺手纠正陈旧的 pid 文件，
      # 否则下一轮看护还会把它当“没在跑”再拉起一次。
      [ "$_f" != "$DS_PID" ] && echo "$_p" > "$DS_PID" 2>/dev/null
      return 0
    fi
  done
  return 1
}

ds_start() {
  [ -f "$DS_SH" ] || return 0
  [ -f "$MODDIR/disable" ] && return 0
  [ -f "$MODDIR/remove" ] && return 0
  [ -f "$PAUSE" ] && return 0
  [ -f "$DATA/safemode" ] && return 0
  # 外部墓碑已接管 Doze/冻结：本模块不再拉起深睡进程，避免抢白名单。
  if [ -d "/data/adb/modules/NoActive" ] || [ -d "/data/adb/modules/noactive" ]; then
    return 0
  fi
  # 总开关关着时不常驻；用户在 WebUI 打开时 api.sh 会立刻拉起。
  [ -f "$DATA/dsleep.conf" ] || return 0
  _e=$(awk '
    /^[[:space:]]*enable[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]]/, "", v); print v; exit
    }' "$DATA/dsleep.conf" 2>/dev/null)
  [ "$_e" = "1" ] || return 0
  ds_alive && return 0
  rm -f "$DS_PID" 2>/dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
  else
    nohup sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
  fi
}

# ── 省电守卫 ────────────────────────────────────────────────────
# 与深睡完全独立：各自一个总开关，可以只开一个，也可以两个都关。
PSG_SH="$MODDIR/bin/supervisor.sh"
PSG_DATA=/data/adb/powersave_guard
PSG_CONF="$PSG_DATA/config.conf"

# 总开关：配置文件不存在时按开启处理（老用户升级后行为不变）。
psg_wanted() {
  [ -f "$PSG_SH" ] || return 1
  [ -f "$MODDIR/disable" ] && return 1
  [ -f "$MODDIR/remove" ] && return 1
  [ -f "$DATA/safemode" ] && return 1
  [ -f "$PSG_CONF" ] || return 0
  _pe=$(awk '
    /^[[:space:]]*enable[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]]/, "", v); print v; exit
    }' "$PSG_CONF" 2>/dev/null)
  [ "$_pe" != "0" ]
}

psg_alive() {
  _sp=$(cat "$PSG_DATA/state/supervisor.pid" 2>/dev/null)
  case "$_sp" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$_sp" ] || return 1
  tr '\0' ' ' < "/proc/$_sp/cmdline" 2>/dev/null | grep -q 'supervisor\.sh'
}

psg_start() {
  psg_wanted || return 0
  psg_alive && return 0
  mkdir -p "$PSG_DATA/state" "$PSG_DATA/log" 2>/dev/null
  chmod 700 "$PSG_DATA" 2>/dev/null
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox setsid sh "$PSG_SH" >/dev/null 2>&1 &
  elif command -v setsid >/dev/null 2>&1; then
    setsid sh "$PSG_SH" >/dev/null 2>&1 < /dev/null &
  else
    ( sh "$PSG_SH" >/dev/null 2>&1 & )
  fi
}

# 等待 + 看护整体放进 ( ... ) &，脚本本身立刻返回。
# KernelSU / Magisk 同步执行 service.sh，前台阻塞会占住 runner，
# 拖住排在本模块之后的所有 service。
(
  i=0
  while [ "$("$GETPROP" sys.boot_completed 2>/dev/null)" != "1" ] && [ "$i" -lt 150 ]; do
    "$SLEEP" 2
    i=$((i + 1))
  done
  "$SLEEP" 5

  # 深睡关闭时开机什么都不做：不拉守护，也不往系统白名单里补豁免。
  # 关就是真关，永久豁免只在开启后进入深睡时生效。

  # ── 省电守卫 ────────────────────────────────────────────────
  # supervisor.sh 自带看门狗循环；这里只负责拉起与总开关判断。
  # 数据目录沿用 /data/adb/powersave_guard，老名单升级后不丢。
  pkill -f "modules/deep_sleep/bin/daemon.sh" 2>/dev/null
  pkill -f "modules/deep_sleep/bin/supervisor.sh" 2>/dev/null
  "$SLEEP" 1
  psg_start

  ds_start
  _up_n=0
  while true; do
    [ -f "$MODDIR/remove" ] && exit 0
    if [ -f "$MODDIR/disable" ]; then
      # 模块被停用：两个守护会自己退出还原，看门狗留着空转等重新开启，
      # 这样停用→开启不用重启手机，10 秒内按各自总开关重新拉起。
      "$SLEEP" 10
      continue
    fi
    [ ! -f "$PAUSE" ] && ds_start
    psg_start
    _up_n=$((_up_n + 1))
    if [ $((_up_n % 5)) -eq 0 ]; then
      sh "$MODDIR/scripts/log_upload.sh" >/dev/null 2>&1 &
    fi
    "$SLEEP" 60
  done
) &
exit 0
