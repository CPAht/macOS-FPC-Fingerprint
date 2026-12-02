#!/bin/sh
# build.sh — 编译全部指纹组件到 ./build（不改动系统里已装的版本）
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/src"
OUT="$HERE/build"
CC=clang
ARCH="$(uname -m)"
CFLAGS="-O2 -mmacosx-version-min=12.0 -arch $ARCH"

mkdir -p "$OUT"

echo "== 采集 / 匹配 / 校准 =="
$CC $CFLAGS -o "$OUT/fpccap"  "$SRC/fpccap.c" -framework IOKit -framework CoreFoundation
$CC $CFLAGS -o "$OUT/fpcmatch" "$SRC/fpcmatch.c" "$SRC/fpcimg.c" -lm
$CC $CFLAGS -o "$OUT/fpcalign" "$SRC/fpcalign.c" "$SRC/fpcimg.c" -lm
echo "   ok"

echo "== 命令行认证客户端 =="
$CC $CFLAGS -o "$OUT/fpcauth" "$SRC/fpcauth.c"
echo "   ok"

echo "== 守护进程 =="
$CC $CFLAGS -o "$OUT/fpcd" "$SRC/fpcd.c" "$SRC/fpcsys.c" "$SRC/fpcmon.c" "$SRC/fpcacpi.c" \
    "$SRC/fpcimg.c" -lm -framework IOKit -framework CoreFoundation
echo "   ok"

echo "== PAM 模块 =="
$CC $CFLAGS -bundle -undefined dynamic_lookup \
    -o "$OUT/pam_fpc.so" "$SRC/pam_fpc.c" -framework AudioToolbox
echo "   ok"

echo "== 诊断工具（可选）=="
$CC $CFLAGS -o "$OUT/fpcprobe" "$SRC/fpcprobe.c" -framework IOKit -framework CoreFoundation || true
$CC $CFLAGS -o "$OUT/hidprobe" "$SRC/hidprobe.c" -framework IOKit -framework CoreFoundation || true
echo "   ok"

echo "== 锁屏解锁 agent（裸二进制，装到 /usr/local/libexec/fpc/FpcUnlock）=="
# 解锁 agent 是常驻进程，不依赖任何 GUI 容器。
$CC -fobjc-arc $CFLAGS \
    -framework Cocoa -framework Security -framework OpenDirectory \
    -framework ApplicationServices -framework IOKit \
    -o "$OUT/FpcUnlock" "$SRC/FpcUnlock.m"
codesign --force --sign - "$OUT/FpcUnlock"
echo "   ok"

echo "== 完成 =="
echo "提示：图形界面请用 FpPowerMenu/ 下的「指纹电源助手」菜单栏 App。"
echo "      cd FpPowerMenu && swift build --disable-sandbox && ./build_app.sh"
ls -1 "$OUT"
