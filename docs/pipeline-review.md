# Where toneless decoding loses the sentence

2026-12-14 · Offline review of `963d42e` · No change to shipped code, weights or defaults

**Keep the hybrid decoder. Replace the way training examples and checkpoints are selected.
Test a small right-context score before pruning.** The current student buys 96 net
toneless first choices for 3.65 MB. Of the remaining 473 misses, it actually
scores the reference in 227 of the 313 cases at ranks 2–16. Of the 160 outside
that window, 125 have a clean path through today's entry caps but lose in word
search. A larger dictionary or a wider final rerank alone misses that distinction.

## What reaches each stage

`tools/probe_pipeline.py quality` uses the real Zig decoder and the same reverse
readings as first_choice_eval. ALL is 226 dev, 236 corpus holdout and 2,000
cv-legacy sentences per mode. Strict @1 / @4 / @16 counts below use the first
16 slots even when recovery returns more. Each line is a snapshot of candidate
order. Recovery can still change the winner after either reranker.

| Stage | Toned | Toneless |
|---|---:|---:|
| Merged bigram beam plus recovery, before trigram | 2158 / 2377 / 2414 | 1793 / 2148 / 2302 |
| Trigram and boundary scores, before repair guard finalization | 2186 / 2377 / 2414 | 1866 / 2190 / 2302 |
| Finalized, neural weight zero, same file | 2200 / 2377 / 2414 | 1893 / 2190 / 2302 |
| Finalized, distilled student | 2253 / 2384 / 2414 | 1989 / 2203 / 2302 |

Trigram rescoring before finalization fixes/breaks 44/16 toned and 102/29
toneless first choices. Comparing **finalized** lists with neural off then on
gives 61/8 and 127/31. This isolates the net effect of the neural stage and
its interaction with recovery. It buys 3.90 toneless points, about 1.07 pp
per MB of weights. Zeroing the weight leaves the storage and evaluator allocated.

| First-choice misses, exclusive | Toned | Toneless |
|---|---:|---:|
| Rank 2–16 and body actually evaluated by MSNM | 111 | 227 |
| Rank 2–16 outside that scoring pass | 50 | 86 |
| Rank 17–19 | 0 | 6 |
| In a split's final beam but missing after merge | 0 | 6 |
| Clean path within caps, missing from every split's final beam | 23 | 125 |
| Clean path only if per-node entry caps are ignored | 25 | 23 |
| No clean path even without those caps | 0 | 0 |
| Total | 209 | 473 |

Rank 2 alone accounts for 99 / 124, ranks 2–4 for 131 / 214. For toneless,
66.2% of misses are ranking opportunities at fixed @16. Only 154 are absent
from the full output. The 23 cap cases include all word lengths. Their
existence does not imply raising one cap will recover them.

The instrumented CLI records the rank before each reranker, actual neural
body evaluations and final rank. It also runs a Boolean reachability check
over zero-repair trie edges visited in each main split, once with entry caps
and once without. The check ignores score cutoffs, retains reading-state
limits, uses one three-byte Han character per syllable and never feeds target
information into scoring. The highest level reached across splits wins.
Instrumented final ranks matched all 4,924 baseline ranks. This localizes
losses on dictionary-generated readings. Natural missing words, arbitrary
alignments, slips and the live pending tail need separate tests.

## Runtime map and decisions

All file names in this table are under `core-zig/src/`. Every proposal keeps
the offline path, original keys, alignment, explicit corrections and the
shared C ABI. Touch has its own spatial option generator in `touch.zig` and
shares word search. These experiments cover the keyboard path.

