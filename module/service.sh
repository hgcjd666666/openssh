#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  用于 KernelSU / APatch / Magisk 的 root SSH 服务
#  开机入口（模块系统在 late_start 阶段执行）。
# ======================================================================

MODDIR=${0%/*}
. "$MODDIR/common/openssh.sh"

# 首次开机：把随包的默认配置落成可编辑的持久配置。
if [ ! -f "$VD_CONFIG" ]; then
    mkdir -p "$VD_DATA" 2>/dev/null
    cp "$MODDIR/common/config.default" "$VD_CONFIG" 2>/dev/null
fi

vd_load_config

if [ "$START_IN_BFU" = "1" ]; then
    # 密钥放在设备加密存储上，此时已经可读。
    vd_start
else
    # 仅 AFU：在后台等用户的凭据加密存储解锁，再启动；
    # 放后台是为了绝不卡住开机流程。
    (
        i=0
        while [ "$i" -lt 900 ] && ! vd_ce_ready; do
            "$VD_TOYBOX" sleep 1 2>/dev/null || sleep 1
            i=$((i + 1))
        done
        vd_ce_ready && vd_start
    ) &
fi
