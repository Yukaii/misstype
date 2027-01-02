# Status

Where the project stands and what is open, in the order it should be taken.
Dated; update the date and the affected bullet when a change lands. Rules
for working in the repository live in `AGENTS.md`; goals and milestones in
[`project-outline.md`](project-outline.md); experiments and measurements in
[`lab-notebook.md`](lab-notebook.md).

Last reviewed: 2027-01-02 (latest stable release v0.8.0, 2026-12-30; preview v0.9.0-rc3, 2027-01-02).

## Platforms

- **macOS sentence reranker and syllable encoder (next release, replacing v0.8.0 V82)**:
  packaged macOS releases ship the updated 8-layer judge (`t83v3.msed`,
  60.87 MiB, trained for toneless, partial-tone and full-tone commits with a
  separate toneless call gate and early-exit probes), a 4-layer native int8
  bidirectional syllable-to-character encoder (`model94b.mssy`, 9.36 MiB), and
  the word model with its 10.37 MiB embedded small judge stripped at packaging
  time (`script/strip_word_model_msed.py`, 43.72 MiB). Total packaged macOS
  model files (`word_model.bin`, `model94b.mssy`, `V82/*`, `homophone.bin`) are
  116.25 MiB (down from 117.26 MiB in v0.8.0, −1.01 MiB). Settings → Decoding
  switches off only the 8-layer judge; the syllable encoder stays on so
  Standard mode keeps full-tone accuracy level (81.97 % vs 82.00 % on 9,000
  selection rows) without the small judge. On a frozen evaluation of unseen
  Taiwan web pages (3,600 sentences per style, clustered 95 % CI vs v0.8.0):
  no tones +7.67 pp (60.53 → 68.19 %), partial tones +6.42 pp (72.42 → 78.83 %),
  full tones +0.47 pp (81.94 → 82.42 %), all toned slips +0.73 pp (uncorrected
  5-type slips −0.45 pp). Open: slower Return latency when tones are omitted
  (batch Return p95 on Apple Silicon: no tones 5.7 → 12.0 ms, partial
  3.3 → 9.1 ms; ~30 ms CPU/sentence), Return latency on a busy machine,
  Intel Mac (`x86_64`) parity against Apple Silicon, and Linux CI verification.
- **Linux**: fcitx5 addon and IBus engine (2026-10-10), both held to the
  conformance scenarios C1–C15 ([`cross-platform.md`](cross-platform.md));
  a core behavior change is not done until Linux still passes. Native
  packages for Ubuntu 24.04, Fedora 43 and Arch (x86_64, aarch64), AUR
  `-git` and release-pinned `-bin` packages (2026-10-11/12). `misstypectl`
  and a GTK4 dictionary editor; settings shared with `misstypectl config`
  ([`linux-port.md`](linux-port.md)). Ships the unchanged `Resources/word_model.bin`
  for now; switching Linux to the stripped word model + `model94b.mssy` (−1.01 MiB,
  partial tones +1.67 pp, full tones −0.03 pp, native Return p95 ≤ +1.03 ms)
  is staged on a separate branch pending Linux/x86_64 conformance tests.
  Open: L6 desktop acceptance in a real session.
- **Web**: the landing page demo and a web editor (site/, Vite): notes with
  folders, per-note and per-workspace CRDT merging, sync to Dropbox or
  Google Drive (2026-11-01/03), an on-screen Zhuyin keyboard for touch
  devices, PWA. Design: [`editor.md`](editor.md). The npm package
  `misstype-wasm` (drop-in `enable` layer, host hooks) and an Obsidian plugin
  (desktop and mobile, 2026-10-25) use the same binding. Web and Obsidian keep
  `Resources/word_model.bin` (with the embedded small judge) rather than the
  syllable encoder, because scalar wasm32 Return p95 rises by +19–32 ms with
  the encoder.
  Since 2026-12-15 the site loads the app's resource set (word model with the
  neural reranker, place names, local phrases) through
  `misstype_engine_new_from_resources` and decodes exactly as the desktop
  IMEs: `tools/web_parity/run.sh` types about 4,800 synthetic sentences
  (95,000 keys) into the native C ABI and the wasm module and compares every
  view (MATCH). The model is a ~56 MB download (50 MB gzipped) and the wasm
  memory about 136 MB. The Obsidian plugin embeds the same set except the
  model, which its settings download on request (pinned SHA-256, into the
  plugin folder; homophone fallback without it); with it the plugin also
  matches native (`tools/web_parity/run.sh --plugin`, MATCH).
- **Windows**: TSF port sketched ([`windows-port.md`](windows-port.md)), paused
  until a Windows machine is available.

## Core

- **The core is Zig** (`core-zig/`, pinned Zig 0.17.0 via
  `script/zig/bootstrap.sh`), the single implementation everywhere. Native
  adapters link its C ABI (`Sources/CMisstype/include/misstype.h`); the
  WebAssembly module is the same ABI compiled for wasm32-wasi (ABI v3,
  2026-11-11), used through `packages/misstype-wasm` by the site, the video
  renderer and the Obsidian plugin. The Swift core was retired on 2026-10-09
  after a differential campaign ([`zig-port.md`](zig-port.md)); its outputs are
  frozen as golden files under `tests/golden/`. The Python prototype was
  retired on 2026-11-11; the tools under `tools/` drive `misstype-dev`.
