# NearMic bench

Deterministic integer points for every engine linked into this binary. Fixtures are generated in-process from seed 42: 4.0 s at 48 kHz (stationary noise at amplitude 0.004, five harmonics in 170 ms bursts, three echoes at 25, 54 and 100 ms) and a deterministic impulse. Nothing here is a recording.

Every scored number is bit-exact or bucketed: speech and pause levels are rounded once to centi-dB, the decay-tail ratio once to per-mille, latency is the engine-table algorithmic delay in samples (frame buffering + model delay + the 256-sample voice-post look-ahead when the engine ships one), and the realtime factor is the median of 5 passes (after 1 warm-up) mapped into buckets at 0.50 and 2.00. No clock, core count, hostname or timing gate feeds a point.

points = quality (not chopped +1, speech within 8 dB of -18 dBFS +2, pause floor held +2, tail under 90% of the raw tail +2) + latency bucket (<=512 samples +3, <=1024 +2, <=2048 +1) + headroom bucket (2 - rtf bucket). pass is the quality gates only.

Fixture reference: speech in -2889 cB, pause in -4213 cB, raw impulse tail 333 pmille.

| engine | pass | points | speech cB | pause cB | tail pmille | latency smp | rtf bucket |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| leveler | no | 8 | -1942 | -3186 | 348 | 0 | 0 |
| dsp | no | 10 | -1927 | -3601 | 138 | 256 | 0 |
| dsp-dereverb | yes | 12 | -2036 | -4109 | 86 | 256 | 0 |
| rnnoise | no | 8 | -2889 | -3635 | 12 | 1216 | 0 |
| deepfilter | no | 5 | -1758 | -3396 | 1452 | 2176 | 0 |
| reuse | no | 4 | -8532 | -8569 | 380 | 2206 | 0 |
| fastenhancer | no | 6 | -1760 | -3195 | 732 | 1280 | 0 |

winner: dsp-dereverb (informational; catalog order breaks ties)
total points: 53
