# 深度睡眠（纯深睡版）

从 **Soc智能限频 V2.3** 裁剪而来的独立模块：只保留深度睡眠，**删掉全部限频与调度修改**。

## 这个模块做什么 / 不做什么

| | |
|---|---|
| 做 | 熄屏且未充电满 20 秒后开始计时；满 60 秒执行 Doze `force-idle`，临时放行 push/短信/媒体；之后按 1/5/30/60 分钟复查，掉出 IDLE 就重新收口。亮屏或插电立即撤白名单并退出 Doze |
| 做 | 永久豁免名单（通讯/健康类应用默认加入）、应用名与唤醒榜、闹钟守卫（时钟类应用半小时内要响闹钟时不进深睡） |
| **不做** | 不写任何 CPU/GPU 频率节点、不换调速器、不碰 cpuset/uclamp、不写 MTK PPM 或高通 msm、不改温控/电量曲线 —— 原项目的 `socfreqd`、`socfreq.conf`、`adapt/`、游戏名单全部不随本模块安装 |
| **不做** | 不冻结任何进程（冻结功能已从上游移除），只保留解开旧版遗留冻结账本的能力 |

深睡是独立 shell 脚本，与系统调度**没有依赖**：它只调用 `dumpsys deviceidle` / `cmd deviceidle` / `settings` / `appops`。

## 安装

需要 root（KernelSU / Magisk / APatch），arm64-v8a。Doze 收口的 60 秒逻辑依赖 Android 12+ 的 DeviceIdleController shell 接口。

| 管理器 | 安装 |
|---|---|
| KernelSU / SukiSU Ultra | 模块页「从本地安装」选 zip；SukiSU ≥ v4.2.1-r2 支持热安装，装完无需重启 |
| Magisk | 模块页安装，重启生效（Magisk 的 WebUI 很可能不可用，命令行仍可用） |
| APatch | 安装到 `/data/adb/ap/modules`，重启生效 |

**从旧版「Soc智能限频」升级**：安装脚本会自动把旧数据目录里
`/data/adb/soc_freqcap/dsleep.conf` 搬到新目录 `/data/adb/deep_sleep/dsleep.conf`，
开关和豁免名单不丢；限频配置一律不搬。旧模块请先自行卸载，避免两个深睡守护同时抢白名单。

## 使用

WebUI：管理器模块页 → 打开 WebUI。首屏有开关、状态、永久豁免名单、日志和维护入口。

命令行（等价操作，参数校验与 WebUI 同一份实现）：

```sh
A=/data/adb/modules/deep_sleep/webroot/api.sh   # APatch: /data/adb/ap/modules/deep_sleep/...
sh "$A" ds_get                    # 配置 + 状态 + 豁免名单
sh "$A" ds_state                  # 只取状态（轮询用）
sh "$A" ds_set enable 1           # 1 开 / 0 关
sh "$A" ds_white_add com.xxx      # 加永久豁免
sh "$A" ds_white_del com.xxx      # 删永久豁免
sh "$A" apps_list all             # 已安装应用（含系统包）
sh "$A" logs service 30           # 关键日志
sh "$A" logs sleep 30             # 深睡日志
sh "$A" pause / resume            # 暂停 / 恢复
sh "$A" safemode_off              # 退出安全模式
```

音量键菜单：管理器里点模块「执行」，音量＋换项、音量－选中，改动项需要再确认一次。

## 数据与日志

数据目录 `/data/adb/deep_sleep`（0700，升级不动），关键文件：

```
dsleep.conf          enable= 开关 + white= 豁免名单
ds_state             进出状态与两张唤醒榜
ds_wakes.conf / ds_stats.conf   唤醒榜持久化
ds_snap.conf         深睡中被杀时留下的临时快照，用于还原
run/dsleep.pid       守护 pid
run/*.saved          Doze 常量 / appops / 旧冻结账本，退出与卸载逐项逆操作
```

**日志只保留两路**，与 WebUI 的两个标签对应：

| 文件 | WebUI 标签 | 内容 |
|---|---|---|
| `service.log` | 关键 | 开机启动、短启动保护/安全模式、音量键菜单操作 |
| `dsleep.log` | 深睡 | 进出深睡、Doze 收口、加白/撤白、异常与守卫 |

两路都有 256KB 上限、超过只留最近 128KB。没有 `socfreqd.log`、没有 `install.log`。

## 安全模式

连续 3 次 120 秒内快速重启会自动进入安全模式（写 `safemode` 文件），深睡守护不再启动。
退出：WebUI「维护 → 退出安全模式」或音量键菜单第 5 项；等价命令 `sh $A safemode_off`。

## 卸载

管理器里卸载：`uninstall.sh` 会先给深睡守护发 TERM 让它撤掉 Doze 与临时白名单，
再按账本逐项还原常量、appops 和旧冻结，最后删除数据目录。异常退出留下的快照也会兜底还原。
不 touch 任何频率节点。

## 源码与自检

```
scripts/deep_sleep.sh   深睡守护（唯一功能代码）
scripts/hotinstall.sh   KernelSU 热安装
scripts/builtin_white.txt  内置豁免清单
webroot/index.html      WebUI（精简深睡页）
webroot/api.sh          WebUI 后端（仅深睡命令 + 两路日志）
service.sh / customize.sh / uninstall.sh / action.sh
src/test_*.sh           深睡状态机 / 事件等待 / appops 还原台架
```

PC 自检：

```sh
bash src/test_deep_sleep.sh        # 用桩 dumpsys/settings 跑真脚本，验进出对称性
sh   src/test_active_wait.sh <模块目录>   # 真机：亮屏事件退出
sh   src/test_appops.sh <模块目录>        # 真机：唤醒锁账本还原
```

## License

本裁剪版沿用原项目的 [LICENSE](LICENSE)：可查看、复制源码并为自己的设备修改/编译/使用（含个人备份），
**不允许再分发**，**不允许任何商业用途**。修改版同样适用。
