# OpenSSH patch set (OpenSSH)

Source patches behind the **OpenSSH** module (`openssh`), which uses **OpenSSH 10.6p1** as its
SSH backend instead of Dropbear.

| Patch | What it does |
|-------|--------------|
| `0000-openssh-10.6p1-wolfssl.patch` | wolfSSL's OpenSSL-compat patch for 10.6p1. Not ours; included so the series is self-contained. |
| `0001-android-port.patch` | The Android port: runtime path resolution, bionic gaps, PBKDF2 password backend. |

Apply both in order with `patch -p1` to a fresh `openssh-10.6p1` tree, then `autoreconf -fi`.

## Building

Sources:

- **OpenSSH portable 10.6p1** — <https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.6p1.tar.gz>
  (mirrors: <https://mirrors.tuna.tsinghua.edu.cn/OpenBSD/OpenSSH/portable/openssh-10.6p1.tar.gz>)
- **wolfSSL 5.9.4**, pinned to tag `v5.9.4-stable` (commit `3c5eead`, 2026-09-25), built shared —
  <https://github.com/wolfSSL/wolfssl/releases/tag/v5.9.4-stable>
- **Android NDK** r27 or newer — <https://developer.android.com/ndk/downloads>
- autoconf / automake / libtool for `autoreconf -fi`

Apply `0000` then `0001` with `patch -p1`, then cross-compile against the shared wolfSSL. The only
non-default `configure` flag that matters is `--with-privsep-user=vdssh`: the privilege-separation
account name is baked in at compile time (it is resolved to a synthesised passwd entry at runtime, no
user is created on the device). PAM, SELinux, audit, Kerberos, utmp/wtmp and lastlog are all disabled.

`libssh.so` is linked from `libssh-pic.a` plus `openbsd-compat/libopenbsd-compat.a` with
`--whole-archive` (without it `sshd` fails at link time on symbols nobody else references), gets
`-Wl,-soname,libssh.so` and an `$ORIGIN` rpath.

### wolfSSL

Check out `v5.9.4-stable`, not a branch head — `master` is two months ahead of that tag and a newer
commit will build too, but then you are no longer building the library this release was tested
against.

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

Three things that cost time:

- **`ANDROID_TARGET` must be exported for `make` as well, not only for `configure`.** `configure`
  probes with the API-28 sysroot and defines `HAVE_DECL_GETRANDOM`, but a bare `make` falls back to
  the wrapper's default `android21`, whose `sysroot` has no `getrandom` declaration — you get
  `error: call to undeclared function 'getrandom'` deep into `random.c`.
- **Do not rsync a working tree that was ever configured in place.** `wolfSSL` gitignores
  `Makefile.in`, `configure`, `aclocal.m4` and `autom4te.cache/`, so those files survive a
  `git checkout` and a plain copy carries a `Makefile.in` from a different revision. Export with
  `git archive HEAD | tar -x -C <dir>` and run `./autogen.sh` there, or the build dies on files the
  tag no longer ships.
- **`--enable-all` is what makes the library 5.2 MB.** Dropping to `--enable-cryptonly` would cut
  roughly 3.7 MB, but nothing has been verified against that configuration.

## What `0001` changes

| File | Change |
|------|--------|
| `misc.c`, `misc.h` | `vd_*` helpers resolving the privsep chroot, pid, mail, `sshd-auth`/`sshd-session` paths and the passwd entry at runtime from `/proc/self/exe`, instead of the compile-time `_PATH_*` constants. |
| `includes.h` | `getpwnam()` routed through `vd_getpwnam()`, which supplies built-in entries for `root` and for the privilege-separation user. bionic has no passwd database. |
| `defines.h` | `USER_PATH` forced to the Android command search path. |
| `auth-passwd.c` | Password auth against a PBKDF2-HMAC-SHA256 hash file instead of `crypt()`/shadow. Format: `<user>:pbkdf2-sha256$<iterations>$<salt_hex>$<hash_hex>`. |
| `openbsd-compat/xcrypt.c`, `explicit_bzero.c`, `getrrsetbyname.c` | Stubs/fallbacks for what bionic does not provide. |
| `ed25519.c` | `load_3`/`load_4` renamed to avoid wolfSSL's same-named exports. |
| `sshd.c`, `sshd-auth.c`, `servconf.c`, `session.c` | Use the `vd_*` paths instead of `_PATH_*`. |

`vd_getpwnam()` is also where the module's `HOME_DIR` and `LOGIN_SHELL` settings land: it fills in
`pw_dir` / `pw_shell` for `root` from `/data/adb/openssh/config`. Both must be absolute paths, since
`session.c` chdir's into `pw_dir` and execs `pw_shell`; anything else falls back to `/data/adb` and
`/system/bin/sh`.

Only `root` can log in; the privilege-separation user is a synthesised passwd entry (uid 9999), not an
account created on the device.