| Layer | What runs | Verdict |
|---|---|---|
| Capture and editing | `session.zig` handle → refresh → livePreview, `composition.zig` raw_keys → parsed / segments. Tone, caret and literal boundaries close runs. Leave the growing tail raw. Alternating arenas preserve the previous view. Settled clean heads, positional pins, UTF-16 alignments and commit rules belong to Session. | **Keep.** Measure preedit churn, undo and effort on real Session traces alongside final ranks. Avoid early commits to hide ambiguity. |
| Phonetic hypotheses | `keyboard.zig`, `lexicon.zig` repairComplete / segmentations / alternativesWith. Try clean splits first, up to four symbol keys per syllable, eight extending prefixes, twelve final splits and twelve merge calls. Untoned variants cost 0.5, wrong Space 4, other wrong tone 5. Partial runs can split before a supplied final tone. | **Improve.** Share repeated prefix work across splits. Keep atomic and repaired options and exact-tone evidence. No clean-set evidence for globally widening the split budget. |
| Dictionary and word beam | Prepared base dictionary, local phrases, optional place names and toneless single-character scores. Compact trie, up to eight syllables per word, 32 intermediate reading states, 16 distinct text paths at each endpoint. Clean model-backed singles get 12 entries per toned reading or 6 per tone variant on bare input, other nodes 4. Single-syllable browsing and pins bypass caps. | **Keep storage, improve pruning.** Use future syllables to protect a few promising prefixes. The uncapped oracle bounds dictionary-only opportunities. |
| Word probabilities | `word_model.zig` and `trigram_lm.zig`. Known words interpolate lexicon and log bigram at 0.5 in decodeOptions, unknowns retain lexical score. rerankTrigrams replaces that contribution, normally uses 0.58 plus 0.35 EOS, handles Latin and punctuation separately and preserves clean winning scale across runs. | **Keep search and backoff. Replace bulky offsets losslessly first.** Model probabilities also affect slip and language-switch thresholds. Early trigrams failed below. |
| Slips | Neighbor, phonetic, transpose, deletion and gated insertion repairs. recover revisits the winning unlearned split, with up to three joins of suspect syllables, and adds up to three distinct alternatives. Eligible same-length repairs on runs of at least three syllables can win after rescoring by clearing 5 nats, 9 with any missing tone. | **Improve.** Reuse unchanged prefix states and test bounded local re-expansion around suspect keys. Keep full recovery as the reference for reachable picks, even with the panel closed. |
| Neural ranking | `neural_lm.zig` and rerankNeural. Int8 4 × 256 causal model, tied adaptive output. Normally up to five clean alternatives within 3.2 nats, plus eligible recovery within 2.0. At least two eligible. Body weight 0.40, optional EOS 0.15 only for close survivors. Persistent 256-node f16 KV trie already shares prefixes across keys. | **Keep, improve training.** Match actual gated inference, including skipped EOS, guard finalization and noisy prefixes. Full-beam neural evaluation multiplies distinct suffixes and risks cache flushes. |
| Mixed English | `english.zig` applyEnglish scans runs of 3–48 keys, proposes spans up to 14 letters, one edit from length five via deletion index. Up to eight spans, three per subset. Probe without neural, rerank winning subsets. Switch penalty 4, automatic margin 3, suggest within 8. English stays inside composition. | **Keep index and split calibration.** Profile duplicate Chinese subproblems, measure false switches and the no-switch track. Mixed results are excluded from incompatible positional learning. |
| Context and learning | noteCommitted retains one last word or Latin in memory, mixes continuation and restart, resets on lost continuity. Neural prefix uses up to 12 tokens of that word. `user_lexicon.zig` stores up to 500 learned entries with tone checks. `channel.zig` discounts slips over 1,500 keys, requires 2.5 evidence, weights reversals 3×, off by default. | **Keep local corrections.** Try a short volatile history only across verified contiguous commits. Never read unrelated app text. Test repeat, transfer, stale-context and false-repair rates separately. |

## Budget

Read from the packed little-endian headers and CSR lengths. Decimal bytes,
one mapped file. Native mapping, index storage and whole-process peaks are
different quantities.

