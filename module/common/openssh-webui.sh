#!/system/bin/sh
# ======================================================================
#  OpenSSH  ::  WebUI 后端
#  index.html 通过 ksu.exec() 调用的各个动词。凡是可能携带任意字节的
#  东西（配置值、密钥行、口令哈希）在穿过 exec 边界时一律 base64 编码。
#
#  这一层把 WebUI 的逻辑字段直接映射到 $VD_SSHD_CONFIG 里的 OpenSSH 指令
#  并落地——没有“中间配置 → 生成 sshd_config”这一层了。三个不属于 OpenSSH
#  的开关（START_IN_BFU / HOME_DIR / LOGIN_SHELL）写回 $VD_CONFIG。
#
#   status                 -> k=v 行（running/pid/port/mode/ce_ready/abi/...）
#   get-config             -> KEY<TAB>base64(值) 行
#   set-config   < b64     -> 把白名单内的 KEY=VALUE 直接写进 sshd_config
#   start | stop | restart -> 执行动作，然后打印 status
#   test-config            -> 语法自检，成功输出空，失败输出 sshd 的原始报错
#   list-keys              -> 序号<TAB>base64(authorized_keys 行)
#   add-key      < b64     -> 追加一个公钥
#   del-key <序号>         -> 删除该序号（从 1 开始）对应的密钥
#   list-pw                -> base64(用户名) 行
#   set-pw  <用户> < b64   -> 覆盖写入 "<用户>:<pbkdf2 描述>"（描述由 WebUI 生成）
#   del-pw  <用户>         -> 删除该账号那一行
# ======================================================================

MODDIR=${0%/*/*}
. "$MODDIR/common/openssh.sh"
vd_load_config

b64()   { printf '%s' "$1" | base64 2>/dev/null | tr -d '\n'; }
unb64() { base64 -d 2>/dev/null; }
die()   { echo "err: $1"; exit 1; }

_secret_ready() {
    _d="$(vd_secret_dir)"
    mkdir -p "$_d" 2>/dev/null || return 1
    chmod 700 "$_d" 2>/dev/null
    echo "$_d"
}

VD_KEYS="START_IN_BFU PORT LISTEN_LOOPBACK LISTEN_ALL LISTEN_IPV4 \
LISTEN_IPV6 LISTEN_ADDRESSES HIDE_IDENT IDENT_STRING PASSWORD_AUTH PUBKEY_AUTH \
MAX_AUTH_TRIES LOGIN_SHELL HOME_DIR EXTRA_ENV IDLE_TIMEOUT KEEPALIVE \
ALLOW_LOCAL_FORWARD ALLOW_REMOTE_FORWARD GATEWAY_PORTS HOSTKEY_TYPE"

_is_key() { for _k in $VD_KEYS; do [ "$1" = "$_k" ] && return 0; done; return 1; }

_sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

_yesno() { [ "$1" = "1" ] && echo yes || echo no; }

# 把 yes/no/1/0/on/off 归一成 1/0
_flag() {
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        yes|1|on|true) echo 1 ;;
        *)             echo 0 ;;
    esac
}

# 单个 ListenAddress 值拆成 "地址<TAB>地址族"（4 或 6），顺便吃掉可选的端口
_split_listen() {
    _v="$1"
    case "$_v" in
        \[*\])      echo "${_v#\[}" | sed 's/\].*/	6/' ;;
        \[*\]:*)    _a="${_v#\[}"; echo "${_a%%\]*}	6" ;;
        *:*:*)      echo "$_v	6" ;;
        *:*)        echo "${_v%%:*}	4" ;;
        *)          echo "$_v	4" ;;
    esac
}

# 从 sshd_config 反推 WebUI 的监听状态，输出一行：LOOPBACK ALL IPV4 IPV6 ADDRESSES
_listen_read() {
    _lp=0; _all=0; _v4=0; _v6=0; _addrs=""
    while IFS= read -r _l; do
        [ -n "$_l" ] || continue
        _s="$(_split_listen "$_l")"
        _a="$(printf '%s' "$_s" | cut -f1)"
        _f="$(printf '%s' "$_s" | cut -f2)"
        if [ "$_f" = "6" ]; then _v6=1; else _v4=1; fi
        case "$_a" in
            0.0.0.0|::)      _all=1 ;;
            127.0.0.1|::1)   _lp=1 ;;
            *)               _addrs="${_addrs:+$_addrs,}$_a" ;;
        esac
    done <<EOF
$(vd_listen_lines)
EOF
    printf '%s %s %s %s %s\n' "$_lp" "$_all" "$_v4" "$_v6" "$_addrs"
}

