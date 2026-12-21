# AGENTS.md

本仓库是 Android root 模块「深度睡眠 + 省电守卫」（id=`deep_sleep`，KernelSU / Magisk / APatch，arm64-v8a）。
两个功能互不依赖、各自独立开关：深度睡眠管 Doze，省电守卫管系统省电模式开关。
不修改 CPU/GPU 频率，不碰系统调度，不冻结、不杀进程、不注入、不 Hook。唯一联网是日志上报日志中心（log.700370.xyz），只在亮屏/充电时发，熄屏未充电绝不唤醒网络。

## 红线（不要违反）

- **省电守卫必须保留**。它和深度睡眠是并列功能，不要删除、不要做纯深睡版、不要把它的入口当死代码清理。V1.6.1 曾误发纯深睡版，已作废。
- **两个总开关关闭 = 真关**，任何改动都不能破坏：
  - 深睡关：守护停掉并校验确实退出、退出已收口的 Doze、临时白名单/appops 按账本还原、模块管的 `white=`/`push=` 从系统 Doze 白名单撤掉；关着时增删豁免只写配置不碰系统。禁止恢复旧的 `--keep` 后台补白名单行为。
  - 省电守卫关：supervisor 与 daemon 都停并校验，是它关掉的省电模式交回系统开启。
  - 开机、看门狗、热安装、恢复暂停、退出安全模式都不得把关掉的功能拉起来；安全模式期间两个守护都不启动，WebUI/命令行也不能绕过。
  - 停守护停不干净必须报错，不许假报已关闭（api 返回错误、WebUI 提示失败、音量键菜单读不到状态就不改动）。
- **暂停只停深睡**，不连带停省电守卫。
- **停用→开启免重启**：模块被停用时两个守护退出还原，service.sh 看门狗不退出、空转等待，重新开启后 10 秒内按各自总开关拉起；看门狗只在模块被标记卸载（remove）时退出。开机时模块已是停用状态的除外（管理器不跑 service.sh）。
- 卸载只在省电守卫确实在跑、或运行态显示是它关掉了省电时才恢复省电开启，不替用户改自己关掉的省电。
- pid 判活必须验明进程身份（cmdline 含对应脚本名），只 `kill -0` 不够，pid 回收会误杀/误判。
- 配置与名单解析要容错：键值周围空白、末行无换行、包名合法性校验（拒绝 `.*`、`*.`、`*..*` 等），写入用原子写。
- 用户上传的包默认只做静态审查，**不运行里面的脚本、不装到手机**，除非用户明确同意。

## 结构

```
module.prop              模块信息、版本号、updateJson（指向本仓库 update.json）
service.sh               开机拉起 + 看门狗（深睡/省电守卫各查各的总开关与安全模式）
post-fs-data.sh          开机早期只清理上一轮 pid/管道/运行锁残留，不动快照与账本
customize.sh             安装：权限、数据目录、旧配置搬运、热安装申请
uninstall.sh             卸载还原（Doze/白名单/appops 账本、省电模式交回）
action.sh                音量键菜单（8 项，改动项二次确认）
scripts/deep_sleep.sh    深睡守护（Doze 收口、豁免、唤醒榜、闹钟守卫）
scripts/hotinstall.sh    KernelSU 热安装（同时重启两个守护，各查各的开关）
scripts/log_upload.sh    三路日志上报日志中心（亮屏/充电才发，密钥构建注入不进仓库，WebUI 可关）
scripts/builtin_white.txt   内置永久豁免清单（一行包名，# 后中文名）
scripts/builtin_labels.txt  系统应用中文名兜底（只影响 WebUI 显示/搜索）
bin/common.sh            省电守卫公共函数、配置/名单解析、pid 身份校验
bin/daemon.sh            省电守卫状态机（logcat 事件 + 兜底轮询）
bin/detect.sh            省电守卫进程/充电检测（充电跳过 battery 的 online）
bin/powerctl.sh          省电守卫省电模式开关
bin/supervisor.sh        省电守卫看门狗（秒退退避 30 秒）
bin/cli.sh               省电守卫 WebUI/命令行接口
webroot/index.html       WebUI 单页三标签（深度睡眠 / 省电守卫 / 日志）
webroot/api.sh           WebUI 后端（三路日志、深睡命令、psg_* 转发 bin/cli.sh）
src/test_*.sh            深睡台架测试（不进发布包）
.github/workflows/release.yml  tag 触发打包 + Release + 更新 update.json
```

