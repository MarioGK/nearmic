# NearMic

A Linux virtual microphone for a voice that is too far from the mic. NearMic
is one executable that runs as a normal desktop application on a PipeWire
machine: it captures the real microphone, runs a DSP chain inside the binary,
and publishes a PipeWire source named **NearMic**. Discord, OBS and the
browser simply pick that source as the microphone. Nothing else on the
machine needs to change.

The chain that ships is DeepFilterNet3 (full-band 48 kHz, embedded in the
binary, no model file at runtime) followed by a voice post stage tuned for a
loud, close-sounding voice: a high-pass/EQ, a speech gate keyed on the
engine's own speech detector, a speech-gated gain rider, and a look-ahead
limiter. RNNoise is the lighter fallback engine; `leveler`, `dsp` and
`dsp-dereverb` are built in. Why this chain: [docs/QUALITY.md](docs/QUALITY.md).

Install steps for a clean machine: [docs/SETUP.md](docs/SETUP.md).

## Quickstart

Needs PipeWire with WirePlumber and a `systemd --user` session. Zig 0.14.1 is
expected at `~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig`
(not on PATH — say the whole path, or pass it as `$ZIG` to the scripts).

```sh
scripts/build-rnnoise.sh        # stages third_party/rnnoise/
scripts/build-deepfilter.sh     # optional, stages DeepFilterNet3
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build \
  -Doptimize=ReleaseFast -Dbundle=true -Dcpu=x86_64_v3
scripts/install-desktop.sh      # binary, user units, dashboard, config seed
```

The build pins the x86-64-v3 baseline (AVX2+FMA, what this desktop and the
staged RNNoise already use); `nearmic doctor` then reports `simd=avx2`.
One command does the whole install instead — the dashboard, both user units
and the config template are compiled into the binary:

```sh
~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig build \
  -Doptimize=ReleaseFast -Dbundle=true -Dcpu=x86_64_v3
zig-out/bin/nearmic install     # ~/.local/bin, units, dashboard, config, enable --now
```

Then point NearMic at the real microphone and check it:

```sh
wpctl status                                   # Audio -> Sources
wpctl inspect @DEFAULT-SOURCE@ | grep node.name
# put that node.name in ~/.config/nearmic/config.toml as source = "..."
nearmic doctor
systemctl --user status nearmic nearmic-dash
```

Pick **NearMic** as the microphone in the app. Turn off the noise suppressor
in Discord or the browser so two denoisers do not fight. The daemon reloads
`engine`, `mode`, `listen`, `gain_db`, `threads` and `cpu_budget` between
audio blocks, so most config edits need no restart:

```sh
nearmic status
nearmic engine rnnoise
nearmic source NODE          # switch microphone live (wpctl status lists them)
nearmic mode bypass          # raw voice, same delay
nearmic listen on            # headphones only; speakers would feed the mic
nearmic quit
```

The console has a microphone picker in the Config card: every source
PipeWire sees, one click, switched live — apps keep recording NearMic
through the switch, and the choice persists.

## The dashboard

The NearMic Console is served on `http://127.0.0.1:8080/` by the
`nearmic-dash` user unit. It is about the NearMic application, not the
machine: the daemon's CPU and memory, its live engine status, services,
config with the microphone picker, an input level meter, and the A/B test.
Python standard library only, bound to localhost. It samples only while a
page is actually open (a client asked within the last 15 s), so a closed tab
costs nothing.

The **Microphone A/B test** card records the same room twice — once through
NearMic, once from the raw configured microphone — and plays both takes back
with peak/RMS levels. A silent take gets a warning pointing at the input
meter: usually the mic is muted at the headset, or the wrong microphone is
selected in the picker. Endpoints: `/mictest/start?src=nearmic|raw`,
`/mictest/status`, `/mictest/play/<src>`.

## The benchmark

```sh
nearmic bench          # human-readable table
nearmic bench --json   # the same numbers as one JSON line
scripts/bench-consistency.sh   # determinism gate
```

`nearmic bench` scores every engine linked into the binary on a synthetic
far-field fixture generated in-process from seed 42, and prints **integer
points only**: speech and pause levels in centi-dB, the decay-tail ratio in
per-mille, latency as the engine table's algorithmic delay in samples, and
the realtime factor as a median-of-5 bucket. The table lives in
[bench/RESULTS.md](bench/RESULTS.md); candidate engines measured outside the
binary are in [bench/AI.md](bench/AI.md) and [bench/EXTERNAL.md](bench/EXTERNAL.md).

**Determinism guarantee: the same binary on the same machine prints
byte-identical output on every run.** Nothing printed is measured directly:
every number is either bit-exact arithmetic on the fixed fixture or a wide
bucket. No wall clock, core count, hostname or load reading feeds a point.
`scripts/bench-consistency.sh` enforces it — ten runs of `bench --json` and
two runs of the table mode must match byte for byte, or it fails. The engine
row set depends on what is linked into the binary (run `nearmic engines`);
each row is deterministic.

`zig build bench` regenerates `bench/RESULTS.md` after a deliberate DSP
change; a score that moved was earned, a score that flickers between runs is
a bug.

## What the chain does

The neural engine returns clean but quiet speech. The post stage makes it
loud and close without pumping the room: the gain rider lifts only while
speech is present (2 s window, up to +12 dB, +9 dB trim), a 12 dB gate fades
the residual noise between phrases, and a limiter with 256 samples of
look-ahead (-2 dBFS ceiling) catches peaks before they reach the output, so
the voice can be loud without flat-topped popping. The default EQ
`hp:80,ls:230:4,pk:1300:0.9:-3,hs:6500:3` was fitted against the long-term
spectrum of close speech; `NEARMIC_EQ` replaces it. Design and measurements:
[docs/QUALITY.md](docs/QUALITY.md).

## Limits

This will not turn a microphone at two meters into a microphone on the chin.
It makes the voice louder, steadier and less hissy and takes some of the room
bloom out; the remaining distance cue is acoustic, and the physical levers
(mic closer, aimed at the mouth, absorption near the talker) still win.
