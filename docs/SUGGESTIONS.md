# NearMic desktop — ranked product suggestions

Scope: the desktop refactor — NearMic as a local PipeWire client on this
Arch/Omarchy machine (PipeWire 1.6.9, WirePlumber 0.5.18, Wayland),
DeepFilterNet3 engine with RNNoise fallback and the voice post chain in the
binary, the Console on localhost, a deterministic `nearmic bench`. Ranked by
impact-to-effort. Every code claim cites the tree; every machine claim names
the command I ran this session.

Snapshot: this reviews the **uncommitted working tree on top of `6444e44`**
(git status shows the old appliance tree gone and the new `dash/`, `config/`,
`systemd/`, `scripts/` layout), read on 2026-11-17. The refactor landed
several pieces *while this review was running* — the deterministic bench
(`src/bench.zig:8`-34, CLI at `src/main.zig:181`-198), the determinism gate
`scripts/bench-consistency.sh` (10 JSON runs + 2 table runs, byte-identical),
the desktop dashboard port (`dash/nearmic-dash.py` binds `127.0.0.1:8080`,
:334), the user units (`systemd/nearmic.service`,
`systemd/nearmic-dash.service`), the per-user installer
`scripts/install-desktop.sh`, and x86_64 DeepFilterNet staging
(`scripts/build-deepfilter.sh:26`, `TRIPLE="x86_64-unknown-linux-gnu"`).
None of that is re-proposed below.

## What I verified on this machine (2026-11-17)

| Fact | Command | Result |
| --- | --- | --- |
| Zig 0.14.1 toolchain | `ls ~/.local/share/nearmic-tools/zig-x86_64-linux-0.14.1/zig` | present (also the `PINNED_ZIG_DIR` in `scripts/build-deepfilter.sh:27`) |
| Vendored engines | `ls third_party/deepfilter third_party/rnnoise` | `libdf.a` (172 MB), `librnnoise.a` (15 MB) + include; git-ignored (`git check-ignore third_party/rnnoise`) |
| Realtime grants | `pacman -Q rtkit` / `pacman -Q realtime-privileges` / `id \| grep realtime` | rtkit not installed; realtime-privileges not installed; user not in a realtime group |
| PipeWire scheduling | `ps -eLo cls,rtprio,comm \| grep -Ei 'pipewire\|wireplumber'` | all threads `TS`, no rtprio |
| Graph quantum | `pw-metadata -n settings 0 clock.force-quantum` | `value:'0'` (not forced) |
| Default source today | `wpctl status` | `G522 LIGHTSPEED ... Mono` is the default; app `hex` captures from it |
| Bar/tray host | `which waybar`, `pgrep -c waybar`, `ls /usr/bin \| grep -E '^(waybar\|hyprpanel\|nwg-panel\|...)$'` | no waybar installed, no bar process running |
| EasyEffects | `which easyeffects` | `/usr/bin/easyeffects` installed |
| Arch zig package | `pacman -Si zig` | `extra/zig 0.17.0-1` (project pins 0.14.1) |
| Audio stack | `pacman -Q wireplumber pipewire` | 0.5.18-1, 1:1.6.9-1 |
| DeepFilterNet source | `git -C ~/.local/share/nearmic-tools/DeepFilterNet log --oneline -1` | `7b14b89`, matches the REV pinned in `scripts/build-deepfilter.sh:14` |
| AUR packaging | `find . -name 'PKGBUILD*' -not -path './.git/*'` | none in the tree |

Not run this session: `zig build` / `zig build test`, the binaries, and the
release pipeline (claims below about the release workflow are read from
`.github/workflows/release.yml`, not executed).

---

## 1. Make apps pick `nearmic` automatically — default-source switching, priority, EasyEffects

**Effort: small. Impact: high.** This is the product: a virtual mic nobody
re-picks per app.