- **Keyboard fuzzy matching** is edit repair (transpose, neighbor/phonetic
  substitution, insert/delete, tone tolerance) costed against exact input,
  with a user-chosen repair strength and an optional learned per-user
  channel model. Context: toneless input reranks by context (2026-10-14),
  an experimental homophone word-bigram table ships on every platform, and
  learned picks reorder words but never choose the syllable split.
  End-to-end quality is measured by `tools/typing_eval.py` (seeded typist
  personas through the real `Session`) against a checked-in baseline.
  Word choice alone is measured on unseen text by
  `tools/first_choice_eval.py` (2026-11-21): toned 74.8 % exact sentences
  and 91.9 % words, toneless 53.4 % / 80.3 %, with the intended sentence in
  the top 16 for 93.0 % / 77.5 %, so most misses are scoring, not
  candidates (`lab-notebook.md`). A pruned HPLT word-pair model
  (MSLM v2, 22 MB, evaluation sentences excluded from training) lifts that
  to 82.2 % / 64.5 % and halves dev/holdout picks, at +1 ms per-key p95.
  It ships in `Resources/word_model.bin` (2026-11-21; rebuilt 2026-12-08 as
  MSLM v3; upgraded 2026-12-12 to 64.0 MB MSTL v1; rebuilt 2026-12-13 as a
  single 58.66 MB MSTL v2 + embedded MSNM v1 file — 8M MKN bigrams + 2.5M MKN
  trigrams in 2-level CSR counted over 422M pure Tier-0 native Taiwan tokens
  from 32 pinned 2022 HPLT shards plus a 3.65 MB per-row int8 4-layer causal
  character Transformer reranker, mapped read-only, old MSLM v1–v3 and MSTL v1
  still supported; together with a compact CSR `EnglishLexicon`, bounded
  session arenas, clean toned single-char recall `cap=12`, score-preserving
  right-boundary reranking, and 1,559 modern Taiwan phrases rescued into
  `local_phrases.tsv`: `first_choice_eval` ALL 86.1 -> 90.7 % toned and
  71.3 -> 78.3 % toneless, `cv-legacy` 84.2 -> 89.6 % toned and 67.7 -> 75.8 %
  toneless; `typing_eval` `zh` holdout 81.1 -> 82.9 % exact and 1.96 -> 1.64
  picks/100, `mixed-dev` 60.8 -> 62.3 % and 0.91 -> 0.74 picks/100,
  `mixed-holdout` 55.7 -> 56.7 % and 1.47 -> 1.26 picks/100, 370 fewer / 235
  more picks with word model and 0 regressions without it; per-key p95
  1.346 -> 1.34 ms mixed off / 1.956 -> 1.86 ms mixed on; peak footprint
  57.9 -> 45.1 MB mixed off, 144.1 -> 77.4 MB mixed on, C ABI `replay`
  61.6 -> 28.1 MB; disk -5.35 MB; followed on 2026-12-13 by mmap'd TSV loads,
  bounded decode scratch arenas, lazy macOS candidate-panel construction,
  contrastive homophone fine-tuning of `MSNM v1` (`tools/train_contrastive_lm.py`,
  same 58.66 MB file), LM-backed single-typo recovery promotion, toneless
  recall `cap=6`, and lattice speedups: `first_choice_eval` ALL 90.7 -> 91.0 %
  toned / 78.3 -> 79.4 % toneless (`corpus:dev` 97.3 / 93.8 %, `corpus:holdout`
  96.2 / 88.6 %), `typing_eval` `zh` dev 83.6 -> 86.8 % (picks 1.36 -> 0.91)
  and holdout 82.9 -> 85.2 % (picks 1.64 -> 1.33, `average` 83.2 -> 89.2 %,
  259 fewer / 9 more picks, mixed steady at 62.4 / 56.8 %), peak footprint
  26.6 MB mixed off / 27.6 MB mixed on (`MisstypeIME --session-trace`
  19.6–19.8 MB, C ABI `replay` 22.6 MB), and interleaved A/B p95 -4 to -5 %;
  followed on 2026-12-13 by interpolating CC BY 4.0 Taiwan corpus n-gram
  statistics and the CC BY 4.0 libchewing bigram LM (`tools/mix_word_lm.py`,
  `alpha=0.50`, `beta=0.35`, `min_raw=5`, exact same 58.66 MB file and embedded
  `MSNM v1`): `first_choice_eval` ALL 91.0 -> 91.3 % toned / 79.4 -> 79.6 %
  toneless (`corpus:dev` 97.3 -> 98.2 / 93.8 -> 95.1 %, `corpus:holdout`
  96.2 -> 97.0 / 88.6 -> 88.6 %, `cv-legacy` 89.7 -> 89.8 / 76.75 -> 76.80 %),
  `typing_eval` `zh` dev 86.8 -> 87.5 % and holdout 85.2 -> 85.8 % (all 10
  personas up, `clean-partial-tones` +1.1 pp, `partial-tones` +0.8 pp,
  `clean-toneless` +0.4 pp, `toneless` +0.3 pp, 120 fewer / 69 more picks with
  LM, 0/0 without LM; `mixed:no-switch` 74.3 / 70.6 % with CER -0.4 pp,
  `mixed-holdout` +0.1 pp), interleaved A/B `bench_zh` p95 1.309 -> 1.305 ms
  and peak footprint 27.00 -> 26.97 MB mixed off; followed on 2026-12-14 by
  toneless-first offline distillation of the embedded 3.65 MB int8 `MSNM v1`
  reranker from an offline training-time Apache-2.0 7B teacher over 100k fresh
  close-candidate lists (`tools/distill_mine.py`, `tools/distill_teacher.py`,
  `tools/distill_train.py`, packed with `tools/trigram_lm.py pack`, exact same
  58,657,484-byte `Resources/word_model.bin`, zero core or latency change):
  `first_choice_eval` ALL 91.31 -> 91.51 % toned (+0.20 pp, 11W/6L, p=0.332)
  and 79.61 -> 80.79 % toneless (+1.18 pp, 37W/8L, McNemar p=0.000015;
  `cv-legacy` 76.80 -> 77.90 %, `corpus:holdout` 88.56 -> 91.10 %),
  `typing_eval` `zh` holdout 85.8 -> 86.3 % (`clean-toneless` 90.9 -> 92.1 %,
  `toneless` 80.1 -> 81.1 %, `clean-partial-tones` 95.0 -> 95.5 %,
  `partial-tones` 82.9 -> 83.4 %, 75 fewer / 44 more picks vs matched control's
  115 fewer / 147 more; mixed English 0.0 regression across all splits),
  interleaved A/B `bench_zh` p95 1.314 -> 1.307 ms mixed off / 1.604 -> 1.596 ms
  mixed on, max peak footprint 29.87 -> 28.31 MB off / 35.19 -> 33.90 MB on;
  trigram pruning rejected because 8M/2M regressed `mixed-holdout` -0.9 pp;
  then on 2026-12-14 the trigram context offsets were stored as 256-entry
  u32 block bases plus u16 deltas (MSTL v2 header flag 4,
  `tools/compact_offsets.py`, exact round trip): 58,657,484 -> 56,345,056
  bytes, every `first_choice_eval` case identical, peak footprint
  28.20 -> 26.67 MB mixed off / 34.13 -> 33.77 MB on, p95 within run-to-run
  noise; wasm linear memory unchanged) with
  `place_names.tsv` (33,802 Taiwan road, village and district names, Open
  Government Data License v1), which the core loads only together with the
  model; macOS, Linux and (since 2026-12-15) the site load both.
  `MISSTYPE_NO_WORD_MODEL` turns both off. Spent `external_v1` on it (2026-11-21): zh exact
  59.2 -> 66.2 %, picks per 100 characters 5.87 -> 4.47, but 3 cases became
  unreachable through pick semantics (a pick re-decodes text the typist had
  accepted); after the pick fixes and the settling fix (2026-12-08) none
  remains. An opt-in local key trace (Settings > Learning,
  keycodes only, 2026-11-21) feeds `tools/keylog_calibrate.py`; the
  `measured` persona (2026-12-06) is calibrated from a week of the
  maintainer's typing: tones chosen per run (most runs toned, a tenth
  toneless), ~0.9 % of keys noticed slips fixed at once. The other personas
  stay as assumptions for comparison.