| Component | Bytes | Basis |
|---|---:|---|
| MSTL header and vocabulary | 2,455,900 | 44 + 153,491 × 16 |
| Bigram rows and entries | 32,613,968 | 153,492 offsets and 8M packed pairs |
| Trigrams | 19,936,524 | 153,492 row offsets, 1,165,319 contexts with backoff, 1,165,320 offsets, 2.5M packed triples |
| Embedded MSNM | 3,651,092 | 4,608 tokens, 512 frequent and 64 clusters |
| **Model total** | **58,657,484** | SHA-256 prefix `9ceff66fcdc2` |
| Chinese index including arena | 4,185,519 | base plus local phrases, index-memory |
| Additional toneless and place indexes | 303,804 + 1,440,891 | full 5,930,214 before resolving LM IDs |
| Entry IDs and log cache | 701,444 + 524,288 | 175,361 × 4 and 32,768 × 16 |
| Neural scratch retained | 2,048,000 + metadata | KV 1,048,576, hidden 262,144, logits 589,824, codepoint table 131,072, RoPE 16,384, plus small node and edge arrays |
| Lazy English index | 6,265,727 | 46,717 words, 296,856 deletion keys, 333,281 postings |

The native full Chinese and English indexes each took about 34–36 ms to build
in one isolated run. Session arenas retain up to 256 KiB each after reset,
16 KiB when idle, decode scratch 1 MiB and mixed scratch 256 KiB. These are
retention limits. Scratch can grow during a key. The replay starts with
empty learning and no persistent user dictionary, so populated learning
costs are unmeasured. The 58.66 MB limit here covers the combined model.
If applied to every language asset, even the baseline exceeds it.

**Wasm needs a separate memory gate.** The optional loader accepts MSTL v2
up to 96 MiB in capi.zig, despite older 8 MiB documentation. The default
demo omits this model. Node 26.13.1, repository ReleaseSmall WASI build,
combined Chinese TSVs with places, no English. Linear memory was 45,023,232 B
after lexicon creation, 112,132,096 B after allocating the upload,
251,592,704 B after loading and freeing it, 253,231,104 B after typing
`su3cl3` → 你好. The binding stages a copy and setWordModel duplicates
into an arena. Freeing the upload does not shrink linear memory. This is
allocated capacity, excludes JS buffers and says nothing about resident
pages or browser speed. Keep the web model opt-in. Test ownership transfer
of a validated allocation through the shared ABI before enabling it by default.

## Two fixed falsification tests

Before evaluating, freeze both variants, require at least +0.5 pp toneless
@16 and positive @1, and reject any latency, peak, wrong-key, toneless or
mixed regression. These test two routes to earlier evidence at zero model
growth. Neither changes the final neural budget. No sweep or checkpoint
selection. Corpus holdout was report-only throughout this review. This split
has been used in prior work and is not a fresh blind benchmark.

* **Cap 12.** Double the clean toneless single-character limit in the main
  lattice. Keep the recovery limit at four. Tests whether rare readings
  are screened out before context can help.
* **Early trigram.** For entirely untoned splits starting at BOS, including
  recovery, score the embedded trigram from word two at 0.5 inside the
  beam. Skip the equivalent later replacement, retain boundary adjustment
  and the final 0.58 calibration. This also changes which path sets the
  repair guard. The prototype reuses cached bigrams, pays for per-edge
  trigram lookup and still walks the finalists. Its speed is specific to
  this implementation. It tests early context with the same parameters.

| Variant | ALL toned @1 / @4 / @16 % | ALL toneless @1 / @4 / @16 % | Toneless W/L @1, @16 | Holdout toneless @1 / @4 / @16 % |
|---|---:|---:|---:|---:|
| Base | 91.51 / 96.83 / 98.05 | 80.79 / 89.48 / 93.50 | — | 91.10 / 97.88 / 99.58 |
| Cap 12 | 91.51 / 96.83 / 98.05 | 81.03 / 89.72 / 93.79 | 6/0, 7/0 | 91.10 / 97.88 / 99.58 |
| Early trigram | 91.51 / 96.83 / 98.05 | 80.83 / 89.60 / 93.95 | 4/3, 16/5 | 90.68 / 97.46 / 99.15 |

