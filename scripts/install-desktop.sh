#!/usr/bin/env bash
# Install NearMic as a per-user desktop application (x86_64 Linux, PipeWire,
# systemd --user).
#
# Idempotent: safe to run repeatedly. It
#   - installs zig-out/bin/nearmic            -> ~/.local/bin/nearmic
#   - installs systemd/*.service              -> ~/.config/systemd/user/
#   - installs dash/*                         -> ~/.local/share/nearmic/dash/
#   - seeds config/nearmic-config.toml        -> ~/.config/nearmic/config.toml
#     (an existing config is NEVER overwritten)
#   - reloads the user manager and enables nearmic.service + nearmic-dash.service
#
# Build first, from the repo root:
#   scripts/build-rnnoise.sh
#   scripts/build-deepfilter.sh        # optional; stages DeepFilterNet3
#   zig build -Doptimize=ReleaseFast -Dbundle=true
#
# Run from a session with a user bus (graphical login or ssh with
# `systemctl --user status` working).
#
# NEARMIC_BIN=/path/to/nearmic overrides the built-binary source path.
set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_SRC="${NEARMIC_BIN:-$REPO/zig-out/bin/nearmic}"
BIN_DST="$HOME/.local/bin/nearmic"
UNIT_DIR="$HOME/.config/systemd/user"
DASH_DST="$HOME/.local/share/nearmic/dash"
CONFIG_SRC="$REPO/config/nearmic-config.toml"
CONFIG_DST="$HOME/.config/nearmic/config.toml"
UNITS=(nearmic.service nearmic-dash.service)

log() { printf 'install-desktop: %s\n' "$*"; }
die() { printf 'install-desktop: %s\n' "$*" >&2; exit 1; }

[ -n "${HOME:-}" ] && [ -d "$HOME" ] || die "HOME is unset or not a directory"
for cmd in systemctl cmp od install; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
done

# --- binary --------------------------------------------------------------
# Refuse anything that is not an x86_64 ELF: a foreign-arch build in zig-out/
# must not land in PATH.
if [ ! -f "$BIN_SRC" ]; then
  die "no binary at $BIN_SRC
build it first:
  scripts/build-rnnoise.sh
  scripts/build-deepfilter.sh
  zig build -Doptimize=ReleaseFast -Dbundle=true"
fi
[ "$(head -c4 "$BIN_SRC")" = "$(printf '\177ELF')" ] || die "$BIN_SRC is not an ELF binary"
read -r machine_hi machine_lo < <(od -An -tu1 -j18 -N2 "$BIN_SRC")
if [ "$machine_hi" != 62 ] || [ "$machine_lo" != 0 ]; then
  die "$BIN_SRC is not an x86_64 binary (e_machine $machine_hi/$machine_lo).
zig-out/ probably holds a stale cross build; rebuild native:
  rm -rf zig-out
  zig build -Doptimize=ReleaseFast -Dbundle=true"
fi
mkdir -p "$(dirname "$BIN_DST")"
if cmp -s "$BIN_SRC" "$BIN_DST"; then
  log "$BIN_DST is already up to date"
else
  tmp="$BIN_DST.new"
  cp "$BIN_SRC" "$tmp"
  chmod 0755 "$tmp"
  mv -f "$tmp" "$BIN_DST"
  log "installed $BIN_DST"
fi

# --- systemd user units ---------------------------------------------------
# Every unit in systemd/ is installed; both NearMic units are user units with
# %h-specifier ExecStart paths, so no templating is needed.
mkdir -p "$UNIT_DIR"
shopt -s nullglob
unit_sources=("$REPO"/systemd/*.service)
shopt -u nullglob
[ "${#unit_sources[@]}" -gt 0 ] || die "no .service files in $REPO/systemd"
for src in "${unit_sources[@]}"; do
  dst="$UNIT_DIR/$(basename "$src")"
  if cmp -s "$src" "$dst"; then
    log "$dst is already up to date"
  else
    install -m 0644 "$src" "$dst"
    log "installed $dst"
  fi
done
for unit in "${UNITS[@]}"; do
  [ -f "$UNIT_DIR/$unit" ] || die "expected unit $unit not found in $REPO/systemd"
done

# --- dashboard ------------------------------------------------------------
mkdir -p "$DASH_DST"
for src in "$REPO"/dash/*; do
  [ -f "$src" ] || continue
  dst="$DASH_DST/$(basename "$src")"
  mode=0644
  case "$dst" in
    *.py) mode=0755 ;;
  esac
  if cmp -s "$src" "$dst"; then
    log "$dst is already up to date"
  else
    install -m "$mode" "$src" "$dst"
    log "installed $dst"
  fi
done

# --- config (seed only; never overwrite) ----------------------------------
mkdir -p "$(dirname "$CONFIG_DST")"
if [ -e "$CONFIG_DST" ]; then
  log "keeping existing $CONFIG_DST"
else
  [ -f "$CONFIG_SRC" ] || die "missing config template $CONFIG_SRC"
  install -m 0644 "$CONFIG_SRC" "$CONFIG_DST"
  log "seeded $CONFIG_DST"
fi

# --- user manager ----------------------------------------------------------
systemctl --user daemon-reload
systemctl --user enable "${UNITS[@]}"
# restart also starts inactive units and loads upgraded code in active units.
systemctl --user restart "${UNITS[@]}"

cat <<EOF

Installed. Next:
  1. NearMic follows the system default microphone out of the box. To pin a
     specific one instead, set source = "node.name" in $CONFIG_DST (discover
     names with: wpctl status; nearmic doctor) or use the console's override.
  2. Check it:      systemctl --user status nearmic nearmic-dash
                    nearmic status
  3. Console:       http://127.0.0.1:8080/
EOF
