#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  热安装钩子
#
#  KernelSU 热安装（MODULE_HOT_RUN_SCRIPT）时由 ksud 调用。此时模块目录
#  已经被换成新版本，旧目录挪到一边、下次开机才删；但正在跑的 sshd 进程
#  还持有旧二进制的 inode，不重启就一直跑老的。这里负责把守护进程换成新的，
#  用户就不用为了升级再重启一次手机。
#
#  只在原本就在运行时重启；原本停着就什么都不做，免得把用户手动停掉的
#  服务又拉起来。
# ======================================================================

# 脚本就在模块根目录，$0 的目录即模块目录。用继承来的 MODDIR 不安全：
# 安装期的 MODDIR 可能指向暂存目录。取不到再回退到标准路径。
MODDIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
[ -n "$MODDIR" ] && [ -f "$MODDIR/common/openssh.sh" ] || MODDIR="/data/adb/modules/openssh"

. "$MODDIR/common/openssh.sh"

vd_load_config

if vd_is_running; then
    _old="$(vd_pid)"
    vd_log "热安装：重启守护进程（旧 pid $_old）以加载新二进制"
    if vd_start; then
        # 守护进程是 setsid 后台拉起的，给它一点时间真正起来再报告结果。
        "$VD_TOYBOX" sleep 0.5 2>/dev/null
        _new="$(vd_pid)"
        if [ -n "$_new" ]; then
            echo "- 已切换到新版本，pid $_new"
        else
            echo "！新版本启动后没有存活，看 $VD_LOG"
        fi
    else
        echo "！新版本启动失败，看 $VD_LOG"
    fi
else
    vd_log "热安装：守护进程未在运行，跳过重启"
    echo "- 守护进程未在运行，没有自动启动"
fi

exit 0
