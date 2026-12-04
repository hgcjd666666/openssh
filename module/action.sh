#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  用于 KernelSU / APatch / Magisk 的 root SSH 服务
#  管理器里的 "操作" 按钮：重启（或启动）这一个守护进程。
# ======================================================================
# 绝不读 stdin（KSU 管理器会一直开着它，脚本会挂住），并且让守护进程
# 自成一个会话，免得管理器的操作流程被进程树拖住。

exec 0</dev/null
MODDIR=${0%/*}
. "$MODDIR/common/openssh.sh"

echo "OpenSSH：正在重启守护进程……"
vd_restart

vd_load_config
if vd_is_running; then
    echo "已启动"
    echo "  PID    : $(vd_pid)"
    echo "  端口   : $(vd_port)"
    echo "  监听   : $(vd_listen_summary)"
    echo "  模式   : $([ "$START_IN_BFU" = "1" ] && echo 'BFU（密钥在设备加密存储上）' || echo 'AFU（密钥在凭据加密存储上）')"
else
    echo "启动失败：守护进程没有在运行。"
    echo "  看日志：$VD_LOG"
fi
