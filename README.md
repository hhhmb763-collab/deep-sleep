# 深度睡眠 + 省电守卫

[![Release](https://img.shields.io/github/v/release/hhhmb763-collab/deep-sleep)](https://github.com/hhhmb763-collab/deep-sleep/releases/latest)

一个 root 模块，两个互不依赖的功能：**深度睡眠**管 Doze，**省电守卫**管系统省电模式开关。可以只开一个，也可以两个都关。

> 不修改 CPU/GPU 频率，不碰系统调度，不冻结、不杀进程、不注入、不 Hook、不联网。

深睡部分从 **Soc智能限频 V2.3** 裁剪而来（已同步上游 V2.5 深睡改动），并入了 **省电守卫 v1.1.3**。

## 功能

| 功能 | 行为 |
|---|---|
| 深度睡眠 | 熄屏且未充电满 20 秒开始计时，满 60 秒执行 Doze `force-idle` 收口，临时放行 push / 短信 / 正在播放的媒体；之后按 1 / 5 / 30 / 60 分钟复查，掉出 IDLE 就重新收口。亮屏或插电立即退出 Doze 并撤掉临时白名单 |
| 永久豁免 | 深睡豁免名单里的应用在深睡期间仍可被唤醒；默认加入本机已安装的通讯 / 健康类应用，可在 WebUI 自行增删 |
| 省电守卫 | 名单内应用有进程（前台或后台）时关闭系统省电模式，全部退出后等 5 秒防抖再开启；插着充电器时关闭省电（优先级最高，可关掉这条规则），拔掉后恢复 |

两个功能都只调用系统公开接口：深睡用 DeviceIdle（Doze）shell 接口，省电守卫用 `cmd power set-mode`（失败回落 `settings put global low_power`）。省电守卫的进程判定读 `/proc/<pid>/cmdline`，logcat 事件驱动 + 兜底轮询，空闲开销极低。

### 不做什么

- 不写任何 CPU/GPU 频率节点、不换调速器、不碰 cpuset/uclamp、不写 MTK PPM 或高通 msm、不改温控 / 电量曲线；原项目的 `socfreqd`、`socfreq.conf`、`adapt/`、游戏名单全部不随本模块安装
- 不冻结任何进程，不杀进程、不注入、不 Hook、不 ptrace、不联网

## 安装

需要 root（KernelSU / Magisk / APatch），arm64-v8a。Doze 收口依赖 Android 12+ 的 DeviceIdleController shell 接口。

从 [Releases](https://github.com/hhhmb763-collab/deep-sleep/releases/latest) 下载最新 `deep-sleep-v*.zip`，在管理器模块页「从本地安装」：

| 管理器 | 说明 |
|---|---|
| KernelSU / SukiSU Ultra | SukiSU ≥ v4.2.1-r2 支持热安装，装完无需重启；其余重启生效 |
| Magisk | 安装后重启生效（Magisk 的 WebUI 可能不可用，命令行仍可用） |
| APatch | 安装到 `/data/adb/ap/modules`，重启生效 |

升级时两个数据目录都不动：深睡配置在 `/data/adb/deep_sleep/`，省电守卫沿用原独立版的 `/data/adb/powersave_guard/`，老名单和开关不丢。从旧版「Soc智能限频」升级会自动搬运深睡配置（限频配置不搬）。如果原先单独装过「省电守卫」模块，请先卸载它，避免两个守护抢省电开关。

## 使用

WebUI：管理器模块页 → 打开 WebUI。顶部三个入口「深度睡眠 / 省电守卫 / 日志」互切，主题支持跟随系统（默认）、浅色、深色。

- **深度睡眠**：总开关、状态、永久豁免名单、唤醒榜、暂停 / 安全模式
- **省电守卫**：总开关、名单应用、运行态、充电规则开关

两个总开关互相独立：

| 设置 | 结果 |
|---|---|
| 只开深睡 | 熄屏收口 Doze；省电守卫不介入，系统省电模式完全由系统决定 |
| 只开省电守卫 | 按名单 / 充电规则开关省电模式；不做 Doze 收口 |
| 两个都关 | 两条守护都退出，开机也不拉起，模块只剩配置与日志 |

### 关闭开关 = 真关

两个总开关拨到关都是真关，不留后台干预：

- **深度睡眠关**：守护进程被停掉并校验确实已退出（停不干净会报错，不假报已关闭）、已收口的 Doze 被退出、临时白名单与 appops 按账本还原、模块管的永久豁免（`white=` / `push=`）从系统 Doze 白名单撤掉。之后开机、看门狗、热安装、恢复暂停、退出安全模式都不会把守护拉起来；关着时在页面增删豁免只改配置，不碰系统。重新打开后，豁免会在下次进入深睡时补回。
- **省电守卫关**：supervisor 与 daemon 都停掉并校验，是它关掉的省电模式会交回系统开启；开机和热安装读到总开关关也不会拉起。

注意：若某应用是你在系统设置里手动设的「无限制」且同时在深睡豁免名单里，关闭深睡时也会被一并撤掉（模块分不清两者），重新打开深睡后会在下次进入深睡时补回。

### 命令行

参数校验与 WebUI 是同一份实现：

```sh
A=/data/adb/modules/deep_sleep/webroot/api.sh   # APatch: /data/adb/ap/modules/deep_sleep/...

# 深度睡眠
sh "$A" ds_get                    # 配置 + 状态 + 豁免名单
sh "$A" ds_set enable 1           # 1 开 / 0 关
sh "$A" ds_white_add com.xxx      # 加永久豁免
sh "$A" ds_white_del com.xxx      # 删永久豁免
sh "$A" pause                     # 暂停深睡（省电守卫不受影响）
sh "$A" resume                    # 恢复
sh "$A" safemode_off              # 退出安全模式

# 省电守卫（也可直接 sh .../bin/cli.sh）
sh "$A" psg_status                # 总开关、守护、名单、充电、当前省电模式
sh "$A" psg_set enable 0          # 省电守卫总开关：1 开 / 0 关
sh "$A" psg_pkgs                  # 各名单应用是否在运行
sh "$A" psg_add com.xxx           # 加名单
sh "$A" psg_del com.xxx           # 删名单
sh "$A" psg_set charge_off 0      # 充电时关闭省电模式：1 开 / 0 关

# 日志
sh "$A" logs service 30           # 关键
sh "$A" logs sleep 30             # 深睡
sh "$A" logs psg 30               # 省电守卫
```

音量键菜单：管理器点模块「执行」，音量＋换项、音量－选中。共 8 项，含深睡开关、暂停 / 恢复、安全模式、省电守卫状态与充电规则开关；改动项需再确认一次，读不到当前状态时不做任何改动。

## 数据与日志

```
/data/adb/deep_sleep/             深度睡眠（0700）
  dsleep.conf                     enable= 开关 + white= / push= / nice= 名单
  ds_state                        进出状态与唤醒榜
  ds_wakes.conf / ds_stats.conf   唤醒榜持久化
  ds_snap.conf                    深睡中被杀时留下的临时快照，用于还原
  run/                            pid、事件管道、账本（Doze 常量 / appops）

/data/adb/powersave_guard/        省电守卫（保留原独立版目录）
  config.conf                     enable= 总开关 + charge_off= 充电规则
  packages.txt                    名单应用
  state/                          pid / 事件管道 / 运行态
  log/daemon.log                  省电守卫日志
```

日志三路，与 WebUI 三个标签对应：

| 文件 | WebUI 标签 | 内容 |
|---|---|---|
| `service.log` | 关键 | 开机启动、短启动保护 / 安全模式、两个守护的拉起、音量键菜单操作 |
| `dsleep.log` | 深睡 | 守护启动 / 停止、进出深睡、Doze 收口、加白 / 撤白、手动开关与暂停 / 恢复 |
| `log/daemon.log` | 省电守卫 | 只在省电开关真的切换时写一行（谁让它切的 + 切成什么），超 128KB 自动裁剪 |

## 安全模式

连续 3 次 120 秒内快速重启会自动进入安全模式（写 `safemode` 文件），深睡守护与省电守卫都不启动。
退出：WebUI「维护 → 退出安全模式」、音量键菜单第 5 项，或 `sh "$A" safemode_off`。总开关关着的功能，退出安全模式后仍保持关。

## 卸载

在管理器里卸载：

- 深睡：先给守护发 TERM 退出 Doze、撤临时白名单，再按账本逐项还原 Doze 常量、appops，异常退出的快照也兜底还原
- 省电守卫：停 supervisor / daemon；只有它确实在跑、或运行态显示是它关掉了省电模式时，才把省电模式恢复开启，不替用户改自己关掉的省电
- 删除 `/data/adb/deep_sleep`；`/data/adb/powersave_guard/` 的名单与配置保留（与原独立版一致），彻底清除需手动 `rm -rf`

## 源码结构

```
module.prop                     模块信息与更新地址
service.sh                      开机拉起 + 看门狗（深睡与省电守卫各查各的总开关）
post-fs-data.sh                 开机早期清理上一轮 pid / 管道残留
customize.sh                    安装：权限、数据目录、旧配置搬运、热安装申请
uninstall.sh                    卸载还原
action.sh                       音量键菜单（8 项）
scripts/deep_sleep.sh           深睡守护
scripts/hotinstall.sh           KernelSU 热安装（同时重启两个守护）
scripts/builtin_white.txt       内置豁免清单
bin/common.sh                   省电守卫：公共函数 / 配置与名单解析
bin/daemon.sh                   省电守卫：状态机
bin/detect.sh                   省电守卫：进程与充电检测
bin/powerctl.sh                 省电守卫：省电模式开关
bin/supervisor.sh               省电守卫：看门狗
bin/cli.sh                      省电守卫：WebUI / 命令行接口
webroot/index.html              WebUI 单页三标签（深度睡眠 / 省电守卫 / 日志）
webroot/api.sh                  WebUI 后端（三路日志、命令转发）
src/test_*.sh                   深睡状态机 / 事件等待 / appops 还原台架（不进发布包）
```

发布：推送 `v*` tag 后，GitHub Actions 自动打包模块 zip、创建 Release 并更新 `update.json`，模块内更新检测据此提示新版本。

PC 自检：

```sh
bash src/test_deep_sleep.sh               # 用桩 dumpsys/settings 跑真脚本，验进出对称性
sh   src/test_active_wait.sh <模块目录>    # 真机：亮屏事件退出
sh   src/test_appops.sh <模块目录>         # 真机：唤醒锁账本还原
```

## 当前版本

**V1.7.2**：省电模式切换失败自动重试（间隔 1 秒、最多三轮），停用/退出交回省电时系统一时没生效也不再一直留着关。V1.7.1：省电守卫新增「名单软件检测」开关，可单独开启/关闭检测名单软件关闭省电模式（关后只剩充电规则）。V1.7.0：接入日志中心上报——三路日志亮屏/充电时自动上报 log.700370.xyz，熄屏未充电不发，WebUI 日志页可关。V1.6.9：更新管理器里显示的模块介绍。V1.6.8：日志增加诊断信息——闹钟守卫报具体 tag 与剩余分钟，进入/退出报豁免与临时加白数量、深睡时长、Doze 是否收口，守护启动报名单计数与守卫参数，快照还原报撤销数量，省电守卫报电量与守护退出码/运行时长；只在状态变化时打，不刷屏。V1.6.7：按真机日志修复——闹钟守卫只认 alarm tag 段（日历/待办同步的普通 alarm 不再整夜拦深睡），未安装的豁免包不再每次进入都报白名单未生效，日志去掉已移除的冻结后端措辞。V1.6.6：支持停用模块后重新开启免重启——停用时两个守护退出还原、看门狗空转等待，重新开启后 10 秒内按各自总开关自动拉起（开机时模块就是停用状态的除外，管理器不会跑 service.sh，需重启或热安装一次）。V1.6.5：优化 WebUI 日志界面——按级别着色（异常红、警告黄、正常绿、闹钟/白名单蓝）、时间戳弱化、关键字过滤、一键复制、自动刷新与跟随底部可开关、刷新不打断翻看旧日志、显示行数与更新时间、终端标题随日志来源切换。V1.6.4：WebUI 深度睡眠界面适配上游 V2.5 的 App 接口能力（上游已无 WebUI，以下为按本模块口径适配、非移植）——永久豁免卡新增「恢复内置豁免」一键补回误删的内置包（只补缺失、关着时只写配置不碰系统），应用搜索与列表增加内置中文名兜底（APK label 解析不出来也能按中文名搜），应用列表覆盖分身 / 多用户。V1.6.3 已同步上游深睡逻辑：巡检间隔 2 秒改 10 秒、收口失败不冒充成功、复查让路临近闹钟、日志节流。

> V1.6.1 为误发的纯深睡版（移除了省电守卫），请直接升级到最新版，省电守卫名单与配置不受影响。

## License

沿用原项目 [LICENSE](LICENSE)：可查看、复制源码并为自己的设备修改 / 编译 / 使用（含个人备份），**不允许再分发**，**不允许任何商业用途**。修改版同样适用。
