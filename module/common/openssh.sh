#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  用于 KernelSU / APatch / Magisk 的 root SSH 服务
#  核心库：sshd_config 读写、密钥仓库、守护进程生命周期。
#  由 service.sh、action.sh 与 WebUI 后端 source 引入；纯 POSIX sh
#  （Android mksh），除随模块自带的二进制外不依赖任何东西。
#
#  配置模型：$VD_SSHD_CONFIG 就是 OpenSSH 的原生配置，唯一真源。
#  WebUI 直接读写它，你也可以随时手改，模块不会在启动时覆盖。
#  只有三项不属于 OpenSSH 的开关留在 $VD_CONFIG 里（见下方 vd_defaults）。
# ======================================================================

VD_NAME="openssh"
VD_PROC="sshd"                  # 生命周期代码查找守护进程用的 argv[0]

# --- 路径 ------------------------------------------------------------------
[ -n "$MODDIR" ] || MODDIR="/data/adb/modules/$VD_NAME"
# bin/ 放可执行文件，lib/ 放共享库。可执行文件自带 $ORIGIN/../lib 的
# rpath，能自己找到库；service 仍然导出 LD_LIBRARY_PATH 作为第二道保险。
VD_ABI="$(getprop ro.product.cpu.abi 2>/dev/null)"   # 仅用于展示，WebUI 会显示
VD_BIN_DIR="$MODDIR/bin"
VD_LIB_DIR="$MODDIR/lib"

VD_SSHD="$VD_BIN_DIR/sshd"
VD_KEYGEN="$VD_BIN_DIR/ssh-keygen"
VD_SFTP="$VD_BIN_DIR/sftp-server"

if [ -x "$VD_BIN_DIR/toybox" ]; then VD_TOYBOX="$VD_BIN_DIR/toybox"; else VD_TOYBOX="/system/bin/toybox"; fi

# 设备加密（DE）存储：运行状态，以及 BFU 模式下才放这里的密钥。
VD_DATA="/data/adb/$VD_NAME"
VD_CONFIG="$VD_DATA/config"              # 只剩三项模块开关
VD_SSHD_CONFIG="$VD_DATA/sshd_config"    # OpenSSH 原生配置，真源
VD_STATE="$VD_DATA/state"
VD_LOG="$VD_STATE/daemon.log"
VD_PIDFILE="$VD_STATE/sshd.pid"
VD_DE_SECRET="$VD_DATA/secret"

# 凭据加密（CE）存储：密钥的安全默认存放位置（仅在 AFU 模式下可用）。
VD_CE_SECRET="/data/misc_ce/0/$VD_NAME/secret"

# 守护进程按自身可执行文件位置推导出的运行时目录
# （见改过的源码里的 vd_selfdir）：privsep 用的 chroot、pid/邮件目录。
VD_EMPTY="$MODDIR/empty"
VD_RUN="$MODDIR/run"
VD_MAIL="$MODDIR/mail"

# --- 小工具 ----------------------------------------------------------------
vd_log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$VD_LOG" 2>/dev/null; }

vd_ce_ready() { [ "$(getprop sys.user.0.ce_available 2>/dev/null)" = "true" ]; }

# --- 模块开关（不在 sshd_config 里的那三项）--------------------------------
vd_defaults() {
    START_IN_BFU=1     # 1 = 开机即用 DE 存储的密钥；0 = 等解锁后用 CE 存储
    HOME_DIR=""        # 空 = /data/adb
    LOGIN_SHELL=""     # 空 = /system/bin/sh
}

vd_load_config() {
    vd_defaults
    [ -f "$VD_CONFIG" ] && . "$VD_CONFIG"
}

# BFU 模式 -> DE 存储（解锁前就能读，代价是有明文落在设备加密分区）。
# AFU 模式 -> CE 存储（用户认证解锁之后才可用）。
vd_secret_dir() {
    if [ "$START_IN_BFU" = "1" ]; then
        echo "$VD_DE_SECRET"
    else
        echo "$VD_CE_SECRET"
    fi
}

