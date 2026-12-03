# NearMic voice quality

This is the engine decision record for NearMic as a desktop application:
which denoising engine ships, what the voice post chain does and why, what
was measured, and what was rejected. The chain itself lives in
`src/engines.zig` and `src/voice.zig`; the deterministic scores live in
[../bench/RESULTS.md](../bench/RESULTS.md).

The measurements below were scored offline on the operator's own far-field
recordings (DNSMOS P.835 via `scripts/score-dnsmos.py`, SIGMOS via
`scripts/score-sigmos.py`) with a Comica VM40 more than arm's length away on
a Maono interface. They are listening-model scores on one voice, not lab
numbers.

## References studied

| Reference | Model / chain | Rate / hop | Latency | What it does right |
| --- | --- | --- | --- | --- |
| `Fovty/hushmic` (DPDFNet2/DPDFNet8) | one learned mask, 48 kHz | 480-sample hop | 2400 samples (50 ms) | No spectral subtraction, AGC, EQ or separate dereverb; a latency-aligned floor blend caps suppression and avoids musical noise |
| `localai-org/LocalVQE` | DeepVQE derivative, joint AEC/NS/dereverb | 16 kHz, 256-sample hop | ~17 ms | Learned complex mask, causal streaming; AEC-oriented, needs a far-end reference; 16 kHz limits bandwidth to 8 kHz |
| RNNoise | recurrent neural denoiser | 48 kHz, 480-sample frame | ~10 ms | Full-band, small, fast on CPU; no separate weights to ship |
| DeepFilterNet3 | learned full-band denoiser | 48 kHz | 2 hops of look-ahead | Best measured quality on this voice; embeds its model, so nothing to install |

## Why the old chain sounded robotic

The previous built-in `dsp-dereverb` ensemble had (history, kept so it is not
rebuilt):

- A 42.7 ms delayed-magnitude "dereverb" subtraction with the current phase
  (an 8-hop comb; metallic/choroidal coloration).
- Oversubtraction and a hard −24 dB gain floor (musical noise).
- Three hypotheses averaged with different gain curves (warbling).
- Broad noise-floor gating that closed on breaths and harmonics.
- AGC with a −34 dB non-speech duck (pumping room tone and keyboard tails).
- A +3–4 dB presence shelf that made sibilance harsh.
- Peak pinned at −0.4 dBFS by the limiter.
- A capture/playout clock deficit that drained the output ring and produced
  periodic underruns: each hole is a few milliseconds of missing audio, and
  that is exactly the "robotic" artifact.

Two lessons carry over to any engine: underruns sound like the denoiser's
fault but are a scheduling/clock problem, and a reactive (non-look-ahead)
limiter cannot hold a loud level without audible clipping. NearMic still
carries a fractional ASRC with a proportional drift servo in `src/app.zig`
to absorb capture/publish clock drift — do not remove it when changing the
DSP, and treat a rising `underruns` counter in `nearmic status` as a
scheduling bug, not a quality knob.

## Current chain

Default: **DeepFilterNet3** (`engine = "deepfilter"`, full-band 48 kHz,
model embedded in the binary by `scripts/build-deepfilter.sh`). Fallback:
**RNNoise** (`engine = "rnnoise"`), about 20 ms less delay, more residual
noise, robotic on far speech. Both run the same voice post stage
(`src/voice.zig`):

```
engine (DeepFilterNet3 or RNNoise, 480-sample frame)
  -> voice.Post:
       EQ      hp:80, ls:230:+4, pk:1300:0.9:-3, pk:3500:1.1:+3,
               hs:6500:+3
       gate    12 dB fade between phrases, keyed on the engine's own
               speech detector (RNNoise VAD / DeepFilterNet local SNR),
               which leads the audio by the model delay
       rider   speech-gated gain rider: 2 s window, target -22 dBFS,
               up to +18 dB of speech-gated lift, +9 dB trim
       limiter look-ahead limiter, -1.0 dBFS ceiling, 256 samples
               (5.3 ms) of look-ahead
  -> NearMic source (mono F32 48 kHz)
```

Why each piece:

