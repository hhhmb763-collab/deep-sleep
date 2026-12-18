#!/system/bin/sh
# 深度睡眠模块 · 卸载还原
# 只还原深睡对系统的改动：Doze 常量、临时白名单、appops、旧冻结账本。
# 不碰任何 CPU/GPU 频率节点 —— 本模块从不修改它们。
MODDIR=${0%/*}
DATA=/data/adb/deep_sleep
DS_SH="$MODDIR/scripts/deep_sleep.sh"
DS_PID="$DATA/run/dsleep.pid"

say() { echo "  $*"; }

# 停深睡进程。TERM 让脚本自己走 ds_exit（unforce + 还原常量 + 撤临时白名单），
# 卡住时 KILL 收尾；快照兜底在下面单独做。
stop_ds() {
  _sig=${1:-TERM}
  _p=$(cat "$DS_PID" 2>/dev/null)
  case "$_p" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ -d "/proc/$_p" ] || return 0
  tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'deep_sleep\.sh' || return 0
  kill "$_sig" "$_p" 2>/dev/null
  if [ "$_sig" = TERM ]; then
    _i=0
    while [ "$_i" -lt 20 ] && [ -d "/proc/$_p" ]; do
      sleep 0.2; _i=$((_i + 1))
    done
  fi
}

stop_ds TERM

# 进程可能已经退出但没来得及还原（或被 KILL）：source 脚本按账本逐项逆操作。
if [ -f "$DS_SH" ]; then
  ( . "$DS_SH" >/dev/null 2>&1
    ds_ops_restore_if_any
    ds_appops_restore_if_any
    ds_freeze_restore_if_any
    ds_snap_restore_if_any ) >/dev/null 2>&1
fi

# 快照还在 = 守护没走正常退出（脚本缺失/被杀）。
# 直接按快照还原 Doze 常量并撤掉本次临时加的白名单，不依赖脚本文件。
SNAP="$DATA/ds_snap.conf"
if [ -f "$SNAP" ]; then
  _c=$(sed -n 's/^constants=//p' "$SNAP" 2>/dev/null | head -n 1)
  dumpsys deviceidle unforce >/dev/null 2>&1
  if [ "$_c" = "@none" ]; then
    settings delete global device_idle_constants >/dev/null 2>&1
  elif [ -n "$_c" ]; then
    settings put global device_idle_constants "$_c" >/dev/null 2>&1
  fi
  sed -n 's/^added=//p' "$SNAP" 2>/dev/null | while read -r _p; do
    [ -n "$_p" ] && dumpsys deviceidle whitelist "-$_p" >/dev/null 2>&1
  done
  rm -f "$SNAP"
fi

# 还原窗口里看护可能又拉起了一个：再停一遍，确保还原之后没有进程重新加白。
stop_ds TERM
sleep 1
stop_ds KILL
rm -f "$DS_PID" 2>/dev/null

# ── 省电守卫 ────────────────────────────────────────────────────
# 停守护；只有它确实在跑、或运行态显示是它关掉了省电模式时，才把省电模式
# 恢复开启。守卫本来就关着、省电是用户自己关的，卸载不替用户改。
_old_psg=0
pgrep -f "modules/deep_sleep/bin/(daemon|supervisor)\.sh" >/dev/null 2>&1 && _old_psg=1
_scene=$(sed -n 's/^scene=//p' /data/adb/powersave_guard/state/runtime 2>/dev/null | head -n 1)
pkill -f "modules/deep_sleep/bin/daemon.sh" 2>/dev/null
pkill -f "modules/deep_sleep/bin/supervisor.sh" 2>/dev/null
sleep 1
case "$_scene" in
  running|charging) _old_psg=1 ;;
esac
[ "$_old_psg" = "1" ] && { cmd power set-mode 1 >/dev/null 2>&1 || settings put global low_power 1 >/dev/null 2>&1; }
rm -f /data/adb/powersave_guard/state/daemon.pid \
      /data/adb/powersave_guard/state/supervisor.pid \
      /data/adb/powersave_guard/state/events.fifo \
      /data/adb/powersave_guard/state/runtime 2>/dev/null
rm -rf /data/adb/powersave_guard/log 2>/dev/null
# 名单与配置保留（与原独立版卸载行为一致），要彻底清需手动 rm -rf 该目录。

# 待更新目录：不删的话重启后 KernelSU 会把模块装回来。
rm -rf /data/adb/modules_update/deep_sleep 2>/dev/null
rm -rf /data/adb/ap/modules_update/deep_sleep 2>/dev/null

# 另一个管理器根下如果还有一份（比如从 KernelSU 换到 APatch 只卸了一边），
# 那份的 service.sh 会照常开机启动。不替用户删，只明确报出来。
_self=$(cd "${MODDIR%/*}" 2>/dev/null && pwd)
for _o in /data/adb/modules/deep_sleep /data/adb/ap/modules/deep_sleep; do
  [ -d "$_o" ] || continue
  _od=$(cd "$_o" 2>/dev/null && pwd)
  [ "$_od" = "$_self" ] && continue
  say "警告：另一个模块根还有一份本模块：$_o（请在对应管理器里也卸载）"
done

# 如果用户以前装过独立的省电守卫模块，会和本模块的省电守卫抢开关，明确报出来。
for _o in /data/adb/modules/powersave_guard /data/adb/ap/modules/powersave_guard; do
  [ -d "$_o" ] && say "警告：还装着旧版独立省电守卫 $_o，请一并卸载以免抢省电开关"
done

# 配置和日志都在这里，卸载一并删掉，避免留下无人可清的 root 私有目录。
# 写成字面量而不是 "$DATA"：变量万一为空，rm -rf 删的就是 /data/adb。
rm -rf /data/adb/deep_sleep 2>/dev/null

say "已还原系统状态并删除配置，深度睡眠模块卸载完成"
exit 0