vd_authkeys_source() { echo "$(vd_secret_dir)/authorized_keys"; }

# --- sshd_config 读写 ------------------------------------------------------
# OpenSSH 的关键字大小写不敏感，且同一个关键字出现多次时第一个生效。
# 这里所有读写都按“大小写不敏感、整行匹配”处理，读第一个、写就删光重加。
vd_sshd_get() {
    _k="$1"; _def="${2-}"
    _line=""
    if [ -f "$VD_SSHD_CONFIG" ]; then
        _line="$(grep -i "^[[:space:]]*$_k[[:space:]]" "$VD_SSHD_CONFIG" 2>/dev/null | head -1)"
    fi
    if [ -z "$_line" ]; then
        printf '%s' "$_def"
        return 0
    fi
    printf '%s' "$_line" | sed 's/^[[:space:]]*[^[:space:]]*[[:space:]]*//; s/[[:space:]]*$//'
}

vd_sshd_get_all() {
    [ -f "$VD_SSHD_CONFIG" ] || return 0
    grep -i "^[[:space:]]*$1[[:space:]]" "$VD_SSHD_CONFIG" 2>/dev/null \
        | sed 's/^[[:space:]]*[^[:space:]]*[[:space:]]*//'
}

vd_sshd_del() {
    [ -f "$VD_SSHD_CONFIG" ] || return 0
    _tmp="$VD_SSHD_CONFIG.tmp.$$"
    grep -v -i "^[[:space:]]*$1[[:space:]]" "$VD_SSHD_CONFIG" > "$_tmp" 2>/dev/null
    mv -f "$_tmp" "$VD_SSHD_CONFIG" 2>/dev/null
    chmod 600 "$VD_SSHD_CONFIG" 2>/dev/null
}

# 值留空 = 只删除该关键字，不写回
vd_sshd_set() {
    _k="$1"; shift
    vd_sshd_del "$_k"
    [ -n "$1" ] && printf '%s %s\n' "$_k" "$*" >> "$VD_SSHD_CONFIG"
    return 0
}

# --- 首次生成 --------------------------------------------------------------
# 只在文件不存在时写一份默认配置；之后无论谁改都保留，启动时不再覆盖。
vd_sshd_init() {
    [ -f "$VD_SSHD_CONFIG" ] && return 0
    mkdir -p "$VD_DATA" 2>/dev/null
    {
        echo "# OpenSSH 的 sshd_config —— WebUI 与本文件是同一份东西，"
        echo "# 手改这里同样生效，模块不会在启动时覆盖你的设置。"
        echo "# 改完用 WebUI 的“重启”按钮，或执行 sh $MODDIR/action.sh 让它生效。"
        echo "#"
        echo "# 只有 HostKey / PidFile / AuthorizedKeysFile / Subsystem 四行由模块"
        echo "# 自动维护（它们必须指向当前密钥仓库），其余全部听你的。"
        echo
        echo "HostKey $(vd_hostkey_path)"
        echo "PidFile $VD_PIDFILE"
        echo "AuthorizedKeysFile $(vd_authkeys_source)"
        echo
        echo "PubkeyAuthentication yes"
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
        echo "PermitRootLogin yes"
        echo "PermitEmptyPasswords no"
        echo "LoginGraceTime 60"
        echo "MaxAuthTries 3"
        echo "MaxStartups 10:30:60"
        echo
        echo "# Android 的 /data 是 0771 system:system，StrictModes 逐级校验必然失败"
        echo "StrictModes no"
        echo "UseDNS no"
        echo "PrintMotd no"
        echo "PermitUserEnvironment no"
        echo
        echo "X11Forwarding no"
        echo "AllowAgentForwarding no"
        echo "PermitTunnel no"
        echo "AllowTcpForwarding yes"
        echo "GatewayPorts no"
        echo
        [ -x "$VD_SFTP" ] && echo "Subsystem sftp $VD_SFTP"
        echo
        echo "Port 22"
        # 默认监听所有网卡。密码认证默认关闭，只有公钥能登录，所以这个默认值
        # 不会把密码暴露出去；一旦用户在 WebUI 里打开密码登录，前端会联动把
        # 监听切回仅本机（见 webroot/index.html 里的 PASSWORD_AUTH 处理）。
        echo "ListenAddress 0.0.0.0"
    } > "$VD_SSHD_CONFIG" 2>/dev/null || return 1
    chmod 600 "$VD_SSHD_CONFIG" 2>/dev/null
    return 0
}