What exists: on daemon start, NearMic remembers the previous default by
parsing `wpctl status` (`src/app.zig:534`), sets itself default with
`wpctl set-default <node>` (`src/app.zig:558`, called at
`src/app.zig:650`), and restores the old default on quit
(`src/app.zig:662`-663). `NEARMIC_NO_DEFAULT` opts out (`src/app.zig:648`).
The published source is a proper `Audio/Source` named `nearmic`
(`src/c/pw_glue.c:345`).

Still missing on a desktop:

- The opt-out is an environment variable, not a config key, and there is no
  runtime toggle — `nearmic default on|off` does not exist (checked:
  no `"default"` subcommand in `src/main.zig`). `mode`/`listen`/`engine`/
  `gain` are already live commands over the control socket
  (`src/main.zig:259` and the `liveOrSave` pattern); default-source should
  join them, plus a `default_source = true` key in the config template
  (`config/nearmic-config.toml`, seeded by `scripts/install-desktop.sh`).
- WirePlumber re-runs default-node election whenever the physical mic
  replugs or changes profile; a stream source with no `priority.session`
  loses to device sources. There is none today (checked: no
  `priority.session` anywhere in `src/`). Set a high
  `node.priority.session` — and `node.icon-name` — in the source properties
  block at `src/c/pw_glue.c:345` so nearmic is *re*-elected, not just
  elected once at startup.
