# AGENTS.md — NearMic desktop application

This file is the contract for an agent working in this repository and for the
maintainer of this machine. Read it before changing the build, the DSP chain,
the user units or the benchmark.

NearMic is a **local desktop application**, not an appliance. It runs on this
Arch Linux x86_64 machine (PipeWire + WirePlumber, Wayland, `systemd --user`)
as one ordinary per-user process.

## Goal

Make the voice picked up by a real microphone sound close and clean, and hand
it to applications as a virtual PipeWire source:

```
real microphone (any PipeWire source)
  -> nearmic-capture (PipeWire capture stream, mono F32 48 kHz)
  -> NearMic worker: DeepFilterNet3 (default) or RNNoise fallback
     + voice post (high-pass/EQ, speech gate, gain rider, look-ahead limiter)
  -> NearMic source: node.name "nearmic" ("NearMic" in wpctl)
  -> Discord / OBS / browser picks "NearMic" as the microphone
```

Optional listen path (`listen = true`, headphones only): the processed voice
also plays on the default sink through the `nearmic-listen` stream
(`src/c/pw_glue.c`).

The DSP chain — engine plus voice post — lives entirely inside the NearMic
binary. NearMic never manages PipeWire, never writes system files and never
needs root. It never captures itself, and `nearmic-listen` never feeds the
capture side, so there is no feedback loop.

NearMic sets itself as the default PipeWire source while it runs and restores
the previous default on quit, unless `NEARMIC_NO_DEFAULT=1` is set
(`src/app.zig`). A running daemon is controlled through the Unix socket
`/tmp/nearmic-$UID.sock` (`src/app.zig`, `socketPath`): `nearmic status`,
`engine`, `gain`, `mode`, `listen`, `quit`.

## Toolchain

Zig 0.14.1 is pinned at `~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig`
and is **not on PATH**. Two ways to use it:

```sh
# directly, for zig build:
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build test -Dbundle=true

# or through $ZIG, which every script in scripts/ honors:
ZIG=~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig scripts/build-rnnoise.sh
```

Every staging script resolves the compiler the same way: `$ZIG`, then `zig`
on PATH, then the pinned copy (`scripts/build-rnnoise.sh`,
`scripts/build-deepfilter.sh`).

Vendored C sources: `third_party/rnnoise-src` (RNNoise, xiph commit
`70f1d25`, cloned on first use) and the DeepFilterNet checkout under
`~/.local/share/nearmic-tools/DeepFilterNet`. `third_party/` is git-ignored;
staged archives are never committed.

## Build

Native x86_64 only. Stage RNNoise first, optionally DeepFilterNet3, then
build:

```sh
scripts/build-rnnoise.sh
# optional, needs rustup and cargo-zigbuild; stages the DeepFilterNet3 model
# into the static library so no model file is needed at runtime
scripts/build-deepfilter.sh

~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build test -Dbundle=true -Dcpu=x86_64_v3
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build -Doptimize=ReleaseFast -Dbundle=true -Dcpu=x86_64_v3
```

`-Dcpu=x86_64_v3` pins the AVX2+FMA baseline (this machine is znver3; the
staged RNNoise is already built for it). `nearmic doctor` reports `simd=avx2`
on that build. Regenerate the bench with the same flag:
`zig build bench -Dbundle=true -Dcpu=x86_64_v3`.

- `scripts/build-rnnoise.sh` compiles the ten RNNoise sources for x86-64-v3
  (AVX2+FMA) and stages `third_party/rnnoise/{librnnoise.a,include/rnnoise.h}`.
- `scripts/build-deepfilter.sh` builds libDF (C API + tract) as
  `third_party/deepfilter/libdf.a` with the DeepFilterNet3 model embedded.
- `-Dbundle=true` links whatever is staged under `third_party/`; either neural
  backend is enough for a bundle (`build.zig`, `findBundle`).
- `speex-dereverb` links only when `/usr/lib/x86_64-linux-gnu/libspeexdsp.a`
  exists (a Debian path). It does not exist on this machine, so
  `nearmic engines` reports it as "not linked in this build".
- `zig build bench` rewrites `bench/RESULTS.md` from a fresh bench run (via
  the `nearmic-bakeoff` helper). Never edit that file by hand.
- `sh scripts/check-ldd.sh` asserts the release binary links nothing beyond
  the C library, libm, libdl, libpthread and libgcc_s.

## Install

Two equivalent ways, both idempotent, per-user, no root:

```sh
zig-out/bin/nearmic install     # everything is inside the binary
scripts/install-desktop.sh      # from the repository tree
```

`nearmic install` (and its alias `nearmic setup`) carries the dashboard, both
user units and the config template compiled into the binary
(`build.zig` embeds `dash/`, `systemd/` and `config/nearmic-config.toml` via
the `nearmic_assets` module), so the built executable alone can install the
whole stack. Either way the install is:

