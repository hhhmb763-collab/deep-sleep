# 深度睡眠 + 省电守卫

从 **Soc智能限频 V2.3** 裁剪而来的独立模块，并入了 **省电守卫 v1.1.3**；深睡部分已同步上游 **V2.4** 的改动（闹钟守卫覆盖日历/待办、内置豁免首次启动兜底补入、新增系统界面/桌面/待办类豁免）。两个功能互不依赖、也可各自独立开关：深度睡眠管 Doze，省电守卫管系统省电开关，可以只开一个，也可以两个都关；**都不修改 CPU/GPU 频率，不碰系统调度**。

## 做什么 / 不做什么

| | |
|---|---|
| 深度睡眠 | 熄屏且未充电满 20 秒开始计时；满 60 秒执行 Doze `force-idle`，临时放行 push/短信/媒体；之后按 1/5/30/60 分钟复查，掉出 IDLE 就重新收口。亮屏或插电立即撤白名单、退出 Doze |
| 省电守卫 | 名单内应用有进程（前台或后台）时关闭系统省电模式，全部退出后等 5 秒防抖再开启；插着充电器时关闭省电（优先级最高，可在 WebUI 关掉这条规则），拔掉后恢复 |
| 永久豁免 | 深睡名单里的应用仍可被唤醒；默认已加入本机已安装的通讯/健康类应用，可自行增删 |
| **不做** | 不写任何 CPU/GPU 频率节点、不换调速器、不碰 cpuset/uclamp、不写 MTK PPM 或高通 msm、不改温控/电量曲线 —— 原项目的 `socfreqd`、`socfreq.conf`、`adapt/`、游戏名单全部不随本模块安装 |
| **不做** | 不冻结任何进程（冻结已从上游移除），不杀进程、不注入、不 Hook、不 ptrace、不联网 —— 对反作弊不可见 |

两个模块都只调用系统公开的 Doze / PowerManager 接口。省电守卫用 `cmd power set-mode 1|0`（失败回落 `settings put global low_power`），进程判定读 `/proc/<pid>/cmdline`，事件驱动（logcat）+ 兜底轮询，空闲 CPU 开销极低。

## 安装

需要 root（KernelSU / Magisk / APatch），arm64-v8a。Doze 收口的 60 秒逻辑依赖 Android 12+ 的 DeviceIdleController shell 接口。

| 管理器 | 安装 |
|---|---|
| KernelSU / SukiSU Ultra | 模块页「从本地安装」选 zip；SukiSU ≥ v4.2.1-r2 支持热安装，装完无需重启 |
| Magisk | 模块页安装，重启生效（Magisk 的 WebUI 很可能不可用，命令行仍可用） |
| APatch | 安装到 `/data/adb/ap/modules`，重启生效 |

**从旧版「Soc智能限频」升级**：安装脚本自动把 `/data/adb/soc_freqcap/dsleep.conf` 搬到新目录 `/data/adb/deep_sleep/dsleep.conf`，开关和豁免名单不丢；限频配置一律不搬。**省电守卫的数据目录 `/data/adb/powersave_guard/` 原样保留**，老名单和配置不会被覆盖。如果原先单独装过「省电守卫」模块，请先卸载它，避免两个守护抢省电开关。

## 使用

WebUI：管理器模块页 → 打开 WebUI。顶部三个入口「深度睡眠 / 省电守卫 / 日志」互切，右上角主题按钮支持跟随系统（默认）、浅色、深色：

- **深度睡眠**：总开关、状态、永久豁免名单、唤醒榜、暂停/安全模式
- **省电守卫**：总开关、名单应用、运行态、充电规则开关；每 3 秒刷新状态

两个总开关互相独立：

| 设置 | 结果 |
|---|---|
| 只开深睡 | 熄屏收口 Doze；省电守卫不介入，系统省电模式完全由系统决定 |
| 只开省电守卫 | 按名单/充电规则开关省电模式；不做 Doze 收口 |
| 两个都关 | 两条守护都退出，开机也不拉起，模块只剩配置与日志 |

命令行（参数校验与 WebUI 同一份实现）：

