# Technical architecture

## Principles

The system is a pipeline with a stable event log at its center. Capture must remain responsive even when decoding is slow. Every later representation is derived from the raw trace and can be replayed.

Source of truth (decision 2026-09-27; Linux cutover 2026-10-08; the Swift core was retired on 2026-10-09; the Python prototype on 2026-11-11): the Zig core in `core-zig/` is the single implementation of keyboard parsing, decoding, selection and learning, on every platform. Native adapters (macOS IMK, fcitx5, IBus) link its C ABI `misstype.h`; the WebAssembly module is that same ABI compiled for wasm32-wasi (ABI v3), used through `packages/misstype-wasm` by the site, the video renderer and the Obsidian plugin. Tools that measure decoding drive `misstype-dev` (`--decode`, `--replay`, `--session-trace`, `--touch`, `--touch-batch`) through `tools/misstype_dev.py`. Persistent files and configuration stay compatible with what the Swift implementation wrote (frozen fixtures in `tests/capi/golden/`), and the Swift reference's outputs are frozen as golden files in `tests/golden/` ([`zig-port.md`](zig-port.md)). Pinned utf8proc supplies extended grapheme boundaries and canonical equality; it is statically linked.

Names below are the Zig core's (`Session`, `Engine`, `View`, `Lexicon`, `Settings`, … in `core-zig/src/`); names in the macOS adapter section that start with `Misstype` or describe panels and preferences belong to the Swift IMK adapter. Dated experiments behind these decisions are in [`lab-notebook.md`](lab-notebook.md).

```text
input surface / keyboard
        ↓
raw event log
        ↓
phonetic normalization + uncertainty
        ↓
phrase decoder (offline first)
        ↓
optional local model / LLM reranker
        ↓
preview and committed text adapters
```

## Components

### Capture layer

Platform-specific adapters emit `RawEvent` values for both surfaces. The first implementation may be a desktop or mobile simulator. It must not know Chinese rules or call a model.

Touch evidence is the raw `(x, y)` of each tap on a versioned layout (`touch.version = "full-split-1"`: 20 left-hand keys plus tones 3/4, 21 right-hand keys plus tones 6/7). `touch.hypothesis` ranks the five nearest keys of the tapped surface by distance and weight; the raw coordinates are kept beside the hypothesis, never replaced by it. JSONL traces (`tests/fixtures/*.jsonl`) record taps as `touch_down` events with `x`/`y` payloads. Tones stay optional: omitting them only lowers confidence on unique matches, so no dedicated neutral-tone touch gesture is planned (see the answered tone question in the project outline). Decoding lives in `core-zig/src/touch.zig`: `touch.decode` closes runs of Zhuyin taps at tone taps, segments each run into slices of up to 4 taps, and lets each slice offer the readings of its cheapest 24 key combinations (cost `spatial_scale x sum(d - d_nearest)`, default 10, one correction when any tap left its nearest key) so spatial evidence competes with the language score inside the decoder's own beam (`Lexicon.decodeSegments`). A second pass adds keyboard edit repair on the 4 cheapest combinations when the first leaves repairs or unresolved text. `touch.decodeBeam` (16 whole-phrase key sequences) is kept as the measured baseline; `core-zig/src/tests/touch_test.zig` locks both. Not yet wired to `Session`; measure with `misstype-dev --touch` and `tools/noise.py` (lab notebook, "Touch fuzzy port").

### Trace store and replay

Append-only session traces are the source of truth. Replay feeds the same events through the core for regression tests and latency measurements: key strings through `misstype-dev --session-trace` (and `core-zig/bench/replay.sh`), JSONL traces through `tools/replay.py` and `tools/bench.py`. The IMEs keep an opt-in local debug key log for turning a reported bug into a fixture; nothing is stored by default.

### Composition (phonetic parsing)