# 四行由模块维护，每次启动对齐到当前密钥仓库。
vd_sshd_sync_paths() {
    vd_sshd_set HostKey "$(vd_hostkey_path)"
    vd_sshd_set PidFile "$VD_PIDFILE"
    vd_sshd_set AuthorizedKeysFile "$(vd_authkeys_source)"
    [ -x "$VD_SFTP" ] && vd_sshd_set Subsystem "sftp $VD_SFTP"
    return 0
}

# --- 从配置里读出来的派生信息 ----------------------------------------------
vd_port() {
    _p="$(vd_sshd_get Port "")"
    case "$_p" in
        ''|*[!0-9]*) echo 22 ;;
        *)           echo "$_p" ;;
    esac
}

vd_listen_lines() { vd_sshd_get_all ListenAddress; }

vd_listen_summary() {
    _a="$(vd_listen_lines | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    [ -n "$_a" ] || _a="全部网卡"
    printf '%s，端口 %s' "$_a" "$(vd_port)"
}

vd_hostkey_type() {
    case "$(vd_sshd_get HostKey "")" in
        *rsa*)   echo rsa ;;
        *ecdsa*) echo ecdsa ;;
        *)       echo ed25519 ;;
    esac
}

# --- 主机密钥 --------------------------------------------------------------
vd_hostkey_path() { echo "$(vd_secret_dir)/hostkey_$(vd_hostkey_type)"; }

vd_ensure_hostkey() {
    _d="$(vd_secret_dir)"; _k="$(vd_hostkey_path)"; _t="$(vd_hostkey_type)"
    mkdir -p "$_d" 2>/dev/null; chmod 700 "$_d" 2>/dev/null
    if [ ! -s "$_k" ]; then
        vd_log "正在生成 $_t 主机密钥：$_k"
        rm -f "$_k" "$_k.pub" 2>/dev/null
        "$VD_KEYGEN" -q -t "$_t" -N '' -f "$_k" >/dev/null 2>&1
        chmod 600 "$_k" 2>/dev/null
    fi
    [ -s "$_k" ]
}

# --- sshd_config 语法自检 --------------------------------------------------
# 手改出错时能在启动前给出确切行号，而不是让 sshd 悄悄退出。
vd_config_test() {
    vd_export_env
    _out="$("$VD_SSHD" -t -f "$VD_SSHD_CONFIG" 2>&1)"
    if [ -n "$_out" ]; then
        vd_log "sshd_config 自检：$_out"
        echo "$_out"
        return 1
    fi
    return 0
}

# 守护进程继承的环境变量。sshd-auth 与 sshd-session 都是 exec 出来的子进程，
# 所以这里导出的变量能穿过 privsep 拆分；同时这些模块路径也编译进了二进制
# 作为默认值，万一环境丢失也不至于让密钥仓库悄悄失效。
vd_export_env() {
    export LD_LIBRARY_PATH="$VD_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export PATH="$VD_BIN_DIR:/system/bin:/system/xbin${PATH:+:$PATH}"
    export VD_PASSWD_FILE="$(vd_secret_dir)/passwd"
    export HOME="${HOME_DIR:-$VD_DATA}"
}

# --- 守护进程生命周期（保证只有一个实例）-----------------------------------
vd_pid() {
    if [ -s "$VD_PIDFILE" ]; then
        _p="$(cat "$VD_PIDFILE" 2>/dev/null)"
        case "$_p" in
            ''|*[!0-9]*) : ;;
            *) [ -d "/proc/$_p" ] && { echo "$_p"; return; } ;;
        esac
    fi
    pgrep -x "$VD_PROC" 2>/dev/null | head -1
}

