#!/system/bin/sh
# 日志上报：把三路日志的新行批量 POST 到日志中心（log.700370.xyz）。
# 只在亮屏或充电时上报，熄屏未充电绝不唤醒网络（不然和深睡目的冲突）。
# 密钥文件 logcenter.key 由发布构建注入，不进公开仓库；没有密钥就静默跳过。
# 开关：/data/adb/deep_sleep/logcenter.conf 里 upload=0 关闭（WebUI 日志页可切）。

MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd) || exit 0
DATA=/data/adb/deep_sleep
CONF="$DATA/logcenter.conf"
KEY_FILE="$MODDIR/logcenter.key"
OFF_FILE="$DATA/run/upload_offsets"
URL="https://log.700370.xyz/api/v1/ingest"

[ -f "$MODDIR/disable" ] && exit 0
[ -f "$MODDIR/remove" ] && exit 0
[ -f "$DATA/safemode" ] && exit 0
[ -s "$KEY_FILE" ] || exit 0
if [ -f "$CONF" ] && grep -q '^[[:space:]]*upload[[:space:]]*=[[:space:]]*0' "$CONF" 2>/dev/null; then
  exit 0
fi

# 亮屏或充电才上报。
_awake=0
case "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" in
  Charging|Full) _awake=1 ;;
esac
if [ "$_awake" = "0" ]; then
  timeout 3 dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake' && _awake=1
fi
[ "$_awake" = "1" ] || exit 0

mkdir -p "$DATA/run" 2>/dev/null
KEY=$(cat "$KEY_FILE" 2>/dev/null)
[ -n "$KEY" ] || exit 0
VER=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -n 1)
MODEL=$(getprop ro.product.model 2>/dev/null)
OS="Android $(getprop ro.build.version.release 2>/dev/null)"
SID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | cut -c1-8)

# 读旧偏移（每路已上报行数），日志被裁剪后行数变小就从头算。
off_get() {
  _v=$(sed -n "s/^$1=//p" "$OFF_FILE" 2>/dev/null | head -n 1)
  case "$_v" in ''|*[!0-9]*) echo 0 ;; *) echo "$_v" ;; esac
}

TMP="$DATA/run/upload_payload.json"
{
  echo '{"logs":['
  _first=1
  _total=0
  for _src in "sleep:$DATA/dsleep.log" "psg:/data/adb/powersave_guard/log/daemon.log" "service:$DATA/service.log"; do
    _tag=${_src%%:*}
    _file=${_src#*:}
    [ -f "$_file" ] || continue
    _lines=$(wc -l < "$_file" 2>/dev/null)
    case "$_lines" in ''|*[!0-9]*) continue ;; esac
    _off=$(off_get "$_tag")
    [ "$_lines" -lt "$_off" ] && _off=0
    [ "$_lines" -le "$_off" ] && continue
    _take=$((_lines - _off))
    [ "$_take" -gt 100 ] && _take=100
    _total=$((_total + _take))
    tail -n "$((_lines - _off))" "$_file" 2>/dev/null | head -n "$_take" | \
    awk -v tag="$_tag" -v ver="$VER" -v model="$MODEL" -v os="$OS" -v sid="$SID" -v first="$_first" '
      function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, " ", s); return s }
      function lvl(s) {
        if (s ~ /失败|错误|未生效|未被接受|停不干净|崩溃/) return "error"
        if (s ~ /警告|暂停|安全模式|暂不|已关闭|退出|未正常/) return "warn"
        return "info"
      }
      NF == 0 { next }
      {
        if (!first) printf ","
        first = 0
        printf "{\"level\":\"%s\",\"message\":\"%s\",\"tag\":\"%s\",\"app_version\":\"%s\",\"session_id\":\"%s\",\"device_model\":\"%s\",\"os\":\"%s\"}",
          lvl($0), esc($0), tag, esc(ver), sid, esc(model), esc(os)
      }'
    _first=0
    # 先记待确认偏移，上报成功才落盘。
    eval "_new_off_$_tag=$((_off + _take))"
  done
  echo ']}'
} > "$TMP" 2>/dev/null

# 没有新日志就不发。
grep -q '"message"' "$TMP" 2>/dev/null || { rm -f "$TMP"; exit 0; }

_ok=0
if command -v curl >/dev/null 2>&1; then
  curl -fsS -m 15 -o /dev/null \
    -H "X-API-Key: $KEY" -H "User-Agent: LogCenter-SDK/1.0" \
    -H "Content-Type: application/json" \
    --data-binary "@$TMP" "$URL" 2>/dev/null && _ok=1
elif [ -x /data/adb/ksu/bin/busybox ]; then
  /data/adb/ksu/bin/busybox wget -q -T 15 -O /dev/null \
    --header="X-API-Key: $KEY" --header="User-Agent: LogCenter-SDK/1.0" \
    --header="Content-Type: application/json" \
    --post-file="$TMP" "$URL" 2>/dev/null && _ok=1
fi
rm -f "$TMP"

if [ "$_ok" = "1" ]; then
  {
    for _tag in sleep psg service; do
      eval "_v=\${_new_off_$_tag:-}"
      [ -n "$_v" ] || _v=$(off_get "$_tag")
      echo "$_tag=$_v"
    done
  } > "$OFF_FILE.tmp" 2>/dev/null && mv -f "$OFF_FILE.tmp" "$OFF_FILE" 2>/dev/null
fi
exit 0