# 按 WebUI 的勾选 + 额外地址重写 ListenAddress 行
_listen_write() {
    _lp="$1"; _all="$2"; _v4="$3"; _v6="$4"; _addrs="$5"
    vd_sshd_del ListenAddress
    _n=0
    if [ "$_all" = "1" ]; then
        [ "$_v4" = "1" ] && { printf 'ListenAddress 0.0.0.0\n' >> "$VD_SSHD_CONFIG"; _n=1; }
        [ "$_v6" = "1" ] && { printf 'ListenAddress ::\n'      >> "$VD_SSHD_CONFIG"; _n=1; }
    elif [ "$_lp" = "1" ]; then
        [ "$_v4" = "1" ] && { printf 'ListenAddress 127.0.0.1\n' >> "$VD_SSHD_CONFIG"; _n=1; }
        [ "$_v6" = "1" ] && { printf 'ListenAddress ::1\n'       >> "$VD_SSHD_CONFIG"; _n=1; }
    fi
    for _b in $(echo "$_addrs" | tr ',' ' '); do
        [ -n "$_b" ] || continue
        printf 'ListenAddress %s\n' "$_b" >> "$VD_SSHD_CONFIG"
        _n=1
    done
    # 一条都没绑定时退回只监听回环，别把设备暴露出去
    [ "$_n" = "1" ] || printf 'ListenAddress 127.0.0.1\n' >> "$VD_SSHD_CONFIG"
    chmod 600 "$VD_SSHD_CONFIG" 2>/dev/null
}

_write_cfg() {
    _tmp="$VD_CONFIG.tmp.$$"
    {
        echo "# OpenSSH 模块开关。"
        echo "# 其余所有设置都在 sshd_config 里（WebUI 与那份文件是同一份东西）。"
        printf 'START_IN_BFU=%s\n' "$START_IN_BFU"
        printf 'HOME_DIR=%s\n' "$(_sq "$HOME_DIR")"
        printf 'LOGIN_SHELL=%s\n' "$(_sq "$LOGIN_SHELL")"
    } > "$_tmp" 2>/dev/null || return 1
    mv -f "$_tmp" "$VD_CONFIG" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    chmod 600 "$VD_CONFIG" 2>/dev/null
    return 0
}

case "$1" in
# ---------------------------------------------------------------- 状态 ----
  status)
    _run=0; _pid="$(vd_pid)"; [ -n "$_pid" ] && _run=1
    _mode=AFU; [ "$START_IN_BFU" = "1" ] && _mode=BFU
    _ce=0; vd_ce_ready && _ce=1
    echo "running=$_run"
    echo "pid=${_pid:-}"
    echo "port=$(vd_port)"
    echo "mode=$_mode"
    echo "ce_ready=$_ce"
    echo "abi=$VD_ABI"
    echo "secret_dir=$(vd_secret_dir)"
    echo "config_file=$VD_SSHD_CONFIG"
    echo "password_auth=$(_flag "$(vd_sshd_get PasswordAuthentication no)")"
    echo "pubkey_auth=$(_flag "$(vd_sshd_get PubkeyAuthentication yes)")"
    echo "version=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)"
    _hk="$(vd_hostkey_path)"
    if [ -s "$_hk" ]; then
        echo "hostkey_fp=$("$VD_KEYGEN" -l -f "$_hk" 2>/dev/null | sed 's/^[^ ]* *//')"
    else
        echo "hostkey_fp="
    fi
    ;;