- **The leveler is the far-field fix.** A plain makeup gain lifts the noise
  floor by the same amount as the voice. The rider measures speech level
  over 2 s, ignores blocks more than 15 dB under it, and holds its gain in
  pauses, so pauses stay quiet while far speech is brought up. Since the
  2026-11 broadcast retune the rider target is −22 dBFS (was −24) with the
  +9 dB trim unchanged, so far speech lands about 2 dB hotter, near
  −15 dBFS on the operator's far-field calibration above.
- **The look-ahead limiter is what makes it loud without popping.** It knows
  the next block's peak before that block reaches the output, so it is
  already at the right gain when a loud syllable arrives: no overshoot, no
  flat-topped clipping. That is what allows the +18 dB rider lift and the
  trim instead of hiding 10 dB of headroom.
- **The EQ is fitted, not guessed.** Against the Byrne et al. (1994)
  long-term spectrum of close speech the processed voice was 6–10 dB short
  at 125–250 Hz, 5–8 dB hot at 1–2 kHz and short above 6 kHz. The default is
  a partial correction (strings above); a full correction scored lower.

The rider sets the default far-field level. For neural engines, `gain_db` adjusts the output after the rider and gate, before the limiter. Start at 0 dB and adjust only if the output level needs it.

Tuning knobs (environment, `src/voice.zig`): `NEARMIC_EQ` (replace the EQ
string), `NEARMIC_NO_GATE`, `NEARMIC_GATE_DB`, `NEARMIC_GATE_HOLD_MS`,
`NEARMIC_GATE_RELEASE_MS`, `NEARMIC_TRIM_DB`, `NEARMIC_LIFT_DB`,
`NEARMIC_LVL_SLOW_S` (0 restores the old syllabic leveler),
`NEARMIC_LVL_TARGET_DB`.

Algorithmic delay per engine (`src/engines.zig` catalog; the NearMic source
reports it as `delay_samples` in `nearmic status`; bypass and mute keep the
active engine's delay so switching modes does not shift the room):

| Engine | Frame | Model delay | Post look-ahead | Total |
| --- | ---: | ---: | ---: | ---: |
| leveler | 256 | 0 | 0 | 0 samples |
| dsp / dsp-dereverb | 256 | 256 | 0 | 256 (5.3 ms) |
| rnnoise | 480 | 480 | 256 | 1216 (25.3 ms) |
| fastenhancer | 320 | 704 + 320 pad | 256 | 1280 (26.7 ms) |
| deepfilter | 480 | 1440 | 256 | 2176 (45.3 ms) |

Around the engine, the `latency` mode sets what the audio waits in (`latency`
in `nearmic status`, `latency_ms` on the console):

| Mode | PipeWire cycle | Output reserve | NearMic adds, deepfilter | NearMic adds, fastenhancer |
| --- | ---: | ---: | ---: | ---: |
| low | 256 samples (5.3 ms) | 512 samples (10.7 ms) | 61.3 ms | 42.7 ms |
| normal | 512 samples (10.7 ms) | 768 samples (16 ms) | 72.0 ms | 53.3 ms |

"NearMic adds" is the engine delay, the reserve and one cycle (the capture
side waits for half a cycle, the playback side for the other half). The path
between PipeWire and the devices is extra and depends on the hardware;
`nearmic status` reports PipeWire's figures (`pw_in_delay`,
`pw_out_delay`, `pw_listen_delay`). The reserve keeps 256 samples (5.3 ms)
above one cycle's read in both modes, so the worker has the same slack when a
cycle arrives; `normal` is the setting that shipped before the mode existed.
Low costs about 11 ms less. The worker's drift servo drives the level the
consumer's last read finds, so the reserve sits at its target exactly
(`out_fill`); keying it on a sample taken from the worker thread parked it
one cycle higher.

## Measured: DeepFilterNet3 vs RNNoise (DNSMOS P.835)

45 s of the operator's own far-field speech (speech about −30 dBFS, room
−55 dBFS), scored with `scripts/score-dnsmos.py`:

| Chain | SIG | BAK | OVRL | speech dBFS |
| --- | ---: | ---: | ---: | ---: |
| raw | 2.32 | 2.37 | 1.84 | −28.6 |
| RNNoise + post | 3.05 | 3.80 | 2.71 | −17.2 |
| DeepFilterNet3 + post | 3.38 | 4.10 | 3.12 | −17.1 |