`Composition` (`composition.zig`) holds the raw keys and parses them into syllables on demand: a tone key closes a syllable, a toneless run stays one fused body that the decoder segments, and Latin runs and punctuation are literals between Zhuyin runs. A `gap` key is a space that is text, never a tone: it ends a pending syllable toneless and separates like a space after a complete one. Session stores Space as a gap while a Latin run is open over a pending syllable (after a Shift tap or `` ` `` the user is typing English, so Space is not tone 1; 2026-12-16), and the opt-in `Settings.auto_space` (C ABI `autoSpace`, default off) inserts `auto` gaps where Chinese meets a Latin run, both ways: before a letter or digit typed in an open run (or the keys a Shift tap re-reads as English) that follows Chinese, and before the first Zhuyin symbol after a run is closed by Shift or `` ` ``. Never beside punctuation, a space or another gap, so a typed space is never doubled; Shift-held letters and English read from bare keys get none (no explicit end). An auto gap is dropped when the key after it is erased and is left out of `rawPhonetic`. Parsing never discards keys; the decoder's alignment maps every output character back to the keys that produced it.

### Decoder interface

Decoding is offline, deterministic and synchronous: `Lexicon.decodeSegments` turns a composition's segments into ranked `Candidate`s (text, score, repair and unresolved counts, and `alignment` from syllables to UTF-16 character ranges). It is always available and needs no model, network or key. The asynchronous model-adapter seam of the Python prototype (`DecoderProtocol`, `decode_with_fallback`, a single-slot runner, a stub adapter) was retired with it; remote assistance (Jev) was removed from the IME on 2026-10-09. A future model must keep the same rule: compute the offline result first and accept a model result only when it is on time and belongs to the current input. An optional `UserLexicon` overlay adds a deterministic bonus to produced candidates for explicitly learned (readings → text) pairs; nil (the default) means byte-identical decode. `Lexicon` decode option `channel` (`ChannelModel`, typed key → intended key → repair cost) is the per-user half of the noisy channel: a learned pair replaces the generic repair cost for that pair only, clamped at `ChannelModel.floor` so exact input keeps a margin; nil by default (byte-identical decode). `Session` sets it per refresh from `Engine.channel_learner` when `Settings.channel_learning` and `user_learning` are both on (core default off), and feeds the learner at learning-grade commits: repairs the committed text used, one-key Backspace re-types, and reverts of a repair by an explicit pick (see Personal channel model in the lab notebook). `repair_cost_offset` and `repair_valid_readings` are the generic half, picked by the user (issue #21): `Settings.repair_strength` (`RepairStrength`; macOS `MisstypeRepairStrength`, a Settings picker that replaced the fuzzy-repair switch; C ABI `misstype_engine_set_repair_strength`). The offset shifts every generic edit-repair tier (transpose, substitute, phonetic, insert/delete) by that many log units, i.e. scales the assumed slip rate by e^−offset; `repair_valid_readings` also runs neighbor/transpose/delete repair on syllables that already spell a real reading (insertion stays gated); such options are word-only (`Option.word_only`): they may complete a multi-syllable word but never stand as a single char, since there only frequency argues for them (好喔→好一). Levels: off (`fuzzy: false`), light (+2, gated), standard (0, gated; byte-identical to before), strong (0, ungated). Both are set per refresh beside `channel`. Tone tolerance and learned channel pairs are unaffected, and light still rescues syllables with no reading (`s3`→你). Measured by the Swift `RepairStrengthSweepTests` (lab notebook, Repair strength; the sweep was not ported): the offset alone moves top-1 by about 2 pp; the gate is the lever. The Swift core also had a re-rank-only corpus-bigram overlay set by a dev `MISSTYPE_BIGRAM` hook (the ChiaKey finding in the lab notebook); it was not ported. Corpus context now comes from the optional homophone word-bigram table (`homophone.zig`, `homophone.bin`) or, when `word_model.bin` is present (mapped read-only via `storage.mapBytes`; macOS and Linux, not wasm), the HPLT word language model (`word_model.zig`): `MSLM` v1–v3 supplies bigram scores in the lattice; `MSTL` v1 and v2 (`trigram_lm.zig`; the shipped 56.35 MB `MSTL` v2 2-level CSR file (blocked context offsets, flag 4) holds 8M MKN bigrams + 2.5M MKN trigrams) supply both the lattice bigrams and a synchronous top-16 N-best trigram rerank over the returned candidate list (score-preserving right-boundary `<latin>`/punctuation/`</s>` rerank so mixed runs stay invariant against pure-Zhuyin splits, and a repair guard keeping higher-repair and recovery-lane candidates below top-1). When an `MSTL` v2 file sets `flags |= 2`, it also carries an embedded `MSNM` v1 per-row int8 4-layer causal character Transformer (`neural_lm.zig`, 3.65 MB, 256-node f16 prefix-trie KV-cache, 16-wide SIMD with ARM64 `sdot` fast path) that synchronously reranks surviving close candidates (margin 3.2 nats, top 5, 2-pass right-boundary EOS). Absent or malformed files leave decoding unchanged.

The MSTL v2 reader also accepts flag 4 (independent of neural flag 2).
It replaces only the trigram entry offsets. Including the final sentinel,
store the first offset of each 256-element block as a little-endian u32,
then all offsets as little-endian u16 differences from their block base.
The first difference is zero. No padding, including before the entries.
Lookups add the two mapped values directly. The reader checks section
lengths before slicing, then block starts, row order, bounds and sentinel.
The offline transcoder rejects a block span above 65,535 and verifies an
exact inverse before writing. Older binaries require the flat variant.

Learned word and context bonuses use toneless keys, but apply only when
every explicitly typed tone in that word agrees with its dictionary reading
(including Space for first tone). Untoned syllables remain unconstrained;
key repairs that preserve a supplied tone can still receive the bonus.
Tone-tolerant alternatives remain candidates at their ordinary repair cost,
and explicit session picks still override the preview. This avoids a stored
暗暗 preference cancelling the first-tone evidence in `0 0sucl`.

A tone key closes a captured run, which can still contain an earlier
untoned syllable. Even when the whole run is a valid reading, the decoder
also tries an apical initial (ㄓㄔㄕㄖㄗㄘㄙ) plus the remaining keys if
an existing two-syllable dictionary word supports that split with no key
or tone repair (`split_valid_tone_runs`). The supplied tone belongs to the
tail; the atomic reading remains viable at its original score. For example,
`-4gj3` can produce 二十五 as well as 二屬. Other valid runs stay atomic;
splitting every vowel combination increased latency and caused a regression
in the typing simulation. This is an offline hypothesis expansion, not a
frequency boost or a change to the captured keys.

Developer ablation only: `Lexicon.repair_requires_no_clean` (default false;
`MISSTYPE_REPAIR_REQUIRES_NO_CLEAN=1` in misstype-dev) gates additional
repair segmentations on whether any complete zero-repair candidate survives
the initial beam, instead of whether its first candidate is clean. It
isolates how language ranking can trigger more search; it does not remove
all score dependence, since the beam is still score-pruned. It is not exposed
in adapter settings or enabled by the C ABI/wasm loaders. The dev typing
experiment found no selection/coverage gain and 20 extra preview changes,
so production keeps its existing gate. Calibration clears this shell flag
to prevent it silently changing the declared parameter profiles.

### Session

`Session` (`session.zig`) owns the composition, picks, pins, the syllable cursor, chunked commit and learning. Every key is handled synchronously and re-decodes the composition (live conversion), so no stale result can overwrite newer input and capture never waits on anything slower than the decoder (per-key latency is measured by `tools/session_latency.py` and `tools/mixed_latency.py`). There is no pause commit: Return commits, and chunked auto-commit (below) keeps long compositions bounded.

### Presentation adapters

The prototype UI shows the live trace, optional preview, committed text, and decoder status. A future IME adapter can consume committed text without changing the core pipeline.

The `packages/misstype-wasm` ESM binding wraps the C ABI compiled for
wasm32-wasi: one engine made from in-memory lexicons
(`misstype_engine_new_from_data`) and one session per `MisstypeWasm`. The host
supplies asset URLs or bytes, feeds DOM key codes (`misstype_key_from_dom_code`),
draws `state()` (the JSON view, `misstype_session_view_json`), passes through
unconsumed keys and drains committed text with `takeCommitted()`; learned
state and the user dictionary go in and out as data. The package adds no
decoding rules or persistent storage.

### Platform boundary: Session

Every editing rule of the IME lives in the Zig core (`core-zig/src/session.zig`), so each platform adapter is only I/O (decision 2026-09-28, ahead of a Linux fcitx5/IBus frontend; before this the rules lived in the IMK controller keyed on macOS key codes):

```text
native key event --adapter--> KeyEvent --> Session.handle --> KeyResult  (one-shot: commit text, pass through, beep, mode flip)
                                              |
                                              +--> Session.view: View  (preedit, UTF-16 caret, candidates, selection, panel visibility)
```

- `KeyEvent` names physical keys by their US-ANSI unshifted label (`kind = .character` with label `"a"`, `.space`, `.shift_left`, …) because the 大千 layout is positional; adapters map scancodes, never layout characters. `release` covers key-up and modifier-only transitions (macOS `flagsChanged`), which only feed lone-Shift tap tracking. `modifiers` is the state after the event. Key tables are data in the core (`misstype_key_from_mac`, `misstype_key_from_evdev`, `misstype_key_from_dom_code` in `capi.zig`), tested on every platform.
- `KeyResult.consumed == false` means the host passes the key to the application after inserting `commit`. Hosts render `view` after every call and skip unchanged state; inserting a commit clears the client's marked text, so hosts record an empty preedit instead of re-sending it.
- `Engine` is the per-process state (decoder, `UserLexicon` and its path, user dictionary, channel learner, 中/英 mode, `ShiftTapTracker`); an engine made from data has no paths and keeps everything in memory. Adapters set `Engine.settings` when preferences change, and it is read once per event, so changes apply on the next keystroke. One `Session` per client (IMK controller, fcitx5/IBus input context, browser page).
- The core has no callback surface: state changes only inside `handle`, `pick` and `commit`. (`InputSessionHost` existed for Jev and was removed with it, 2026-10-09.)
- `misstype_engine_new(resource_dir, …)` (`capi.zig`, `loadDecoder`) builds the shipping decoder (lexicon + local phrases + toneless order + optional homophone table and `english.tsv`, word penalty 0.5) from any directory; `misstype_engine_new_from_data` does the same from bytes. `storage.defaultPath` is `~/Library/Application Support/Misstype` on macOS and `$XDG_DATA_HOME/misstype` (default `~/.local/share`) elsewhere.
- The adapter contract (key translation, applying results, rendering, lifecycle, delivery rules) and the conformance scenarios every platform must pass are in `docs/cross-platform.md`; the Linux (fcitx5) task plan and the C ABI (`misstype.h`) are in `docs/linux-port.md`.
- `Package.swift` declares the macOS targets only (IMK adapter, Settings/installer, Carbon source tool, `MisstypeMacKit` UI types, the Swift bridge to the C ABI). The core is tested by `zig build test` in `core-zig` (CI `zig-core`); `core-zig/src/tests/session_test.zig` (the port of `InputSessionTests`) replays key traces through the session and is the reference for any new adapter.

### macOS adapter (M5)

The macOS system integration is an InputMethodKit target. `IMKServer` manages client connections and each `IMKInputController` owns one `Session` (see Platform boundary); the behavior below is the session's, the controller only translates NSEvents and draws `View`. The macOS adapter runs the Zig core (through the C ABI) for keyboard parsing, composition state, trie-based phrase segmentation, and conservative one-key fuzzy rescue; it sends marked preview text and only committed text back to the client. Space is a boundary, never a commit: after pending keys it marks first tone — strong evidence like any tone key (RIME bopomofo parity, user decision 2026-09-27); reading it as another tone pays 4.0, and 5.0 after a tone key ˊˇˋ˙, because Space also ends a syllable before English or punctuation (2026-12-08: ㄗˋㄩㄢˊ 字元 no longer becomes 資源) — otherwise it stays a literal separator (empty composition passes it straight through); only Return commits — the preview, raw Bopomofo tail included, except that settled words of the run being typed may be re-decided (below) (注音文; a run that cannot start a syllable, like ㄏㄏㄏㄏ, stays raw whole), trailing whitespace trimmed; Shift+Return commits the keys as typed (`rawPhonetic`, never learned) for 注音文 made of valid syllables, like a lone ㄗ. Accepted text settles: earlier runs and words 3+ syllables before the end (one-character words 4+, since transient splits leave them behind; 2026-10-14) become character-level automatic pins (never learned, overridden by explicit picks), so the list only varies text near the cursor. A commit is the "decode later" step (2026-12-15, `Session.revisedCommit`): with no pick, pin, open list or syllable cursor, no raw tail and no English reading, the run being typed is re-decoded with its settled pins released (pins of earlier runs, closed by punctuation, a space or Latin, stay); that reading is committed instead of the preview when it beats the shown text by `Lexicon.commit_revise_margin` (1.0 nat; inf = off), and never when the shown text fell out of its list (a beam artifact). When an embedded `MSED v1` bidirectional ELECTRA discriminator (`core-zig/src/electra_rerank.zig`, MSTL v2 flag `0x08`) is present in `Resources/word_model.bin` (alongside 3-byte calibrated 6-bit MSTL v2 entries under flag `0x10`, packed by `tools/pack_word_model.py`, which keeps the source model's backoff weights since Part 17, and `MSNM v1` under flag `0x02`), live keystrokes pass `.rerank_electra = false` (zero keystroke overhead) and only `revisedCommit` runs `rerankElectra` on fully-toned runs (skipping toneless/partial-tone runs so Return never flips live-previewed toneless text behind the user's back; default margin `2.8` nats, `max_cands = 4`, `pad = 4`, `max_toks = 48` (Part 17; was 3 / 28), commit margin `0.45` nats, candidates scored on `Lexicon.electra_threads = 2` threads (`Evaluator.scoreBatchThreads`; a candidate's score depends only on its own tokens, so threading is bit-identical, and single-threaded targets such as wasm score serially), and `commit_revise_skip_recover = true` when the shown candidate is clean; runtime-dispatched `aarch64 i8mm` `smmla` with `sdot`/portable SIMD fallback). During live typing, `Session` also retains bit-exact cross-keystroke forward DP caches (`Lexicon.BeamCache` for both the clean primary split and `recover()`'s recovery lane, guarded by decoder stamp, `Before`, and an exact UTF-16 offset bound over `settled_dense`) so extending a composition reuses earlier beam columns instead of recomputing from syllable 0. It is a user setting, on by default: `Settings.commit_revision`, C ABI named setting `commitRevision` (`misstype_engine_set_setting`; `misstype_engine_set_settings` keeps it), macOS `MisstypeCommitRevision` (Settings → General → Typing), Linux `CommitRevision` in `misstype.conf` (fcitx5 page, IBus, `misstypectl config`), wasm `commitRevision`. Off commits exactly the preview, as before 2026-12-15. An opt-in local re-decode (Part 18, `Session.localRefine`, off unless `Lexicon.local_redecode_positions` > 0; no user setting) can follow on a fully toned single run: around the commit's most suspicious characters by MSED per-token logits (`Evaluator.tokenLogits`) a 3-syllable span is re-decoded with every other character pinned as settled text, and its reading replaces the commit when it beats the commit by `Lexicon.local_redecode_margin` in that list. An experimental sentence reranker (Part 26, `core-zig/src/rerank26.zig`, `Session.rerank26Commit`) runs after both when a separate base-size MSED model is attached to `Lexicon.rerank26`; only `misstype-dev` attaches one (`MISSTYPE_RERANK26`), so by default nothing is loaded, allocated or started. The model may be MSED v1 or v2 (Part 28: FF weights as int4 codes plus f16 ratios, rebuilt to v1 int8 at load by `expandV2`); `Reranker.load` can map a v1 file, or a cached v1 rebuild of a v2 file, instead of reading it onto the heap. An optional call gate (Part 29, `rerank26.SkipModel`) skips the model when a logistic estimate over pool features known before scoring says it is unlikely to change the commit. With `Reranker.Load.map4` an MSED v2 file is used in place (Part 35): FF blocks stay int4 and are dequantised one 64-row block at a time into a bounded per-thread tile before the int8 kernels. `Session.speculate` (Part 37, experimental) can compute that decision ahead of Return; the commit reuses it only when the committing key is the only event since. The preview itself still never revises settled text while typing. Only the clean head of each run settles (2026-12-08, `Lexicon.settle_requires_clean`): words that are an exact reading of their own syllables, up to the first word read through a repair or left raw. A repaired word may sit on a syllable split the whole input no longer prefers (土耳其 over ㄊㄧ|ㄦ|ㄑㄧ where 天氣 reads ㄊㄧㄦ as one mistyped ㄊㄧㄢ), and settled characters are pinned by offset in the run, so one behind an unsettled word would hold the old split all the same. A pick from the syllable cursor's list re-decodes without the caret the walk parks on the cursor (a mid-composition caret ends a syllable, and a toneless run before it would read as one raw syllable). Continuous toneless pending keys convert live as they are typed (`livePendingCut`: the whole run when it segments cleanly, else up to 3 trailing keys — the syllable in progress — stay raw; with repair on, trailing keys that cannot grow into any syllable but read after one edit (ㄑㄡ for ㄏㄡ), and a run whose first syllable reads only after one substitution, transposition or dropped key (ㄍㄛㄖㄣ for 個人), convert with the run instead, since a raw typo can only be retyped; a key typed three times running marks 注音文 and keeps the old rule; a Shift tap still reads the keys no clean reading covers as English, issue #142), so tones stay optional and nothing waits for space; decode of a 57-key (26-syllable) toneless run measured ~90 ms per keystroke. They are jointly segmented in `decodeComposition`, fused tone-terminated runs are repaired onto the trailing piece, explicit tones are soft hints (same-base variants stay viable with a penalty, late tones re-hit via `retoneLast`), invalid readings get tiered edit repair (transpose 4.0, neighbor- and
phonetic-confusion substitute 5.0 — ㄧㄨㄩ / 捲平舌 / n-l / nasals ride
along even on valid bases, cost-capped so exact input keeps winning;
insert/delete 6.0 stay gated on no-clean-reading; a recovery lane,
`Lexicon.recover`, re-decodes the winning split with valid readings repaired
too and joins a stray key's syllable to its neighbor, adding up to three such
readings in room of their own and clamping unpromoted readings below the first
candidate, so a typo that spells other valid syllables (比方 for 地方,
怎麼北岸 for 怎麼辦) stays one pick away. When a word model is active on a
pure mostly-toneless run (`>= 5` syllables, `<= 1` explicit tone, no adjacent
Latin boundary, `Lexicon.slip_recovery`, dev off-switch
`MISSTYPE_SLIP_RECOVERY=0`), recovery caps search at `top.repairs + 1` edits
(both lane and join variants), enables `slotCompletions` on lone one-character
words in the winning split, and allows shorter-by-1 join candidates to promote
alongside same-length single-repair candidates when clearing
`slip_promote_margin` (6.0 nats, plus a +6.0-nat length-normalization offset
for shorter-by-1 candidates); the English pass and touch beam, which compare
scores across hypotheses, decode without recovery), and destructive editing
(plain Backspace erases one converted syllable when nothing is pending,
else one raw key; Option+Backspace one syllable, or a whole Latin word with
the spaces after it; Cmd+Backspace clears) never commits first. An explicitly picked candidate pins by text (Tab/arrows/
digit/click set `pinned_pick`): continued typing keeps the exact match, else
the first candidate extending it; only unmatched fresh evidence clears the
pin. A syllable cursor replaces the old Opt+Right segment lock (retired:
file-trace showed toneless input only beeped, fully toned input committed
exactly like Return). Plain Left/Right move the cursor over the converted
span — the caret parks at the focused word via marked-text selection and the
panel shows that span's options (`segmentOptions`, beam-independent trie
query); Tab/digit/click pin the choice into session-only `locked`
pins (reading-keyed decisive bonus, held till commit/clear/Escape, never
disk) and advance the cursor to the next word, Up/Down only move the
highlight. Return on a focused word pins the highlighted option if it
differs from the shown text, then ends the walk: caret back at the end,
however far back the cursor was (with return-confirms on, the next Return
commits; decision 2026-11-12 — Return used to pin-and-advance like a pick,
one press per word after the correction). The list also offers what the
same keys spell when divided into other syllables (ㄕㄨㄛ 說 as ㄕ|ㄨㄛ 是我;
`Session.divisionOptions`): likely ones above the single characters, others
below the first five, none but likely ones in a fully toned run. Such a pick
pins its words and keeps the division as a `Split` (run, symbol-key offset,
keys, syllable lengths; `DecodeOptions.splits`), which rules out every
syllable crossing it in later decodes until its keys change or the
composition ends. It is never learned. A pick also holds the text shown in
its run, but for two characters on each side (`Session.held`, settled-style
character pins): typing on frees the last three characters, an edit frees what
follows it. Any
composition edit returns the cursor to end; pins survive tail typing.
Insertion caret (decision 2026-10-07, issues #32/#33): the cursor also sets
`Composition.caret`, a raw-key index, and typing goes there
(McBopomofo-style): the cursor shows its focused list but never arms the
selection keys, so home-row Zhuyin keys type at the caret; Tab/Down/Up arm
them, Esc disarms (cursor stays), a second Esc returns the caret to the end.
Edits run through `Composition.atCaret`, which applies the ordinary
end-of-composition rule to the keys before the caret and re-attaches the
rest, and a mid-composition caret is a toneless syllable boundary in
`segments`/`parsed`, so keys typed there fuse backwards (toneless typing as
usual) but never into the syllable after. `CompositionLayout` maps raw keys
to preview UTF-16 offsets and decoded syllables (a body's keys handed out by
each syllable's key count) and gives the word stops: Option+Left/Right jump
to the previous word start / next word end (decoded words, Latin words,
single marks) and resume the Latin run when the caret lands after Latin
text. Mid-composition Backspace erases the decoded syllable before the
caret (Latin: one letter), Forward Delete the one after; Right past the
last syllable or Esc returns to the end. While the caret is mid-composition
the English pass, settled pins, chunked auto-commit and the re-type channel
heuristic are skipped (they read from the end); returning re-decodes. Known
limits: an English reading of the mixed pass has no layout, so Option+arrows
over it still commit and pass; explicit pins after the caret in the same
run stop matching once an insertion shifts their offset; a lone initial
typed mid-composition can be absorbed by delete repair until its syllable
is complete (at the end it would stay raw as `pending`).
`Candidate.alignment` (syllable ↔ UTF-16 char ranges, rebased across
runs in `decodeSegments`) is the single source for caret placement and span
lookup; the cursor indexes the candidate's own decoded `syllables` (a toneless run is one fused syllable in the composition, so a rebuilt list never matched). The IME never reads surrounding text (`stringFromRange:` on the client): eager per-keystroke lookup segfaulted inside Chromium/Electron legacy client wrappers, offline decoding never needs it, and its only consumer (Jev) was removed 2026-10-09. Lexicon data: `script/prepare_lexicon.py` builds `lexicon.tsv` from pinned McBopomofo sources, then applies `Resources/reading_order.tsv` (hand-reviewed single-syllable top-1 swaps; stale rows fail the build) and adds everyday Taiwanese readings to words it already has (`--colloquial`: 這/那/哪 + measure word fusions, the reviewed rows of `Resources/colloquial_readings.tsv`, 不 words with the citation ㄅㄨˋ; each a step below the word's best reading and never on a reading, toned or toneless, that another word has; 2026-12-08); it also writes `toneless.tsv`, where single chars that share a toneless base swap score slots by NAER standalone frequency. `Lexicon.create(gpa, tsvs, toneless)` reads those scores only for a one-syllable span typed without a tone, so toned input and words never see them; `Lexicon.word_penalty` (0.5 as the C ABI and misstype-dev load it, 0 in a bare `Lexicon`) charges each dictionary word on a path, rebalancing word vs split-into-chars against McBopomofo's inflated single-char scores; `Resources/local_phrases.tsv` is concatenated at load. The IME binary is launched and supervised by TIS on demand — installers and scripts must never start it by hand, or the stray copy squats the `InputMethodConnectionName` Mach service and the TIS-launched instance fails to bind. Panel echoes are muted 150 ms around our own data-set/drive, and
refresh skips identical panel updates (`displayedTexts`) — the file trace
showed every keystroke's setCandidateData auto-firing Changed(first), which
used to drag selection back to 0; mid-composition Shift brush is ignored for
phonetic keys instead of committing, so fast typing never accepts early. A custom borderless `CandidatesPanel` (own NSPanel, vertical list, one page of `View.page_size` rows) mirrors the visible page: single source of truth for the highlight, so no IMK sync loop is possible. Auto-show (`Settings.auto_show_candidates`, macOS `MisstypeAutoShowCandidates`, default off; core/Linux default on) decides whether the panel opens while composing; off, it appears only once selection starts (Tab/Up/Down, syllable cursor; the symbol menu follows the same rule) and closes when selection ends. Return-confirms (`Settings.return_confirms_selection`, macOS `MisstypeReturnConfirmsSelection`, default on; core/Linux default off): while selecting (list, focused word, symbol menu) Return only confirms the pick and leaves selection, the next Return commits; off = Return commits at once. Backspace drops separator-derived pins (`settled_pins`, non-explicit `pinned_pick`) so erasing a space re-opens the full candidate list. The panel draws only rows (and the mark hint in its footer): the composition and its caret are the client's marked text (decision 2026-10-02: the earlier header that re-drew the preedit with our own `|` cursor marker was removed; a client that draws no marked-text caret now shows none). Down/Up step and enter selection mode; Tab/Shift+Tab and PageUp/PageDown turn pages (default bindings, decision 2026-10-05: Tab no longer steps one row; on a single page the first one only enters selection mode, then it beeps; Tab on a focused word pages its options instead of pinning, which selection keys and Return still do), where the selection keys (`MisstypePrefs.candidateKeys`, default home row `asdfghjk`; Zhuyin keys outside the mode, dim labels) and click pick; any other typing leaves the mode, the first Escape leaves it keeping the text, Return commits; Shift+digit is the full-width symbol layer (＠＃＄％︿＆＊（）＋｛｝～), not selection; plain Left/Right walk the syllable cursor back over the converted span — it indexes the top candidate's own decoded `syllables` (never a list rebuilt from the composition, where a toneless run is one fused syllable), the panel lists every word covering the cursor within its Zhuyin run (`cursorOptions`, longest first), and a pick pins only its span while earlier picks keep their characters outside it (`UserLexicon.pin`; session-only, any edit returns to end), Cmd+Left focuses the first word and Cmd+Right leaves the cursor walk without confirming, caret back at the end (bindable `cursorStart`/`cursorEnd`, decision 2026-11-12; with an empty composition they still go to the app), other modified arrows commit first and pass through; caret via `IMKTextInput.attributes(forCharacterIndex:lineHeightRectangle:)` walking back from marked end (McBopomofo-style, no permission needed — an Accessibility detour was tried and reverted the same day), falling back to last anchor then mouse. Preferences (`MisstypePrefs`: repairStrength, toneTolerance, candidateKeys, userLearning) are read live per keystroke from UserDefaults as a `Settings` snapshot and threaded through every decode entry point; the input menu opens the panel. Keyboard and panel options (decision 2026-10-05, issue #12): `Settings.page_size` (candidates per page, 4–10, default 8; selection keys address the first `pageSize` keys, the session pages by it and reports it in `View.page_size`), `keybindings` (`keybindings.zig`: per `Action` — 中/英 toggle, Down/Up step, pages (Tab/Shift+Tab and PageUp/PageDown), syllable cursor (plus first word / leave: Cmd+Left/Right), phrase mark, commit, raw commit, cancel, latin run — a list of `Chord`s or the defaults; `resolve` rewrites a bound chord into the action's canonical key before `type` runs, so the editing rules stay keyed on one key set; a removed default goes to the app, except Shift+Space, which becomes a plain Space; printable keys bind only with Control/Option/Command, editing keys never; explicit bindings win over another action's default; macOS stores the text form in `MisstypeKeyBindings`) (`-`/`=` also page while selecting; a selection key wins over them). `cursor_candidates` narrows the syllable cursor's list (vChewing's "cursor in front of / behind the phrase", checked against its source 2026-10-05): `covering` (default, every word covering the cursor syllable, caret before it), `ending_at` (macOS Zhuyin style: words ending after the cursor syllable, caret after it, so the first Left lists the last word) or `beginning_at` (Microsoft New Phonetic style: words starting at it, caret before it). Core defaults equal the previous fixed behavior. The panel look (`PanelStyle`: light/dark/system, a color scheme (`PanelTheme`: system colors with a neutral gray highlight, or Solarized, Nord, Gruvbox, Catppuccin, each with published light and dark palettes picked by the effective appearance; plus a user-defined one: four colors (background, text, selection key, highlighted row) for light and for dark, stored as `MisstypeCustomTheme` (`ThemeColors`, `bg,text,key,highlight` shared or `light|dark`), edited with color wells and hex fields in the theme gallery sheet `ThemeStudio`, which can start from a preset and copy/paste the text), font size 12–24 with row height scaled, separate font families for the words and the selection keys (`MisstypeCandidateFontFamily`, `MisstypeCandidateKeyFontFamily`; empty = system), a corner radius 0–20 (`MisstypePanelCornerRadius`; rows follow at radius − 4), and a grid layout showing up to 4 pages as columns: Up/Down walk the list across columns, Tab turns pages, only the current page's column is labeled with selection keys) is macOS-only presentation and never reaches the core, with one exception: in the grid Left/Right turn columns (pages, row kept, wrapping like Tab) while the selection keys are armed and the list has more than one page, and stay the syllable cursor otherwise (`Settings.arrows_turn_pages`, named setting `arrowsTurnPages`, set from `MisstypeCandidateGrid`; decision 2026-11-12: the cursor shows a word's list unarmed, so ← → keep walking words until Tab/Down arm the keys, and Esc gives them back; Cmd+Left/Right never turn columns). Settings has Appearance and Shortcuts panes for them. `IMKCandidates` proved undrivable (selectCandidateWithIdentifier: returns YES and moves nothing; synthesized stepping events only beep) and was removed. Punctuation literals and separator spaces pin the current pick and continue (no commit — Return owns that; tone-marking space with pending keys is unaffected). Latin runs work the same way via backtick-toggle (`L:`-marked keys, verbatim: letters, digits and ASCII symbols stay half-width in the run, space too; the toggle or a commit key ends it), plus Shift-hold letters appending inline with no commit; a lone Shift tap mid-composition toggles the same latin run (no commit, no global flip — the 中/英 flip only happens with an empty composition and no run open). An open run survives Esc, Cmd+Backspace and delete-all (decision 2026-10-06: wiping text is not a vote for Zhuyin; only the toggle or a commit key closes it, and the tap that ends it is not a global flip). A run a Shift tap opened that is still open at Return becomes English mode after the commit (`KeyResult.mode_changed`; decision 2026-11-12: the tap flashes 英, so accepting quietly returned to 中 and the next keys came out as Zhuyin); a backtick run is an inline chunk and still closes. When the shown text is stranded Zhuyin (an unresolved syllable, or a raw tail longer than one syllable) the tap first re-reads the trailing Zhuyin keys as the letters typed (`Composition.convertTailToLatin`; tones become digits, Space stays) and leaves the run open, so English typed in the wrong mode needs no retyping and no `mixed_english`. Ctrl is a second route to the marks (issue #137, as the macOS Zhuyin IME does): Ctrl+Shift+key equals Shift+key, Ctrl alone types ，。？； on `,` `.` `/` `;` (keys that are Zhuyin unmodified), and every other Ctrl chord still commits and passes to the app (Ctrl+`[` is Escape in terminals, Ctrl+digit switches Spaces). Smart quotes (`Punctuation.smartQuote`) and the symbol menu (`SymbolMenu`, groups in `Punctuation.groups`; the typed mark is swapped in place via `Composition.replaceLastLiteral`) live in the session, not the adapters. Chunked auto-commit (`commitSettledHead`, `Settings.auto_commit_syllables`, default 24, `defaults write MisstypeAutoCommitSyllables`, 0 = off): once the shown sentence passes the limit, its head — whole words, all but the last `limit / 2` syllables — is returned as `KeyResult.commit` while the tail keeps composing; it only fires when the head is exactly what the keys said (no repairs or unresolved syllables) and no explicit pick, pin, cursor or open list exists, never trains learning, and consumes the head's raw keys. Backspace on a tone that closes a fused toneless body erases one decoded syllable, not the whole body. Backspace keeps an open latin run (and resumes one when it edits back into a latin tail), so fixing a typo needs no re-toggle. Clients that cannot show marked text (decision 2026-10-06, after vChewing's "mitigation level 2": Electron/WebView apps, detected by an `electron`/`mswebview`/`slimcorewebview` mark in Info.plist or `Frameworks/`, plus a built-in list and `MisstypePopupCompositionClients`) get a floating `CompositionPopup` below the caret with the preedit, caret and phrase mark, while the client receives a one-space placeholder as marked text so IMK keeps the composition alive and leaks no later keys; the blanket Electron rule (`MisstypePopupCompositionForElectron`) is OFF by default because several Electron apps (Obsidian) draw marked text fine; apps that do not are listed by bundle ID: built-ins plus a per-app input-menu toggle "Floating composition in this app" (`MisstypePopupCompositionClients` forces the popup, `MisstypeNativeCompositionClients` forces native and wins). The toggle exists because the broken case is a single element (t3code's terminal) inside an app whose other fields work, and the probe could not tell them apart (caret height 18 in the input vs 21 in the terminal was the only difference). Native-vs-popup cannot be detected at run time: after `setMarkedText` the working Obsidian and the broken t3code report identical `markedRange` / `attributedSubstring` / rect results (probe log, 2026-10-06), because those answer from the client's text model, not from what it paints. Marked text is sent as one clause segment per word (decision 2026-10-06, as vChewing/McBopomofo do): `View.segments` (UTF-16 ranges tiling the preedit, from the shown candidate's alignment, with Latin/punctuation gaps and the raw tail as their own segments) and `focus` (the syllable cursor's word); the IMK adapter gives each segment its own `markedClauseSegment` index with underline style 1, the focused word style 2 (thick), so clients draw a split underline. Candidate UI, preferences, and language switching belong at this boundary. 中/英 mode is a global `Engine.english` flag (one keyboard, all clients; Chinese on launch): Shift-tap and Shift+Space toggle, English passes keys straight through like a Latin IME, and a pill flashes plus the input menu shows the mode. Event inlet is raw `handleEvent` (vChewing parity, NOT `inputText`): the server takes the managed path whenever `inputText:key:modifiers:client:` exists and `handleEvent` never fires (verified 2026-09-18), so the controller omits it and parses NSEvents once — tap detection tracks Shift modifier state transitions with hold/cooldown guards, never event types (Electron duplicates cycles). The Zig core is the single source of truth for that behavior (see Principles).

The IME bundle also owns its Text Input Services presentation metadata. The
bundle and the visible `Misstype.Zhuyin` input mode are localized through
`Resources/*/InfoPlist.strings`; the input mode ID must be mapped explicitly or
macOS falls back to showing the internal reverse-DNS identifier in the
Command-Space menu. `tsInputMethodIconFileKey` and
`tsInputModeMenuIconFileKey` point at the bundled 16×16
`MisstypeMenuIcon.tiff` (22×16, 16 px high); the larger `MisstypeIcon.png` remains the app master so
Text Input Services never uses a 1024×1024 asset as a menu row. The smooth
app master lives in `MisstypeIcon.svg`/`MisstypeIcon.png`; the menu version has
its own pixel-grid source in `MisstypeMenuIcon.svg` and is exported as a hard
edged 16×16 TIFF.
The product logo is separate from the IME icon: a keycap whose face is
two different eyes and a mouth. The dark bar is decoded text, the lilac
caret (`#A496D6`) is text still being composed, and the peach wavy line under
them is the raw trace, kept and never replaced (capture first, decode
later). It names no input method, so it fits Bopomofo and any IME added
later. There is one variant: a flat cream key on a dark tile, sitting on a
soft lilac-grey shadow rather than a solid lip so the bottom does not read
heavy; the dark tile keeps it distinct on light and dark backgrounds alike.
The source is `MisstypeLogo.svg`, on a 64-unit grid so shapes land on whole
pixels at 16 and 32 px; `MisstypeLogo.png` is the 1024 px export. The same
mark is the Settings About pane image, the website header and favicon
(`site/icon.svg`, `site/favicon.svg`), the editor PWA icon
(`site/editor/icon.png`) and the README logo. The bundle, input mode and
menu icons above stay unchanged.

Icon design rules (logo, favicon, any future mark), because small renders
get misread:

- No elongated or rounded shape pressing into, entering, or resting its tip
  on the peach key or any small pink spot. Keep pointers apart from the key,
  or drawn unmistakably as a hand (outlined, bent at the knuckle, with a
  thumb).
- Never fill a finger or hand solid; outline it, or leave it out. A solid
  finger stops reading as a hand and becomes a wand, pen or blob.
- Check every candidate at 16 px and 32 px and slightly blurred, on light
  and dark backgrounds; that is where misreadings happen. If a detail is
  under one pixel at 16 px, simplify the favicon rather than shrink the logo.
- Have a second person look at the small sizes before an icon ships.

**App Sandbox (macOS, decision 2026-10-04, from vChewing's design).** The IME is signed with `Resources/Misstype.entitlements`: `app-sandbox`, `network.client` (Sparkle update checks and downloads; decoding opens no socket), `files.user-selected.read-only` (Settings → My Dictionary → Import… reads the one file the user picks; the merge goes into the editor and applies only on Save) and the `mach-register.global-name` exception for the IMK connection name (must equal `InputMethodConnectionName`). A sandboxed process cannot obtain a global keyboard tap, which backs the privacy stance. Consequences: `homeDirectoryForCurrentUser` resolves into `~/Library/Containers/org.misstype.inputmethod.Misstype/Data`, so the user files and the debug log live there (the paths in `cross-platform.md` §6 are container-relative); pre-sandbox files in the real home are not migrated (closed beta, never published). Anything outside the container needs a user-granted bookmark (not used yet). Verified on a real Mac (2026-10-04, ad-hoc signed build): IMK connection, typing and marked text, candidate panel, Settings Reveal in Finder, user dictionary save. Not yet verified: Developer ID signed/notarized build from `package_release.sh`.

## Core data contracts

The adapter contract is `misstype.h` (`misstype_key_event` → `misstype_key_result`, `misstype_view` or its JSON form); [`cross-platform.md`](cross-platform.md) defines how adapters apply it. Raw traces keep the capture format, one JSON object per line:

```text
RawEvent {
  session_id, sequence, timestamp_ns,
  surface: left | right,
  kind: touch_down | touch_move | touch_up | key | gesture,
  code?,             # BPMF:<key>, BPMF_FUZZY:<key>, LATIN:<text>, SPACE
  payload?           # touch: { x, y, layout, … } normalized to the surface
}
```

Use monotonic timestamps for ordering and a separate wall-clock field only for diagnostics. Sequence numbers make dropped or duplicated events detectable. `tools/misstype_dev.py` (`trace_input`) documents how a trace maps onto session keys or touch taps.

## Decode policy

### Chunked commit with mixed input

Chunked auto-commit operates on the settled, whole-word prefix even when the
composition has a later unresolved tail. The prefix is committed only when its
rendered word maps back to the exact captured phonetic keys; repaired words are
left in the composition for correction. Raw Latin runs (including text entered
with Shift) and exact automatic English spans are skipped while matching the
Chinese prefix, so a long mixed-language composition cannot make earlier safe
Chinese text stop committing. Automatic English spans carrying an edit remain
uncommitted until Return.

1. Keep every key; parse and segment without blocking capture.
2. Re-decode the whole composition on every key (live conversion); there is
   no debounce.
3. Commit on Return, or a settled head through chunked auto-commit.
4. Tone marks are optional hints: an exact-tone match commits at full
   confidence, a unique toneless match at reduced confidence, and an
   ambiguous toneless match stays a visible fallback for later repair.
5. Decoding is offline only. Remote assistance (Jev, an opt-in LLM
   re-ranker) was removed on 2026-10-09; LLM re-ranking remains a
   tools-only experiment (`tools/lm_choose.py`), never wired to the IME.
6. There is no asynchronous result to reconcile: decoding finishes inside
   the key event that triggered it.
7. User phrase learning (default on, opt-out in Preferences; local JSON
   only, never network): committing after an explicit pick
   (Tab/arrows/digit/click — never separator pinning) that corrected
   something records word-level (readings → text) pairs
   (`UserLexicon.learnedWords`): cursor picks of 2+ syllables still pinned
   at commit, words a whole-sentence pick changed versus top-1, or the input
   itself when it is one word. A pick that only confirms what was shown (top
   row) pins for the
   session but never trains words or the channel model (`learn_pins`;
   learning confirmations stored the decoder's own mistakes, 2026-10-06). Whole
   sentences are never stored — the decoder boosts only dictionary words, so
   they never applied. Single characters inside a sentence are learned only
   in context, keyed "previous word|readings" (下次|ㄗㄞ -> 再), and boost
   that char only after that word in the same run — a global 再 bonus would
   bury 在. File format v2; v1 stores load empty (user-approved reset of
   the inert whole-sentence entries). Pairs go into a local capped JSON store
   (`~/Library/Application Support/Misstype/user_phrases.json`, portable —
   copy it to export, Reveal/Clear in Preferences). The next decode of the
   same readings boosts the learned text (+6 first pick, +1 per repeat,
   cap +10). Learning never creates new segmentations, only re-ranks
   produced candidates.
9. User dictionary (explicit, local, always on): unlike learning it creates
   paths. Shift+Left/Right mark syllables of the converted text (from the
   cursor, else the end); `View.mark` carries the UTF-16 range, the
   text, the toned reading and what Return will do. Return files the 2–8
   syllable span in `UserDictionary` (`user_dictionary.tsv`, sibling of
   `user_phrases.json`: `text reading [weight]` (vChewing userdata format; the legacy `reading<TAB>text` order is still read, decision 2026-10-04), `!` lines hide a
   built-in word) or, when the pair is already there, removes it; it never
   commits. `Engine.setUserDictionary` persists and calls
   `Lexicon.applyUserDictionary`, which writes the words into the trie
   as ordinary entries (default weight 0, above every built-in score) and can
   restore the built-in lexicon exactly; readings come from
   `Lexicon.readings`, the tone-exact path of the
   displayed word, so toneless typing still files toned readings. A mark may
   not cross punctuation/Latin or raw-Zhuyin text. The file is re-read when a
   composition starts if its mtime changed, so the macOS Settings "My
   Dictionary" pane (a text editor over the same file) and any external edit
   apply without a restart. Linux (fcitx5) gets the same behavior through the
   C ABI: `misstype_engine_set_user_dictionary_path` and the appended
   `misstype_view.mark_*` fields; the addon draws the mark as a highlighted
   preedit segment and the hint in the aux-down line (C13); the browser through
   `misstype_engine_set_user_dictionary_text`. Linux has a GTK4 editor, macOS
   a Settings pane, the web editor its own pane.
8. Syllable cursor (no modifiers): going back pins a word choice as a
   session-only decisive bonus (+1000, same overlay mechanism as learning
   but never persisted); the sentence still commits once at Return.

Remote input is opt-in and should be represented in the UI and event metadata. No remote call is required for correctness.

## Repository shape

```text
core-zig/src/         the core: session, composition, lexicon, touch, english, C ABI (capi.zig)
core-zig/src/tests/   behavior suites; core-zig/bench/ golden gates
Sources/              macOS: IMK adapter, Settings, installer, Swift bridge to the C ABI
linux/                fcitx5 addon, IBus engine, packaging (AUR, native)
packages/             misstype-wasm (JS binding), obsidian-misstype
site/                 landing page, demo and web editor (Vite)
tests/                fixtures, golden files, C ABI smoke, wasm and tool tests
tools/                replay, measurement and evaluation scripts (drive misstype-dev)
script/               build, install, release and check scripts
docs/                 decisions, status, lab notebook
```

## Failure and observability

Capture failures must be visible and recoverable without losing already-recorded events. Decoder failures fall back to the last offline result. Record structured metrics for event drops, queue depth, decode latency, timeout, confidence, and decoder source; never log raw text by default.

### Mixed-language decode

`english.mixedPass` (`english.zig`) reads bare keys as English when that wins on score: candidate English spans (exact words of an `EnglishLexicon` or one edit away for words of 5+ letters) are decoded as latin segments through `decodeSegments` and priced `word ln p - 6 x edits - switch_penalty` (default 4) against the all-Chinese reading. The English list is built by `script/prepare_lexicon.py` from the pinned FrequencyWords source into `.cache/frequencywords/english.tsv` and is optional: without it nothing changes. Measurements and limits are in the lab notebook ("Mixed Chinese/English without a switch").

Session wiring: after the live preview, `Session.refresh` calls `applyEnglish` when `Settings.mixed_english` is on and `Engine.englishLexicon()` has a list: built from `english.tsv` the first time mixed English needs it (the C ABI builds it when settings turn mixed English on), or handed over by `misstype_engine_load_english`. The English reading is inserted first when it beats the Chinese one by `english.auto_margin` beyond the penalty, second within `suggest_window`, else not at all. Inserted readings are tracked in `complete_texts`: preedit shows no raw tail with them, and they are excluded from settled pins, `pinDifferences`, the syllable cursor (`focusFrame`), chunked auto-commit and learning, since their positional run indexes differ from the composition's. Punctuation, earlier latin keys and spaces in the composition are carried through unchanged; English spans are bare letter keys, optionally led by Shift-typed latin capitals (`Python`). Live readings show the syllable being typed as raw Zhuyin and charge `raw_key_cost` per raw key; a different extra letter after a whole word is never read as a typo. macOS default off (`MisstypeMixedEnglish`); core, C ABI and the browser binding default on when the word list is present.

### Developer word-model experiment (2026-10-14)

`word_lm.zig` reads complete word-pair counts with absolute-discount conditional
probabilities and add-one unigram backoff. The optional model interpolates its
log conditional probability with each lexicon entry score **inside** word-path
search, before beam pruning. Lexicon scores are heuristic scores, so this is
score interpolation, not interpolation of two normalized probability models.
Repair costs, user learning and locks retain their existing terms. At positive
weight this model replaces the later homophone PMI rerank; zero weight retains
it. The developer CLI alone loads `MISSTYPE_WORD_LM` with an explicit
`MISSTYPE_WORD_LM_WEIGHT`; platform adapters have no loader for this full model.
No model is bundled and defaults stay unchanged. Interactive prefixes use BOS
but no EOS bonus. Unknown words use UNK; unknown Chinese glyphs in training are
mapped to UNK. The existing beam and per-reading entry cap still bound recall.
Model counts and source provenance are generated locally by `tools/word_lm.py`;
fixed dev comparisons run through real Sessions with `tools/eval_word_lm.py`.


### Repair picks and captured readings (2026-10-14)

A positional Session pick is keyed by the captured, toneless reading at its
run-local character offset. Decoder paths may use repaired dictionary readings;
they also check the captured span key for positional pins and entry-cap bypass.
This honors explicit repair choices without replacing raw keys or changing edit
costs. Legacy dictionary-reading lookup remains compatible. Reproduction,
paired typing results and intentional replay updates: [repair-pick.md](repair-pick.md).


### Optional sparse word model (experimental)

The offline decoder accepts the full `MWLM` table and `MSLM` v1 through
`word_model.Table`. MSLM stores sorted hash/unigram/backoff word records
(16 bytes) and sorted vocabulary-ID/direct-mass pairs (12 bytes). Pruning
transfers deleted probability mass to unigram backoff; parsing validates
normalization and special symbols. The scorer and repair search are shared.

The C ABI (and so the wasm module) exposes `misstype_engine_load_word_model(engine, ptr, len, weight)` for explicit
experiments only: MSLM, at most 8 MiB, finite weight in [0,1], one successful
load per initialization. The decoder owns a copy; the upload buffer can be
freed. A model read from a resource directory (`loadDecoder`, and
`misstype-dev`'s `MISSTYPE_WORD_LM`) is validated once and the decoder adopts
the file's buffer instead of copying it (`Lexicon.adoptWordModel`). Loading
resolves each lexicon entry's model ID (`Entry.lm`, kept across user
dictionary overlays); a decoded word carries its ID as the next word's
history, and a 16K-slot memo of ln P(w | h) per decoder
(`word_model.LogCache`) answers the pairs each key re-scores. The memo is
exact and, like the rest of the engine, single-threaded (2026-12-08,
`lab-notebook.md`). A positive weight replaces homophone reranking.

Left context (`Lexicon.DecodeOptions.before`, 2026-12-08): a composition's
first word is scored after what the session last committed in place
(`Session.before`: its last word, `<latin>` after English or digits, or
sentence start), so a clause typed after Return or after a chunked
auto-commit keeps its bigram (再/在, 的/得). The committed word may have
ended its sentence, so the first word is scored P(w | word) + P(</s> | word)
P(w | <s>) (`committed_boundary`); a word the model does not know keeps
sentence start. The context lives in memory only and returns to sentence
start whenever the text before the caret may have changed without the
session: any key the app receives, Escape on a composition, a commit
ending in punctuation, Zhuyin or a symbol, Space after Chinese, and
`commit()`, which every adapter calls on focus out, deactivation and client
reset. Later runs of a composition read `<latin>` after an English word or
number in the same clause and sentence start after punctuation, as before.
Without a model nothing changes. The JS URL loader
falls back to the existing optional homophone table on failure. No model or
new weight becomes a shipping default. Results and limitations are in
[lightweight-models.md](lightweight-models.md).

### Sentence reranker and syllable encoder on macOS

Packaged macOS releases set `MisstypeV82Trial` and stage three model layers
through `script/stage_v82.py`:

1. **Stripped word model (`word_model.bin`, 43.72 MiB)**: derived at packaging
   time from `Resources/word_model.bin` by `script/strip_word_model_msed.py`,
   clearing `MSTL` v2 flag `0x08` and dropping the trailing 10.37 MiB small
   MSED section (verified by pinned input/output SHA-256). One Zig engine reads
   both `word_model.bin` variants (`flags=0x1e` with small MSED for Web, npm,
   Obsidian and current Linux; `flags=0x16` without it for macOS).
2. **Native int8 syllable encoder (`model94b.mssy`, 9.36 MiB, `core-zig/src/syl_enc.zig`)**:
   a 4-layer Pre-LN bidirectional Transformer (`d=320`, `h=5`, `d_ff=1280`,
   `max_len=64`, `MSSY` v1 with CRC32) auto-loaded by `loadDecoder` when
   present in the resource directory (and loadable via
   `misstype_engine_load_syl_enc`). It runs at most once per clause at Return
   (zero work on ordinary keys), scores only lexicon-allowed characters per
   typed `(base_id, tone_id)`, feeds a `w=0.08` search bonus into Return-time
   word search, and supplies an auxiliary score with repair-neutral position
   masking to the accept rule. Loading it disables any embedded small MSED so
   older `word_model.bin` files also work cleanly. Missing, corrupted, or
   unsupported-version files fall back silently without losing typed text.
3. **8-layer sentence judge (`V82/`: `t83v3.msed`, 60.87 MiB, two exit probes,
   and `skip.txt` + `toneless_skip.txt`)**: loaded via
   `misstype_engine_set_trial_reranker` when both Smart ranking
   (`MisstypeV82Mode == "smart"`, default) and commit revision are on. It
   covers full-tone, partial-tone, and toneless commits with style-dependent
   thresholds and a separate toneless call gate.

Switching Settings → Decoding to Standard turns off **only** the 8-layer judge;
the syllable encoder stays active so Return-time reranking maintains full-tone
quality without the embedded small judge. Switching never replaces the session,
its raw input, or the user's dictionary. Web, npm, Obsidian, and current Linux
packages continue to ship the unmodified `Resources/word_model.bin` without
`V82/` or `model94b.mssy`.
