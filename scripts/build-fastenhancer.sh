#!/bin/sh
# Build faster-enhancer.c (FastEnhancer-Medium, 48 kHz, int8) natively for
# x86-64 and stage it for
#   zig build -Doptimize=ReleaseFast -Dbundle=true
#
# It creates third_party/fastenhancer/{libfe.a,include/fe.h,fe.q8,LICENSE,NOTICE}.
# build.zig embeds fe.q8 in the binary, so no model file is needed at runtime.
# The repository ignores third_party/ because the build tree is large.
#
# Needs: cmake and a GNU-style C compiler (gcc or clang, $CC). The engine has
# no other dependency and picks its SIMD kernels at run time, so the build
# stays plain x86-64. POSIX sh.
set -eu

REPO="$(cd -- "$(dirname -- "$0")/.." && pwd)"
SRC="${FE_SRC:-$REPO/third_party/fastenhancer-src}"
REV="${FE_REV:-6838816e9ea5369f94f64c57d900796aa9e6a2d5}"
OUT="$REPO/third_party/fastenhancer"
BUILD="${FE_BUILD:-$REPO/third_party/fastenhancer-build}"

CC_BIN=""
if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1; then
  CC_BIN="$CC"
elif command -v cc >/dev/null 2>&1; then
  CC_BIN="$(command -v cc)"
elif command -v gcc >/dev/null 2>&1; then
  CC_BIN="$(command -v gcc)"
fi
[ -n "$CC_BIN" ] || {
  echo "no C compiler found (\$CC, cc, gcc); faster-enhancer.c is not built with zig cc" >&2
  exit 1
}
CMAKE_BIN=""
if [ -n "${CMAKE:-}" ] && command -v "$CMAKE" >/dev/null 2>&1; then
  CMAKE_BIN="$CMAKE"
elif command -v cmake >/dev/null 2>&1; then
  CMAKE_BIN="$(command -v cmake)"
fi
[ -n "$CMAKE_BIN" ] || {
  echo "cmake not found (\$CMAKE, PATH)" >&2
  exit 1
}
echo "toolchain: $("$CC_BIN" --version | head -1), $("$CMAKE_BIN" --version | head -1)"

if [ ! -d "$SRC/.git" ]; then
  git clone https://github.com/kdrkdrkdr/faster-enhancer.c "$SRC"
fi
git -C "$SRC" checkout -q "$REV"

# FE_QGEMM_QUIET drops the one-line "[fe_qgemm] cpu=... tier=..." banner the
# library prints on init: nearmic bench must not write to stderr, and
# scripts/bench-consistency.sh fails the run when it does.
"$CMAKE_BIN" -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release \
  -DFE_BUILD_TESTS=OFF -DCMAKE_C_COMPILER="$CC_BIN" -DCMAKE_C_FLAGS=-DFE_QGEMM_QUIET > /dev/null
"$CMAKE_BIN" --build "$BUILD" --parallel > /dev/null

mkdir -p "$OUT/include"
cp "$BUILD/libfe.a" "$OUT/libfe.a"
cp "$SRC/include/fe.h" "$OUT/include/fe.h"
cp "$SRC/weights/fe.q8" "$OUT/fe.q8"
cp "$SRC/LICENSE" "$SRC/NOTICE" "$OUT/"

echo "staged $OUT/libfe.a (faster-enhancer.c $REV)"
echo "now: zig build -Doptimize=ReleaseFast -Dbundle=true"