- DeepFilterNet3 beats RNNoise by about 0.4 OVRL on this voice. That is why
  it is the desktop default and RNNoise the fallback.
- The speech dBFS column above was measured on the pre-2026-11 post chain
  (rider target −24 dBFS): the SIG/BAK/OVRL scores stand, the absolute
  levels sit about 2 dB hotter after the retune described below.
- The same DSP scored worse through a live path than offline whenever the
  audio thread had no realtime priority: the capture had hundreds of
  128–255-sample holes in under a minute. The daemon asks for `SCHED_FIFO`
  itself (`src/rt.zig`); if the journal says it fell back to CFS, fix the
  priority before touching the DSP (see [AGENTS.md](../AGENTS.md)).
- Attenuation limits (12–30 dB), the post-filter and libDF's stage-skipping
  thresholds (`DF_MIN_DB`, `DF_MAX_ERB_DB`, `DF_MAX_DF_DB`) changed the
  score by less than 0.05; they stay available as environment switches.

## Measured: making the far microphone sound closer

Same 45 s far-field recording, three predictors, because none of them is the
ear: DNSMOS P.835 (16 kHz), SIGMOS (48 kHz, separate REVERB/COL/DISC scores)
and SRMR (speech-to-reverberation modulation ratio, higher = drier):

| Step | SIGMOS OVRL | SIGMOS REVERB | SIGMOS DISC | SRMR | DNSMOS OVRL |
| --- | ---: | ---: | ---: | ---: | ---: |
| raw microphone | 1.98 | 3.63 | 3.25 | 3.47 | 1.84 |
| old chain (the one called robotic) | 2.45 | 3.67 | 3.36 | 3.92 | 2.77 |
| DeepFilterNet3 + old post chain | 2.70 | 3.78 | 3.68 | 4.85 | 3.12 |
| DeepFilterNet3 + new post chain | 2.70 | 3.88 | 3.77 | 5.50 | 3.08 |

What was tried, and what it measured:

- **WPE dereverberation** (nara_wpe, offline 3-iteration best case, 1024/256
  and 512/128 STFT, 20–30 taps) in front of DeepFilterNet: SRMR 4.85 → 4.92,
  DNSMOS 3.12 → 3.12. No measurable gain, so it was not ported.
- **DPDFNet2 48 kHz HR** (sherpa-onnx, the heavier model): SIGMOS OVRL 2.52
  against 2.63 for DeepFilterNet3 at equal loudness, SRMR 4.76 against 5.53.
  Not better on this voice.
- **The syllabic leveler was adding room.** It lifted everything under
  −24 dBFS with a 60 ms detector, so the quiet tail of each word came up:
  SIGMOS REVERB 4.16 without the post chain, 3.79 with it. Replaced by the
  speech-gated gain rider: SRMR 4.88 → 5.39, REVERB 3.79 → 3.93 with the
  other scores unchanged.
- **EQ.** The correction described above; the previous EQ (+4 dB at 3.2 kHz,
  −2 dB below 300 Hz) pushed the opposite way and sounded harsh.
- **Gate** −20 → −12 dB: same overall scores, better loudness and
  discontinuity. Shorter gate hold (120–150 ms, to cut word tails) lowered
  every score.

Where it stands: the predictors plateau near 2.7 (SIGMOS) / 3.1 (DNSMOS)
for every model and setting tried. What is left is the acoustic distance
itself. The effective levers are physical: the microphone closer or aimed at
the mouth (each halving of distance is +6 dB of direct sound over the room),
and absorption near the talker.

## 2026-11 retune: hotter broadcast operating point

The operator's interface gain is maxed and the voice still read quiet on
calls, so the post chain was retuned to spend the headroom the quiet input
leaves (a "studio broadcast" level) without touching suppression:

- rider target −24 → −22 dBFS; the +9 dB trim, the +18 dB lift / −12 dB cut
  caps, the 2 s window and its loud-fast/soft-slow asymmetry are unchanged
  (the asymmetry is the REVERB protector measured above)
- limiter ceiling −2.0 → −1.0 dBFS: one more dB of true peak before the
  safety clamp, the standard streaming TP
