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
    chmod 0644 "$_t" 2>/dev/null
    if mv -f "$_t" "$1" 2>/dev/null; then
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
    printf '%s\n' '# nice=包名：深睡不碰它（只是保留项，不影响 Doze）。'
    printf '%s\n' '# push=包名[:进程]：把这个包加入 Doze 白名单，保证熄屏后消息还能进来。'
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
# pid 文件和运行锁里的 pid 都看：只看 pid 文件的话，文件被删/写坏时
# 会误判“没在跑”，再拉起一个注定抢锁失败的实例，stop 也停不掉真身。
_ds_pid() {
  for _f in "$DS_PID" "$RUN/dsleep.lock.d/pid"; do
    [ -f "$_f" ] || continue
    _p=$(cat "$_f" 2>/dev/null)
    case "$_p" in ''|*[!0-9]*) continue ;; esac
    [ -d "/proc/$_p" ] || continue
    if tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'deep_sleep\.sh'; then
      [ "$_f" != "$DS_PID" ] && echo "$_p" > "$DS_PID" 2>/dev/null
      echo "$_p"; return 0
    fi
  done
  return 1
}
_ds_alive() { _ds_pid >/dev/null 2>&1 && echo 1 || echo 0; }

_ds_state_val() {
  [ -f "$DS_STATE" ] || { echo ""; return 0; }
  awk -v k="$1" '
    index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$DS_STATE" 2>/dev/null
}

_ds_start() {
  [ -f "$DS_SH" ] || return 0
  # 暂停 / 安全模式 / 模块停用时不拉起：以前 WebUI 拨开关或点恢复能绕过安全模式。
  [ -f "$PAUSE" ] && return 0
  [ -f "$SAFEMODE" ] && return 0
  [ -f "$ROOT/remove" ] && return 0
  [ -f "$ROOT/disable" ] && return 0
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
  _p=$(_ds_pid)
  if [ -n "$_p" ]; then
    _was=1
    kill "$_p" 2>/dev/null
    _i=0
    while [ "$_i" -lt 25 ] && [ -d "/proc/$_p" ]; do sleep 0.2; _i=$((_i + 1)); done
    if [ -d "/proc/$_p" ]; then
      kill -9 "$_p" 2>/dev/null
      _i=0
      while [ "$_i" -lt 10 ] && [ -d "/proc/$_p" ]; do sleep 0.2; _i=$((_i + 1)); done
    fi
  fi
  rm -f "$DS_PID" 2>/dev/null
  [ -f "$DS_SH" ] && ( . "$DS_SH" >/dev/null 2>&1; ds_freeze_restore_if_any; ds_ops_restore_if_any; ds_snap_restore_if_any )
  _ds_state_active_off
  [ "$_was" = "1" ] && _ds_log "已停止深睡守护（$_why）"
  # 停没停干净要验：pid 文件删了不等于进程没了。还活着就报失败，
  # 不能让页面显示“已关闭”而守护还在跑（它读到 enable=0 后也会自己退，
  # 但那之前可能已经又进了一轮深睡）。
  if [ "$(_ds_alive)" = "1" ]; then
    _ds_log "停止深睡守护失败：进程仍在运行（$_why）"
    return 1
  fi
  return 0
}

