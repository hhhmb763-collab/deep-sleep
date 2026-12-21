#!/system/bin/sh
# 深度睡眠模块 · 安装脚本
SKIPUNZIP=0

# ui_print 由管理器提供；缺失时退化为 echo，避免调用报错淹没安装输出。
command -v ui_print >/dev/null 2>&1 || ui_print() { echo "$@"; }

DATA=/data/adb/deep_sleep
mkdir -p "$DATA/run" 2>/dev/null
chmod 0700 "$DATA" "$DATA/run" 2>/dev/null

# ── 权限 ────────────────────────────────────────────────────────
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh"              0 0 0755
set_perm "$MODPATH/action.sh"               0 0 0755
set_perm "$MODPATH/post-fs-data.sh"         0 0 0755
set_perm "$MODPATH/uninstall.sh"            0 0 0755
set_perm "$MODPATH/scripts/deep_sleep.sh"   0 0 0755
set_perm "$MODPATH/scripts/hotinstall.sh"   0 0 0755
set_perm "$MODPATH/scripts/log_upload.sh"   0 0 0755
[ -f "$MODPATH/logcenter.key" ] && set_perm "$MODPATH/logcenter.key" 0 0 0600
set_perm "$MODPATH/webroot/index.html"      0 0 0644
set_perm "$MODPATH/webroot/api.sh"          0 0 0755
# 省电守卫六个脚本全部可执行（daemon / supervisor / cli / common / detect / powerctl）
set_perm_recursive "$MODPATH/bin" 0 0 0755 0755

# ── 从旧版「Soc智能限频」迁移深睡配置 ────────────────────────────
# 只搬 dsleep.conf（开关 + white= 豁免名单）；限频配置一律不搬，
# 本模块没有、也不会去读那些文件。旧目录留在原地由用户自行处理。
OLD=/data/adb/soc_freqcap
if [ ! -f "$DATA/dsleep.conf" ] && [ -f "$OLD/dsleep.conf" ]; then
  cp -f "$OLD/dsleep.conf" "$DATA/dsleep.conf" 2>/dev/null \
    && ui_print "  已迁移旧版深睡配置与豁免名单"
fi

# 追加写入前保证目标文件以换行结尾：末行无换行时 >> 会把新行粘到末行上，
# 键和包名看似都在但 grep 一条都匹配不上。
ensure_final_newline() {
  [ -s "$1" ] || return 0
  if [ -n "$(tail -c 1 "$1" 2>/dev/null | tr -d '\n')" ]; then
    printf '\n' >> "$1" 2>/dev/null
  fi
}

