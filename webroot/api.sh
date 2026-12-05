#!/system/bin/sh
# 深度睡眠模块 —— WebUI 后端
#
# 调用方式：sh api.sh <命令> [参数…]（由管理器以 root 身份执行）
# 输出约定：所有内容写到 stdout；出错时 stderr 打一行 "E/<原因码>"，退出码非零。
# 只保留深睡相关的命令与两路日志；不读写任何 CPU/GPU 频率配置。

set -u

# ── 定位模块目录 ────────────────────────────────────────────────
# api.sh 位于 <模块>/webroot/ 下。无路径调用时 ${0%/*} 剥掉的是文件名本身，
# 因此先按最后一个斜杠切出目录，再按 webroot 后缀裁一次。
_self=$0
case "$_self" in
  */*) _d=${_self%/*} ;;
  *)   _d=. ;;
esac
case "$_d" in
  */webroot) _d=${_d%/webroot} ;;
  webroot)   _d=. ;;
  .)         _d=$(pwd) ;;
esac
ROOT=$_d
[ -d "$ROOT" ] || { echo "E/MODDIR" >&2; exit 2; }

# 可变状态不在模块目录里：升级时管理器会先删模块目录再解包。
DATA="${SOCFREQ_DATA_DIR:-/data/adb/deep_sleep}"
RUN="$DATA/run"
DS_CONF="$DATA/dsleep.conf"
DS_STATE="$DATA/ds_state"
DS_PID="$RUN/dsleep.pid"
DS_SH="$ROOT/scripts/deep_sleep.sh"
SVC_LOG="$DATA/service.log"
DS_LOG="$DATA/dsleep.log"
# 省电守卫沿用独立数据目录，日志是第三路（只在切换省电模式时写一行）。
PSG_DATA="${PSG_DATA_DIR:-/data/adb/powersave_guard}"
PSG_LOG="$PSG_DATA/log/daemon.log"
PSG_CLI="$ROOT/bin/cli.sh"
PAUSE="$DATA/pause"
SAFEMODE="$DATA/safemode"
BOOT_GUARD="$DATA/boot_guard"

mkdir -p "$DATA" "$RUN" 2>/dev/null
chmod 0700 "$DATA" "$RUN" 2>/dev/null

die() { echo "E/$1" >&2; exit "${2:-1}"; }

is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
is_switch() { [ "${1:-}" = "0" ] || [ "${1:-}" = "1" ]; }
# Android 包名：段(.段)+，段内字母数字下划线，不允许首尾点或连续点。
is_package() {
  case "${1:-}" in
    ''|*[!A-Za-z0-9._]*) return 1 ;;
    *..*|.*|*.) return 1 ;;
  esac
  case "$1" in *.*) return 0 ;; *) return 1 ;; esac
}

# 原子写入：读全量 → 改 → 写同目录临时文件 → rename。
# 任何一步失败原文件都不动；临时文件与目标同目录，rename 才是原子的。
write_atomic() {
  _t=$1.tmp.$$
  if cat > "$_t"; then
    if mv -f "$_t" "$1" 2>/dev/null; then
      chmod 0644 "$1" 2>/dev/null
      return 0
    fi
  fi
  rm -f "$_t" 2>/dev/null
  return 1
}

# 追加之前补一个换行：末行缺换行时新行会和末行粘成一条，两个键同时失效。
ensure_final_newline() {
  [ -s "$1" ] || return 0
  if [ -n "$(tail -c 1 "$1" 2>/dev/null | tr -d '\n')" ]; then
    printf '\n' >> "$1" 2>/dev/null
  fi
}

# ── 深睡辅助 ────────────────────────────────────────────────────

# 手动开/关时往深睡日志写一行：不走状态机的操作原本一条日志都没有，
# 页面“深睡”标签会是空的，看不出到底停没停。
_ds_log() {
  mkdir -p "$DATA" 2>/dev/null
  printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$DS_LOG" 2>/dev/null
}

_ds_conf_init() {
  mkdir -p "$DATA" "$RUN" 2>/dev/null
  [ -f "$DS_CONF" ] && return 0
  {
    printf '%s\n' '# 深度睡眠配置'
    printf '%s\n' '# enable=1 打开；0 关闭。新装默认开，升级保留原值。'
    printf '%s\n' 'enable=1'
    printf '%s\n' '# 每行一条 white=包名，名单里的应用深睡时也允许被唤醒。'
    printf '%s\n' '# white=com.tencent.mm'
  } | write_atomic "$DS_CONF"
}

_ds_enable() {
  [ -f "$DS_CONF" ] || { echo 0; return 0; }
  awk '
    /^[[:space:]]*enable[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]]/, "", v); print v; exit
    }' "$DS_CONF" 2>/dev/null | awk '{print ($1 == "1") ? 1 : 0; f = 1} END {if (!f) print 0}'
}