Holdout toned is 228 / 236 / 236 of 236 in all three runs. One holdout
sentence is 0.42 pp. Both tests missed the recall target. Small effects on
reused data are hypotheses for subsequent tests.

### Forgiveness and correction effort

Seed 42, 462 corpus + first 1,000 legacy rows, counts @1 / @4 / @16.
The last two rows are additional diagnostics. Generate the identical error,
then remove every tone key including Space. This holds the edit fixed
while removing both tone and boundary evidence.

| Input | Base | Cap 12 | Early trigram |
|---|---:|---:|---:|
| 25% of tones kept | 1259 / 1369 / 1410 | 1261 / 1371 / 1412 | 1259 / 1369 / 1409 |
| One neighbor substitution, toned | 1193 / 1328 / 1345 | same | same |
| One mixed edit, toned | 1194 / 1337 / 1359 | same | same |
| Wrong tone | 1227 / 1390 / 1424 | same | same |
| One neighbor substitution, bare | 558 / 1022 / 1070 | 561 / 1025 / 1072 | 564 / 1039 / 1083 |
| One mixed edit, bare | 571 / 944 / 1003 | 571 / 945 / 1003 | 584 / 951 / 1013 |

**Make bare-key slips a release metric.** The toned neighbor probe gives
81.60% at first choice. Bare input gives 38.17%, with 512 additional
answers at ranks 2–16 and 392 outside. Early trigrams buy 13 net bare
mixed edits but zero first choices on that holdout slice (93 correct in
both runs). The usual typo rows alone would have missed this behavior.

Full typing_eval through Session, two seeds, 12,600 cases. Exact compares
the uncorrected output after whitespace normalization. Picks/100 and
fix keys are conditional on reaching the reference, so track unreachable
cases alongside them.

| Metric | Base | Cap 12 | Early trigram |
|---|---:|---:|---:|
| Chinese holdout exact count / 4,482 | 3869 | 3869 | 3866 |
| Chinese holdout picks/100, fix keys, unreachable % | 1.16, 0.32, 6.6 | 1.16, 0.32, 6.6 | 1.19, 0.34, 6.5 |
| Clean-toneless / toneless exact % | 92.1 / 81.1 | 92.1 / 81.1 | 92.1 / 81.1 |
| Clean-toneless / toneless picks per 100 | 1.07 / 1.48 | 1.07 / 1.48 | 1.10 / 1.50 |
| Mixed dev / holdout exact % | 61.7 / 56.7 | 62.3 / 57.3 | 61.7 / 56.7 |
| No-switch mixed dev / holdout exact % | 74.3 / 70.6 | 75.3 / 71.7 | 74.3 / 70.6 |
| Newly exact / lost exact, fewer / more picks | — | 23/0, 23/0 | 8/4, 9/8 |
| Newly reachable / lost | — | 14/0 | 2/0 |

All 23 cap wins in Session were mixed cases. In typo_reach's 400 words ×
seven classes the base misses 0 toned, 0 bare, 0 wrong-tone, 56 bare stray,
32 toned stray, 112 bare neighbor, 68 toned neighbor. Cap 12 has zero
reachability flips. Early trigrams lose four bare stray and two bare neighbor
cases, with no gains. Reject both as blanket changes.

### Cost per key

Apple Silicon, macOS arm64, pinned Zig 0.17.0 ReleaseFast, baseline CPU.
Three rotated serial passes per variant and mixed setting, each a fresh
process over the same 2,420 synthetic Chinese sessions (42,620 labels).
Median run p95 and largest macOS time -l peak footprint, decimal MB.
Session.handle wall time excludes drawing, subsequent panel corrections and
Return. Mixed on enables detection on Chinese keys. It does not measure
English-heavy typing. Other local work overlapped some passes, so small
differences require a dedicated idle rerun.