- EQ gains a presence band, +3 dB at 3.5 kHz (Q 1.1); the 80 Hz high-pass,
  +4 dB shelf at 230 Hz, −3 dB dip at 1.3 kHz and +3 dB shelf at 6.5 kHz
  are unchanged
- gate unchanged: 12 dB fade, 300 ms hold, 150 ms release; the SIGMOS
  tests above (deeper scored no better, shorter hold scored worse) still
  stand, and the loudness now comes from the rider and the ceiling, not
  from gating harder

Bench movement (regenerate with `zig build bench -Dbundle=true
-Dcpu=x86_64_v3`): deepfilter speech −1230 → −1042 cB (+1.9 dB, 758 of
the 800 cB loud_enough allowance around −18 dBFS), pause −2841 → −2653,
tail 1366 → 1449 pmille (the new 3.5 kHz band rings slightly on the
impulse); rnnoise speech −2107 → −2051, pause −2772 → −2712,
tail 19 → 17 pmille. No gate flips and no point changes:
deepfilter's pauses_ok/tail_ok were already failing on the
synthetic fixture's pause-mask echoes before and after.

## fastenhancer

[faster-enhancer.c](https://github.com/kdrkdrkdr/faster-enhancer.c) at
`6838816e` running the published FastEnhancer-Medium weights (both MIT), as
`engine = "fastenhancer"` when `scripts/build-fastenhancer.sh` was staged.
It is a 48 kHz int8 C runtime with no dependencies: `libfe.a` is 331 KB, the
weights 565 KB, both inside the binary, and `check-ldd.sh` still passes.

Measured on this machine (Ryzen 7 5800X, AVX2 tier, 15 s synthetic
speech-plus-noise clip, 6 runs): median 0.9 to 1.0 ms per 6.67 ms frame,
worst p99 1.5 ms, worst single frame 2.1 ms, a realtime factor of 0.13 to
0.16 on one core. The impulse through the whole slot peaks at exactly the
catalog delay (1280 samples; unit test in `src/engines.zig`). On the
synthetic fixture it scores like deepfilter: speech -1010 cB, pause -2367
cB, tail 562 pmille, 6 points, no pass (the pause floor is the fixture's
echoes). Its published PESQ on VoiceBank-DEMAND is 3.05 against about 3.03
for DeepFilterNet; on the operator's voice it has not been scored. The model
exposes no speech confidence, so the gate falls back to the level-based
presence detector. The console's FastEnhancer switch is there to judge it by
ear next to deepfilter at the same delay.

## Measured alternatives (outside the shipped binary)

Rows and method: [../bench/AI.md](../bench/AI.md), [../bench/EXTERNAL.md](../bench/EXTERNAL.md).

- **DPDFNet** (native runtime, x86-64 with AVX-VNNI): dpdfnet8 realtime
  factor 0.115 on one core, hop p99 1.20 ms, impulse tail ratio 0.012
  against a raw 0.333; dpdfnet2 0.051, 0.57 ms, 0.034. Both are comfortably
  fast enough here and remove essentially all room tone (mean −91 dBFS
  against −44 dBFS in), but at the model's own level speech sits at −32 dBFS
  and fails the loudness gate until a constant +6 dB makeup is added by
  hand. The delay is 50 ms (2400 samples), and the weights are a 14 MB file.
  It is selectable (`nearmic engine dpdfnet2` when linked) but not the
  default: the makeup gain is not automatic.
- **LocalVQE**: 16 kHz only (8 kHz of bandwidth) and every joint model needs
  a far-end reference for AEC. Not linked; it runs only when its shared
  library and gguf are already on disk. On a full-band 48 kHz microphone it
  sounds duller than RNNoise regardless of noise suppression.

## The deterministic bench

`nearmic bench` (see [AGENTS.md](../AGENTS.md)) scores every linked engine
on the seed-42 synthetic fixture and prints integer points only; the current
table is [../bench/RESULTS.md](../bench/RESULTS.md) and
`scripts/bench-consistency.sh` proves it does not flicker. The bench is the
regression tripwire for the chain: quality gates (speech within 8 dB of
−18 dBFS, pause floor held, decay tail under 90 % of the raw tail, not
chopped), latency and headroom buckets, all from rounded integers. If a DSP
change moves a bench score, regenerate the table (`zig build bench`) and
record why in this file.