```sh
A=/data/adb/modules/deep_sleep/webroot/api.sh   # APatch: /data/adb/ap/modules/deep_sleep/...
# 深度睡眠
sh "$A" ds_get                    # 配置 + 状态 + 豁免名单
sh "$A" ds_set enable 1           # 1 开 / 0 关
sh "$A" ds_white_add com.xxx      # 加永久豁免
sh "$A" ds_white_del com.xxx      # 删永久豁免
sh "$A" pause / resume            # 暂停 / 恢复
sh "$A" safemode_off              # 退出安全模式
# 省电守卫（也可直接 sh .../bin/cli.sh）
sh "$A" psg_status                # 总开关、守护、名单、充电、当前省电模式
sh "$A" psg_set enable 0          # 省电守卫总开关：1 开 / 0 关（关时守护退出）
sh "$A" psg_pkgs                  # 各名单应用是否在运行
sh "$A" psg_add com.xxx           # 加名单
sh "$A" psg_del com.xxx           # 删名单
sh "$A" psg_set charge_off 0      # 充电时关闭省电模式：1 开 / 0 关
sh "$A" psg_log 50                # 省电守卫日志
# 日志
sh "$A" logs service 30           # 关键
sh "$A" logs sleep 30             # 深睡
sh "$A" logs psg 30               # 省电守卫
```

音量键菜单：管理器点模块「执行」，音量＋换项、音量－选中。共 8 项，含深睡开关、暂停/恢复、安全模式、省电守卫状态与充电规则开关；改动项需再确认一次。

## 数据与日志

两个数据目录各自独立，升级都不动：

```
/data/adb/deep_sleep/         深度睡眠（0700）
  dsleep.conf                 enable= 开关 + white= 豁免名单
  ds_state                    进出状态与两张唤醒榜
  ds_wakes.conf / ds_stats.conf   唤醒榜持久化
  ds_snap.conf                深睡中被杀时留下的临时快照，用于还原
  run/dsleep.pid              守护 pid
  run/*.saved                 Doze 常量 / appops / 旧冻结账本

/data/adb/powersave_guard/    省电守卫（保留原独立版目录）
  config.conf                 charge_off= 充电规则
  packages.txt                名单应用
  state/                      pid / 事件管道 / 运行态
  log/daemon.log              省电守卫日志
```

**日志三路**，与 WebUI 的三个标签对应：

| 文件 | WebUI 标签 | 内容 |
|---|---|---|
| `service.log` | 关键 | 开机启动、短启动保护/安全模式、两个守护的拉起、音量键菜单操作 |
| `dsleep.log` | 深睡 | 守护启动/停止、进出深睡、Doze 收口、加白/撤白、异常与守卫；WebUI 或命令行手动开关、暂停/恢复也会各写一行，能直接看到是不是真的停了 |
| `log/daemon.log` | 省电守卫 | **只在省电开关真的切换时写一行**（谁让它切的 + 切成什么），超 128KB 自动裁剪 |

没有 `socfreqd.log`、没有 `install.log`。

## 安全模式

连续 3 次 120 秒内快速重启会自动进入安全模式（写 `safemode` 文件），深睡守护不再启动、省电守卫也不拉起。
退出：WebUI「维护 → 退出安全模式」或音量键菜单第 5 项；等价命令 `sh $A safemode_off`。

## 卸载

管理器里卸载：

- 深睡：先给守护发 TERM 撤掉 Doze 与临时白名单，再按账本逐项还原常量、appops 和旧冻结，异常退出的快照也兜底还原
- 省电守卫：停 supervisor/daemon，并把系统省电模式留在**开启**状态
- 删除 `/data/adb/deep_sleep`；`/data/adb/powersave_guard/` 的名单与配置**保留**（与原独立版一致），彻底清除需手动 `rm -rf`

不 touch 任何频率节点。

## 源码与自检

```
scripts/deep_sleep.sh   深睡守护
scripts/hotinstall.sh   KernelSU 热安装（同时重启两个守护）
scripts/builtin_white.txt  内置豁免清单
bin/common.sh / daemon.sh / detect.sh / powerctl.sh / supervisor.sh / cli.sh
                        省电守卫：公共函数 / 状态机 / 进程检测 / 省电开关 / 看门狗 / WebUI 接口
webroot/index.html + api.sh       统一风格 WebUI（单页三标签：深度睡眠 / 省电守卫 / 日志）与后端（三路日志）
service.sh / post-fs-data.sh / customize.sh / uninstall.sh / action.sh
src/test_*.sh           深睡状态机 / 事件等待 / appops 还原台架
```

PC 自检：

```sh
bash src/test_deep_sleep.sh        # 用桩 dumpsys/settings 跑真脚本，验进出对称性
sh   src/test_active_wait.sh <模块目录>   # 真机：亮屏事件退出
sh   src/test_appops.sh <模块目录>        # 真机：唤醒锁账本还原
```

## License

深睡部分沿用原项目 [LICENSE](LICENSE)：可查看、复制源码并为自己的设备修改/编译/使用（含个人备份），
**不允许再分发**，**不允许任何商业用途**。修改版同样适用。
