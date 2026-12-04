#!/bin/bash
# 本机全量构建（可复现）：out-of-tree 编 OpenSSH 10.6p1 + wolfSSL 兼容层。
#
# 三个可复现开关（与上游 VD-dropbear 的 v1.15.2 同一套思路）：
#   SOURCE_DATE_EPOCH    固定 __DATE__/__TIME__，换机器换时间产物都一致
#   -ffile-prefix-map    把源码/构建/NDK/wolfSSL 的绝对路径压成相对路径，不进 DWARF
#   -Wl,--build-id=none  去掉随机的 ELF build-id note（这不是 strip，符号都在）
# 两次 clean 构建的 sha256 完全相同，见 README 里的说明。
#
# Makefile 是 configure 生成的，重跑 configure 会把三个 map 冲掉；所以每次
# 构建前都确保它们在，缺了就补上。
set -euo pipefail

BUILD=/home/h/dsh/openssh-backend/build
CC=/home/h/dsh/.tools/ndk-min/bin/android-clang
WOLF=/home/h/dsh/build/wolfssl/inst

export ANDROID_TARGET=aarch64-linux-android28
export ANDROID_API=28
export SOURCE_DATE_EPOCH=1735689600
export AR=/usr/bin/llvm-ar
export RANLIB=/usr/bin/llvm-ranlib

cd "$BUILD"

MAPS=' -ffile-prefix-map=/home/h/dsh/openssh-backend/src=. -ffile-prefix-map=/home/h/dsh/openssh-backend/build=. -ffile-prefix-map=/home/h/dsh/.tools/ndk-min=/ndk -ffile-prefix-map=/home/h/dsh/build/wolfssl/inst=/wolfssl'

# CFLAGS 用于顶层 .o 与可执行文件；CFLAGS_NOPIE 用于 .lo（libssh.so 的成员），
# 两个都得有，否则 libssh.so 里会留下绝对路径。openbsd-compat 是独立子 make，
# 它自己的 CFLAGS 也要补。
python3 - "$MAPS" <<'PY'
import sys
maps = sys.argv[1]
targets = ['Makefile', 'openbsd-compat/Makefile']
for path in targets:
    with open(path) as f:
        lines = f.read().split('\n')
    changed = False
    for i, line in enumerate(lines):
        if line.startswith(('CFLAGS=', 'CFLAGS_NOPIE=')) and 'ffile-prefix-map' not in line:
            lines[i] = line + maps
            changed = True
    if changed:
        with open(path, 'w') as f:
            f.write('\n'.join(lines))
PY

make clean >/dev/null 2>&1 || true

# openbsd-compat 是单独的子 make，顶层 libssh.a 不依赖它，必须先建。
( cd openbsd-compat && make )

# libssh.a / libssh-pic.a 必须串行：并行 make 会把其中一个静默跳过。
make libssh.a
make libssh-pic.a

# 共享库：OpenSSH 自己的对象全量拉进来（--whole-archive），否则 sshd 链接时
# 会缺符号。rpath 用 $ORIGIN，这样 lib/ 里的 so 不会再去找父目录。
"$CC" -shared -o libssh.so \
    -Wl,--whole-archive libssh-pic.a openbsd-compat/libopenbsd-compat.a -Wl,--no-whole-archive \
    -Wl,-soname,libssh.so -Wl,-rpath,'$ORIGIN' -Wl,--build-id=none \
    -L"$WOLF/lib" -lwolfssl -lz -ldl

make -j"$(nproc)"
