#!/bin/sh
# Build optimized NVIDIA Real-time RE-USE (re-use-rs, 24 kHz internal + 31-tap
# half-band 48 kHz <-> 24 kHz FIR resampler) as a localized static library for:
#   zig build -Doptimize=ReleaseFast -Dbundle=true -Dcpu=x86_64_v3
#
# Creates third_party/reuse/libreuse.a with only reuse_eng_{new,free,process,vad}
# exported (zero symbol collisions with libdf.a), and stages the model weights
# at ~/.local/share/nearmic/realtime-reuse.safetensors.
set -eu

REPO="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TOOLS="${NEARMIC_TOOLS:-$HOME/.local/share/nearmic-tools}"
SRC="${REUSE_SRC:-$TOOLS/re-use-rs}"
MODEL_CACHE="${REUSE_MODEL:-$TOOLS/realtime-reuse/model.safetensors}"
MODEL_DST="$HOME/.local/share/nearmic/realtime-reuse.safetensors"
OUT="$REPO/third_party/reuse"

CARGO_BIN="${CARGO:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
[ -x "$CARGO_BIN" ] || { echo "cargo not found" >&2; exit 1; }
[ -d "$SRC" ] || { echo "re-use-rs source not found at $SRC" >&2; exit 1; }

if [ ! -f "$MODEL_CACHE" ]; then
  mkdir -p "$(dirname "$MODEL_CACHE")"
  curl -fsSL -o "$MODEL_CACHE" \
    "https://huggingface.co/nvidia/Real-time_RE-USE/resolve/main/model.safetensors"
fi
mkdir -p "$(dirname "$MODEL_DST")"
cp -u "$MODEL_CACHE" "$MODEL_DST"

cd "$SRC"
CARGO_PROFILE_RELEASE_LTO=true \
CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
CARGO_PROFILE_RELEASE_PANIC=abort \
RUSTFLAGS="-C target-cpu=x86-64-v3" \
"$CARGO_BIN" build --release --lib

mkdir -p "$OUT"
tmp_comb="$(mktemp /tmp/reuse_combined.XXXXXX.o)"
tmp_loc="$(mktemp /tmp/reuse_localized.XXXXXX.o)"
trap 'rm -f "$tmp_comb" "$tmp_loc"' EXIT

ld -r --whole-archive target/release/libreuse_rs.a -o "$tmp_comb"
objcopy \
  -R .eh_frame -R .eh_frame_hdr \
  -G reuse_eng_new \
  -G reuse_eng_free \
  -G reuse_eng_process \
  -G reuse_eng_vad \
  "$tmp_comb" "$tmp_loc"
rm -f "$OUT/libreuse.a"
ar rcs "$OUT/libreuse.a" "$tmp_loc"

echo "staged $OUT/libreuse.a and $MODEL_DST"
echo "now: zig build -Doptimize=ReleaseFast -Dbundle=true -Dcpu=x86_64_v3"
