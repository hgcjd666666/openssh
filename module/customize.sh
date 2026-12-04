#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  用于 KernelSU / APatch / Magisk 的 root SSH 服务
#  安装期处理（由 KSU/APatch/Magisk 的模块安装器 source 执行）。
# ======================================================================
SKIPUNZIP=0

VER=$(grep_prop version "$MODPATH/module.prop")
ui_print " "
ui_print "  OpenSSH $VER"
ui_print " "
ui_print "  ********************* 警告 *********************"
ui_print "   任何认证通过的连接都会得到一个 ROOT shell。"
ui_print "   优先使用密钥；不要把端口暴露到公网。"
ui_print "   端口、密钥、密码都在 WebUI 里管理。"
ui_print "  **********************************************"
ui_print " "

# 只提供 arm64 二进制；32 位设备直接拒绝安装，
# 而不是留下一个装好却起不来的模块。
ABI="$(getprop ro.product.cpu.abi 2>/dev/null)"
case "$ABI" in
    arm64*) : ;;
    *)
        ui_print "！本模块只提供 arm64 二进制，当前设备 ABI=$ABI，已中止。"
        abort "不支持的 ABI"
        ;;
esac

# 给随包的可执行文件和脚本补上执行位。
set_perm_recursive "$MODPATH/bin" 0 0 0755 0755
set_perm_recursive "$MODPATH/lib" 0 0 0755 0755
set_perm "$MODPATH/service.sh"                    0 0 0755
set_perm "$MODPATH/action.sh"                     0 0 0755
set_perm "$MODPATH/common/openssh.sh"           0 0 0755
set_perm "$MODPATH/common/openssh-webui.sh"     0 0 0755

# 持久数据目录（放在模块目录之外，升级/卸载都还在）。
VD_DATA="/data/adb/openssh"
mkdir -p "$VD_DATA/state" 2>/dev/null
if [ ! -f "$VD_DATA/config" ]; then
    cp "$MODPATH/common/config.default" "$VD_DATA/config"
    ui_print "- 默认配置已写入 $VD_DATA/config"
else
    ui_print "- 保留已有配置 ($VD_DATA/config)"
fi
chmod 700 "$VD_DATA" 2>/dev/null

ui_print "- 完成。打开 WebUI 设置端口/密钥，然后重启（或点操作按钮立即启动）。"