| Source | Destination |
| --- | --- |
| `zig-out/bin/nearmic` | `~/.local/bin/nearmic` |
| `systemd/nearmic.service`, `systemd/nearmic-dash.service` | `~/.config/systemd/user/` |
| `dash/*` | `~/.local/share/nearmic/dash/` |
| `config/nearmic-config.toml` | `~/.config/nearmic/config.toml` (seeded once, **never overwritten**) |

then `systemctl --user daemon-reload` and `enable --now` on both units. A
fresh config seed pins `source` to the current default microphone when one is
detectable, so the first start does not race PipeWire. The script refuses
anything that is not an x86_64 ELF binary, so a stale cross build in
`zig-out/` cannot land in PATH.

## Units and runtime

- `nearmic.service` — `Type=simple`, `ExecStart=%h/.local/bin/nearmic run`,
  `Restart=always`, `RestartSec=2`, `Wants`/`After=pipewire.service`,
  `WantedBy=default.target`. NearMic only needs PipeWire to be up first; it
  never manages it.
- `nearmic-dash.service` — runs the dashboard with `/usr/bin/python3`,
  `Restart=always`, `RestartSec=5`.
- Realtime: the DSP worker asks for `SCHED_FIFO` 10 itself (`src/rt.zig`).
  Without an RLIMIT_RTPRIO the kernel refuses and NearMic keeps working on
  plain CFS, noting it in the journal ("SCHED_FIFO 10 not granted (PERM);
  running on CFS"). Install the `realtime-privileges` package and re-login to
  actually get realtime. `LimitRTPRIO=95` in the unit is clamped to the
  session's hard limit, so it is inert on a stock desktop.
- The worker stops computing while no application is recording the NearMic
  source; `nearmic status` then shows `streaming=0`. That is by design, not a
  fault.

## Config reference

`~/.config/nearmic/config.toml` (template: `config/nearmic-config.toml`).
`engine`, `mode`, `listen`, `gain_db`, `threads` and `cpu_budget` are picked
up between audio blocks while `nearmic run` is up — most changes need no
restart. A bad edit is ignored and the previous values stay in effect.
`source` switches live too, without dropping the virtual mic:
`nearmic source NODE` (or the picker in the console) rebuilds only the
capture stream, keeps every app recording NearMic connected, and persists
the choice to config.toml. Unknown node names are rejected — a retarget
PipeWire cannot match would fall back to the default source, which is
NearMic itself.

| Key | Default | Meaning |
| --- | --- | --- |
| `profile` | `"desktop"` | The only profile. Machine budget: 2 DSP threads, 0.25 CPU ceiling (`src/config.zig`). |
| `engine` | `"deepfilter"` | DeepFilterNet3, full-band 48 kHz, bundled in the binary. `rnnoise` is the lighter fallback; `leveler`, `dsp`, `dsp-dereverb` are the built-in Zig engines. `nearmic engines` lists what this binary can run. |
| `mode` | `"suppress"` | `suppress`, `bypass` (raw voice, same delay) or `mute`. |
| `listen` | `false` | Play the processed voice to the default sink. Headphones only. |
| `gain_db` | `0` | Makeup gain after the engine. Leave 0 for `deepfilter`; the voice post chain levels speech on its own. |
| `source` | `""` | PipeWire `node.name` of the real microphone. Empty means whichever source was default when the daemon started; set it explicitly to avoid racing PipeWire on startup. |
| `threads` | profile (2) | Explicit line overrides the profile. `0` means every core, capped at `nproc`. |
| `cpu_budget` | profile (0.25) | Fraction of the machine the worker may use. Ceiling, not a spin. |

Voice post tuning knobs (environment, `src/voice.zig`): `NEARMIC_EQ`
(default `hp:80,ls:230:4,pk:1300:0.9:-3,hs:6500:3`), `NEARMIC_NO_GATE`,
`NEARMIC_GATE_DB`, `NEARMIC_GATE_HOLD_MS`, `NEARMIC_GATE_RELEASE_MS`,
`NEARMIC_TRIM_DB`, `NEARMIC_LIFT_DB`, `NEARMIC_LVL_SLOW_S`,
`NEARMIC_LVL_TARGET_DB`. Design notes: [docs/QUALITY.md](docs/QUALITY.md).

## Dashboard

The NearMic Console is a local page on `http://127.0.0.1:8080/`, about the
NearMic application rather than the machine: the daemon's CPU and memory,
its engine state, services, config with the live microphone picker, an input
level meter, and the A/B mic test.

- Source: `dash/nearmic-dash.py` and `dash/index.html`, installed to
  `~/.local/share/nearmic/dash/`. Python standard library only.
- Endpoints: `/` (page), `/api` (JSON snapshot, incl. the `sources` picker
  list), `/levels` (input meter), `/source/set?name=NODE` (live microphone
  switch), and the microphone A/B test: `/mictest/start?src=nearmic|raw`,
  `/mictest/status`, `/mictest/play/<src>` (two 5 s takes — processed vs raw —
  played back in the browser; one recording at a time, the raw take needs a
  configured `source`).
- Bound to 127.0.0.1 only; port override with `NEARMIC_DASH_PORT`.
- Idle by default: it samples only while a client asked for data in the last
  15 s, and the meter (a `pw-record` tap) runs only then. The first `/api`
  hit right after boot returns `{"ts": 0}`; the next one returns data.

## Benchmark and determinism

`nearmic bench` is the deterministic engine benchmark. **Contract: the same
binary on the same machine prints byte-identical output on every run.**
Everything that feeds a printed number is (`src/bench.zig`):

- a fixed fixture: seed-42 PRNG far-field microphone plus a deterministic
  impulse — no wall clock, no `/proc/cpuinfo`, no core count, no hostname;
- every quality float rounded exactly once, to centi-dB or per-mille, and
  the gates read only those integers;
- latency is the engine-table algorithmic delay in samples, never measured;
- the only timed quantity is the realtime factor, and only its median-of-5
  bucket (edges 0.50 and 2.00) is printed.

The engine row set is linkage-dependent (what this binary can run); each row
is deterministic. Current machine output: [bench/RESULTS.md](bench/RESULTS.md).

```sh
scripts/bench-consistency.sh   # gate: 10 runs of `bench --json` + 2 table
                               # runs must all be byte-identical
```

Any change that makes a printed number depend on timing, load or machine
state breaks the contract and the gate. If a DSP change moves a score, that
is expected; regenerate the table with `zig build bench` and say so.

## Verification commands

Everything below was run and passed on this machine on 2026-11-17.

```sh
# build and test (Zig 0.14.1 is not on PATH; use the pinned path)
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build test -Dbundle=true
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build -Doptimize=ReleaseFast -Dbundle=true
sh scripts/check-ldd.sh

# determinism gate
scripts/bench-consistency.sh

# install and run
scripts/install-desktop.sh
systemctl --user status nearmic nearmic-dash --no-pager

# PipeWire graph
wpctl status                          # "NearMic" must appear under Sources
nearmic status                        # engine, source, streaming, underruns
nearmic doctor                        # config path, pipewire_library, simd, daemon
nearmic engines                       # what this binary can run
nearmic qa                            # gate suite; exits non-zero on failure

# dashboard
curl -s http://127.0.0.1:8080/api | head -c 300
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/
```

Expected: both units `active (running)`; `nearmic doctor` prints
`pipewire_library=present` and `daemon=running`; `nearmic status` shows the
configured source and `underruns=0`. `streaming=0` until an app records the
NearMic source. If `pipewire_library=missing`, rebuild the glibc fallback and
reinstall.

## Repo layout

| Path | Purpose |
| --- | --- |
| `src/` | Zig sources: `app.zig` (daemon, socket, PipeWire glue), `bench.zig`, `config.zig`, `voice.zig` (post chain), `engines.zig`, `dsp.zig`, `asrc.zig`, `rt.zig`, `install.zig`, `qa.zig`, `main.zig` (CLI) |
| `src/c/` | C glue: `pw_glue.c` (PipeWire streams), `rnnoise_eng.c`, `dpdf_eng.c`, `speex_eng.c` |
| `third_party/` | Staged static libraries and sources; git-ignored, never committed |
| `scripts/build-rnnoise.sh` | Stage RNNoise for x86-64-v3 into `third_party/rnnoise/` |
| `scripts/build-deepfilter.sh` | Stage DeepFilterNet3 (libDF) into `third_party/deepfilter/` |
| `scripts/bundle.sh` | Stage everything (RNNoise, DPDFNet, FFTW) in one go |
| `scripts/install-desktop.sh` | Per-user installer: binary, units, dashboard, config seed |
| `scripts/bench-consistency.sh` | Bench determinism gate (10 JSON + 2 table runs) |
| `scripts/check-ldd.sh` | Assert the release binary's dynamic link surface |
| `scripts/patches/` | The DeepFilterNet patch (embedded model, parallel ERB decoder, `DF_THREADS`) |
| `systemd/` | `nearmic.service`, `nearmic-dash.service` (user units) |
| `config/nearmic-config.toml` | Config template seeded by the installer |
| `dash/` | NearMic Console: `nearmic-dash.py`, `index.html` |
| `bench/` | `RESULTS.md` (generated: `zig build bench`), `AI.md`, `EXTERNAL.md` (candidate measurements) |
| `docs/` | `SETUP.md` (install), `QUALITY.md` (engine analysis and voice post design) |
| `build.zig` | Build definition; `-Dbundle=true` links `third_party/` |

## Working agreements

- Before reporting any change as done, run and pass, in this order:
  `zig build test -Dbundle=true`, the ReleaseFast build, and
  `scripts/bench-consistency.sh`. After a DSP change also run `nearmic qa`.
- Never commit secrets, private keys or tokens, and never commit anything
  under `third_party/` — it holds large staged archives and cloned sources.
- Keep `nearmic bench` deterministic: a printed integer may come only from
  the fixed fixture or a bucket, never from a measurement.
- Build native x86_64 only. The installer rejects other ELF machines, and
  this desktop is the only target.
- Fix what is broken before reporting back; prefer running a verification
  command over asking a question it would answer.