- EasyEffects interop (installed here: `/usr/bin/easyeffects`): with nearmic
  as the default source, EE's input pipeline inserts itself after nearmic and
  you get double denoising — the exact failure mode the usage text warns
  about for apps ("Turn off the noise suppressor inside Discord or the
  browser. Two denoisers fight.", `src/main.zig:34`). Support and detect two
  orders: (a) mic → nearmic → apps with EE input off; (b) mic → nearmic →
  EasyEffects → apps with
  `NEARMIC_NO_DEFAULT=1` so EE's source is what apps pick. `nearmic doctor`
  already prints a status block (`src/main.zig:224`); extend it to look
  for an `easyeffects` capture stream linked to `nearmic:` (one
  `pw-link -o` call) and warn.

First step: the config key + live command; then `priority.session`.

## 2. Turn realtime on for real — and stop `nearmic setup` from undoing it

**Effort: small. Impact: high.** The board's "robotic microphone" postmortem
was scheduling, not DSP: non-RT graph threads missing ~4 cycles/s, each a
3-4 ms hole (AGENTS.md, 24/7 policy). This desktop is in exactly that state
right now:

- Nothing grants realtime: rtkit is not installed, `realtime-privileges` is
  not installed, the user is in no realtime group (all verified above), and
  PipeWire/WirePlumber threads run `TS` with no rtprio.
- The new user unit carries `LimitRTPRIO=95`
  (`systemd/nearmic.service:19`) but its own comment block (:13-18) says
  the user manager clamps this to the session's hard limit — i.e. it is
  **inert on a stock desktop** until `realtime-privileges` (plus group
  membership and a re-login) or an equivalent is installed. NearMic's
  worker asks for SCHED_FIFO 10 itself (`src/rt.zig:11`-13, `promote`) and
  degrades to CFS silently when refused.
- Divergence: `nearmic setup` (the binary's self-installer) still writes its
  own unit — `Restart=on-failure`, no limits (`src/install.zig:22`-36,
  ExecStart at :29) — over the same
  `~/.config/systemd/user/nearmic.service` path that
  `scripts/install-desktop.sh` installs the better repo unit to. One
  `nearmic setup` after install silently drops the limits and the restart
  policy. Make `serviceText` match `systemd/nearmic.service` byte-for-byte,
  or have setup detect the installed unit and leave it alone (the AGENTS
  "do not run nearmic setup after apply-appliance" problem again).

Do this:

1. Document (and PKGBUILD-depend on, §4) `realtime-privileges`: install,
   add the user to the `realtime` group, re-login. Alternatively install
   `rtkit` — PipeWire 1.6.9 uses it directly, which also fixes the graph
   threads being `TS`; NearMic's own `LimitRTPRIO` path works with
   `realtime-privileges` and needs no daemon.
2. Fix the `install.zig` unit divergence above.
3. Prefer per-stream latency over a global quantum: nothing forces one
   today (`clock.force-quantum` → `value:'0'`, verified), and the board's
   global 128-frame fix is rightly gone. Set
   `node.latency = "256/48000"` on the capture and source streams in
   `src/c/pw_glue.c` (props near :325 and :345) so NearMic's own path
   stays tight without taxing every other stream on a shared desktop.
4. Make `nearmic doctor` print scheduling truth (worker `cls,rtprio`, like
   `ps -eLo cls,rtprio,comm | grep nearmic`) so "no RT" is visible rather
   than silent.

## 3. Console: control endpoints, engine A/B toggle, bench-score history

**Effort: medium. Impact: high.** The desktop port is done (see snapshot);
the page is still read-only. The handler is GET-only
(`dash/nearmic-dash.py:307`-327: `/`, `/api`, `/levels`), while the daemon's
control socket (`/tmp/nearmic-<uid>.sock`, `src/app.zig:74`-76;
`sendCommand`, `src/app.zig:683`) already accepts `engine`, `gain`, `mode`,
`listen` lines.

- **POST endpoints**: add `do_POST` for `/api/engine`, `/api/mode`,
  `/api/gain` that write one line to the socket and return the reply —
  a ~15-line addition next to `do_GET`. The page already renders engine,
  mode, delay, underruns and rates (`dash/index.html:147`-155), so the
  buttons have somewhere to live.
- **Engine A/B toggle**: `nearmic engine NAME` already hot-switches the
  running daemon (`src/main.zig:144`-156, `liveOrSave`). Give the
  page two named slots (localStorage) and one big switch button; deepfilter
  vs rnnoise listening tests become one click, which is the only realistic
  way users will ever compare them live.
- **Bench-score history**: `nearmic bench --json` exists and is gated
  byte-identical (`src/main.zig:181`-198; `scripts/bench-consistency.sh`).
  Nothing consumes it yet. Append each run's JSON to
  `~/.local/share/nearmic/bench-history.jsonl` (the share dir helper is
  `src/weights.zig:17`) — from the dashboard's POST handler or a tiny
  `nearmic bench --json >> ...` cron — and chart the series (per-engine
  points over time, plus `overall_total`) in `index.html` with vanilla JS;
  the page has no dependencies today. This is what makes the deterministic
  bench a product feature instead of a CI artifact.
- While there: `/api` currently reports `nearmic.service` state only via
  `unit_detail` (`dash/nearmic-dash.py:187`-196); include the daemon's
  `streaming=` and `underruns=` keys (already parsed by `status_kv`,
  :142-154, from `src/app.zig:211`) in the header pills so a dead mic is
  visible without scrolling.

## 4. Packaging: AUR PKGBUILD, and a release binary that matches CI's promises

**Effort: medium. Impact: high.** `scripts/install-desktop.sh` is a good
per-user installer, but "one binary, Linux and PipeWire" still has no
distro install path, and the release pipeline has three concrete holes.

- **`nearmic-bin` PKGBUILD**: the release workflow uploads
  `nearmic-linux-x86_64` + `SHA256SUMS` (`.github/workflows/release.yml`,
  last step). Built on an Ubuntu runner, its glibc is older than Arch's, so
  it runs here. Verify the sha256 in `package()`, install to `/usr/bin`,
  and install the desktop entry the self-installer writes
  (`src/install.zig:38`-48) into `/usr/share/applications`.
- **`nearmic` source PKGBUILD**: Arch's zig is 0.17.0 (`pacman -Si zig`,
  verified) while the project pins 0.14.1 — fetch the 0.14.1 tarball in
  `prepare()` (the same one `ci.yml` downloads) instead of
  `makedepends=(zig)`. DeepFilterNet needs rust + cargo-zigbuild
  (`scripts/build-deepfilter.sh` documents this); either vendoring that in
  the PKGBUILD or shipping the bundle-less build (dsp engines + RNNoise via
  `scripts/build-rnnoise.sh`) is a legitimate first cut.
- **Speex is silently lost on Arch**: `build.zig:175` probes only Debian's
  `/usr/lib/x86_64-linux-gnu/libspeexdsp.a` (linked verbatim at
  `build.zig:199`); Arch puts it in `/usr/lib`. A source build here ships
  without `speex-dereverb` and nothing warns. Probe both paths, or use
  pkg-config.
- **Release consistency**: `ci.yml:35`-36 runs the bench determinism gate,
  but `release.yml` never runs `scripts/bench-consistency.sh` on the actual
  release binary — the one place the row set includes DeepFilterNet3. And
  the deepfilter link needs `libgcc_s` (`build.zig:209`-215,
  `linkSystemLibrary("gcc_s")`) while `scripts/check-ldd.sh`'s allowlist
  (lines 4-11) covers only vdso/ld/libc/libm/libpthread/libdl — read as
  written, `sh scripts/check-ldd.sh` in the release "Test and build" step
  would fail the first deepfilter-bundled release. Not run here — flagged
  from reading both files; fix the allowlist or link `libgcc_eh` statically
  before tagging.

## 5. Latency/quality presets, and promote the env knobs to config

**Effort: small. Impact: medium.** `Profile` is now a lone `desktop`
(`src/config.zig:6`) with defaults `engine = "deepfilter"`, 2 threads,
budget 0.25 (`src/config.zig:46`, `:70`-71). What users actually want to
choose is a trade-off, and every ingredient already exists in the engine
catalog (`src/engines.zig:21`-32):

| preset | engine | algo delay | character |
| --- | --- | --- | --- |
| low-latency | `dsp-dereverb` | 1 hop (:24) | ~5.3 ms, light CPU |
| balanced | `rnnoise` | 480 samples (:29) | ~10 ms, classic denoise |
| max-quality | `deepfilter` | 1440 samples (:30) | ~30 ms, best cleanup |

A `preset = "..."` key that renders to engine + gain + threads + budget
(and `mode`) in one edit, hot-reloaded like the existing keys, plus
`nearmic status` already printing `delay_samples` (`src/app.zig:211`) so
the tray/dashboard can show the real number.

The enabler: the voice-post tuning surface is environment-variables-only,
read once at init — `NEARMIC_EQ`, `NEARMIC_TRIM_DB`, `NEARMIC_LIFT_DB`,
`NEARMIC_LVL_SLOW_S`, `NEARMIC_LVL_TARGET_DB` (`src/voice.zig:39`-66), the
deepfilter attenuation `NEARMIC_DF_ATTEN_DB` (`src/engines.zig:314`-315),
and `NEARMIC_NO_POST` (`src/engines.zig:371`). The bench has to scrub
exactly this list to stay deterministic (`pinEnv`,
`src/bench.zig:236`-245) — which is the proof that they matter and are
easy to get wrong. Promote them to config keys on the existing hot-reload
path and presets can differ in gate/EQ, not just engine.

## 6. Per-application routing into nearmic

**Effort: medium. Impact: medium.** The complement to §1: keep the hardware
mic (here the G522, today's default) as the global default and route only
chosen apps — Discord, OBS, the browser — into nearmic. WirePlumber 0.5
(0.5.18 verified) applies `target.object` to streams matched on
`application.name`/`media.name` via a
`~/.config/wireplumber/wireplumber.conf.d/` fragment. NearMic should own
the plumbing: `nearmic route add <app-pattern>` writes the fragment and
reloads WirePlumber (the binary already shells out to `wpctl`,
`src/app.zig:561`), `nearmic route list/rm` manages it, and doctor warns
when a routed app is not running. Without the helper, users must learn
WirePlumber rule syntax by hand; with it, §1's `NEARMIC_NO_DEFAULT` mode
becomes the streamer-friendly configuration instead of a footgun.

## 7. Tray / Waybar quick control

**Effort: medium (module+script) / large (SNI tray). Impact: medium.**
Verified: no waybar is installed or running on this Omarchy desktop
(`which waybar` → not found; `pgrep -c waybar` → 0), so do not make waybar
a hard dependency. The control plane already exists — the daemon's socket
(`/tmp/nearmic-<uid>.sock`, `src/app.zig:74`-76) speaks `mode`, `engine`,
`gain`, `listen`, `status` (`sendCommand`, `src/app.zig:683`).

- Minimal (recommended first): ship `scripts/nearmic-waybar.sh` that prints
  waybar JSON from `nearmic status` — engine, mode, `streaming`,
  `underruns` — and toggles `nearmic mode` on click, plus a commented
  module snippet for the user's waybar config. A Hyprland keybind calling
  `nearmic mode suppress|bypass` is the zero-dependency variant and belongs
  in the README next to the existing CLI list (`src/main.zig:29`-30).
- Full tray: a StatusNotifierItem icon needs D-Bus/SNI — real work next to
  a stdlib-only project. Do it only after §3's dashboard covers the same
  toggles in the browser.
- Feedback for either: `mako`/`dunst` notification on engine switch is one
  `notify-send` in the toggle script.

## 8. Microphone noise-profile tuning on real recordings

**Effort: large. Impact: medium.** Every quality number in the tree is
fitted to a synthetic fixture — `makeFarMic`'s fixed-PRNG harmonics+echoes
(`src/bench.zig:47`-87, seed 42 at :53), with the bench header saying
plainly "Nothing here is a recording" (`src/bench.zig:383`). The voice-post
EQ/gate defaults plus the env knobs (§5) are the only per-mic tuning
surface today.

Proposal — `nearmic calibrate [seconds]`:

1. Capture N seconds from the configured source via a `pw-record` tap (the
   dashboard meter already does exactly this,
   `dash/nearmic-dash.py:243`-245).
2. Offline in the binary: measure the noise floor and speech-band spectrum
   (the in-tree FFT in `src/dsp.zig` is enough), fit the EQ string and gate
   thresholds — the formats exist: `Post.setEq` parses the documented
   `kind:freq[:q]:gain` grammar (`src/voice.zig:74`-75) and the shipped
   `default_eq = "hp:80,ls:230:4,pk:1300:0.9:-3,pk:3500:1.1:3,hs:6500:3"`
   (`src/voice.zig:89`) is explicitly fitted to the Comica VM40 this chain
   was tuned on (rationale in the comment block, `src/voice.zig:77`-88) —
   a G522 headset user is wearing the wrong curve today; gate
   depth/hold/release and leveler trim/lift/target are plain fields
   (`src/voice.zig:55`-68).
3. Write the result into `config.toml` via the existing patcher
   (`config.patchFile`, the same one `liveOrSave` uses) and print a
   before/after comparison.
4. Validate on the real mic, not the fixture: `nearmic score` already
   scores arbitrary f32 renderings (`scoreExternal`,
   `src/bench.zig:472`-546), and the tree carries DNSMOS/SIGMOS scorers
   (`scripts/score-dnsmos.py`, `scripts/score-sigmos.py`; local checkouts
   under `~/.local/share/nearmic-tools/dnsmos` and `/sigmos`, verified
   with `ls`). Expose `nearmic bench --wav mine.wav` on top of
   `scoreExternal` so users bench their own voice.

Cheapest slice first: `bench --wav` (mostly argument plumbing onto
`scoreExternal`), then calibration.

---

### Ranking summary

| # | Suggestion | Effort | Impact |
| --- | --- | --- | --- |
| 1 | Default-source switching + priority.session + EasyEffects interop | small | high |
| 2 | Realtime actually granted; fix setup/unit divergence; stream latency | small | high |
| 3 | Dashboard POST/A/B toggle + bench-score history | medium | high |
| 4 | AUR PKGBUILD + release-pipeline consistency | medium | high |
| 5 | Latency/quality presets; env knobs → config | small | medium |
| 6 | Per-application routing | medium | medium |
| 7 | Tray / Waybar quick control | medium | medium |
| 8 | Real-mic noise-profile calibration | large | medium |