- **Ranking research (2026-12-14)**. On the `cdee2a3` model, 104 of 166
  recoverable toned misses and 148 of 342 toneless misses were already at
  rank 2; a local 7B teacher gained 20 / 84 sentences on close candidates,
  while a 128-step continuation tied its control. Follow-up toneless-first
  distillation over 100k mined close-candidate lists shipped above (+1.18 pp
  toneless, `p = 0.000015`, +0.20 pp toned, 75 fewer / 44 more `typing_eval`
  picks, beating its matched hard-label control on both accuracy and real
  typing). See
  [the probe results](lab-notebook.md#where-the-next-sentence-gain-might-come-from-2026-12-14)
  and [toneless-first distillation](lab-notebook.md#toneless-first-distillation-into-msnm-v1-2026-12-14).
- **Ranking and offsets (2026-12-14)**. [Frozen v1 trial](ranking-5.md)
  on disjoint Taiwan sites and documents. Keep the distilled student.
  Hard labels won validation over teacher margins but lost one clean
  toneless first choice and gained only three bare neighbor repairs in
  1,024 test documents, with worse correction effort and pronoun drift.
  The v1 test is spent. Treat dev, corpus holdout and legacy as regression
  checks only. MSTL v2 flag 4 now supports lossless blocked offsets,
  saving 2,312,428 bytes at identical output. The initial trial retained flat
  offsets pending a noise check. The compact file now ships as described above.
- **Protected beam trial (2026-12-14, rejected)**. [Slip-beam trial](slip-beam.md)
  on the frozen v1 split (`tools/probes/slip-beam.patch`, production code
  unchanged). Locked `slots=2`, `weight=0.5`, `margin=6.0` (with exact
  cached `min_proj` bounds, 2-syllable clean lookahead, length-normalized
  shorter-by-1 promotion, deferred raw fallbacks, and 1-edit recovery
  cap): interleaved A/B median p95 fell `1.320 -> 1.305 ms` mixed off and
  `1.628 -> 1.607 ms` mixed on (`+0` model bytes; max peak `29.15 ->
  29.46 MB` off / `36.85 -> 36.50 MB` on), and bare-slip `@1` jumped
  sharply on both validation (`+89` neighbor, `+91` transpose, `+31`
  delete, `+169` insert, `+1` wrong; `0/0` toned, partial, mixed, and
  `typo_reach`) and once-only test diagnosis (`+129` neighbor, `+139`
  transpose, `+38` delete, `+257` insert, `+1` wrong; `-95` unreachable,
  `-87` picks). Rejected under pre-registered stop rules because
  `bare/clean` missed both clean targets (`+6` vs `>= +7` `@16` and `+0`
  vs `>= +2` `@1` on validation; `+4` / `+0` on test; even a `beam=32`
  oracle reaches only `+8` / `+1` clean), and `typing_eval` saw a minor
  `zh/clean-toneless` pick regression (`1.071 -> 1.101`, one sentence)
  and one lost sloppy-reachable case (`41` gained / `1` lost). Component
  ablation isolated the bare-slip `@1` wins to recovery promotion and
  isolated-syllable `slotCompletions`, not protected beam slots.
- **Minimal toneless slip recovery (2026-12-14, shipped)**. [Slip-recovery trial](slip-recovery.md)
  kept only the two winning recovery-lane pieces in `core-zig/src/lexicon.zig`
  (no protected slots or right-context lookahead; `MISSTYPE_SLIP_RECOVERY=0`
  off-switch verified byte-identical on 11,520 v1 validation decodes and 1,280
  sessions): on pure mostly-toneless runs (`>= 5` syllables, `<= 1` explicit
  tone, word model active), cap recovery search (lane + join variants) at
  `top.repairs + 1`, enable `slotCompletions` on lone 1-char words in recovery,
  and allow length-normalized shorter-by-1 join promotion (`slip_promote_margin
  = 6.0`, `+6.0` shorter-by-1 offset). Locked `m6` on v1 validation (`+89`
  `bare/neighbor @1` vs `+55` for `m9`, `0/0` clean) and confirmed once on a
  new sealed v2 split (`1,024` docs, `347` domains, unused HPLT shard `01655`):
  `bare/neighbor @1` `325 -> 458` (`+133`, `133W/0L`, `p = 1.84e-40`),
  `bare/transpose @1` `+144` (`144W/0L`), `bare/delete @1/@16` `+50/+62`
  (`50W/0L`, `63W/1L`), `bare/insert @1` `+245` (`245W/0L`), `bare/clean`
  `0W/0L`, all 12 `toned`/`partial` rows `0W/0L`, v2 sessions `-101`
  unreachable / `-77` picks / `-1,226` fix keys / `+0` switches; `typing_eval`
  `zh` `7,569 -> 7,645` (`76W/0L`, `p = 2.65e-23`, `40` fewer / `0` more
  both-reached picks, unreachable `601 -> 566`), `mixed` `0W/0L`, `typo_reach`
  `0W/0L`, interleaved A/B p95 `-40.2 us` off / `-12.1 us` on (batch 2, 5 reps),
  peak steady, `+0` model bytes.
- **Toneless LM weight & cap calibration trial (2026-12-14, rejected)**.
  [Toneless-gap trial](toneless-gap.md) diagnosed the `243` paired
  toned-right / bare-wrong gap rows across spent dev splits (`v1-val` + `v2`,
  `1,664` docs): `139` (`57.2%`) were in `@16`, `98` (`40.3%`) absent (`69`
  beam-pruned in caps, `23` cut by entry caps), and MSTL v2 already had
  `78.7%–79.6%` exact bigram/trigram hits (`0%` OOV), with `0.50 * entry.score`
  double-counting static unigram frequency against Taiwan context. Locked
  `tlm-cap12` on dev (pure toneless runs `>= 4` syllables, `pure_run`,
  non-Latin boundaries, balanced `w = w_tri = 0.75`, primary-split `cap = 12`,
  off-switch `MISSTYPE_TONELESS_LM=0` verified byte-identical on `29,952` dev
  decodes and `3,328` sessions; dev `+52` `bare/clean @1`, `+58 @16`) and
  evaluated once on a new sealed `v3` split (`1,024` docs, `753` domains,
  unused HPLT shard `01651`, seed `501216`): `bare/clean @1` rose `713 -> 727`
  (`+14`, `+1.37%`, `26W/12L`, McNemar `p = 0.03355`), missing the
  pre-registered `>= +21` (`>= +2.0%`) and `p < 0.01` primary bar despite
  passing every other gate (`bare/clean @16` `+26` [`28W/2L`, `p = 8.68e-7`],
  `bare/neighbor @1` `+38` [`p = 1.21e-6`], `bare/transpose` `+19`,
  `bare/delete` `+8`, `bare/insert` `+11`, all 12 `toned`/`partial` rows
  `0W/0L`, v3 sessions `-6` unreachable / `-101` picks / `-2,491` fix keys /
  `+0` switches, `typing_eval` `zh` `49W/20L` / `mixed` `0W/0L`, `typo_reach`
  `2W/0L`, 5-rep A/B p95 `+3.38%` off / `+6.93%` on, peak `+0.00 / -0.18 MB`,
  `+0` model bytes). Rejected under pre-registered stop rules; production code
  and model reverted to baseline and replayable patch preserved at
  `tools/probes/toneless-gap/toneless-lm.patch`.
- **Toneless search and rerank reach trial (2026-12-14, rejected)**.
  [Toneless-search trial](toneless-search.md) tested H1 (bit-identical batched
  prefix-trie MSNM `scoreBatch` with wider toneless rerank reach `k=10, m=6.0`)
  and H2 (decoupled LM-scored beam pruning using pre-resolved MSTL v2 trigrams
  on the primary split + cached bigrams on split 2, keeping baseline `w = 0.50`
  / `w_tri = 0.58` final scoring so reading priors stay intact), exploring
  5 configs on combined spent dev (`v1-val` + `v2` + `v3`, `2,688` docs).
  Locked `h1h2-fast` on dev (`+50` `bare/clean @1` [`71W/21L`, `p = 1.62e-7`],
  `+87 @16` [`96W/9L`, `p = 1.63e-19`], `+39/+37/+14/+66` bare slips, `0W/0L`
  toned/partial, `MISSTYPE_TONELESS_SEARCH=0` byte-identical across `48,384`
  dev decodes and `5,376` sessions, `typing_eval` `zh` `51W/12L` / `mixed`
  `0W/0L`, `typo_reach` `0W/0L`, 5-rep A/B p95 `+3.72%` off / `+7.00%` on, peak
  `-1.80 / +0.34 MB`, `+0` model bytes) and evaluated once on a new sealed `v4`
  split (`1,024` docs, `493` domains, unused HPLT shard `01660`, seed `501217`):
  `bare/clean @1` rose `688 -> 704` (`+16`, `+1.56%`, `26W/10L`, McNemar
  `p = 0.01133`), missing the pre-registered `>= +21` (`>= +2.0%`) and
  `p < 0.01` primary bar (and `v4` session `unreachable` moved `388 -> 391`,
  `+3`) despite lifting `bare/clean @4` `+34` (`+3.32%`), `bare/clean @16` `+32`
  (`38W/6L`, `p = 9.43e-7`), bare slips (`+12/+7/+4/+29`), `v4` session picks
  `-73` / fix keys `-1,105` / switches `+0`, and `0W/0L` across all 12
  `toned`/`partial` rows. Rejected under pre-registered stop rules; production
  code and model reverted to baseline and replayable patch preserved at
  `tools/probes/toneless-search/toneless-search.patch`.
- **Confirmatory v5 replication of `h1h2-fast` (2026-12-14, rejected)**.
  [Toneless-confirm replication](toneless-confirm.md) tested Part 9's locked
  `h1h2-fast` patch byte-for-byte (zero tuning) once on a larger sealed `v5`
  split (`2,048` docs, `509` domains, cap `170` / max `134`, seed `701219`,
  unused HPLT shards `01670` + `01675`, domain-disjoint from `v1`–`v4`,
  SHA-256 `c50d530e...`): `bare/clean @1` rose `1,375 -> 1,397` (`+22`,
  `+1.07%`, `51W/29L`, McNemar `p = 0.01832`), failing the pre-registered
  primary bar (`>= +31` / `>= 1.5%` and `p < 0.01`) even though every other
  guard passed (`bare/clean @4` `+54`, `bare/clean @16` `+73` [`82W/9L`,
  `p = 7.09e-16`], bare slips `+29/+13/+10/+74`, all 12 `toned`/`partial` rows
  `0W/0L`, v5 sessions `unreach -9` / `picks -120` / `fix -1,120` / `switches
  +0`, `typing_eval` model-off `0W/0L` vs baseline and model-on `zh 51W/12L` /
  `mixed 0W/0L`, `typo_reach 0W/0L`, 5-rep A/B p95 `+7.94%` off / `+7.03%` on,
  peak `-0.97 / +0.97 MB`). Rejected under the pre-registered stop rule;
  production `core-zig/` reverted to `e463141` and scripts preserved under
  `tools/probes/toneless-confirm/`.
- **Toneless top-K candidate ordering on top of `h1h2-fast` (2026-12-14,
  rejected on latency)**. [Toneless top-K ordering](toneless-order.md)
  diagnosed Part 9/10's `@16 -> @1` bottleneck on combined spent dev (`v1-val`
  + rebuilt `v3-dev`/`v4-dev` + `v5`, `4,736` docs; `v2` absent offline) and
  tested 5 real Zig configs. Locked `cfg3-clean-poly-prod` — decomposing static
  `entry.score` into context-free `best_uni` (`0.50 -> 0.15`) + polyphone
  `reading_prior` (`0.50 -> 0.75`, `~62 KB` table, `+0` `Resources/` bytes)
  with clean-anchored dual lift (`REC=0`) and production LM weights (`w_tri =
  0.58, w_nn = 0.40, w_neos = 0.15`) on top of `h1h2-fast`, with
  `MISSTYPE_TONELESS_SEARCH=0` and `MISSTYPE_TONELESS_ORDER=0` byte-identical
  off switches — and evaluated once on sealed `v6` (`2,048` docs, `613` domains
  capped at `8`, text-disjoint rule A from HPLT shards `01680` + `01685`, seed
  `801223`, SHA-256 `d5531e42...`): **passed Thresholds 1–4** (`bare/clean @1`
  `1,391 -> 1,449`, `+58`, `+2.83%`, `90W/32L`, `p = 1.449e-7`; `@4 +86`,
  `@16 +72` [`81W/9L`, `p = 1.28e-15`]; all 4 bare slips `+18/+47/+17/+22`, all
  `p < 0.01`; all 12 `toned`/`partial` rows `0W/0L`; v6 sessions `unreach +4` /
  `picks -179` / `fix -2,539` / `switches +0`; `typing_eval` model-off `0W/0L`
  and model-on `zh +4` [`47W/43L`, zero regressions `p < 0.05`] / `mixed 0W/0L`;
  `typo_reach 0W/0L`; peak memory `+0.98 / +0.10 MB`), **failed Threshold 5** on
  interleaved fresh-process A/B `mixed_on` p95 (`+12.42%` / `+222.5 us` in
  5-rep confirm and `+32.97%` / paired `+267.7 us` in 7-rep check vs `<= +10%`
  budget, because unscaled `neural_margin = 6.0` admits more MSNM calls after
  `best_uni` compression). Rejected under the pre-registered stop rule;
  production `core-zig/` reverted byte-identical to `e463141` and replayable
  patch preserved at `tools/probes/toneless-order/toneless-order.patch`.
- **Toneless search + top-K ordering with exact-parity speedups (2026-12-15,
  ACCEPTED on `exp/toneless-speed-12`)**.
  [Toneless speed optimization](toneless-speed.md) profiled Part 11's locked
  `cfg3-clean-poly-prod` (`07131cb`) vs `e463141` (`decodeOptions` = `85–88%`
  of runtime; `mixedPass` = `31.5%` of `mixed_on` p95 tail; `PinLookup`
  settled-key overhead = `~77–122 us`) and shipped five provably exact,
  byte-identical speedups in `core-zig/` default-on (`c47e312`, zero `Resources/`
  changes, off switches `MISSTYPE_TONELESS_ORDER=0` / `MISSTYPE_TONELESS_SEARCH=0`):
  `PinLookup` settled-key (`@<digits>`) skip, AoS `LogCache` + deduplicated
  prefix LM/trigram histories + index-ordered zero-alloc `Beam` pre-check,
  `PrefixBeamCache` + `AltCache` across splits and recovery variants, bounded
  top-2 `RunCache` for `mixedPass` + same-input `Session.livePreview` memo,
  and wider `B <= 8` / 4-row `neural_lm` batching (`cache_cap = 256`).
  **Parity Gate A PASS** (`0` diffs across all `85,248` dev decodes / `9,472`
  dev sessions vs `07131cb`, all `85,248` / `9,472` `SEARCH=0` vs `e463141`,
  `11,520` / `1,280` `ORDER=0` vs `h1h2-fast`, `12,600` `typing_eval` cases
  model-off/model-on/`SEARCH=0` with `0/0` vs `tools/baseline/typing_eval.json`,
  `2,800` `typo_reach` cases, `zig build test`, `zig build wasm`, `ctl_test.py`,
  `unittest`, `tools/bench.py`, `compare.sh`, `parity.sh`, and all 4 `replay.sh`
  transcripts; zero golden or baseline changes needed).
  **Parity Gate B PASS (sealed `v6`, SHA-256 `d5531e42...`)**: `0 / 36,864`
  decode diffs and `0 / 4,096` session diffs (`frozen c47e312` vs `locked
  07131cb`; cross-checks `base bare/clean @1 = 1391`, `locked @1/@4/@16 =
  1449 / 1675 / 1774` exact match), carrying over Part 11's sealed `v6` gain
  (`bare/clean @1 +58/2,048`, `90W/32L`, `p = 1.449e-7`; all 12 `toned`/`partial`
  rows `0W/0L`).
  **Once-only 15-rep interleaved A/B Latency & Memory Gate PASS** (kept as-is;
  maintainer's brief `00:30–00:32` disk-wide `find` overlapped ~reps 1–3,
  shared across interleaved arms): `mixed_off` median p95 `1.370 -> 1.359 ms`
  (`-11.0 us`, `-0.80%`, paired `-66.3 us`, `14/15` faster, peak `-1.44 MB`);
  `mixed_on` median p95 `1.634 -> 1.470 ms` (`-163.6 us`, `-10.01%`, paired
  `-196.5 us`, `15/15` faster, peak `+2.13 MB`).
- **Pipeline audit (2026-12-14, research only)**. On `963d42e`, of 473
  toneless first-choice misses, 313 were at ranks 2–16 and 125 had clean
  paths within the entry caps but failed word beam search. Raising the cap
  and scoring trigrams during search both missed the quality and latency
  targets. One substitution with all tones removed exposed a larger gap
  (558/1,462 correct). See the [pipeline review](pipeline-review.md) for
  stage timings, wasm allocation, experiments and next tests.
- **Toned homophone diagnosis (2026-12-15, Part 13, research only)**. On
  dev data (4,274 sentences, toned, Return, no picks), 493 commits were wrong.
  Of the 412 that are not pronoun- or 臺台-only, the reference was at ranks
  2–16 for 71 %, absent but reachable by picks for 23 % (pruned from the
  16-best, not missing from the lexicon) and lost by the Session's early
  prefix choice for 7 %. MSNM already rescores the reference in 60 % of the
  in-list misses and loses (median 1.5 nats). Widening its window adds 2
  sentences, and the one-word committed context nets −10. Part 14 should
  strengthen the reranker. See the lab notebook entry and
  `tools/probes/homophone-diag/`.
- **Reranker training on the decoder's own lists (2026-12-15, Part 14,
  negative)**. Fine-tuning the shipped `MSNM v1` on 250k natural candidate
  lists (listwise or pairwise one-character margin), and a 10 M-parameter
  reranker (ppl 49 vs 56), all landed within −6 to +2 sentences of the
  shipped model on 3,217 toned dev sentences, fixing about as many as they
  broke. No model change. A larger reranker fits the size and latency
  budget (62.9 MB, p95 1.47 ms) but does not pick better from web-text
  labels alone. See the lab notebook entry and `tools/probes/reranker-14/`.
