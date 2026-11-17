#!/bin/sh
# Build DeepFilterNet3 (libDF C API + tract) natively for x86-64 and stage it
# for
#   zig build -Doptimize=ReleaseFast -Dbundle=true
#
# It creates third_party/deepfilter/libdf.a with the DeepFilterNet3 model
# embedded (no model file at runtime). scripts/patches/
# deepfilternet-nearmic.patch adds:
#   - a parallel ERB decoder thread (the DF decoder runs on the caller), with
#     bit-identical output; DF_THREADS=1 turns it off (nearmic bench sets it),
#   - df_create(NULL, ...) loading the embedded model,
#   - DF_PROF=1 per-stage timings on stderr.
#
# Needs: rustup and cargo-zigbuild (cargo install cargo-zigbuild). The Zig
# toolchain is located without any PATH setup: $ZIG, then zig on PATH, then
# the pinned copy at ~/.local/share/nearmic-tools/ (cargo-zigbuild links
# through it). Cargo is located the same way: $CARGO, then cargo on PATH,
# then ~/.cargo/bin/cargo. POSIX sh.
set -eu

REPO="$(cd -- "$(dirname -- "$0")/.." && pwd)"
SRC="${DF_SRC:-$HOME/.local/share/nearmic-tools/DeepFilterNet}"
# Upstream main at the time of the port; the patch applies to this commit.
REV="${DF_REV:-7b14b895fe7fc42cab72b4a4c1e49c982bd6404b}"
OUT="$REPO/third_party/deepfilter"
TRIPLE="x86_64-unknown-linux-gnu"
PINNED_ZIG_DIR="$HOME/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1"

CARGO_BIN=""
if [ -n "${CARGO:-}" ] && command -v "$CARGO" >/dev/null 2>&1; then
  CARGO_BIN="$CARGO"
elif command -v cargo >/dev/null 2>&1; then
  CARGO_BIN="$(command -v cargo)"
elif [ -x "$HOME/.cargo/bin/cargo" ]; then
  CARGO_BIN="$HOME/.cargo/bin/cargo"
fi
[ -n "$CARGO_BIN" ] || {
  echo "cargo not found (\$CARGO, PATH, ~/.cargo/bin/cargo); install rustup first" >&2
  exit 1
}
# cargo-zigbuild is the cargo addon next to cargo, and it links through a
# zig. Put both on PATH without any user setup.
CARGO_DIR="$(dirname "$CARGO_BIN")"
[ -x "$CARGO_DIR/cargo-zigbuild" ] || {
  echo "cargo-zigbuild not found next to cargo ($CARGO_DIR); cargo install cargo-zigbuild" >&2
  exit 1
}

ZIG_DIR=""
if [ -n "${ZIG:-}" ] && command -v "$ZIG" >/dev/null 2>&1; then
  ZIG_DIR="$(dirname "$ZIG")"
elif command -v zig >/dev/null 2>&1; then
  ZIG_DIR="$(dirname "$(command -v zig)")"
elif [ -x "$PINNED_ZIG_DIR/zig" ]; then
  ZIG_DIR="$PINNED_ZIG_DIR"
fi
[ -n "$ZIG_DIR" ] || {
  echo "zig not found (\$ZIG, PATH, $PINNED_ZIG_DIR/zig); cargo-zigbuild needs it" >&2
  exit 1
}
PATH="$ZIG_DIR:$CARGO_DIR:$PATH"
export PATH
echo "toolchain: zig $(zig version), cargo $("$CARGO_BIN" --version | awk '{print $2}')"

if [ ! -d "$SRC/.git" ]; then
	git clone https://github.com/Rikorose/DeepFilterNet.git "$SRC"
fi
cd "$SRC"
git checkout -q "$REV"
if ! git diff --quiet -- libDF; then
	echo "$SRC/libDF has local changes; resetting before applying the patch"
	git checkout -q -- libDF
fi
git apply "$REPO/scripts/patches/deepfilternet-nearmic.patch"

# x86-64-v3 (AVX2+FMA) matches the ISA surface of the RNNoise staging.
# rustc/LLVM spells the cpu "x86-64-v3" (dashes); zig cc's -mcpu spelling
# "x86_64_v3" (underscores) is NOT a recognized rustc processor and fails
# the build with "64-bit code requested on a subtarget that doesn't
# support it".
CARGO_PROFILE_RELEASE_LTO=true \
	CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
	RUSTFLAGS="-C target-cpu=x86-64-v3" \
	cargo zigbuild --release --target "$TRIPLE" \
	-p deep_filter --lib --no-default-features --features capi

mkdir -p "$OUT"
cp "target/$TRIPLE/release/libdf.a" "$OUT/libdf.a"
git checkout -q -- libDF

echo "staged $OUT/libdf.a"
echo "now: zig build -Doptimize=ReleaseFast -Dbundle=true"