| Variant | Model bytes | Peak off / on MB | p95 off / on ms |
|---|---:|---:|---:|
| Base | 58,657,484 | 29.30 / 34.78 | 1.321 / 1.619 |
| Cap 12 | 58,657,484 | 27.56 / 35.01 | 1.358 / 1.790 |
| Early trigram | 58,657,484 | 30.75 / 33.75 | 1.569 / 2.252 |

Cap 12 adds 0.24 pp @1 for +0.037 / +0.171 ms (roughly 6.7 / 1.4 pp per
additional ms). Early trigrams add 0.04 pp for +0.248 / +0.633 ms
(0.16 / 0.06 pp per additional ms). These ratios are descriptive, especially
unstable around zero. Neither buys acceptable p95. The base mixed-off p95
range was 1.315–1.366 ms. Both mixed-on increases exceed the full baseline
range of 1.603–1.652 ms. Peak footprint varied by multiple MB even within a
configuration. No evidence of a reliable memory saving.

One separate instrumented pass per setting, in ms per label. Each cell is
mean / p95 over **all** keys, including zero for stages skipped. Wall time
is exclusive. Nested work stays with recovery or English. First-use English
index construction falls under Session. Decoder arena resets and merging
are included in the surrounding stage. The p95 values do not add.

| Stage | Mixed off | Mixed on |
|---|---:|---:|
| Session handling outside live preview and mixed pass | 0.0012 / 0.0037 | 0.0021 / 0.0038 |
| Live parse, pending cut, pins and run assembly | 0.0055 / 0.0220 | 0.0055 / 0.0219 |
| Split expansion, reading options, merge and finalization | 0.0217 / 0.0609 | 0.0216 / 0.0610 |
| Word lattice including bigrams and pin/learning checks | 0.1486 / 0.6771 | 0.1481 / 0.6742 |
| Recovery including its own searches | 0.1108 / 0.3822 | 0.1115 / 0.3888 |
| Trigram rerank | 0.0044 / 0.0084 | 0.0044 / 0.0084 |
| Neural rerank | 0.0207 / 0.1484 | 0.0210 / 0.1480 |
| English and nested decodes | 0 / 0 | 0.1065 / 0.6643 |
| **Total instrumented** | **0.3129 / 1.3304** | **0.4206 / 1.6025** |

Main word search and recovery consume 83% of mean mixed-off key time.
English takes 25% with detection enabled. The 19.94 MB trigram section
uses only 0.0044 ms on average after beam pruning. Removing it could save
download bytes but offers little direct latency headroom.

## What to change next

### Offline pipeline and evaluation

* **Keep provenance and deterministic builds.** The pinned dictionary
  preparation feeds the trie and reverse readings. `trigram_lm.py` buckets
  counts by middle word, computes continuation and backoff statistics,
  prunes by gain and packs the neural trailer. `mix_word_lm.py` interpolates
  Taiwan counts into the fixed vocabulary's unigrams and bigrams while
  preserving special transitions. The trigrams still come from the original
  text. Previous count changes yielded small gains and pruning changed
  mixed output. Preserve all observed transitions for the next trial.
* **Replace the sampling and selection loop.** `train_char_lm.py` supplies
  causal pretraining and int8 export, `train_contrastive_lm.py` adds fused
  listwise ranking. `distill_mine.py` runs the decoder twice, requires at
  least two clean close candidates and the gold already in that list.
  `distill_teacher.py` scores offline, `distill_train.py` blends soft and hard
  listwise targets, expected character error and a causal anchor. This
  selection cannot train recovery of absent targets. The 4,209 validation
  lists out of 10,500 sampled clauses measure conditional ranking. Track
  **all** sampled clauses, keep natural easy wins, include gated-out misses,
  noisy prefixes, competing splits and negative English switches. Use forced
  references only for training a proposal model. Evaluate actual generated
  lists. Capture gate decisions before finalization for training since
  final output with neural weight zero already includes the recovery clamp.