# ------------------------------------------------------------- 读取配置 ----
  get-config)
    vd_sshd_init
    _listen="$(_listen_read)"
    LISTEN_LOOPBACK="$(echo "$_listen" | cut -d' ' -f1)"
    LISTEN_ALL="$(echo "$_listen"      | cut -d' ' -f2)"
    LISTEN_IPV4="$(echo "$_listen"     | cut -d' ' -f3)"
    LISTEN_IPV6="$(echo "$_listen"     | cut -d' ' -f4)"
    LISTEN_ADDRESSES="$(echo "$_listen" | cut -d' ' -f5)"
    : "${LISTEN_LOOPBACK:=0}"; : "${LISTEN_ALL:=1}"
    : "${LISTEN_IPV4:=1}";     : "${LISTEN_IPV6:=0}"

    PORT="$(vd_port)"

    _va="$(vd_sshd_get VersionAddendum "")"
    if [ -n "$_va" ]; then
        HIDE_IDENT=1
        if [ "$_va" = "none" ]; then IDENT_STRING=""; else IDENT_STRING="$_va"; fi
    else
        HIDE_IDENT=0; IDENT_STRING=""
    fi

    PASSWORD_AUTH="$(_flag "$(vd_sshd_get PasswordAuthentication no)")"
    PUBKEY_AUTH="$(_flag "$(vd_sshd_get PubkeyAuthentication yes)")"
    MAX_AUTH_TRIES="$(vd_sshd_get MaxAuthTries 3)"

    EXTRA_ENV=""; _sep=""
    for _e in $(vd_sshd_get_all SetEnv); do
        EXTRA_ENV="${EXTRA_ENV}${_sep}${_e}"; _sep=";"
    done

    _cai="$(vd_sshd_get ClientAliveInterval 0)"
    _cac="$(vd_sshd_get ClientAliveCountMax 3)"
    case "$_cai" in ''|*[!0-9]*) _cai=0 ;; esac
    IDLE_TIMEOUT=0; KEEPALIVE=0
    if [ "$_cai" -gt 0 ] 2>/dev/null; then
        if [ "$_cac" = "1" ]; then IDLE_TIMEOUT="$_cai"; else KEEPALIVE="$_cai"; fi
    fi

    case "$(vd_sshd_get AllowTcpForwarding yes | tr 'A-Z' 'a-z')" in
        yes)    ALLOW_LOCAL_FORWARD=1; ALLOW_REMOTE_FORWARD=1 ;;
        local)  ALLOW_LOCAL_FORWARD=1; ALLOW_REMOTE_FORWARD=0 ;;
        remote) ALLOW_LOCAL_FORWARD=0; ALLOW_REMOTE_FORWARD=1 ;;
        *)      ALLOW_LOCAL_FORWARD=0; ALLOW_REMOTE_FORWARD=0 ;;
    esac
    GATEWAY_PORTS="$(_flag "$(vd_sshd_get GatewayPorts no)")"
    HOSTKEY_TYPE="$(vd_hostkey_type)"

    for _k in $VD_KEYS; do
        eval "_v=\$$_k"
        printf '%s\t%s\n' "$_k" "$(b64 "$_v")"
    done
    ;;
