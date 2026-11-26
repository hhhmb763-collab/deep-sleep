#!/system/bin/sh
# 深度睡眠模块在 post-fs-data 阶段不做任何事：
# 所有系统改动都发生在开机完成后的守护进程里，并由账本保证可逆。
exit 0