# 关闭开关时把本模块管的白名单（white= + push= 基包）从系统 Doze 白名单撤掉。
# 以前关闭后还会跑 --keep 把它们补进系统白名单，等于关了还在干预；
# 现在关就是真关：守护停、Doze 退、临时与永久豁免都撤，系统恢复原样。
# 只撤当前确实在系统白名单里的，少发无用命令。注意：若某包是用户自己在
# 系统设置里手动设的「无限制」且同时在 white= 里，也会被一并撤掉——
# 模块分不清这两者，重新打开开关后会在下次进入深睡时补回。
_ds_whitelist_clear_managed() {
  [ -f "$DS_CONF" ] || return 0
  _snap=$(timeout 3 dumpsys deviceidle whitelist 2>/dev/null | tr -d '\r' | awk '
    BEGIN { FS = "[,[:space:]]+" }
    NF == 0 { next }
    $1 ~ /^[A-Za-z0-9][A-Za-z0-9_.]*$/ && index($1,".") > 1 { print $1; next }
    $2 ~ /^[A-Za-z0-9][A-Za-z0-9_.]*$/ && index($2,".") > 1 { print $2 }
  ' | tr '\n' ',')
  [ -n "$_snap" ] || return 0
  _pkgs=$(awk '
    /^[[:space:]]*(white|push)[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v)
      gsub(/[[:space:]\r]/, "", v); sub(/:.*/, "", v)
      if (v ~ /^[A-Za-z0-9_][A-Za-z0-9_.]*$/ && !(v in seen)) { seen[v]=1; print v }
    }' "$DS_CONF" 2>/dev/null)
  _n=0
  for _pkg in $_pkgs; do
    case ",$_snap" in *",$_pkg,"*) ;; *) continue ;; esac
    timeout 2 dumpsys deviceidle whitelist "-$_pkg" >/dev/null 2>&1
    timeout 2 cmd deviceidle whitelist "-$_pkg" >/dev/null 2>&1
    _n=$((_n + 1))
  done
  [ "$_n" -gt 0 ] && _ds_log "已撤掉系统 Doze 白名单中的模块豁免：$_n 个"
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
  [ "${#_n}" -gt 4 ] && _n=4000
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
    # 真关：停守护（停不干净就报错，不假报已关闭）、撤掉模块管的系统白名单，
    # 之后看门狗/开机/热安装读到 enable=0 都不会再拉起，也不再有后台进程补白名单。
    _ds_stop || die "STOP" 7
    _ds_whitelist_clear_managed
    _ds_log "深度睡眠已关闭（守护已停，系统白名单已撤）"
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
  # 开着时“永久豁免”立刻落到系统 Doze 白名单，不能等 ds_enter；
  # 关着时只写配置，不碰系统——关了就真关，重新打开后下次进入深睡会补上。
  if [ "$(_ds_enable)" = "1" ]; then
    timeout 2 dumpsys deviceidle whitelist "+$_p" >/dev/null 2>&1
    timeout 2 cmd deviceidle whitelist "+$_p" >/dev/null 2>&1
  fi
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
  # 立刻从系统白名单撤掉，深睡中也一样：守护只处理“新加入”，
  # 不处理移除，等到退出深睡才撤等于用户删了却还一直豁免。
  # 若该包同时在 push= 里，守护 5 分钟白名单复查会把它补回（那是 push 的保护）。
  timeout 2 dumpsys deviceidle whitelist "-$_p" >/dev/null 2>&1
  timeout 2 cmd deviceidle whitelist "-$_p" >/dev/null 2>&1
  printf 'OK %s\n' "$_p"
}

# 列出已安装应用。all = 连系统包一起（厂商短信/电话包可能不在 -3 里）。
# 带上 --user all：分身/多用户下的包只查主用户会漏，搜索里找不到。
cmd_apps_list() {
  if [ "${1:-}" = "all" ]; then
    { pm list packages 2>/dev/null; pm list packages --user all 2>/dev/null; }
  else
    { pm list packages -3 2>/dev/null; pm list packages -3 --user all 2>/dev/null; }
  fi | sed -n 's/^package://p' | awk '{print $1}' | tr -d '\r' | grep -v '^$' | sort -u
  return 0
}

# 内置显示名兜底：一行「包名<TAB>中文名」。
# 来源两份：builtin_white.txt 的注释名 + builtin_labels.txt 的系统应用名。
# 只影响 WebUI 显示与搜索（APK label 解析不出来时用），不参与任何匹配判断。
cmd_builtin_labels() {
  for _f in "$ROOT/scripts/builtin_white.txt" "$ROOT/scripts/builtin_labels.txt"; do
    [ -f "$_f" ] || continue
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*$/ { next }
      {
        h = index($0, "#")
        p = (h > 0) ? substr($0, 1, h - 1) : $0
        n = (h > 0) ? substr($0, h + 1) : ""
        gsub(/^[ \t]+|[ \t]+$/, "", p)
        sub(/[ \t].*$/, "", p)
        gsub(/^[ \t]+|[ \t]+$/, "", n)
        if (p != "" && n != "") printf "%s\t%s\n", p, n
      }' "$_f"
  done
  return 0
}

