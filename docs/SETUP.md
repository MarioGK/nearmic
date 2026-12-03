# NearMic setup — this machine

Install steps for NearMic as a per-user desktop application on this Arch
Linux x86_64 machine (PipeWire + WirePlumber, Wayland, `systemd --user`).
Everything installs under `$HOME`; no root is needed after the build
dependencies are present.

## 0. Prerequisites

Already satisfied on this machine (verified 2026-11-23):

- PipeWire + WirePlumber user session (`wpctl status` answers).
- `systemd --user` session (`systemctl --user status` answers).
- `/usr/bin/python3` (3.14) for the dashboard.
- Zig 0.14.1 at `~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig`
  — **not on PATH**; scripts find it via `$ZIG` or the pinned fallback, and
  `zig build` must be invoked with the full path.
- `git` (RNNoise sources are cloned on first use).
- `cmake` and `gcc` 16.2 (the optional FastEnhancer staging).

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

Optional, the low-delay engine:

```sh
scripts/build-fastenhancer.sh
```

Builds [faster-enhancer.c](https://github.com/kdrkdrkdr/faster-enhancer.c)
(the int8 C runtime for FastEnhancer-Medium, 48 kHz) with cmake and gcc and
stages `third_party/fastenhancer/`. The weights are embedded in the binary.
With it, `engine = "fastenhancer"` adds 26.7 ms of delay against 45.3 ms for
DeepFilterNet3, at about 0.9 ms of CPU per 6.7 ms frame on this machine. It
needs AVX2, FMA and F16C; `nearmic engines` says so when the CPU lacks them.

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

## 4. Microphone choice

NearMic follows the system default microphone by default: `source` ships
empty, the daemon resolves the default at start and re-checks it while it
runs, so plugging a headset or `wpctl set-default` is picked up live.

To pin a specific input instead, find its `node.name` and put it in
`~/.config/nearmic/config.toml`:

```sh
wpctl status                                   # Audio -> Sources
wpctl inspect @DEFAULT-SOURCE@ | grep node.name
```

```toml
source = "alsa_input.usb-...."
engine = "deepfilter"     # or "rnnoise" for the lighter fallback
```

A config edit applies the next time the daemon starts; the other keys reload
between audio blocks. Live instead of on restart: `nearmic source NODE` pins,
`nearmic source default` clears back to following (the console's override
checkbox does the same). Then restart and check:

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
nearmic latency low|normal     # live; watch latency_ms and underruns
scripts/bench-consistency.sh
```

Expected on this machine (all observed 2026-11-23): both units
`active (running)`; `nearmic doctor` prints `pipewire_library=present`,
`simd=avx2 cpu_model=znver3`, `daemon=running`; `streaming=0` until an app
records the NearMic source or the monitor is on; `qa passed`; the bench gate
reports "10 json runs and 2 table runs byte-identical"; `nearmic status`
shows `latency=low`, `reserve=512`, `cycle=256`, `cpu_budget=0.60` and
`underruns=0`.

Pick **NearMic** as the microphone in the application, and turn off the
app's own noise suppression so two denoisers do not fight.

## 6. Dashboard

Open `http://127.0.0.1:8080/`. The first card is the **Live test**: a
FastEnhancer on/off switch, **Hear it live** (plays the processed voice to
the default output device; headphones only), Processed / Raw / Mute, and Low
latency / Normal. The big number is NearMic's delay, with the engine, the
output reserve and the PipeWire cycle under it, and PipeWire's own figures
for the path to the microphone and to the apps or headphones in the total
line. Every switch lands within one audio block, and raw keeps the engine's
delay, so you can flip it while you talk. The other cards show CPU, memory,
the engine state, both level meters, the services and the config with the
microphone picker. It samples only while a browser is watching (and its
output meter keeps the daemon streaming meanwhile). Port override:
`NEARMIC_DASH_PORT` (then `systemctl --user edit nearmic-dash` or your own
drop-in).

## Troubleshooting

- **Journal says "SCHED_FIFO 10 not granted (PERM); running on CFS"** —
  expected on a stock session; NearMic keeps working. To actually get
  realtime, install the `realtime-privileges` package, add your user to the
  `realtime` group, and re-login. This matters for underrun-free capture at
  high load, not for basic function.
- **Journal says "SCHED_FIFO 10 not granted (RLIMIT_RTTIME is 0)"** —
  `rtkit-daemon` is running. PipeWire then lowers RLIMIT_RTTIME to 0 in its
  clients, and the kernel kills a process whose realtime thread is caught
  running. NearMic keeps its PipeWire threads out of realtime for that
  reason and works normally; it just cannot run its worker at `SCHED_FIFO`.
- **The service restarts every minute (`code=killed, status=9/KILL`), or a
  second after an app starts recording** — a realtime thread under
  RLIMIT_RTTIME 0. Not a crash: there is no core and nothing else in the
  journal. Check that the installed binary is the current one
  (`cmp zig-out/bin/nearmic ~/.local/bin/nearmic`, then
  `systemctl --user restart nearmic`); builds before 2026-11-23 let PipeWire
  run their callbacks at realtime priority and die this way while
  `rtkit-daemon` runs.
- **`underruns` climbs in the dashboard** — the worker is missing its
  deadline. Switch latency to Normal, or give the worker realtime priority
  (above).
- **`nearmic doctor` says `pipewire_library=missing`** — the binary was
  built without the glibc runtime link; rebuild the ReleaseFast fallback
  and rerun `scripts/install-desktop.sh`.
- **`streaming=0` while you expect audio** — nobody is recording the
  NearMic source. Open an app that records and select NearMic; the worker
  stops computing on purpose when nobody listens.
- **Wrong microphone captured** — pin it with `nearmic source NODE` (step 4).
  An empty `source` follows the system default, re-checked while the daemon
  runs.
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