# ── 内置深睡永久豁免：常用通讯 / 运动健康 ───────────────────────
# 深睡会强制进 Doze；通讯和健康应用被压住就是“锁屏收不到消息/步数不动”。
# 只给本机已安装的包写 white=；用户删掉的不会被下次升级塞回来
# （基准 builtin_white.base.txt 只补“新版清单新增”的包）。
W_NEW="$MODPATH/scripts/builtin_white.txt"
W_BASE="$DATA/builtin_white.base.txt"
W_CONF="$DATA/dsleep.conf"
if [ -f "$W_NEW" ]; then
  # 没有 dsleep.conf 时先按深睡脚本自己的模板建一份，别在安装脚本里另抄格式。
  if [ ! -f "$W_CONF" ] && [ -f "$MODPATH/scripts/deep_sleep.sh" ]; then
    ( SOCFREQ_DATA_DIR="$DATA"; export SOCFREQ_DATA_DIR
      . "$MODPATH/scripts/deep_sleep.sh"
      ds_conf_write ) >/dev/null 2>&1
  fi
  if [ -f "$W_CONF" ]; then
    pm list packages 2>/dev/null | sed 's/^package://' | tr -d '\r' \
      | grep -v '^$' | sort -u > "$DATA/.winst" 2>/dev/null
    if [ -s "$DATA/.winst" ]; then
      sed -n 's/^[[:space:]]*\([A-Za-z0-9_][A-Za-z0-9_.]*\).*/\1/p' "$W_NEW" \
        | grep -v '^$' | sort -u > "$DATA/.wnew" 2>/dev/null
      if [ -f "$W_BASE" ]; then
        sed -n 's/^[[:space:]]*\([A-Za-z0-9_][A-Za-z0-9_.]*\).*/\1/p' "$W_BASE" \
          | grep -v '^$' | sort -u > "$DATA/.wold" 2>/dev/null
      else
        : > "$DATA/.wold"
      fi
      if [ -s "$DATA/.wold" ]; then
        grep -Fxv -f "$DATA/.wold" "$DATA/.wnew" > "$DATA/.wadd" 2>/dev/null || : > "$DATA/.wadd"
        # 上游清单删掉的包：只撤 white= 整行（用户自己填的其它值不碰）。
        grep -Fxv -f "$DATA/.wnew" "$DATA/.wold" > "$DATA/.wdel" 2>/dev/null || : > "$DATA/.wdel"
      else
        cp -f "$DATA/.wnew" "$DATA/.wadd" 2>/dev/null || : > "$DATA/.wadd"
        : > "$DATA/.wdel"
      fi
      _nr=0
      while read -r _p; do
        case "$_p" in ''|*[!A-Za-z0-9._]*) continue ;; esac
        grep -Fxq -- "white=$_p" "$W_CONF" 2>/dev/null || continue
        grep -Fxv -- "white=$_p" "$W_CONF" > "$W_CONF.rm" 2>/dev/null \
          && mv -f "$W_CONF.rm" "$W_CONF" 2>/dev/null && _nr=$((_nr + 1))
      done < "$DATA/.wdel"
      [ "$_nr" -gt 0 ] && ui_print "  深睡豁免已撤下：$_nr 个（新版清单移除）"
      _nw=0
      ensure_final_newline "$W_CONF"
      while read -r _p; do
        case "$_p" in ''|*[!A-Za-z0-9._]*) continue ;; esac
        grep -Fxq -- "$_p" "$DATA/.winst" 2>/dev/null || continue
        awk -v k="white=$_p" '{ l = $0; sub(/[[:space:]#].*/, "", l); if (l == k) f = 1 }
          END { exit !f }' "$W_CONF" && continue
        printf 'white=%s\n' "$_p" >> "$W_CONF" 2>/dev/null && _nw=$((_nw + 1))
      done < "$DATA/.wadd"
      cp -f "$W_NEW" "$W_BASE" 2>/dev/null
      [ "$_nw" -gt 0 ] && ui_print "  深睡永久豁免已加入：$_nw 个（通讯/健康，可删）"
    fi
    rm -f "$DATA/.winst" "$DATA/.wnew" "$DATA/.wold" "$DATA/.wadd" "$DATA/.wdel" "$W_CONF.rm" 2>/dev/null
  fi
fi

chmod 0700 "$DATA" "$DATA/run" 2>/dev/null
# 不往模块目录回填配置：并存两份时改模块目录那份无效，且更难排查。
# 关键日志：装机留一行，WebUI「关键」标签不会是空白。
printf '%s 安装完成 %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" \
  "$(sed -n 's/^version=//p' "$MODPATH/module.prop" 2>/dev/null | head -n 1)" \
  >> "$DATA/service.log" 2>/dev/null

# ── 省电守卫数据目录 ─────────────────────────────────────────────
# 沿用原独立目录，老名单/配置不会被覆盖；这里只补齐缺失的模板与目录。
PSG_DATA=/data/adb/powersave_guard
mkdir -p "$PSG_DATA/state" "$PSG_DATA/log" 2>/dev/null
chmod 700 "$PSG_DATA" 2>/dev/null
if [ ! -f "$PSG_DATA/config.conf" ]; then
  cat > "$PSG_DATA/config.conf" <<'EOF'
# enable=1 启用省电守卫；=0 关闭（守护退出，系统省电模式交回系统）
enable=1
# charge_off=1 插上充电器自动关闭省电模式，拔掉后恢复；=0 关闭该规则
charge_off=1
EOF
fi
[ -f "$PSG_DATA/packages.txt" ] || : > "$PSG_DATA/packages.txt"
chmod 600 "$PSG_DATA/config.conf" "$PSG_DATA/packages.txt" 2>/dev/null
rm -f "$PSG_DATA/state/daemon.pid" "$PSG_DATA/state/supervisor.pid" \
      "$PSG_DATA/state/events.fifo" "$PSG_DATA/state/runtime" 2>/dev/null

# ── 申请 KernelSU 热安装 ─────────────────────────────────────────
# 本模块不写 system/，装完就能用：KernelSU 会用新目录替换模块，
# 并执行 scripts/hotinstall.sh（停旧深睡与旧省电守卫 → 起新守护）。
# 不支持热安装的管理器会忽略这两个变量，回到“重启后生效”的老路。
export MODULE_HOT_INSTALL_REQUEST=true
export MODULE_HOT_RUN_SCRIPT=scripts/hotinstall.sh
case "${KSU_HAS_HOT_INSTALL:-}" in
  true|1)
    ui_print "  安装完成：已热安装，直接打开 WebUI 即可，无需重启"
    ;;
  *)
    ui_print "  安装完成：请重启手机后再使用"
    ;;
esac