* **Separate tuning from reporting.** Dev, corpus holdout and legacy have
  all informed past iterations. Legacy supplies 81% of ALL. The last
  distillation compared multiple checkpoints and weights on familiar sets.
  Treat those sets as regression tests. Freeze a versioned document and
  source-disjoint split before mining, deduplicate exact and sliding windows
  across references and candidates, exclude test documents from counts and
  all training stages. Fit on train, select one quantized checkpoint solely
  on grouped validation effort with predeclared reachability, drift and
  latency gates. Lock model hash, weights and noise seeds before one test
  run. Retire that test for selection if examined. Use paired uncertainty
  clustered by source sentence across seeds and modes.
* **Report the cost of correction first.** Use typing_eval for picks,
  fix keys, unreachable, churn and mixed methods, typo_reach for paired
  reachability, first_choice_eval for clean strict ranks, probe_forgiving
  plus the bare edit conditions here for robustness. Keep bench.py for
  raw trace replay and the Session bench for latency. Add wrong-switch
  counts on Chinese-only and bilingual composition, tail latency by prefix
  length, first English key, and transfer to unrelated sentences. The
  measured persona's historical tone mix underweights today's bare input.

### Ranked alternatives

Order prioritizes likely toneless benefit within the byte and p95 limits.
Ranges below are **planning targets**, with zero or negative gains plausible.
The older teacher experiment's 83.02% on earlier close lists is a signal,
not a measured ceiling for this student's candidates. Added inference cost
must be offset before considering adoption.

| Priority | Design and expected benefit | Incremental resources | Risk and failure mode |
|---|---|---|---|
| 1 | Retrain the same student with production gates, natural Taiwan text and paired bare slips, calibrated teacher margins and hard control. Target +0.3–0.8 pp clean, +1 pp bare edits. | 0 model bytes, unchanged architecture. Check p95 because changing winners affects later keys. | Low–medium. Prior drift, public-text overlap and bias toward in-gate wins. |
| 2 | Use a small bidirectional syllable encoder or sparse right-neighbor table once per split to reserve 1–2 of 16 paths for plausible suffixes and local edits. Target +0.2–0.6 pp clean and +1 pp @16. | Budget 0.25–1 MB, 0.05 ms gross, about 0.2–2.4 pp/MB and 4–12 pp/ms at that budget. Fund with lossless offsets and shared prefix work. | Medium. Ambiguous segmentation and rare-tail displacement. Pre-pruning evidence can change recovery. |
| 3 | Extend existing one-word context to a short verified clause, bounded to 12 previous tokens, with restart interpolation. Target +0.5 pp on contiguous second clauses, no gain expected on isolated ALL rows. | No new weights. Reuse KV only with matching context, measure cache churn. | Medium. Stale context can harm unrelated input. Clear on focus loss, cursor movement, app-handled keys and reset. |
| 4 | Replace flat context offsets with block bases and u16 deltas. Target exact parity and smaller bytes. Separate experiment from changing scores. | 256 offsets per block, maximum within-block delta 19,676 here. 4,661,280 → 2,348,852 B, freeing 2.31 MB. One additional indexed read. | Low–medium. Validate overflow and malformed data, support old files. Native footprint may barely change. |
| 5 | Much smaller word model with stronger neural context. Test quantized score codebooks or protected Latin and repair rows before deleting counts. Expect losses without retraining. | A 6-bit direct score plus 18-bit ID saves 10.5 MB on 10.5M entries before tables and exceptions. Must preserve probability mass and measure lookup cost. | High. Prior 8M/2M pruning lost 0.9 pp mixed holdout. Earlier 3M/0.75M plus larger student remained behind and slower. |
| 6 | Incremental neural beam sharing prefix KV, replacing trigram and final rerank. Potential access to the 125 beam losses. No positive net estimate yet. | Removing trigram storage frees 19.94 MB. Beam-wide distinct prefixes exceed current close-list work. Measure new KV nodes per key before training. | High. Existing cache clears near capacity, causal scores lack right evidence, and provisional rankings affect pins. |
| 7 | Replace word search with one syllable-to-Han model. Start with aligned non-autoregressive output constrained by readings. Consider a blank/repeat alignment model only for unsplit noisy keys. | Removing all MSTL frees 55.01 MB. Prototype at 4–8 MB total weights. No reliable gain or time estimate. | Very high. Independent labels miss dependencies. Repeated characters, slip alignments, mixed literals, dictionary injection and recoverable alternatives still need constrained search. |

