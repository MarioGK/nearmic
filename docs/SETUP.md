# NearMic setup — this machine

Install steps for NearMic as a per-user desktop application on this Arch
Linux x86_64 machine (PipeWire + WirePlumber, Wayland, `systemd --user`).
Everything installs under `$HOME`; no root is needed after the build
dependencies are present.

## 0. Prerequisites

Already satisfied on this machine (verified 2026-11-17):

- PipeWire + WirePlumber user session (`wpctl status` answers).
- `systemd --user` session (`systemctl --user status` answers).
- `/usr/bin/python3` (3.14) for the dashboard.
- Zig 0.14.1 at `~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig`
  — **not on PATH**; scripts find it via `$ZIG` or the pinned fallback, and
  `zig build` must be invoked with the full path.
- `git` (RNNoise sources are cloned on first use).

Only needed for the optional DeepFilterNet3 staging:
`rustup` and `cargo-zigbuild` (`cargo install cargo-zigbuild`).

## 1. Stage the engines

```sh
cd ~/Projects/nearmic

scripts/build-rnnoise.sh
```

Compiles the ten RNNoise sources for x86-64-v3 (AVX2+FMA) and stages
`third_party/rnnoise/{librnnoise.a,include/rnnoise.h}`. Clones and pins xiph
RNNoise at commit `70f1d25` into `third_party/rnnoise-src` on first use.

Optional, the shipped default engine:

```sh
scripts/build-deepfilter.sh
```

Builds libDF with the DeepFilterNet3 model **embedded** and stages
`third_party/deepfilter/libdf.a`. Without this step the binary still builds
and runs with RNNoise; with it, `engine = "deepfilter"` works out of the box.

## 2. Build and test

```sh
ZIG=~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig
$ZIG build test -Dbundle=true
$ZIG build -Doptimize=ReleaseFast -Dbundle=true
sh scripts/check-ldd.sh
```

`-Dbundle=true` links what is staged under `third_party/`. Native x86_64
only — do not pass `-Dtarget`/`-Dcpu`; the installer rejects non-x86_64
binaries. Note: `speex-dereverb` is not linked on this machine (the build
looks for a Debian-only static libspeexdsp path); `nearmic engines` lists it
as "not linked in this build". Everything else works.

## 3. Install

```sh
scripts/install-desktop.sh
```

Idempotent. Installs `~/.local/bin/nearmic`, the user units
(`~/.config/systemd/user/nearmic.service`, `nearmic-dash.service`), the
dashboard (`~/.local/share/nearmic/dash/`), seeds
`~/.config/nearmic/config.toml` (an existing config is never overwritten),
then enables and starts both units.

## 4. Point it at the real microphone

```sh
wpctl status                                   # Audio -> Sources
wpctl inspect @DEFAULT-SOURCE@ | grep node.name
```

Put that `node.name` in `~/.config/nearmic/config.toml`:

```toml
source = "alsa_input.usb-...."
engine = "deepfilter"     # or "rnnoise" for the lighter fallback
```

`source` applies the next time the daemon starts; the other keys reload
between audio blocks. Then restart and check:

```sh
systemctl --user restart nearmic
```

## 5. Verify

```sh
systemctl --user status nearmic nearmic-dash --no-pager
wpctl status                       # "NearMic" appears under Sources
nearmic status                     # engine, source, streaming, underruns
nearmic doctor                     # pipewire_library=present, daemon=running
nearmic engines
nearmic qa
scripts/bench-consistency.sh
```

Expected on this machine (all observed 2026-11-17): both units
`active (running)`; `nearmic doctor` prints `pipewire_library=present`,
`simd=sse cpu_model=znver3`, `daemon=running`; `streaming=0` until an app
actually records the NearMic source; `qa passed`; the bench gate reports
"10 json runs and 2 table runs byte-identical".

Pick **NearMic** as the microphone in the application, and turn off the
app's own noise suppression so two denoisers do not fight.

## 6. Dashboard

Open `http://127.0.0.1:8080/`. It shows CPU, memory, temperatures, the
NearMic process, its live status and config, and an input level meter. It
samples only while a browser is watching. Port override:
`NEARMIC_DASH_PORT` (then `systemctl --user edit nearmic-dash` or your own
drop-in).

## Troubleshooting

- **Journal says "SCHED_FIFO 10 not granted (PERM); running on CFS"** —
  expected on a stock session; NearMic keeps working. To actually get
  realtime, install the `realtime-privileges` package, add your user to the
  `realtime` group, and re-login. This matters for underrun-free capture at
  high load, not for basic function.
- **`nearmic doctor` says `pipewire_library=missing`** — the binary was
  built without the glibc runtime link; rebuild the ReleaseFast fallback
  and rerun `scripts/install-desktop.sh`.
- **`streaming=0` while you expect audio** — nobody is recording the
  NearMic source. Open an app that records and select NearMic; the worker
  stops computing on purpose when nobody listens.
- **Wrong microphone captured** — set `source` explicitly (step 4). An empty
  `source` grabs whichever source was default when the daemon started.
- **The dashboard first `/api` returns `{"ts": 0}`** — the sampler is idle
  by design; it fills in on the next request within a few seconds.
- **Units not found after editing them** — `systemctl --user daemon-reload`,
  then rerun `scripts/install-desktop.sh` (it does this itself).

## Uninstall

```sh
systemctl --user disable --now nearmic nearmic-dash
rm -f ~/.config/systemd/user/{nearmic,nearmic-dash}.service \
      ~/.local/bin/nearmic
rm -rf ~/.local/share/nearmic ~/.config/nearmic
systemctl --user daemon-reload
```

PipeWire itself is untouched throughout.
