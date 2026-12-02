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
$CC $CFLAGS -o "$OUT/fpcd" "$SRC/fpcd.c" "$SRC/fpcimg.c" -lm
echo "   ok"

echo "== PAM 模块 =="
$CC $CFLAGS -bundle -undefined dynamic_lookup \
    -o "$OUT/pam_fpc.so" "$SRC/pam_fpc.c" -framework AudioToolbox
echo "   ok"

echo "== 诊断工具（可选）=="
$CC $CFLAGS -o "$OUT/fpcprobe" "$SRC/fpcprobe.c" -framework IOKit -framework CoreFoundation || true
$CC $CFLAGS -o "$OUT/hidprobe" "$SRC/hidprobe.c" -framework IOKit -framework CoreFoundation || true
echo "   ok"

echo "== 锁屏解锁客户端 =="
# 安装脚本会以 root 在 build/ 里重编一次，之后这里的产物属主变 root、普通用户删不掉。
# 删不掉不算错，清一下属主再继续。
if ! rm -rf "$OUT/FpcUnlock.app" 2>/dev/null; then
    echo "   note: build/FpcUnlock.app 属主为 root，尝试修正"
    chown -R "$(id -u):$(id -g)" "$OUT/FpcUnlock.app" 2>/dev/null || true
    rm -rf "$OUT/FpcUnlock.app" 2>/dev/null || true
fi
mkdir -p "$OUT/FpcUnlock.app/Contents/MacOS"
cp "$HERE/FpcUnlock.app/Contents/Info.plist" "$OUT/FpcUnlock.app/Contents/Info.plist"
$CC -fobjc-arc $CFLAGS \
    -framework Cocoa -framework Security -framework OpenDirectory \
    -framework ApplicationServices -framework IOKit \
    -o "$OUT/FpcUnlock.app/Contents/MacOS/FpcUnlock" "$SRC/FpcUnlock.m"
codesign --force --deep --sign - "$OUT/FpcUnlock.app"
echo "   ok"

echo "== 指纹录入 App =="
if ! rm -rf "$OUT/FpcEnroll.app" 2>/dev/null; then
    chown -R "$(id -u):$(id -g)" "$OUT/FpcEnroll.app" 2>/dev/null || true
    rm -rf "$OUT/FpcEnroll.app" 2>/dev/null || true
fi
mkdir -p "$OUT/FpcEnroll.app/Contents/MacOS"
cp "$HERE/FpcEnroll.app/Contents/Info.plist" "$OUT/FpcEnroll.app/Contents/Info.plist"
$CC -fobjc-arc $CFLAGS -framework Cocoa \
    -o "$OUT/FpcEnroll.app/Contents/MacOS/FpcEnroll" "$SRC/FpcEnroll.m"
codesign --force --deep --sign - "$OUT/FpcEnroll.app"
echo "   ok"

echo "== 完成 =="
ls -1 "$OUT"