- **Return re-decides settled words (2026-12-15, Part 15, core change)**.
  The Session's wrong commits where the full decode was right came from
  settled pins only. A commit with no pick now re-decodes the run being typed
  with its settled pins released, and takes that reading when it wins by
  ≥ 1 nat (`Lexicon.commit_revise_margin`); the preview still never revises
  settled text while typing. Toned dev, Return, no picks: 3,781 → 3,793 of
  4,274 (+14 / −2; held-out dev-B +1 / −0). Slip and toneless variants:
  +390 / −42 of 36,864. Return costs one decode (p95 0.59 ms), other keys
  unchanged. Trade-off: a revised commit is text the typist did not see
  (typing_eval without the word model: 1 case right → wrong). User setting
  "Correct earlier words when sending" (2026-12-16), on by default on every
  platform: C ABI `commitRevision`, macOS General → Typing, Linux
  `CommitRevision` (fcitx5, IBus, `misstypectl`), wasm `commitRevision`; off
  commits exactly the preview. See the lab notebook entry and
  `tools/probes/session-commit-15/`.
- **Headline measure (2026-11-21): effort, not first guess.** Exact first
  choice has a ceiling (some input is ambiguous from keys alone, more so
  without tones; the intended sentence is in our top 16 for 95 % toned /
  89 % toneless), so decoder work reports first `typing_eval`'s
  `picks_100` + `fix_keys` (effort to reach the intended text) and
  `unreach_pct` (target 0: every sentence fixable by picking), then
  first-choice rates as a diagnostic. Corpus statistics for word choice
  follow the established statistical-IME method; our own work goes into
  picks that never undo accepted text, typo repair, toneless typing, local
  personal learning and late correction from the kept raw keys.
  Done (2026-11-21): picks keep the text before them, the word model reads
  Chinese after English, place names, learning measured with the model
  (bonuses unchanged), multi-character words in context (measured, no
  gain on synthetic typing, not adopted), place names under every common
  reading. Typo recovery (2026-12-02, issue #142): a one-key typo that
  spells other valid syllables (比方 for 地方, a stray ㄟ making 怎麼北岸 of
  怎麼辦) is offered one pick away below the first candidate, and live
  conversion no longer leaves a typo in the first or last syllable raw;
  first choice unchanged, 160 fewer / 1 more pick cases, unreachable
  -2.0 / -1.5 points dev / holdout, at +27 % per-key p95 on dev
  (`lab-notebook.md`, `tools/typo_reach.py`). Issue #143 (a tone repair
  that cannot be picked back), 2027-01-02: words typed in exactly their own
  tones stay in the cursor list behind frequent words one tone away
  (unlisted 17 -> 4 of 6,400), and a toneless run with a typo no longer
  turns back into Zhuyin when a tone, Space, punctuation or edit ends it
  (177 -> 0 of 1,936 typo sentences). The same day: the cursor list also
  offers other divisions of the same keys (說 for 是我 and back), and the
  picked division holds while typing goes on; a pick leaves text more than
  two characters away as shown (clean toneless sentences no pick can fix
  121 -> 63 of 1,496; first in v0.9.0-rc3). A typed tone key is
  stronger evidence than Space (2026-12-08): reading it as another tone
  costs 5.0 instead of 4.0, so ㄗˋㄩㄢˊ stays 字元 instead of 資源; 25
  fewer / 17 more pick cases, every loss an injected wrong tone
  (`lab-notebook.md`). `[` `]` type 「 」 (were 『 』). Learned typing slips
  (experimental, off by default) are stricter (2026-12-02): about three
  recent re-types or picks before a pair counts, Return on the decoder's own
  repair is no evidence, evidence halves over 1,500 keys, and no repair of
  a syllable typed right lands on a user dictionary word (要改 had become
  爆改). Decoder speed (2026-12-08): the same candidates at about a fifth
  of the time; per-key p95 with the word model 8.4 -> 1.4 ms (single
  process; `typing_eval` zh dev 33.9 -> 4.9 ms under 8 jobs), below where
  it stood before the recovery lane; model load 156 -> 119 ms and peak RSS
  -19 MB through the C ABI (`lab-notebook.md`). Memory (2026-12-11): the English list is built only when mixed English is first needed (off by default on macOS) and the word model is mapped from its file, and the lexicon is stored as a compact trie with flat entry arrays: peak footprint at load 140 -> 26 MB with mixed English off (C ABI with it on 139 -> 59 MB), outputs identical (`lab-notebook.md`). Skipping the lane while the
  list is hidden would save about 40 % more but changes what `View`
  reports, a contract decision. Correctness on top of it (2026-12-08,
  `lab-notebook.md`; with the model per-key p95 +0.04 ms, none without):
  only the clean head of a run settles, so a repaired word can no longer
  hold a syllable split the whole input left (天氣即時預報粉絲團 reachable
  again), and a pick from the word cursor's list no longer turns a
  toneless head raw (a bug since before the model): with the model 20
  fewer / 0 more picks on `typing_eval`. The word model reads the word the
  session last committed as a composition's left context (a clause after
  Return or chunked auto-commit: cv-legacy second clauses +1.3 / +2.1
  points toned / toneless), mixed with sentence start by the model's own
  end-of-sentence chance, so an unrelated next sentence loses nothing; it
  ends on focus loss, any key the app receives and punctuation.
  `prepare_lexicon.py` adds everyday Taiwanese readings to words the
  dictionary has, never on a reading another word owns: 這/那/哪 fusions
  (這個 ㄓㄟˋ-ㄍㄜ˙, 那些 ㄋㄟˋ-ㄒㄧㄝ), 垃圾 ㄌㄚ-ㄐㄧ and four more, 不 words
  with the citation ㄅㄨˋ; colloquially typed sentences 72.7 -> 83.8 %
  toned, 60.6 -> 74.7 % toneless, dictionary readings unchanged.
  Everyday vocabulary (2026-12-08, `lab-notebook.md`): 109 words the
  dictionary lacked (已讀不回, 載具, 統編, 連假, 補班, 手搖飲, 半糖, 一卡通,
  閃退, 網紅 ...) in `local_phrases.tsv`, scored by a frequency fit, and the
  word model rebuilt with them as words plus a Kneser-Ney lower order
  (no format or runtime change). With the model, against the build before:
  cv-legacy 81.1 -> 82.3 % toned, 64.2 -> 65.4 % toneless; everyday
  sentences 53.7 -> 80.0 % / 27.4 -> 51.6 %; `typing_eval` 55 more exact
  sentences and 63 fewer picks (clean-toneless picks per 100 characters
  2.49 -> 2.32), 3 sloppy cases newly unreachable and 9 newly reachable;
  per-key p95 unchanged (1.4 ms). Without the model 25 fewer / 0 more
  picks.
  **Open, in order:** the 3 sloppy cases the rebuild made unreachable, and
  vocabulary from real typing rather than one curated pass; the colloquial
  readings that collide with another word (那個 ㄋㄟˋ vs 內閣, 不是 ㄅㄨˋ),
  measured on real typing.