_ds_switch() {
  _k=${1:-}; _d=${2:-1}
  [ -f "$DS_CONF" ] || { echo "$_d"; return 0; }
  _v=$(awk -v k="$_k" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]]/, "", v); print v; exit
    }' "$DS_CONF" 2>/dev/null)
  case "$_v" in 0|1) echo "$_v" ;; *) echo "$_d" ;; esac
}

# pid 只能当线索：kill -9 后文件会残留，真正判据是 /proc 里的 cmdline。
_ds_alive() {
  _p=$(cat "$DS_PID" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) echo 0; return 0 ;; esac
  if [ -d "/proc/$_p" ] && tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null \
       | grep -q 'deep_sleep\.sh'; then
    echo 1
  else
    echo 0
  fi
}

_ds_state_val() {
  [ -f "$DS_STATE" ] || { echo ""; return 0; }
  awk -v k="$1" '
    index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$DS_STATE" 2>/dev/null
}

_ds_start() {
  [ -f "$DS_SH" ] || return 0
  # 外部墓碑接管时不再拉起深睡进程，避免抢白名单。
  if [ -d "/data/adb/modules/NoActive" ] || [ -d "/data/adb/modules/noactive" ]; then
    return 0
  fi
  [ "$(_ds_enable)" = "1" ] || return 0
  [ "$(_ds_alive)" = "1" ] && return 0
  mkdir -p "$RUN" 2>/dev/null
  rm -f "$DS_PID" 2>/dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
  else
    nohup sh "$DS_SH" >/dev/null 2>&1 < /dev/null &
  fi
  # 等它写出 pid：页面紧接着就读 alive，差这一下会显示成“没在跑”。
  _i=0
  while [ "$_i" -lt 10 ] && [ "$(_ds_alive)" != "1" ]; do sleep 0.2; _i=$((_i + 1)); done
  _ds_log "已启动深睡守护（手动开启）"
  return 0
}

# TERM 正常退出会写 state；被 kill -9 时不会。兜底把 dsactive 改成 0。
_ds_state_active_off() {
  [ -f "$DS_STATE" ] || return 0
  awk 'index($0, "dsactive=") == 1 { print "dsactive=0"; next } { print }' "$DS_STATE" \
    | write_atomic "$DS_STATE"
  return 0
}

_ds_stop() {
  _why=${1:-手动关闭}
  _was=0
  _p=$(cat "$DS_PID" 2>/dev/null)
  case "$_p" in
    ''|*[!0-9]*) ;;
    *)
      # 只判数字不够：pid 残留几天后可能已被别的进程回收，会误杀无关进程。
      if [ -d "/proc/$_p" ] \
         && tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'deep_sleep\.sh'; then
        _was=1
        kill "$_p" 2>/dev/null
        _i=0
        while [ "$_i" -lt 25 ] && [ -d "/proc/$_p" ]; do sleep 0.2; _i=$((_i + 1)); done
        [ -d "/proc/$_p" ] && kill -9 "$_p" 2>/dev/null
      fi
      ;;
  esac
  rm -f "$DS_PID" 2>/dev/null
  [ -f "$DS_SH" ] && ( . "$DS_SH" >/dev/null 2>&1; ds_freeze_restore_if_any; ds_ops_restore_if_any; ds_snap_restore_if_any )
  _ds_state_active_off
  [ "$_was" = "1" ] && _ds_log "已停止深睡守护（$_why）"
  return 0
}

# full=带白名单（页面首次加载）；不带参数只给状态（轮询用）。
_ds_dump() {
  _ds_conf_init
  printf 'enable=%s\n' "$(_ds_enable)"
  printf 'alive=%s\n' "$(_ds_alive)"
  printf 'paused=%s\n' "$([ -f "$PAUSE" ] && echo 1 || echo 0)"
  printf 'safemode=%s\n' "$([ -f "$SAFEMODE" ] && echo 1 || echo 0)"
  printf 'noactive=%s\n' "$([ -d /data/adb/modules/NoActive ] || [ -d /data/adb/modules/noactive ] && echo 1 || echo 0)"
  if [ -f "$DS_STATE" ]; then
    grep -E '^(dsactive|wcsince|dsw|dswc)=' "$DS_STATE" 2>/dev/null
    grep -q '^dsactive=' "$DS_STATE" 2>/dev/null || printf 'dsactive=0\n'
  else
    printf 'dsactive=0\nwcsince=0\ndsw=\ndswc=\n'
  fi
  [ "${1:-}" = "full" ] || return 0
  awk '
    /^[[:space:]]*white[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]\r]/, "", v)
      if (v != "") printf "white=%s\n", v
    }' "$DS_CONF" 2>/dev/null
  return 0
}