# ------------------------------------------------------------- 写入配置 ----
  set-config)
    vd_sshd_init
    vd_load_config
    mkdir -p "$VD_DATA" 2>/dev/null
    # stdin 只能读一次，先整体落盘
    _in="$VD_DATA/.setin.$$"
    unb64 > "$_in" 2>/dev/null
    [ -s "$_in" ] || { rm -f "$_in"; die "没有收到配置"; }

    # 用当前状态打底，输入里没出现的字段保持原样
    _BFU="$START_IN_BFU"; _HOME="$HOME_DIR"; _SHELL="$LOGIN_SHELL"
    _port="$(vd_port)"
    _listen="$(_listen_read)"
    _LP="$(echo "$_listen" | cut -d' ' -f1)"
    _ALL="$(echo "$_listen" | cut -d' ' -f2)"
    _V4="$(echo "$_listen"  | cut -d' ' -f3)"
    _V6="$(echo "$_listen"  | cut -d' ' -f4)"
    _ADDRS="$(echo "$_listen" | cut -d' ' -f5)"
    _L=0; _R=0
    case "$(vd_sshd_get AllowTcpForwarding yes | tr 'A-Z' 'a-z')" in
        yes) _L=1; _R=1 ;; local) _L=1 ;; remote) _R=1 ;;
    esac
    _idle=0; _keep=0
    _cai="$(vd_sshd_get ClientAliveInterval 0)"
    _cac="$(vd_sshd_get ClientAliveCountMax 3)"
    case "$_cai" in ''|*[!0-9]*) _cai=0 ;; esac
    if [ "$_cai" -gt 0 ] 2>/dev/null; then
        if [ "$_cac" = "1" ]; then _idle="$_cai"; else _keep="$_cai"; fi
    fi
    _hide="$(vd_sshd_get VersionAddendum "")"
    _ident=""
    [ "$_hide" = "none" ] && _hide=1 || {
        if [ -n "$_hide" ]; then _ident="$_hide"; _hide=1; else _hide=0; fi
    }
    _envs=""
    _hktype="$(vd_hostkey_type)"

    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in *=*) : ;; *) continue ;; esac
        _k=${_line%%=*}; _v=${_line#*=}
        _is_key "$_k" || continue
        _v=$(printf '%s' "$_v" | tr -d '\r')
        case "$_k" in
            START_IN_BFU)     _BFU="$(_flag "$_v")" ;;
            HOME_DIR)         _HOME="$_v" ;;
            LOGIN_SHELL)      _SHELL="$_v" ;;
            PORT)             case "$_v" in ''|*[!0-9]*) ;; *) _port="$_v" ;; esac ;;
            LISTEN_LOOPBACK)  _LP="$(_flag "$_v")" ;;
            LISTEN_ALL)       _ALL="$(_flag "$_v")" ;;
            LISTEN_IPV4)      _V4="$(_flag "$_v")" ;;
            LISTEN_IPV6)      _V6="$(_flag "$_v")" ;;
            LISTEN_ADDRESSES) _ADDRS="$_v" ;;
            PASSWORD_AUTH)    vd_sshd_set PasswordAuthentication "$(_yesno "$(_flag "$_v")")" ;;
            PUBKEY_AUTH)      vd_sshd_set PubkeyAuthentication   "$(_yesno "$(_flag "$_v")")" ;;
            MAX_AUTH_TRIES)   case "$_v" in ''|*[!0-9]*) ;; *) vd_sshd_set MaxAuthTries "$_v" ;; esac ;;
            GATEWAY_PORTS)    vd_sshd_set GatewayPorts "$(_yesno "$(_flag "$_v")")" ;;
            ALLOW_LOCAL_FORWARD)  _L="$(_flag "$_v")" ;;
            ALLOW_REMOTE_FORWARD) _R="$(_flag "$_v")" ;;
            IDLE_TIMEOUT)     case "$_v" in ''|*[!0-9]*) ;; *) _idle="$_v" ;; esac ;;
            KEEPALIVE)        case "$_v" in ''|*[!0-9]*) ;; *) _keep="$_v" ;; esac ;;
            HIDE_IDENT)       _hide="$(_flag "$_v")" ;;
            IDENT_STRING)     _ident="$_v" ;;
            EXTRA_ENV)        _envs="$_v" ;;
            HOSTKEY_TYPE)     case "$_v" in ed25519|rsa|ecdsa) _hktype="$_v" ;; esac ;;
        esac
    done < "$_in"
    rm -f "$_in"

    # 端口 + 监听
    vd_sshd_set Port "$_port"
    _listen_write "$_LP" "$_ALL" "$_V4" "$_V6" "$_ADDRS"

    # 端口转发：两个开关合成 AllowTcpForwarding 的四种取值
    if [ "$_L" = "1" ] && [ "$_R" = "1" ]; then
        vd_sshd_set AllowTcpForwarding "yes"
    elif [ "$_L" = "1" ]; then
        vd_sshd_set AllowTcpForwarding "local"
    elif [ "$_R" = "1" ]; then
        vd_sshd_set AllowTcpForwarding "remote"
    else
        vd_sshd_set AllowTcpForwarding "no"
    fi

    # 会话计时：空闲超时优先于保活
    if [ "$_idle" -gt 0 ] 2>/dev/null; then
        vd_sshd_set ClientAliveInterval "$_idle"
        vd_sshd_set ClientAliveCountMax 1
    elif [ "$_keep" -gt 0 ] 2>/dev/null; then
        vd_sshd_set ClientAliveInterval "$_keep"
        vd_sshd_set ClientAliveCountMax 3
    else
        vd_sshd_del ClientAliveInterval
        vd_sshd_del ClientAliveCountMax
    fi

    # 额外环境变量：多条 SetEnv
    vd_sshd_del SetEnv
    if [ -n "$_envs" ]; then
        _IFS="$IFS"; IFS=';'
        for _kv in $_envs; do
            [ -n "$_kv" ] && printf 'SetEnv %s\n' "$_kv" >> "$VD_SSHD_CONFIG"
        done
        IFS="$_IFS"
    fi

    # 版本附加串（OpenSSH 隐藏不了版本号本身，只能改附加部分）
    if [ "$_hide" = "1" ]; then
        vd_sshd_set VersionAddendum "${_ident:-none}"
    else
        vd_sshd_del VersionAddendum
    fi

    # 主机密钥类型变了就换路径，密钥本身在下次启动时生成
    if [ "$_hktype" != "$(vd_hostkey_type)" ]; then
        vd_sshd_set HostKey "$(vd_secret_dir)/hostkey_$_hktype"
    fi

    START_IN_BFU="$_BFU"; HOME_DIR="$_HOME"; LOGIN_SHELL="$_SHELL"
    _write_cfg || die "写入模块开关失败"
    chmod 600 "$VD_SSHD_CONFIG" 2>/dev/null
    echo "ok"
    ;;
# ----------------------------------------------------- 守护进程生命周期 ----
  start)   vd_start   >/dev/null 2>&1; exec "$0" status ;;
  stop)    vd_stop    >/dev/null 2>&1; exec "$0" status ;;
  restart) vd_restart >/dev/null 2>&1; exec "$0" status ;;
  test-config)
    vd_config_test
    ;;