vd_is_running() { [ -n "$(vd_pid)" ]; }

vd_stop() {
    _p="$(vd_pid)"
    [ -n "$_p" ] || return 0
    vd_log "正在停止守护进程，pid $_p"
    kill "$_p" 2>/dev/null
    _i=0
    while [ "$_i" -lt 15 ] && vd_is_running; do
        _i=$((_i + 1)); "$VD_TOYBOX" sleep 0.2 2>/dev/null
    done
    vd_is_running && kill -9 "$(vd_pid)" 2>/dev/null
    rm -f "$VD_PIDFILE" 2>/dev/null
    ! vd_is_running
}

# --- freezer 逃逸 ----------------------------------------------------------
# Android 的 CachedAppOptimizer 会把缓存应用的整个 cgroup 一起冻结。管理器的
# Action 按钮和 WebUI 都跑在管理器 App 里，从任一处启动的守护进程都会继承
# /sys/fs/cgroup/apps/uid_<uid>/pid_<pid>；管理器被缓存后守护进程跟着冻住，
# 套接字仍被它持有（backlog 在内核里）：TCP 连接继续完成，但没有人 accept()，
# 客户端永远卡在 "Connection established ... Local version string"，两端都不报错，
# /proc/<pid>/wchan 读到的是 do_freezer_trap 而不是 do_select。
# setsid() 只脱离会话，不脱离 cgroup。所以 fork 之前先把执行 spawn 的 shell 自身
# 移进根 cgroup（freezer 从不碰它），守护进程继承这次搬家。开机时由 service.sh
# 启动，本来就在 /，以及在没有 freezer 的平台上，这里都是 no-op。
# pid 必须用内建读，命令替换会 fork 出子 shell，拿到的是那个（已经死掉的）子 shell。
vd_own_pid() { read -r VD_OWN_PID _ < /proc/self/stat 2>/dev/null; }

vd_escape_freezer() {
    [ -w /sys/fs/cgroup/cgroup.procs ] || return 0
    case "$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)" in
        /apps/*) ;;
        *) return 0 ;;
    esac
    vd_own_pid || return 1
    [ -n "$VD_OWN_PID" ] || return 1
    echo "$VD_OWN_PID" > /sys/fs/cgroup/cgroup.procs 2>/dev/null || return 1
    vd_log "已把 pid $VD_OWN_PID 从应用 cgroup 移到 /（freezer 逃逸）"
}

vd_spawn() {
    mkdir -p "$VD_STATE" 2>/dev/null
    vd_escape_freezer
    vd_export_env
    # setsid：给守护进程独立会话，管理器的 Action 才不会卡在进程树上
    # （它只脱离会话与进程组，cgroup 由上面的 vd_escape_freezer 负责）。
    "$VD_TOYBOX" setsid "$VD_SSHD" -D -e -f "$VD_SSHD_CONFIG" </dev/null >>"$VD_LOG" 2>&1 &
    vd_log "已启动 sshd（$(vd_listen_summary)，模式 $([ "$START_IN_BFU" = 1 ] && echo BFU || echo AFU)）"
}

vd_start() {
    vd_load_config
    vd_stop
    # 运行时目录：empty/ 必须存在、属 root 且为空（privsep 的 chroot 点）
    mkdir -p "$VD_STATE" "$VD_RUN" "$VD_MAIL" "$VD_EMPTY" 2>/dev/null
    chown 0:0 "$VD_EMPTY" 2>/dev/null
    chmod 755 "$VD_EMPTY" 2>/dev/null
    vd_sshd_init || { vd_log "致命错误：无法写入 sshd_config"; return 1; }
    vd_ensure_hostkey || { vd_log "致命错误：没有主机密钥，不启动"; return 1; }
    vd_sshd_sync_paths
    vd_config_test || { vd_log "致命错误：sshd_config 有语法错误，不启动"; return 1; }
    vd_spawn
}

vd_restart() { vd_start; }