### Next three experiments and stop rules

1. **Training-only trial.** Compare frozen student, matched hard labels and
   teacher margins on the same noisy lists and batches. Select on fresh
   full-stream validation. Stop below +0.3 pp clean toneless or +1 pp bare
   substitutions, on worse effort, >2% perplexity growth, or pronoun and
   orthography drift. Confirm paired generalization once after freezing.
2. **Buy space and time.** Round-trip the block offsets exactly, then
   independently cache immutable prefix work shared by recovery joins.
   Stop compression below 2 MB saved or on any output difference. Stop
   caching below 0.05 ms p95 saved, any memory growth or changed pick.
   Test native and wasm allocation including the upload copy.
3. **Spend only measured savings.** Compare two protected beam slots with
   a fixed-budget right-context proposer against the original 16. Train on
   reachable and excluded targets, including single-key neighbors without
   tones. Stop below +1 pp strict toneless @16 or +0.2 pp @1, on increased
   false switches, or on any newly unreachable typo. Require no regression
   in toned, partial, mixed, wrong-key, picks, peak or p95 and total model
   ≤58,657,484 bytes for every shipping candidate.

## Replay

Start from the reviewed tree with the packed LFS model, pinned reverse
lexicon at `.cache/mcbopomofo/lexicon.tsv`, local legacy source used by
first_choice_eval and the matching default bundle TSVs. Use fresh ignored
directories for both research builds. The patches apply only to copies,
leaving the shipping Zig core untouched. Run the timing probe on macOS.

```sh
unset MISSTYPE_RESOURCES
export MISSTYPE_WORD_LM="$PWD/Resources/word_model.bin" MISSTYPE_WORD_LM_WEIGHT=0.5
res=dist/MisstypeIME.app/Contents/Resources
test -s "$res/lexicon.tsv"
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build dev index-memory wasm -Doptimize=ReleaseFast)
for name in early profile; do
  dir=.cache/$name
  mkdir -p "$dir/core-zig"
  cp -R core-zig/build.zig core-zig/build.zig.zon core-zig/src "$dir/core-zig/"
  ln -s "$PWD/third_party" "$dir/third_party"
  case "$name" in
    early) patchname=early-trigram ;;
    profile) patchname=stage-times ;;
  esac
  patch -d "$dir/core-zig" -p1 < "tools/probes/$patchname.patch"
  (cd "$dir/core-zig" && "$zig_bin" build dev -Doptimize=ReleaseFast)
done
for mode in Chinese Chinese-toneless Chinese-full english; do
  core-zig/zig-out/bin/misstype-index-memory "$res" "$mode"
done
python3 tools/probe_pipeline.py quality
python3 tools/probe_pipeline.py profile
python3 tools/probe_pipeline.py bench
node tools/probes/wasm-load.mjs
early=.cache/early/core-zig/zig-out/bin/misstype-dev
python3 tools/typing_eval.py --save .cache/base.te
MISSTYPE_TONELESS_CAP=12 python3 tools/typing_eval.py --baseline .cache/base.te --save .cache/cap.te
python3 tools/typing_eval.py --bin "$early" --baseline .cache/base.te --save .cache/early.te
python3 tools/typo_reach.py --save .cache/base.reach
MISSTYPE_TONELESS_CAP=12 python3 tools/typo_reach.py --baseline .cache/base.reach --save .cache/cap.reach
python3 tools/typo_reach.py --bin "$early" --baseline .cache/base.reach --save .cache/early.reach
```

The bench reconstructs the previous synthetic fixture (SHA-256 prefix
`b402dddbc860b`) from seed zero and five personas. The quality probe
clears unrelated decoder overrides. No training, teacher inference, user
traces, network requests or private benchmark are required.
