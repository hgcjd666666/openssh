# 第三方组件声明

本模块自身的代码（模块脚本、WebUI、补丁、配置）以 **Apache-2.0** 授权，见 [`LICENSE`](LICENSE)。
分发包同时捆绑了下列第三方二进制，各自适用自己的许可证。完整许可证文本随二进制一起分发，
放在 `module/licenses/`。

| 组件 | 作用 | 许可证 | 来源 |
|------|------|--------|------|
| **OpenSSH 10.6p1** (`sshd`, `sshd-auth`, `sshd-session`, `ssh-keygen`, `sftp-server`) | SSH 服务端 | BSD 样式（多份许可证并列） | <https://github.com/openssh/openssh-portable> |
| **wolfSSL 5.9.4** (`libwolfssl.so`) | 加密库，替代 OpenSSL | **GPL-3.0** | <https://github.com/wolfSSL/wolfssl> |
| zlib | 压缩，链接系统 `libz.so`，**未捆绑** | zlib | <https://github.com/madler/zlib> |

OpenSSH 的许可证全文见 `module/licenses/openssh-LICENSE`（其中包含 OpenSSH 项目自身以及它
内嵌各组件的完整条款）。wolfSSL 的 GPL-3.0 全文见 `module/licenses/wolfssl-COPYING`。

`libwolfssl.so` 是以 `--enable-all --enable-shared --disable-static` 编出来的共享库，
`libssh.so` 通过 `$ORIGIN` rpath 在运行时加载它。因为捆绑了 GPL-3.0 的 wolfSSL，
整个分发包在再分发时须遵守 GPL-3.0 的条款；本模块自己的 Apache-2.0 代码与 GPL-3.0 兼容。
