# OpenSSH 补丁集

`openssh` 模块的源码补丁。模块用 **OpenSSH 10.6p1** 替换 Dropbear 作为 SSH 后端。

## 补丁列表

| 补丁 | 内容 |
|------|------|
| `0000-openssh-10.6p1-wolfssl.patch` | wolfSSL 官方的 OpenSSL 兼容补丁。不是本项目写的，放进来只是为了让补丁序列自包含 |
| `0001-runtime-paths.patch` | `misc.c` / `misc.h`：运行时路径解析与 passwd 合成，全部 `vd_*` 辅助函数都在这里 |
| `0002-path-callsites.patch` | `sshd.c` / `sshd-auth.c` / `servconf.c` / `session.c`：把调用点从编译期 `_PATH_*` 常量换成 `vd_*` |
| `0003-passwd-database.patch` | `includes.h`：`getpwnam()` 改走 `vd_getpwnam()` |
| `0004-pbkdf2-password.patch` | `auth-passwd.c`：PBKDF2-HMAC-SHA256 密码认证后端，替代 `crypt()` / shadow |
| `0005-bionic-stubs.patch` | `openbsd-compat/explicit_bzero.c`、`getrrsetbyname.c`、`xcrypt.c`：bionic 缺失部分的替代实现 |
| `0006-wolfssl-symbols.patch` | `ed25519.c`：`load_3` / `load_4` 改名，避开 wolfSSL 导出的同名符号 |
| `0007-build-defines.patch` | `defines.h`：`USER_PATH` 强制指向 Android 的命令搜索路径 |

## 应用

```sh
cd openssh-10.6p1
for p in /path/to/patches/0*.patch; do patch -p1 < "$p"; done
autoreconf -fi
```

顺序不能调换：`0001` 定义的函数是 `0002`、`0003` 的引用对象，其余补丁互相独立。

补丁只改源码树，`configure`、`Makefile.in`、`config.h.in` 这些 autoreconf 产物不在补丁里，应用后自己跑一遍 `autoreconf -fi`。

## 构建

源码：

- **OpenSSH portable 10.6p1** — <https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.6p1.tar.gz>
  （国内镜像：<https://mirrors.tuna.tsinghua.edu.cn/OpenBSD/OpenSSH/portable/openssh-10.6p1.tar.gz>）
- **wolfSSL 5.9.4**，钉在 tag `v5.9.4-stable`（commit `3c5eead`，2026-09-25），按共享库构建 —
  <https://github.com/wolfSSL/wolfssl/releases/tag/v5.9.4-stable>
- **Android NDK** r27 或更新 — <https://developer.android.com/ndk/downloads>
- autoconf / automake / libtool，供 `autoreconf -fi` 使用

打完补丁后交叉编译，链接上面那份共享 wolfSSL。唯一需要非默认值的 configure 参数是
`--with-privsep-user=vdssh`：特权分离账户名在编译期写死，运行时由合成出来的 passwd 条目解析，
设备上不创建任何用户。PAM、SELinux、audit、Kerberos、utmp/wtmp、lastlog 全部关闭。

`libssh.so` 由 `libssh-pic.a` 和 `openbsd-compat/libopenbsd-compat.a` 用 `--whole-archive`
链接而成（不加这个参数，`sshd` 会因无人引用的符号在链接期报错），再挂上 `-Wl,-soname,libssh.so`
和 `$ORIGIN` rpath。

### wolfSSL

检出 `v5.9.4-stable`，不要用分支头：`master` 比这个 tag 晚两个月，更新的提交也能编过，但那就不是
本版本验证过的那份库了。

```sh
export ANDROID_TARGET=aarch64-linux-android28 ANDROID_API=28
export CC=<ndk>/bin/android-clang
./configure --host=aarch64-linux-android \
            --enable-all --enable-shared --disable-static \
            --prefix=<abs>/wolfssl-inst \
            CFLAGS='-O2 -fPIC'
make -j"$(nproc)"
make install
```

三个会浪费时间的坑：