# -------------------------------------------------------- authorized keys ----
  list-keys)
    _f="$(vd_authkeys_source)"
    [ -f "$_f" ] || exit 0
    _i=0
    while IFS= read -r _line || [ -n "$_line" ]; do
        _i=$((_i+1))
        [ -n "$_line" ] || continue
        case "$_line" in \#*) continue ;; esac
        printf '%s\t%s\n' "$_i" "$(b64 "$_line")"
    done < "$_f"
    ;;
  add-key)
    _d="$(_secret_ready)" || die "密钥目录不可用"
    _f="$_d/authorized_keys"
    _key="$(unb64)"
    _key="$(printf '%s' "$_key" | sed -n '1{p;q}')"
    case "$_key" in
        ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*\ *|sk-ssh-*\ *|sk-ecdsa-*\ *) : ;;
        *) die "这不是一个公钥" ;;
    esac
    if [ -f "$_f" ] && grep -qF "$_key" "$_f" 2>/dev/null; then echo "ok"; exit 0; fi
    [ -s "$_f" ] && [ -n "$(tail -c1 "$_f" 2>/dev/null)" ] && printf '\n' >> "$_f"
    printf '%s\n' "$_key" >> "$_f" || die "追加失败"
    chmod 600 "$_f" 2>/dev/null
    echo "ok"
    ;;
  del-key)
    _f="$(vd_authkeys_source)"
    _idx="$2"
    case "$_idx" in ''|*[!0-9]*) die "序号不合法" ;; esac
    [ -f "$_f" ] || die "还没有任何密钥"
    _tmp="$_f.tmp.$$"; _i=0
    while IFS= read -r _line || [ -n "$_line" ]; do
        _i=$((_i+1)); [ "$_i" = "$_idx" ] && continue
        printf '%s\n' "$_line"
    done < "$_f" > "$_tmp"
    mv "$_tmp" "$_f" 2>/dev/null || { rm -f "$_tmp"; die "写入失败"; }
    chmod 600 "$_f" 2>/dev/null
    echo "ok"
    ;;
# -------------------------------------------------------------- 密码 ----
  list-pw)
    _f="$(vd_secret_dir)/passwd"
    [ -f "$_f" ] || exit 0
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in ''|\#*) continue ;; esac
        printf '%s\n' "$(b64 "${_line%%:*}")"
    done < "$_f"
    ;;
  set-pw)
    _user="$2"
    case "$_user" in ''|*[!a-zA-Z0-9_]*) die "用户名不合法" ;; esac
    _spec="$(unb64)"
    case "$_spec" in pbkdf2-sha256\$*\$*\$*) : ;; *) die "哈希格式不合法" ;; esac
    _rest="${_spec#pbkdf2-sha256\$}"
    _iter="${_rest%%\$*}"; _rest="${_rest#*\$}"; _salt="${_rest%%\$*}"; _hash="${_rest#*\$}"
    case "$_iter" in ''|*[!0-9]*) die "哈希格式不合法" ;; esac
    case "$_salt" in ''|*[!0-9a-fA-F]*) die "哈希格式不合法" ;; esac
    case "$_hash" in ''|*[!0-9a-fA-F]*) die "哈希格式不合法" ;; esac
    _d="$(_secret_ready)" || die "密钥目录不可用"
    _f="$_d/passwd"; _tmp="$_f.tmp.$$"
    if [ -f "$_f" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            case "$_line" in "$_user":*) continue ;; esac
            printf '%s\n' "$_line"
        done < "$_f" > "$_tmp"
    else
        : > "$_tmp"
    fi
    printf '%s:%s\n' "$_user" "$_spec" >> "$_tmp"
    mv "$_tmp" "$_f" 2>/dev/null || { rm -f "$_tmp"; die "写入失败"; }
    chmod 600 "$_f" 2>/dev/null
    echo "ok"
    ;;
  del-pw)
    _user="$2"
    case "$_user" in ''|*[!a-zA-Z0-9_]*) die "用户名不合法" ;; esac
    _f="$(vd_secret_dir)/passwd"; [ -f "$_f" ] || { echo "ok"; exit 0; }
    _tmp="$_f.tmp.$$"
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in "$_user":*) continue ;; esac
        printf '%s\n' "$_line"
    done < "$_f" > "$_tmp"
    mv "$_tmp" "$_f" 2>/dev/null || { rm -f "$_tmp"; die "写入失败"; }
    chmod 600 "$_f" 2>/dev/null
    echo "ok"
    ;;
  *)
    die "未知动词：${1:-}"
    ;;
esac