# ── 命令 ────────────────────────────────────────────────────────

cmd_ping() { printf 'PONG\n'; }

cmd_status() { _ds_dump; }

cmd_about() {
  printf 'MOD=%s\n' "$ROOT"
  printf 'DATA=%s\n' "$DATA"
  printf 'SH=%s\n' "$([ -f "$DS_SH" ] && echo 1 || echo 0)"
  printf 'CONF=%s\n' "$([ -f "$DS_CONF" ] && echo 1 || echo 0)"
  # module.prop 原文原样吐出，前端自己挑字段。
  [ -f "$ROOT/module.prop" ] && cat "$ROOT/module.prop"
  return 0
}

# 三路日志：关键（service.log）、深睡（dsleep.log）、省电守卫（daemon.log）。
# src=all/service/sleep/psg；未知来源一律按 all 处理。缺失文件直接跳过，不报错。
cmd_logs() {
  _src=${1:-all}
  _n=${2:-200}
  _full=0
  [ "$_src" = "export" ] && { _src=all; _full=1; }
  case "$_src" in
    all|sleep|service|psg) ;;
    *) _src=all ;;
  esac
  is_uint "$_n" || _n=200
  [ "$_n" -gt 4000 ] && _n=4000
  [ "$_src" = "all" ] && [ "$_n" -gt 1000 ] && [ "$_full" = "0" ] && _n=1000

  _emit() { # label file
    printf '===== %s =====\n' "$1"
    # 文件还没生成时给一条明确提示，别让前端显示成一片空白。
    if [ ! -f "$2" ]; then
      printf '（暂无日志：%s 尚未生成）\n\n' "$2"
      return 0
    fi
    if [ "$_full" = "1" ]; then
      cat "$2" 2>/dev/null
    else
      _txt=$(tail -n "$_n" "$2" 2>/dev/null)
      [ -n "$_txt" ] && printf '%s\n' "$_txt" \
        || printf '（暂无日志：%s 还没有内容）\n' "$2"
    fi
    printf '\n'
  }

  case "$_src" in
    sleep)   _emit 深睡 "$DS_LOG" ;;
    service) _emit 关键 "$SVC_LOG" ;;
    psg)     _emit 省电守卫 "$PSG_LOG" ;;
    all)
      _emit 关键 "$SVC_LOG"
      _emit 深睡 "$DS_LOG"
      _emit 省电守卫 "$PSG_LOG"
      ;;
  esac
  return 0
}

# 清空日志：按来源单独清，或 all 一次清三路。
# 文件不存在时也要建出来，前端才能看到“还没有内容”而不是旧状态。
cmd_logs_clear() {
  _src=${1:-all}
  case "$_src" in
    all|sleep|service|psg) ;;
    *) die "BAD_SRC" 2 ;;
  esac
  _clear_one() {
    mkdir -p "$(dirname "$1")" 2>/dev/null
    : > "$1" 2>/dev/null || die "WRITE" 5
  }
  case "$_src" in
    service) _clear_one "$SVC_LOG" ;;
    sleep)   _clear_one "$DS_LOG" ;;
    psg)     _clear_one "$PSG_LOG" ;;
    all)
      _clear_one "$SVC_LOG"
      _clear_one "$DS_LOG"
      _clear_one "$PSG_LOG"
      ;;
  esac
  printf 'OK cleared=%s\n' "$_src"
}

# 省电守卫命令直接转发给 bin/cli.sh：包名校验、名单去重、原子写都在那一份里，
# 这里不重复实现，避免 WebUI 与命令行两套行为。
cmd_psg() {
  [ -f "$PSG_CLI" ] || die "NO_PSG" 3
  sh "$PSG_CLI" "$@"
}

cmd_ds_get()   { _ds_dump full; }
cmd_ds_state() { _ds_dump; }

cmd_ds_set() {
  _k=${1:-}; _v=${2:-}
  [ "$_k" = "enable" ] || die "BAD_KEY"
  is_switch "$_v" || die "RANGE"
  _ds_conf_init || die "WRITE" 5
  if grep -q "^[[:space:]]*$_k[[:space:]]*=" "$DS_CONF" 2>/dev/null; then
    awk -v k="$_k" -v v="$_v" '
      $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { print k "=" v; next } { print }' \
      "$DS_CONF" | write_atomic "$DS_CONF" || die "WRITE" 5
  else
    ensure_final_newline "$DS_CONF"
    { cat "$DS_CONF"; printf '%s=%s\n' "$_k" "$_v"; } | write_atomic "$DS_CONF" \
      || die "WRITE" 5
  fi
  [ "$(_ds_switch "$_k")" = "$_v" ] || die "VERIFY" 6
  if [ "$_v" = "1" ]; then
    _ds_start
  else
    _ds_stop
    # 关深睡后把永久豁免补进系统 Doze 白名单，避免“关了深睡反而通知被压”。
    if [ -f "$DS_SH" ]; then
      if command -v setsid >/dev/null 2>&1; then
        setsid sh "$DS_SH" --keep >/dev/null 2>&1 < /dev/null &
      else
        nohup sh "$DS_SH" --keep >/dev/null 2>&1 < /dev/null &
      fi
    fi
  fi
  printf 'OK %s=%s\n' "$_k" "$_v"
}

