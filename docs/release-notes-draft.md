# Release notes draft (next release after v0.8.0)

## Highlights (macOS)

- **Much stronger no-tone and partial-tone decoding, with full tones slightly higher**:
  replaces v0.8.0's V82 judge (`h8bv3.msed`) with an updated 8-layer sentence
  judge (`t83v3.msed`) trained on toneless, partial-tone, and full-tone
  candidate pools, paired with a compact 4-layer native int8 syllable-to-character
  encoder (`model94b.mssy`) that guides Return-time search and scoring.
- **No increase in app size**: the 10.37 MiB small embedded judge inside
  `word_model.bin` is stripped at macOS packaging time (`54.09 → 43.72 MiB`),
  bringing total packaged macOS model files (`word_model.bin`, `model94b.mssy`,
  `V82/*`, and `homophone.bin`) from **117.26 MiB** (v0.8.0: `word_model.bin`,
  `V82/*`, `homophone.bin`) down to **116.25 MiB** (**−1.01 MiB**).
- **Measured accuracy on unseen Taiwan web pages** (`3,600` sentences per style,
  paired against v0.8.0, 95 % CI clustered by document):
  - No tones: **68.19 %** vs 60.53 % (**+7.67 pp**, `[+6.65, +8.69]`)
  - Partial tones (75 % tones typed): **78.83 %** vs 72.42 % (**+6.42 pp**, `[+5.41, +7.43]`)
  - Full tones: **82.42 %** vs 81.94 % (**+0.47 pp**, `[−0.16, +1.11]`)
  - Toned typing slips (all modes): **71.71 %** vs 70.98 % (**+0.73 pp**, `[−0.45, +1.92]`)
- **Settings → Decoding ("Standard")**: turning off Smart reranking disables
  only the 8-layer judge; the syllable encoder remains active so Standard mode
  keeps full-tone accuracy level (81.97 % vs 82.00 % on development selection
  rows) without carrying the old small judge.

## Known trade-offs

- **Slower Return when tones are omitted**: because both the syllable encoder
  and the 8-layer judge now reconsider toneless and partial-tone commits at
  Return, measured batch Return p95 on Apple Silicon rises from **5.7 → 12.0 ms**
  with no tones and **3.3 → 9.1 ms** with partial tones (v0.8.0 skipped the
  8-layer judge when tones were missing; full-tone real-pace Return p95 is
  unchanged at ~23 ms, and ordinary keystroke latency is unchanged).
- **Intel Macs (x86_64) not yet tested against Apple Silicon**: all macOS
  accuracy, latency, and bundle checks in this build ran on Apple Silicon
  (`arm64`); `x86_64` parity and Linux conformance suites remain open until
  verified on x86_64 / Linux CI.
- **Small regression on unnoticed toned typing slips**: on the five uncorrected
  single-key slip modes (neighbor key, transposition, missing key, extra key,
  wrong tone without user correction), whole-sentence accuracy is slightly
  lower than v0.8.0 (**−0.45 pp** on 2,000 unseen sentences; −58 of 7,500 on
  development slip rows) because the encoder reads the mistyped syllable keys
  before repair, even with repair-neutral position masking. Overall slip
  accuracy across all modes still improves (+0.73 pp) due to strong gains on
  missing-last-tone and two-clause slips.

## Other platforms

- **Web, `misstype-wasm`, Obsidian**: unchanged model (`Resources/word_model.bin`,
  54.09 MiB) and unchanged output. Scalar wasm32 runs the syllable encoder too
  slowly at Return (+19–32 ms p95), so Web does not switch.
- **Linux (fcitx5 / IBus)**: unchanged model and output in this release. A
  follow-up branch prepares the switch to the stripped word model +
  `model94b.mssy` (−1.01 MiB, +1.67 pp partial tones) pending Linux and x86_64
  conformance testing.
- **Dev tooling**: `script/linux/run_container.sh` now excludes `.cache/`
  except the pinned lexicon caches (`mcbopomofo`, `naer`, `frequencywords`).
