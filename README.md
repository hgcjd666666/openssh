# OpenSSH

[![](https://img.shields.io/badge/powered_by-dsh-4D6BFE?style=flat-square&logo=deepseek&logoColor=white)](https://github.com/deepseek-ai/deepseek-harness)

KernelSU / APatch / Magisk 上的独立 root SSH 服务。后端是 **OpenSSH 10.6p1**，不是 Dropbear。

模块自包含：`sshd` 和它的 privsep 子进程（`sshd-auth` / `sshd-session`）都是自己编的，
运行时通过 `/proc/self/exe` 反推自己在模块里的绝对路径，不依赖系统里的 `ssh`，也不需要开
ADB 或 USB 调试。

## 换成 OpenSSH 的理由

核心就一条：**`publickey-hostbound-v00@openssh.com`**。

OpenSSH 的主机绑定公钥认证会把服务端主机密钥的公钥指纹签进认证请求里，签名只在这一次握手、
这一台服务端上有效。抓包抓到的签名没法拿去打另一台机器，也没法重放到别的会话。keystore
里那类"私钥永不出安全区、签名由硬件做"的 agent 正好卡在这个点上——没有 host-bound，
签名是可搬运的。

其余能力顺带就有：`authorized_keys` 的 `restrict` / `permitopen` / `command=` 这些限制项、
`Match` 块、端口转发的细粒度开关（`AllowTcpForwarding no/local/remote`），以及
`SetEnv`、`VersionAddendum` 这些 Dropbear 给不了的东西。

## 功能

- 端口、监听地址、主机密钥类型、密码、公钥、转发权限全在 WebUI 里配，直接读写 `sshd_config`。
- 启动时机二选一：**解锁后启动**（AFU）或在**解锁前启动**（BFU），后者适合开机就要连的场景。
- 自带 `sftp-server`，SFTP 可用。
- 公钥登录与密码登录并存。密码是自实现的 PBKDF2-HMAC-SHA256（盐 + 迭代次数存在本地文件里），
  不依赖 bionic 缺失的 `crypt(3)` / shadow。
- 登录后固定是 **root shell**，没有普通账户这条路。
- 支持 **KernelSU 热安装**：升级刷完 zip 就把守护进程换到新版本，不用重启手机。
- 没有在线更新（不检查新版本、不下载），升级靠刷入新包。

## 安装

1. 在 KernelSU / APatch / Magisk 里刷入 `openssh-*.zip`。
2. 重启，或从 WebUI 手动启动。
3. 打开 WebUI 设置端口（默认 22）和认证方式。

仅支持 `arm64-v8a`，`customize.sh` 会在其它架构上直接中止。

### 默认值

| 项 | 默认 |
|---|---|
| 端口 | `22` |
| 监听 | `0.0.0.0`（所有网卡） |
| 密码登录 | 关闭，只认公钥 |
| 端口转发 | 允许（`AllowTcpForwarding yes`），`GatewayPorts` 为 `no` |

**打开密码登录时，WebUI 会自动把监听切到「仅本机」（`127.0.0.1`）。** 这个模块还没有密码强度
校验，密码一旦暴露在网络上就是可爆破的。切过去之后可以手动取消「监听本机」，保存时会弹一次
确认——它只是提醒，不会拦住你。

`GatewayPorts` 保持 `no` 意味着即使远端用 `-R` 在设备上开监听，那个端口也只绑回环，外部网络
连不到。

### 热安装

模块不往 `system` 分区写任何东西，文件换完、把 `sshd` 重启一下就是新版本，所以
`customize.sh` 会向安装器请求热安装：

```sh
export MODULE_HOT_INSTALL_REQUEST=true
export MODULE_HOT_RUN_SCRIPT=hotinstall.sh
```

KernelSU 支持这套协议，安装成功后会把模块目录换成新版本，再执行模块里的 `hotinstall.sh`。
那个脚本只做一件事：**原本在跑就停掉重启**，原本没跑就不动——它不会把用户手动停掉的服务
重新拉起来。旧版本的目录被挪到一边，下次开机才删除，所以运行中的旧进程不会被打断在半路。

Magisk / APatch 会忽略这两个变量，按常规流程等下次开机生效。全新安装也一样需要手动启动，
因为那时本来就没有守护进程在跑。

注意热安装**不会**执行 `service.sh`：启动逻辑由 `hotinstall.sh` 直接调用
`common/openssh.sh` 里的 `vd_start` 完成。

### 从旧版本迁移

模块 id 是 `openssh`。如果你装过 id 为 `hjopenssh` 的旧包，管理器会把它当两个不同模块，
旧的 `/data/adb/modules/hjopenssh` 和 `/data/adb/hjopenssh`（配置、主机密钥、`authorized_keys`
都在里面）不会自动搬过来，需要手动挪或者重配。

## 数据位置

| 路径 | 内容 |
|------|------|
| `/data/adb/openssh/config` | 模块自己的开关（`START_IN_BFU`、`HOME_DIR`、`LOGIN_SHELL`） |
| `/data/adb/openssh/sshd_config` | OpenSSH 配置，WebUI 直接改这个文件 |
| `/data/adb/openssh/authorized_keys` | 公钥 |
| `/data/adb/openssh/passwd` | PBKDF2 密码哈希 |
| `/data/adb/openssh/` | 主机密钥、pid、日志 |

主密钥存放在 `/data/misc_ce/0/openssh/secret`（CE 存储，解锁后才可读），所以 BFU 模式启动时
需要确认该目录已就绪。

## 构建

源码补丁在 [`patches/`](patches/)，共 8 个：wolfSSL 官方的 OpenSSL 兼容补丁，加上把 10.6p1
移植到 Android/bionic 的七个（路径解析、调用点、passwd、密码后端、bionic 缺失、符号冲突、
构建宏）。应用顺序、构建参数和每个补丁的作用见
[`patches/README.md`](patches/README.md)。

`build-once.sh` 是本机用的全量构建脚本，路径是硬编码的，当作参考而不是通用脚本。

## 许可证

本模块自己的代码是 Apache-2.0。捆绑的 OpenSSH 是 BSD 样式，wolfSSL 是 GPL-3.0。
详见 [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md)。