- **`ANDROID_TARGET` 必须同时导给 `make`，不能只导给 `configure`。** `configure` 用 API 28 的
  sysroot 探测，会定义 `HAVE_DECL_GETRANDOM`；而裸跑 `make` 时包装脚本回落到默认的
  `android21`，那个 sysroot 里没有 `getrandom` 的声明，于是 `random.c` 深处报
  `error: call to undeclared function 'getrandom'`。
- **不要 rsync 一个曾经就地 configure 过的工作树。** wolfSSL 把 `Makefile.in`、`configure`、
  `aclocal.m4`、`autom4te.cache/` 都写进了 `.gitignore`，这些文件能熬过 `git checkout`，
  直接拷贝就会带上别的 revision 的 `Makefile.in`，然后因为该 tag 已经不发的文件而构建失败。
  用 `git archive HEAD | tar -x -C <目录>` 导出，在里面跑 `./autogen.sh`。
- **`--enable-all` 就是那个 5.2 MB 的来源。** 换成 `--enable-cryptonly` 大约能省 3.7 MB，
  但那个配置没有验证过。

## 各补丁详解

### 0001 运行时路径

`vd_*` 一族辅助函数，全部靠 `/proc/self/exe` 反推二进制自己的位置，再推导出模块根目录、
privsep chroot、pid 目录、maildir、`sshd-auth` / `sshd-session` 的绝对路径。编译期那套
`_PATH_*` 常量在模块化安装下没有意义——模块可能被装在任意目录。

同一个文件里还有 `vd_getpwnam()`：bionic 没有 passwd 数据库，它只认两个名字，分别是 `root`
（uid 0、gid 0）和特权分离用户（uid/gid 9999，目录 `/`、shell `/system/bin/sh`），其它名字一律
返回 NULL。

### 0002 调用点

把 `sshd.c`、`sshd-auth.c`、`servconf.c`、`session.c` 里所有走 `_PATH_*` 的地方改成调用
`vd_*`。

### 0003 passwd 数据库

`includes.h` 里把 `getpwnam()` 重定向到 `vd_getpwnam()`。这是全局宏替换，所以任何仍会调用
`getpwnam()` 的代码路径都自动落到合成的条目上，而不是去查一个不存在的 `/etc/passwd`。

### 0004 密码后端

bionic 没有 `crypt(3)`，也没有 shadow(5)，所以密码认证改查模块自己的凭据文件，格式就是 WebUI
写出来的那个：

```
<user>:pbkdf2-sha256$<迭代次数>$<盐的hex>$<哈希的hex>
```

账户一行一个，`root` 所有、权限 0600。登录是否成功，取决于「用行里的盐和迭代次数、以存储摘要的
长度作为密钥长度」算出的 PBKDF2-HMAC-SHA256 摘要是否等于存储的摘要，比较是常数时间的，所有失败
路径都是 fail-closed。

文件路径取 `$VD_PASSWD_FILE`，没有则用模块默认路径；模块的服务脚本把两者指向同一个位置，
所以环境变量丢了也不会读到别的地方去。

### 0005 bionic 缺失

- `explicit_bzero.c` —— bionic 没这个函数，补一个不会被优化掉的实现。
- `getrrsetbyname.c` —— Android 的 resolver 没有 `res_query` / `__res_state`，补上桩。
- `xcrypt.c` —— 没有 `crypt(3)` 时的替代，配合 0004 使用。

### 0006 wolfSSL 符号冲突

`ed25519.c` 里的静态函数 `load_3` / `load_4` 与 wolfSSL 导出的同名符号撞车，改了名字。纯重命名，
逻辑没动。

### 0007 构建宏

`defines.h` 把 `USER_PATH` 强制成 Android 的命令搜索路径，否则 `sshd` 会按编译宿主机的路径去找
`sh`、`sftp-server` 之类的东西。

## 补充说明

`vd_getpwnam()` 同时承接了模块的 `HOME_DIR` 和 `LOGIN_SHELL` 两项设置：它用
`/data/adb/openssh/config` 里的值填 `root` 的 `pw_dir` / `pw_shell`。两者必须是绝对路径——`session.c`
会 `chdir` 进 `pw_dir`、exec `pw_shell`——否则分别回落到 `/data/adb` 和 `/system/bin/sh`。

只有 `root` 能登录；特权分离用户是合成出来的 passwd 条目（uid 9999），不是设备上真实创建的账户。