# 一键恢复内置豁免：把 builtin_white.txt 里「本机装了、名单里还没有」的包补上。
# 适配本模块口径：已在 white=/push=/nice= 任一名单的跳过（不重复、不改策略分级）；
# 总开关关着时只写配置、不碰系统白名单（真关），打开后下次进入深睡补上。
cmd_ds_seed_builtin() {
  _f="$ROOT/scripts/builtin_white.txt"
  [ -f "$_f" ] || die "NO_LIST" 1
  _ds_conf_init || die "WRITE" 5
  mkdir -p "$RUN" 2>/dev/null
  _inst="$RUN/.inst.$$"
  { pm list packages 2>/dev/null; pm list packages --user all 2>/dev/null; } \
    | sed -n 's/^package://p' | tr -d '\r' | sort -u > "$_inst" || : > "$_inst"
  _add=0
  while IFS= read -r _line; do
    case "$_line" in ''|'#'*) continue ;; esac
    _p=${_line%%#*}
    _p=$(printf '%s' "$_p" | tr -d ' \t\r')
    is_package "$_p" || continue
    grep -qxF -- "$_p" "$_inst" || continue
    tr -d '\r' < "$DS_CONF" | grep -qE "^(white|push|nice)=$_p$" && continue
    ensure_final_newline "$DS_CONF"
    if printf 'white=%s\n' "$_p" >> "$DS_CONF"; then
      if [ "$(_ds_enable)" = "1" ]; then
        timeout 2 dumpsys deviceidle whitelist "+$_p" >/dev/null 2>&1
        timeout 2 cmd deviceidle whitelist "+$_p" >/dev/null 2>&1
      fi
      _add=$((_add + 1))
    fi
  done < "$_f"
  rm -f "$_inst"
  [ "$_add" -gt 0 ] && _ds_log "已恢复内置豁免：补入 $_add 个"
  printf 'OK %s\n' "$_add"
}

# 退出安全模式：删标记 + 清短启动计数，再拉起深睡守护。
cmd_safemode_off() {
  [ -f "$ROOT/remove" ] || [ -f "$ROOT/disable" ] && die "DISABLED" 8
  rm -f "$SAFEMODE" "$BOOT_GUARD" 2>/dev/null
  _ds_start
  printf 'OK\n'
}

cmd_pause() {
  # 先落暂停标记再停守护：反过来中间有个窗口，看门狗可能把刚停掉的又拉起来。
  touch "$PAUSE" 2>/dev/null || die "WRITE" 5
  _ds_stop 暂停 || die "STOP" 7
  printf 'OK paused\n'
}

cmd_resume() {
  rm -f "$PAUSE" 2>/dev/null
  # 总开关关着时恢复暂停也不会启动守护，日志别写得像已经恢复了。
  [ "$(_ds_enable)" = "1" ] && _ds_log "已恢复深度睡眠（取消暂停）"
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
  log_upload_get)
    if grep -q '^[[:space:]]*upload[[:space:]]*=[[:space:]]*0' "$DATA/logcenter.conf" 2>/dev/null; then echo 0; else echo 1; fi ;;
  log_upload_set)
    mkdir -p "$DATA" 2>/dev/null
    if [ "${2:-}" = "0" ]; then echo "upload=0" > "$DATA/logcenter.conf"; else echo "upload=1" > "$DATA/logcenter.conf"; fi
    echo OK ;;
  ds_get)        cmd_ds_get ;;
  ds_state)      cmd_ds_state ;;
  ds_set)        cmd_ds_set "${2:-}" "${3:-}" ;;
  ds_white_add)  cmd_ds_white_add "${2:-}" ;;
  ds_white_del)  cmd_ds_white_del "${2:-}" ;;
  apps_list)     cmd_apps_list "${2:-}" ;;
  builtin_labels) cmd_builtin_labels ;;
  ds_seed_builtin) cmd_ds_seed_builtin ;;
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