数据目录（升级不覆盖）：深睡 `/data/adb/deep_sleep/`，省电守卫 `/data/adb/powersave_guard/`（沿用原独立版）。
日志三路：`service.log`（关键）、`dsleep.log`（深睡）、`log/daemon.log`（省电守卫，只记切换）。

名单分级口径：`white=` 永久豁免 Doze；`push=` 进深睡时临时加白；`nice=` 只保活不豁免。
微信/QQ/钉钉/音乐/健康类走 `push=`/`nice=`，不要塞回 `white=`；正在播放的媒体进深睡时临时加白。

## 上游同步（Soc智能限频）

深睡部分源自上游 Soc智能限频（当前已同步 V2.5 深睡逻辑）。同步时只适配深睡相关改动，**适配不是移植**：

- 上游数据目录是 `soc_freqcap`，本模块保持 `deep_sleep`，不要改。
- 上游已无 WebUI（App 控制台 + `api.sh` 接口）；界面能力按本模块口径适配进现有 WebUI，不要移植 App 界面，不要引入上游限频/分应用档位逻辑。
- 上游删除守护启动/停止日志的改动不要同步，保留日志以便验证真关。
- 上游视频/社交/阅读分类一键加白不要适配，与本模块 `push=`/`nice=` 分级口径冲突。
- 同步后在 README「当前版本」和提交信息里写清同步了什么、没同步什么及原因。

## 修改约定

- Shell 脚本目标是 Android `/system/bin/sh`（mksh）：只用 POSIX 语法，`local` 可用；不要用 bash 数组、`[[ ]]`、`${var//}` 等 bashism。
- 热路径注意 fork 成本：`printf` 在 Android 上不是内建（约 16ms/次），省电守卫热路径用 `echo` + 全局变量；深睡守护已是事件驱动，不要加回高频轮询（未进深睡巡检 10 秒、深睡维护 300 秒）。
- WebUI 不加载 Google Fonts（系统字体）；图标 CDN 离线可降级；页面不可见时暂停轮询；名单未变化不重建 DOM。
- 改功能时同步改 README（功能表、真关说明、命令行、当前版本）和本文件（如约定变化）。
- 不要把 token、密码、订阅配置等秘密写进仓库或提交信息。

## 验证（改完必做）

```sh
for f in *.sh scripts/*.sh bin/*.sh webroot/api.sh; do sh -n "$f" || echo "FAIL $f"; done
# 提取 WebUI 内嵌 JS 做语法检查
python3 -c "import re,pathlib; s=pathlib.Path('webroot/index.html').read_text(); pathlib.Path('/tmp/ui.js').write_text('\n'.join(re.findall(r'<script>(.*?)</script>',s,re.S)))"
node --check /tmp/ui.js
bash src/test_deep_sleep.sh   # 深睡状态机台架（桩 dumpsys/settings）
```

真机验证（用户在 OnePlus Ace 5 上做，助手不代装）：熄屏 60 秒日志有「系统已接受一次深度休眠请求」、亮屏退出；深睡拨关后日志有「深度睡眠已关闭（守护已停，系统白名单已撤）」且不再收口；省电守卫名单应用运行时省电关闭、退出后恢复。

## 发布流程

1. 升版：`module.prop` 的 `version` 与 `versionCode` 同步递增（如 V1.6.4 / 16004），README「当前版本」更新为本版说明。
2. 提交到 `main`，提交信息写清本版变更；再打同名 tag（如 `v1.6.4`）并推送。
3. GitHub Actions 自动打包 `deep-sleep-v<版本>.zip`、创建 Release、回写 `update.json`；发布包包含 `bin/` 与 `scripts/builtin_labels.txt`，不含 `src/`、`.github/`、`update.json`、本文件。
4. **Release 说明只写当前版本的变更，简洁明了**：提交正文写 3-5 条短条目，每条一行、只说关键变化，不写原因和实现细节；workflow 取正文条目生成说明，不写累计功能清单。
5. 发布后核对：Actions 成功、Release 资产存在且含 `bin/`、`update.json` 版本已更新；仓库 About（描述/主页/topics）与功能一致，主页指向最新 Release。
6. 纯文档改动只推 `main`，不打 tag、不发 Release。