cmd_ds_white_add() {
  _p=${1:-}
  is_package "$_p" || die "BAD_PKG"
  _ds_conf_init || die "WRITE" 5
  if tr -d '\r' < "$DS_CONF" | grep -q -F -x -- "white=$_p"; then
    printf 'DUP %s\n' "$_p"
    return 0
  fi
  ensure_final_newline "$DS_CONF"
  printf 'white=%s\n' "$_p" >> "$DS_CONF" || die "WRITE" 5
  # “永久豁免”要立刻落到系统 Doze 白名单，不能等 ds_enter。
  timeout 2 dumpsys deviceidle whitelist "+$_p" >/dev/null 2>&1
  timeout 2 cmd deviceidle whitelist "+$_p" >/dev/null 2>&1
  printf 'OK %s\n' "$_p"
}

cmd_ds_white_del() {
  _p=${1:-}
  is_package "$_p" || die "BAD_PKG"
  _ds_conf_init || die "WRITE" 5
  if ! tr -d '\r' < "$DS_CONF" | grep -q -F -x -- "white=$_p"; then
    printf 'MISS %s\n' "$_p"
    return 0
  fi
  tr -d '\r' < "$DS_CONF" | grep -v -F -x -- "white=$_p" \
    | write_atomic "$DS_CONF" || die "WRITE" 5
  # 不在深睡时系统白名单没人替我们撤，这里补一刀。
  if [ "$(_ds_state_val dsactive)" != "1" ]; then
    dumpsys deviceidle whitelist "-$_p" >/dev/null 2>&1
    timeout 2 cmd deviceidle whitelist "-$_p" >/dev/null 2>&1
  fi
  printf 'OK %s\n' "$_p"
}

# 列出已安装应用。all = 连系统包一起（厂商短信/电话包可能不在 -3 里）。
cmd_apps_list() {
  if [ "${1:-}" = "all" ]; then
    pm list packages 2>/dev/null | sed -n 's/^package://p' \
      | awk '{print $1}' | tr -d '\r' | grep -v '^$' | sort
  else
    pm list packages -3 2>/dev/null | sed -n 's/^package://p' \
      | awk '{print $1}' | tr -d '\r' | grep -v '^$' | sort
  fi
  return 0
}

# 退出安全模式：删标记 + 清短启动计数，再拉起深睡守护。
cmd_safemode_off() {
  [ -f "$ROOT/remove" ] || [ -f "$ROOT/disable" ] && die "DISABLED" 8
  rm -f "$SAFEMODE" "$BOOT_GUARD" 2>/dev/null
  _ds_start
  printf 'OK\n'
}

cmd_pause() {
  _ds_stop 暂停
  touch "$PAUSE" 2>/dev/null || die "WRITE" 5
  printf 'OK paused\n'
}

cmd_resume() {
  rm -f "$PAUSE" 2>/dev/null
  _ds_log "已恢复深度睡眠（取消暂停）"
  _ds_start
  printf 'OK resumed\n'
}

# ── 分发 ────────────────────────────────────────────────────────
case "${1:-}" in
  ping)          cmd_ping ;;
  status)        cmd_status ;;
  about)         cmd_about ;;
  logs)          shift; cmd_logs "$@" ;;
  logs_clear)    cmd_logs_clear "${2:-}" ;;
  ds_get)        cmd_ds_get ;;
  ds_state)      cmd_ds_state ;;
  ds_set)        cmd_ds_set "${2:-}" "${3:-}" ;;
  ds_white_add)  cmd_ds_white_add "${2:-}" ;;
  ds_white_del)  cmd_ds_white_del "${2:-}" ;;
  apps_list)     cmd_apps_list "${2:-}" ;;
  safemode_off)  cmd_safemode_off ;;
  pause)         cmd_pause ;;
  resume)        cmd_resume ;;
  psg_status)    cmd_psg status ;;
  psg_pkgs)      cmd_psg pkgs ;;
  psg_add)       cmd_psg add "${2:-}" ;;
  psg_del)       cmd_psg del "${2:-}" ;;
  psg_set)       cmd_psg set "${2:-}" "${3:-}" ;;
  psg_log)       cmd_psg log "${2:-}" ;;
  *)             echo "E/UNKNOWN" >&2; exit 9 ;;
esac