- **Touch** (`core-zig/src/touch.zig`, `misstype-dev --touch`): on the real
  lexicon coordinate-aware decoding beats keyboard repair by 20–50 pp at
  jitter 0.10–0.12 without touching exact input (`tools/noise.py`,
  2026-11-11); the lattice version adds +30 to +40 pp over the first beam
  version on 11+ tap phrases. Break-even vs a keyboard: touch must spread
  within ~0.07–0.10 of key centre. **Open, in order:** measure human tap
  spread, then wire a touch surface to the session. No hardware until that
  shows a measurable benefit (product constraint).
- **Mixed Chinese/English** with no mode switch (`core-zig/src/english.zig`):
  English words and one-letter typos recognized from bare keys, no false
  switches on 600 pure-Chinese inputs; clean English adopted 92%, pure
  Chinese 0%. 4.5 ms mean / 21 ms max per key toneless
  (`tools/mixed_latency.py`). On by default in the browser binding, off by
  default on macOS. **Open:** real-typing quality.
  Since 2026-12-16 Space right after a Shift tap (or `` ` ``) over an
  untoned syllable is a space, not tone 1 (`ji3ru0⇧ hello` gave 我間hello,
  now 我見 hello), and an opt-in *auto space* setting (`autoSpace`, all
  platforms, default off) spaces Chinese from a Shift-tap Latin run both
  ways; English recognized from bare keys is not spaced.

## Engineering

- CI runs the macOS job only when Swift-side inputs change and skips repeat
  suites on squash merges whose tree already passed as a PR
  (`script/ci/plan.sh`); `script/check.sh` runs the same layer mapping
  locally. Releases (`vMAJOR.MINOR.PATCH` via Tag release, `AGENTS.md`)
  cross-compile the Zig C ABI once per target on Linux, run Linux and macOS
  packaging in parallel using weekly pre-baked GHCR distro images
  (`.github/workflows/release-images.yml`), and publish from a Linux job
  (2026-11-26).
- The repository is private; attestation enables itself once public.

## Next, in order

1. Human tap-spread measurement for the touch layer, then a touch surface
   wired to the session (the project's main hypothesis).
2. Linux L6 desktop acceptance in a real fcitx5 and IBus session.
3. Real-typing quality of mixed Chinese/English (consented sessions kept
   outside the repository).
4. Windows TSF port, once a Windows machine is available.
