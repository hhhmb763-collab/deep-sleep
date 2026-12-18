#!/system/bin/sh
# 深度睡眠模块 · 模块管理按钮（音量键操作）
#
# 管理器点「执行」时 stdin 不是终端，唯一能用的物理输入是音量键：
# 拿 root 轮询 getevent，一次读一个事件，读到音量键的 DOWN 算一次按键。
# 必须防的两件事：timeout / getevent 缺一个就会无限等待；/dev/input 打不开会空转。
# 超时是硬性的：菜单 90 秒、二次确认 20 秒，到点自动退出，不改动任何东西。

_self=$0
case "$_self" in
  */*) MODDIR=${_self%/*} ;;
  *)   MODDIR=$(pwd) ;;
esac
API="$MODDIR/webroot/api.sh"
DATA=/data/adb/deep_sleep

# ui_print 由管理器提供；点「执行」的运行环境里不一定有。
if ! command -v ui_print >/dev/null 2>&1; then
  ui_print() { echo "$@"; }
fi
say() { ui_print "  $1"; }

# 所有操作转给 api.sh：校验、原子写、回执格式只有一份实现。
api() { sh "$API" "$@" 2>/dev/null; }

# 关键日志只写 service.log（和 WebUI 的「关键」同源），不新开日志文件。
_T0=$(date +%s 2>/dev/null || echo 0)
atrace() {
  [ -n "$_T0" ] || return 0
  _t=$(date '+%s %H:%M:%S' 2>/dev/null)
  _s=${_t% *}; _c=${_t#* }
  [ -n "$_s" ] || return 0
  printf '%s action: %s (用时 %ss)\n' "${_c:-?}" "$1" "$((_s - _T0))" \
    >> "$DATA/service.log" 2>/dev/null
  return 0
}
_KILL=""
trap '_KILL=HUP;  exit 129' HUP
trap '_KILL=TERM; exit 143' TERM
# SIGPIPE 不能退：管理器的输出区不再读管道后，任何一次 ui_print 都会拿到 SIGPIPE。
trap 'atrace "输出管道已断，继续等按键"' PIPE
trap 'atrace "结束 rc=$?${_KILL:+ 因为是 $_KILL}"' EXIT
atrace "开始 pid=$$ getevent=$(command -v getevent >/dev/null 2>&1 && echo 有 || echo 无)"

# 音量＋ 和音量－ 常常挂在不同的 /dev/input 节点上，读数不能带设备参数。
can_use_keys() {
  command -v getevent >/dev/null 2>&1 || return 1
  command -v timeout >/dev/null 2>&1 || return 1
  [ -r "$API" ] || return 1
  return 0
}

# 等一次音量键：输出 up / down / other / timeout / spin <原因>。
# -c 1 一次只取一个事件，松手（UP）单独占一次读数，必须丢掉。
# 空转判据用用时对读数次数，不看退出码（过管道后 $? 是最后一个命令的）。
key_wait() {
  _lim=${1:-90}
  _t0=$(date +%s 2>/dev/null)
  _n=0
  while :; do
    _now=$(date +%s 2>/dev/null)
    if [ -z "$_t0" ] || [ -z "$_now" ]; then
      sleep 1
      continue
    fi
    _el=$((_now - _t0))
    if [ "$_el" -ge "$_lim" ]; then
      atrace "超时 lim=${_lim}s 读数=${_n} 次"
      echo "timeout"; return
    fi
    if [ "$_n" -gt $((_el * 12 + 40)) ]; then
      atrace "空转：${_el} 秒里读了 ${_n} 次（getevent 打不开输入设备）"
      echo "spin getevent 每次都立刻返回空，读不到 /dev/input"; return
    fi
    _n=$((_n + 1))
    _ev=$(timeout 0.1 getevent -lqc 1 2>/dev/null)
    case "$_ev" in
      *KEY_VOLUMEUP*DOWN*)   echo "up";    return ;;
      *KEY_VOLUMEDOWN*DOWN*) echo "down";  return ;;
      *EV_KEY*)              echo "other"; return ;;
    esac
    sleep 0.05
  done
}

# ── 动作表 ──────────────────────────────────────────────────────
# 只读的（1/2/6）按下去直接执行；改东西的（3~5）二次确认：
# 音量+ 取消、音量- 确认。
NITEMS=8

label() {
  case "$1" in
    1) echo "查看运行状态" ;;
    2) echo "最近 30 行关键日志" ;;
    3) echo "切换深度睡眠（开 ↔ 关）" ;;
    4) echo "暂停 / 恢复深度睡眠" ;;
    5) echo "退出安全模式" ;;
    6) echo "查看省电守卫状态" ;;
    7) echo "充电时关闭省电模式（开 ↔ 关）" ;;
    8) echo "显示等价命令" ;;
  esac
}
readonly_item() { [ "$1" -eq 1 ] || [ "$1" -eq 2 ] || [ "$1" -eq 6 ] || [ "$1" -eq 8 ]; }

psg() { sh "$MODDIR/bin/cli.sh" "$@" 2>/dev/null; }

toggle_ds() {
  _v=$(api ds_get | sed -n 's/^enable=//p' | head -n 1 | tr -d ' \r\t')
  case "$_v" in
    0|1) ;;
    *) say "读不到当前开关状态，未做任何改动"; return ;;
  esac
  [ "$_v" = "1" ] && _n=0 || _n=1
  if api ds_set enable "$_n" >/dev/null; then
    say "深度睡眠：$([ "$_n" = 1 ] && echo 开 || echo 关)"
  else
    say "切换失败，未做任何改动"
  fi
}

do_item() {
  case "$1" in
    1) api ds_get | sed -nE 's/^(enable|alive|paused|safemode|noactive|dsactive|wcsince|dsw|dswc)=/    \1 = /p' ;;
    2) api logs service 30 | tail -n 30 | sed 's/^/    /' ;;
    3) toggle_ds ;;
    4) if [ -f "$DATA/pause" ]; then say "恢复深睡…"; api resume; else say "暂停深睡…"; api pause; fi ;;
    5) say "退出安全模式…"; if api safemode_off >/dev/null; then say "已完成"; else say "失败（模块可能已停用）"; fi ;;
    6) psg status | sed 's/^/    /' ;;
    7)
      _v=$(psg status | sed -n 's/^charge_off=//p' | head -n 1 | tr -d ' \r\t')
      case "$_v" in
        0|1) ;;
        *) say "读不到省电守卫状态，未做任何改动" ;;
        *)
          [ "$_v" = "1" ] && _n=0 || _n=1
          if psg set charge_off "$_n" | grep -q '^ok='; then
            say "充电时关闭省电模式：$([ "$_n" = 1 ] && echo 开 || echo 关)"
          else
            say "切换失败，未做任何改动"
          fi
          ;;
      esac
      ;;
    8)
      say "1 sh $API ds_get"
      say "2 sh $API logs service 30"
      say "3 sh $API ds_set enable 1   （0 = 关深睡）"
      say "4 sh $API pause   ／   sh $API resume"
      say "5 sh $API safemode_off"
      say "6 sh $MODDIR/bin/cli.sh status"
      say "7 sh $MODDIR/bin/cli.sh set charge_off 0   （1 = 开）"
      ;;
  esac
}

# ── 头部信息 ────────────────────────────────────────────────────
ui_print "━━━━━━━━━━━━━━━━━━━━"
ui_print "  深度睡眠"
ui_print "━━━━━━━━━━━━━━━━━━━━"
say "机型：$(getprop ro.product.model 2>/dev/null)"
_s=$(api ds_get | sed -n 's/^dsactive=//p' | head -n 1)
say "状态：${_s:-未知}（暂停标记 $([ -f "$DATA/pause" ] && echo 有 || echo 无)）"
ui_print ""

if ! can_use_keys; then
  ui_print "  这台机缺少 getevent / timeout（或读不到 api.sh），只列出等价命令："
  ui_print ""
  say "1 sh $API ds_get"
  say "2 sh $API logs service 30"
  say "3 sh $API ds_set enable 1"
  say "4 sh $API pause / resume"
  say "5 sh $API safemode_off"
  say "6 sh $MODDIR/bin/cli.sh status"
  say "7 sh $MODDIR/bin/cli.sh set charge_off 0"
  ui_print ""
  exit 0
fi

ui_print "  音量＋ 切换选择项"
ui_print "  音量－ 执行（改动的操作还要再确认一次）"
ui_print "  90 秒无按键自动退出，什么都不会改"
ui_print ""

print_menu() {
  _i=1
  while [ "$_i" -le "$NITEMS" ]; do
    if [ "$_i" = "$CUR" ]; then say "> $_i $(label "$_i")"; else say "  $_i $(label "$_i")"; fi
    _i=$((_i + 1))
  done
  ui_print ""
  say "（音量＋ 换一个，音量－ 选中）"
}

CUR=1
SEL=""
print_menu
atrace "菜单已画出，开始等按键（上限 90s）"
while :; do
  K=$(key_wait 90)
  case "$K" in
    timeout) atrace "菜单超时退出"; ui_print ""; say "超时退出，未做任何改动"; exit 0 ;;
    other)   continue ;;
    spin*)
      ui_print ""
      say "${K#spin }"
      say "这台机器的管理器环境里用不了音量键，已退出，未做任何改动"
      exit 1 ;;
    up)
      CUR=$((CUR + 1)); [ "$CUR" -gt "$NITEMS" ] && CUR=1
      atrace "音量＋ → 选中 $CUR"
      if [ -t 1 ]; then
        printf '\033[H\033[2J'; print_menu
      else
        say "→ $CUR $(label "$CUR")"
      fi ;;
    down) SEL="$CUR"; atrace "音量－ 确认选中 $SEL"; break ;;
  esac
done

ui_print ""
say "已选中：$SEL $(label "$SEL")"

if readonly_item "$SEL"; then
  atrace "执行只读项 $SEL"
  do_item "$SEL"
  ui_print ""
  exit 0
fi

ui_print "  音量－ 确认执行 ／ 音量＋ 取消 ／ 20 秒不按键 = 取消"
while :; do
  C=$(key_wait 20)
  case "$C" in spin*) say "${C#spin }，已取消"; exit 1 ;; esac
  [ "$C" = "other" ] && continue
  break
done
case "$C" in
  down) atrace "确认，执行 $SEL"; say "执行中…" ;;
  up)   atrace "用户取消 $SEL"; say "已取消，未做任何改动"; exit 0 ;;
  *)    atrace "确认超时，取消 $SEL"; say "超时取消，未做任何改动"; exit 0 ;;
esac

do_item "$SEL"
ui_print ""
exit 0
