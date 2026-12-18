# 深度睡眠（纯深睡版）

从 **Soc智能限频 V2.3** 裁剪而来的独立模块，深睡部分已同步上游 **V2.4** 的改动（闹钟守卫覆盖日历/待办、内置豁免首次启动兜底补入、新增系统界面/桌面/待办类豁免）。

**V1.6.1 起为纯深睡版**：不再包含「省电守卫」（原包缺失其 `bin/` 脚本，相关入口全部为死代码，现已整体移除）。从含省电守卫的旧版升级时，热安装/开机脚本会停掉旧守护进程，不再拉起，也不改当前系统省电模式状态；旧数据目录 `/data/adb/powersave_guard/` 原样保留。**不修改 CPU/GPU 频率，不碰系统调度。**

## 做什么 / 不做什么

| | |
|---|---|
| 深度睡眠 | 熄屏且未充电满 20 秒开始计时；满 60 秒执行 Doze `force-idle`，临时放行 push/短信/媒体；之后按 1/5/30/60 分钟复查，掉出 IDLE 就重新收口。亮屏或插电立即撤临时白名单、退出 Doze |
| 永久豁免 | 深睡名单里的应用仍可被唤醒；默认已加入本机已安装的通讯/健康类应用，可自行增删 |
| **不做** | 不写任何 CPU/GPU 频率节点、不换调速器、不碰 cpuset/uclamp、不写 MTK PPM 或高通 msm、不改温控/电量曲线 |
| **不做** | 不冻结任何进程（冻结已从上游移除，只按账本解开旧版本残留冻结），不杀进程、不注入、不 Hook、不 ptrace —— 对反作弊不可见 |

只调用系统公开的 Doze / PowerManager 接口。深睡激活后阻塞等亮屏事件（logcat `screen_toggled`），维护轮最长 5 分钟一次，事件源不可用时退化为 30 秒巡检。

## 安装

需要 root（KernelSU / Magisk / APatch），arm64-v8a。Doze 收口的 60 秒逻辑依赖 Android 12+ 的 DeviceIdleController shell 接口。

| 管理器 | 安装 |
|---|---|
| KernelSU / SukiSU Ultra | 模块页「从本地安装」选 zip；SukiSU ≥ v4.2.1-r2 支持热安装，装完无需重启 |
| Magisk | 模块页安装，重启生效（Magisk 的 WebUI 很可能不可用，命令行仍可用） |
| APatch | 安装到 `/data/adb/ap/modules`，重启生效 |

**从旧版「Soc智能限频」升级**：安装脚本自动把 `/data/adb/soc_freqcap/dsleep.conf` 搬到新目录 `/data/adb/deep_sleep/dsleep.conf`，开关和豁免名单不丢；限频配置一律不搬。

## 使用

WebUI：管理器模块页 → 打开 WebUI。两个入口「深度睡眠 / 日志」，右上角主题按钮支持跟随系统（默认）、浅色、深色。

- **深度睡眠**：总开关、状态、永久豁免名单、唤醒榜、暂停/安全模式
- 页面不可见时暂停 3 秒状态轮询，回到前台自动恢复

命令行（参数校验与 WebUI 同一份实现）：

```sh
A=/data/adb/modules/deep_sleep/webroot/api.sh   # APatch: /data/adb/ap/modules/deep_sleep/...
sh "$A" ds_get                    # 配置 + 状态 + 豁免名单
sh "$A" ds_set enable 1           # 1 开 / 0 关
sh "$A" ds_white_add com.xxx      # 加永久豁免（立刻落到系统 Doze 白名单）
sh "$A" ds_white_del com.xxx      # 删永久豁免（立刻从系统白名单撤掉，深睡中也一样）
sh "$A" pause / resume            # 暂停 / 恢复
sh "$A" safemode_off              # 退出安全模式
sh "$A" logs service 30           # 关键日志
sh "$A" logs sleep 30             # 深睡日志
```

音量键菜单：管理器点模块「执行」，音量＋换项、音量－选中。共 6 项，含深睡开关、暂停/恢复、安全模式；改动项需再确认一次。

### 关闭开关 = 真关

拨到关（或 `ds_set enable 0`）后：守护进程被停掉并校验确实已退出（停不干净会报错，不假报已关闭）、已收口的 Doze 被退出、临时白名单与 appops 按账本还原、模块管的永久豁免（white=/push=）从系统 Doze 白名单撤掉。之后开机、看门狗、热安装、恢复暂停、退出安全模式都不会把守护拉起来，也没有后台进程再往系统白名单补东西；关着时在页面增删豁免只改配置，不碰系统。重新打开后，豁免会在下次进入深睡时补回。

注意：若某应用是你在系统设置里手动设的「无限制」且同时在 white= 名单里，关闭时也会被一并撤掉（模块分不清两者）。

## 数据与日志

```
/data/adb/deep_sleep/         深度睡眠（0700）
  dsleep.conf                 enable= 开关 + white=/nice=/push= 名单
  ds_state                    进出状态与两张唤醒榜
  ds_wakes.conf / ds_stats.conf   唤醒榜持久化
  ds_snap.conf                深睡中被杀时留下的临时快照，用于还原
  run/dsleep.pid              守护 pid
  run/*.saved                 appops / 旧冻结账本
```

**日志两路**，与 WebUI 的两个标签对应：

| 文件 | WebUI 标签 | 内容 |
|---|---|---|
| `service.log` | 关键 | 开机启动、短启动保护/安全模式、守护拉起、音量键菜单操作 |
| `dsleep.log` | 深睡 | 守护启动/停止、进出深睡、Doze 收口、加白/撤白、异常与守卫；手动开关、暂停/恢复也会各写一行 |

两份日志超 256KB 自动裁剪，只留最近 128KB。

## 安全模式

连续 3 次 120 秒内快速重启会自动进入安全模式（写 `safemode` 文件），深睡守护不再启动；WebUI 拨开关、点恢复也不能绕过。
退出：WebUI「维护 → 退出安全模式」或音量键菜单第 5 项；等价命令 `sh $A safemode_off`。

## 卸载

管理器里卸载：

- 先给守护发 TERM 撤掉 Doze 与临时白名单，再按账本逐项还原 appops 和旧冻结，异常退出的快照也兜底还原
- 旧版省电守卫守护若还在跑，会被停掉并把系统省电模式恢复开启；否则不碰系统省电模式
- 删除 `/data/adb/deep_sleep`；`/data/adb/powersave_guard/` 不动，彻底清除需手动 `rm -rf`

不 touch 任何频率节点。

## 源码结构

```
scripts/deep_sleep.sh   深睡守护
scripts/hotinstall.sh   KernelSU 热安装（停旧守护 → 起新守护）
scripts/builtin_white.txt  内置豁免清单
webroot/index.html + api.sh  WebUI（单页两标签：深度睡眠 / 日志）与后端
service.sh / post-fs-data.sh / customize.sh / uninstall.sh / action.sh
```

测试脚本（`src/test_*.sh`）不再随正式包分发，需要时从源码仓库取。

## License

深睡部分沿用原项目 [LICENSE](LICENSE)：可查看、复制源码并为自己的设备修改/编译/使用（含个人备份），
**不允许再分发**，**不允许任何商业用途**。修改版同样适用。
