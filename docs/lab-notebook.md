# Lab notebook

Dated experiments, measurements and decisions moved verbatim from
[`project-outline.md`](project-outline.md) on 2026-11-11, so the outline can
stay a short statement of goals and milestones. Entries describe the code as
it was on their date: paths under `Sources/MisstypeCore/` and `src/misstype/`
are the retired Swift core (replaced by `core-zig/` on 2026-10-09, last
present at commit `c89b857`; its `--decode`/`--replay` app modes and
`MISSTYPE_*_SWEEP` tests were not ported, see
[`zig-port.md`](zig-port.md)) and Python prototype (retired 2026-11-11);
`PYTHONPATH=src python tools/...` is now `python3 tools/...`. The
measurements stay valid as records; rerun them with the current tools before
relying on a number. Add new experiments at the end, dated.

## M4 — Local model and optional LLM: findings

Finding (local-LM repair falsified, 4 synthetic cases, `tools/lm_rescore.py`):
qwen2.5 0.5b/1.5b via localhost ollama, temp 0, repair-mode with a
verify-then-accept gate (same length + per-char toneless-base match).
Zero top-1 flips: 2 verbatim echoes, 1 near-miss pick (答對 for 打對,
defensibly fluent), 2 hallucinations correctly gated to fallback
(海 for 測, 汝 for 你). Warmed latency 0.6–2.7 s per sentence — usable
only behind the async deadline seam, never inline. Lesson: the offline
decoder's job is recall (truth in top-N, now top-8), and any generative
adapter ships only with the verification gate. Next lever with proven
ROI is a visible candidate window over the existing top-8.

Finding (scoring rerank falsified for qwen2.5 ≤1.5b instruct,
`tools/lm_rerank.py`, llama.cpp server + local GGUF, char-trie edge
scoring): bare-prefix scoring flipped 打對 but was methodologically
unsound (instruct model without template puts mass on 答案/Engl-style
continuations; targets routinely miss top-200). Chat-template scoring
is clean and fast (4–6 requests, 60–840 ms) but flips nothing —
0.5b and 1.5b agree, controls hold. Verdict: instruct-tuned ≤1.5b
models cannot rank single-character continuations reliably; rerank
needs base (non-instruct) weights or bigger iron. The seam, protocol,
and fixtures stay — the model choice (M4 open question) is still open.

Finding (corpus bigram falsified decisively, 6.8M-dialogue LCCC/MIT
counts via `tools/corpus_bigram.py`, same uniform mechanism as the
wordlist run): the table loads (2.2M pairs) and the mechanism runs,
but full sentences degenerate into common-char soup
(A-case: 策是一下回不回答對 repairs=3; long: 好哦先在看看回不回…),
because per-char bigram variance (±several points × 26 syllables)
steamrolls word scores, tone exactness, and repair penalties alike.
Pair margins confirm it: 不打/不大 11784/10663 (Δlog 0.1, needs β>12
against word Δ1.18 — no sane weight works), 以辨/以便 17/308 and
識成/是成 0/4009 (adversarial both sides), 功嗎/功麼 unattested.
QingJian ships this shape successfully — likely because pinyin input
has no tones, so bigram carries load that tones already carry for us,
and because of careful interpolation we did not build. Lesson: for
tonal Zhuyin fuzzy input, n-gram context is the wrong lever; the
residual ties (不大/便是/麼/大隊) need user signals — phrase learning
(explicit opt-in) or the visible window — not a bigger count table.
Reverted fully (scores byte-identical to pre-experiment); the script
and counts stay under ~/.cache as the negative-result record.

Finding (trigram rerank falsified, same protocol via `tools/tri_rerank.py`,
18M distinct trigrams from the same LCCC run): 0 flips, active damage —
打對 falls to 測試以下會不會大對, 辨識 to the 哦-variant. Mechanism:
only 2 of 17 needed trigrams are attested (formal phrasing absent from
casual dialogue), so floors decide and the colloquial bias (哦, 以下)
wins ties; controls hold only via the acoustic tiebreak. The count
family is dead for this job (wordlist-bigram adversarial, corpus-bigram
steamrolls, trigram sparse-and-colloquial). Remaining honest levers:
user phrase learning (deterministic, local-only, now default-on) and the visible
window (shipped); neural rerank needs base weights or bigger iron.

Finding (choice rerank falsified, `tools/lm_choose.py`, localhost ollama,
temp 0, strict index-parse with abstain-to-offline): repair asked for
generation and scoring asked for calibration — choice asks only
discrimination (pick one number from the offline top-8, hallucinations
unrepresentable). Still dead. 1.5b: 0 flips (dada truth #8 打對 sits in
the list, model picks #6 答對), 1 WORSE — the lone clean control 你好
gets replaced by ㄋㄧˇ好, junk containing raw Bopomofo: the model cannot
even recognize well-formed Chinese. 0.5b: 0 flips, 3 WORSE (你好→擬好,
大對→大堆), always-vote-#3 position bias, 0 abstentions across both
models (they always vote, even wrongly). yue (truth outside top-16) stays
junk→junk as designed. Warmed latency 73–485 ms (1.5b; first call 5.4 s
cold) — faster than repair-mode, moot on quality. Verdict: instruct-tuned
≤1.5b is now 0-for-3 framings (generation, scoring, choice); neural rerank
still needs base weights or bigger iron. Side calibration: nihao-wrongtone
resolves to 泥好 (CER 0.5) on the real 112k lexicon — the old "wrong tone
recovers to 你" finding was fixture-lexicon-backed and does not transfer;
future controls must be cut against the real table.

Decision 2026-10-09: Jev was removed from the product (IME, core and
settings; maintainer decision during the Zig port). The findings below stay
as the research record; the `tools/lm_choose.py` harness remains a
tools-only experiment.

Finding (Jev choice, `tools/lm_choose.py --backend jev` + `tools/jev_choice.cjs`,
Vercel AI Gateway `typesafe-ai/jev`, 5 cases x 3 reps): architecturally the
cleanest fit yet — typed Choice over the top-8 (no text, no parse), native
probabilities, 307–585 ms in-model, ~8.6k input tokens total (~$0.0004).
Behaviorally: safe but useless. 0 flips, 0 WORSE, 0 abstains, bit-identical
picks across reps. Controls hold at sane confidences (你好 1.0 x3,
junk-vs-junk ~0.5). But dada repeats the qwen miss almost exactly — #6 答對
at 0.97 x3 with truth #8 打對 sitting in the list. A 0.97 on the wrong
answer is a calibration data point against RLCD claims outside their
workflow distribution (n=1 case, not a calibration study — stated as such).
Confidence-threshold abstain changes nothing on this set (all picks >= 0.5,
nothing WORSE to save). Verdict: Jev passes the safety bar qwen failed
(never regresses, deterministic) but fails the flip bar all the same;
the 答對/打對 class needs a user signal (learning/window), not a better
voter. Toolchain note: Gateway evaluation is AI-SDK-only (no REST), so the
backend is Python-orchestrated + thin node helper with a self-bootstrapping
`ai` package (never vendored); ESM import ignores NODE_PATH, hence `.cjs`.

Follow-up (flow design falsified too, `--jev-mode noul`): TypeSafe's own
guidance says to decompose into parallel atomic questions combined in code,
so the same 5 cases ran as 8 parallel boolean Nouls per request with code
argmax. Identical picks to single-Choice on all decidable cases (long #1,
dada #6 答對 at 0.86–0.88 with truth #8 at 0.16–0.18, wrongtone #1, toned
#1 at 0.89–0.90); only pure-junk yue wobbles (#1 vs #6, max ~0.3 — honest
low-confidence disagreement, same CER). Mechanism is not the blocker: two
flows agree, both confidently wrong on dada. One constructive signal: Noul
max-prob reads as a usable uncertainty meter (0.9 clean / ~0.5 mid / ~0.3
junk), better behaved than Choice's 0.97-on-wrong — if Jev ever assists,
Noul-argmax with a threshold is the right shape. Standing verdict across 2
models x 4 framings (generation, scoring, choice, decomposed-noul): the
答對/打對 class needs a user signal, not a better voter.

Finding (ChiaKey word bigram, 2026-09-27, `tools/bigram_eval.py` +
`tools/chiakey_export.py`, 40 dev + 40 holdout synthetic sentences from
`cursor_replay`, toned + toneless; baseline top-1 dev 56/80, holdout
55/80). Hypothesis: a word-level, Taiwan-corpus homophone bigram (ChiaKey
Lexicon 2026.09.3, previous-word -> current-word bonus) can replace Jev
for tie breaking where the char-level LCCC bigram failed. Results:
(a) ChiaKey's bigram table over our lexicon: clean/ODbL 0 flips at any
weight; full (CC BY-NC) at weight 3 +3/-0 (上線 after 還沒, 已經寄出).
Safe but nearly inert — rows exist only where they change a pick under
*ChiaKey's own* unigram, and most of our misses are single-char ties
(帶/代, 再/在, 做/作, 吃/持, 得/的) that their unigram already decides, so
no row covers them. (b) ChiaKey unigram replacing ours: +21/-21, net 0
(scale 1/3/6 all alike); with its bigram +25/-22. It fixes exactly those
function-word ties but breaks 他→她, 你→妳, 那→哪, 在→債/再, 時間→事件,
and the damage concentrates in toneless input (+13/-15 vs toned +8/-6):
KeyKey scores rank words *within* a reading, so they are not comparable
across tones, which toneless decoding needs. Decode ~2x slower (27 → 55
ms mean, bigger table). Verdict: no drop-in replacement for Jev; the
lever that transfers is the *data*, not the table — a per-reading
function-word tie fix on our unigram (the 帶/再/吃/得 class) and a
bigram layer calibrated against our own unigram with our own held-out
fix/steal gate. `ContextBigrams` stays as a nil-by-default seam
(`MISSTYPE_BIGRAM`/`MISSTYPE_LEXICON` dev-only env hooks, byte-identical
decode when unset); ChiaKey data stays in `~/.cache`, never committed
(full table is CC BY-NC; clean is ODbL, share-alike on derived DBs).

Follow-up (within-reading reorder, `chiakey_export.py --reorder`): keep
our lexicon and scores, only permute score values inside one exact
reading into ChiaKey's order, so cross-reading (toneless) comparisons
keep our scale. Single-syllable readings only: +6/-1 (dev +4/-1, holdout
+2/-0; 帶, 做, 門 fixed; 喝→呵 broken, ChiaKey margin 0.03). All readings:
+7/-3 — multi-syllable reorder adds 你的→妳的 and 會不會→會部會, so
it is worse. Adding the full bigram at weight 3 on top: +10/-3. The
single-syllable reorder flips top-1 on 276 of 1309 readings, and the
battery covers only a handful, so the flips need human review before
shipping. ChiaKey's margins are near ties (帶/代 0.01), so no margin gate
separates good flips from bad. Still open: accept or reject each flip,
and the license terms for shipping a derived order.

Shipped (curated order, `Resources/reading_order.tsv`): 276 flips
hand-reviewed for "which char is typed alone in Taiwan everyday
writing". 95 accepted (帶, 做, 門, 聊, 店, 記, 見, 住, 常, 話, 還, 睡, 認,
嗯, 嘛, 的 ㄉㄧˊ …), about 40 rejected (呵 over 喝, 宜 over 一, 甚 over 蛇,
中 over 重, 維 over 為, 各 over 個, 加 over 家, 劉 over 流 …), the rest
left alone as near ties or rare chars. `prepare_lexicon.py` swaps only
the reviewed pair's scores and fails on stale rows. Battery: +6/-0 (dev
56→60, holdout 55→57, i.e. 111→117/160), offline, decode latency
unchanged (dada ~50 ms, 26-syllable ~90 ms). The rows are our own
decisions (no ChiaKey scores copied); ChiaKey was only the source of
candidates. Toneless cross-reading misses (吃→持, 再→在) stay open;
they need context, not per-reading order.

Finding (toneless cross-tone order, NAER 通用詞頻表, 2026-09-27). After
the curated order, 38 of 43 battery misses have no ChiaKey bigram row
(so it is a data gap, not a trigger problem). Most are toneless
cross-tone picks (吃→持, 請→情, 貴→規, 嗎→馬, 找→照): McBopomofo's char
counts include bound morphemes (持 via 支持, 情 via 事情), so formal
chars beat standalone ones. NAER's word-frequency table counts segmented
tokens, so a single char's value is its standalone use (吃 931 vs 持 48
per million; CC BY 4.0). Falsified first: interpolating it into
unigrams. At 0.5 the gain nets ~0; single chars only at 0.9 gives +7/-4
(記得→及的, 吃辣→吃那: standalone chars outgrow words and the 5.0 repair
cost); all words at 0.9–0.99 also brings 週→周 variants. Scale changes
leak everywhere. Also falsified: a lexicon-wide slot permutation within a
toneless base. On a fresh set (400 Common Voice zh-TW sentences, CC0,
unrelated to tuning, 800 cases) it scored +32/-17, but toned was +15/-16
churn, because it rewrote each char's own-reading score. Shipped:
the same permutation as a *toneless-only* override (`toneless.tsv`, 4,616
chars). It is read only for a one-syllable span typed without a tone, so
toned input is untouched by construction. Common Voice: 459→475/800,
+17/-1 (toned 0/0). Battery: 117→122/160, +6/-1. Both breaks are word
vs char segmentation (這件事|請, 刷|處) that the old order hid by
accident. Offline; latency unchanged (dada 51 vs 52 ms, 26-syllable 93
vs 95 ms, sequential). `tools/bigram_eval.py --set cv` is the new
held-out gate (sentences stay in `~/.cache`).

Finding (word vs char segmentation, per-word cost, 2026-09-27). Of 325
Common Voice misses, 179 are segmentation errors, mostly a dictionary
word losing to a split into common chars (面試→面是, 各式→個是,
進程→近成, 成見→成件). Scores explain it: relative to NAER's token
counts, McBopomofo single chars are about 1.26 too high and words about 0.48
too low (medians over 5.6k chars and 63k words). So each extra token is
over-rewarded by about 1.7 (面試 -11.9 vs 面+是 -11.1; NAER -11.3 vs -13.1).
Fix: the classic word insertion penalty, a constant cost per dictionary
word on a path (`LexiconDecoder.wordPenalty`; `LexiconLoader` sets 0.5;
core default 0 keeps fixtures identical). Sweep on Common Voice (800):
0.5 +18/-3, 1.0 +25/-11, 1.5 +33/-15, 2 +33/-17, 3 +37/-22. Larger
values fix more words but merge toneless coincidences faster (想吃→相持,
在找→在朝, 弟弟→低低: under toneless input any tone forms a word).
Synthetic battery at 0.5: +1/-2. Shipped 0.5, net +14 over 960 cases,
latency unchanged. Deliberately not tuned further (e.g. a separate
toneless value): both sets are too small to tune on without overfitting.
Remaining: words that need >= 1.0 (面試), and context-bound picks
(再/在, 得/的, 打對).

Finding (homophone word-bigram rerank, 2026-10-12, `tools/homophone_bigram.py`,
experiment only, not wired into the core). Trigger: 一串字 decoded as 一串自
(-62.3 vs -63.8; lexicon unigram 自 -6.2, 字 -7.7). Earlier count families
failed on char-level counts across word boundaries (各自|的 counted as 自|的)
and on floors for unseen pairs. This run: HPLT zho_Hant (CC0 dataset; local
cache only), words from our own lexicon DP, only pairs whose second word has
a homophone, a pair speaks only at >= 3 sightings (unseen = 0), bonus is a
capped, add-m smoothed PMI, and only candidates in the top-1's homophone class
(same length, differing chars share a reading) are reordered; raw decoder
scores otherwise untouched. Held-out: Common Voice zh-TW (CC0), 400
sentences x toned/toneless, sentences found verbatim in the counted shards
dropped. 1 shard (193M chars, 1.7M pairs, 23 MB tsv): 497 base, w=0.25
+22/-5, w=0.5 +33/-10, w=1 +39/-34. 4 shards (66 MB tsv): 459 base,
smooth 3: w=0.5 +35/-7, w=0.75 +40/-12, w=1 +44/-17. dev+holdout synthetic
(160 cases): w=0.5 +3/-0 including 一串字 and 再打/再聊; w>=1 breaks 他→她,
去→娶 (corpus topic prior overriding the curated unigram). Verdict: unlike the
char and ChiaKey tables this is a real net gain at a small weight (about
+3.5 pp top-1 on Common Voice), but the damage grows fast with weight and the
table is far too big to ship (tens of MB). Open: calibrate per pair against
our unigram (not corpus frequency), prune to a few MB, check toned/toneless
split, port to the Zig core behind a nil-by-default seam and run the wasm
size budget. Licence of a table derived from HPLT web text is undecided.

Follow-up (shipped as an optional seam, 2026-10-12, `core-zig/src/homophone.zig`).
The Python rerank above re-segmented candidates itself and compared any
two words. The core version is stricter: a candidate is in the top-1's
class only when its alignment has the same syllable spans and every word
comes from the same trie node (same reading), and only then gains
`weight * (bonus - top bonus)`; nothing else moves, so no repair or
segmentation is overridden. Table: sorted 8-byte entries (40-bit FNV-1a key,
i8 value in 0.25 nat), binary-searched in place, 8 bytes/pair, the top K by
sqrt(count)*|capped add-3 PMI|. Native gate (`eval --native`, 4 HPLT shards,
Common Voice zh-TW 400 sentences x toned/toneless + 160 synthetic cases,
960 cases, baseline top-1 610): 100k pairs (0.8 MB) +9/-0; 200k (1.6 MB)
+17/-0 at weight 0.75, +19/-0 at 1.0, +19/-1 at 1.5, +19/-3 at 2.0, +19/-5
at 3.0 (breaks: 與→語, 的→地, 零→齡); 400k (3.2 MB) +12/-0 at 0.5 and
+13/-0 at 0.75 on a 560-case subset; 1.2M (9.6 MB) +14/-0; all 3M (24 MB)
+14/-0. 200k at weight 1.0 is the knee and the default weight. Latency
(60 toned sentences, 200k table): 7.15 -> 7.18 ms mean decode, max
unchanged; resident +1.5 MB. Without `homophone.bin` decode is byte
identical (replay and parity gates MATCH). Not wired into any adapter's
packaging yet; the table is not committed (derived from HPLT web text,
licence undecided).

Finding (toneless cross-tone class, 2026-10-14, `tools/typing_eval.py`).
Trigger: with no tones typed, a typo-free typist needed 5.8 picks per 100
characters against 1.5 with tones, and most misses were a word of another
tone outscoring the right one on unigram alone (喝→何, 杯→被, 寫→些,
份→分, 棒→幫). The rerank above never saw them: its class requires the
same trie node, i.e. the same toned reading. Hypothesis: over syllables
typed without a tone, words that differ only by tone (another node, no
extra repair or unresolved syllable) can join the top-1's class with their
own weight, without touching toned input. Falsified if the typo-free toned
control moves, or holdout does not improve. Dev sweep
(`MISSTYPE_TONELESS_HOMOPHONE_WEIGHT`, 200k table, picks per case vs weight
0): w=0.5 68 fewer / 5 more, w=1 79/5, w=2 80/20, w=3 81/74, w=4 76/182;
clean-toneless no-pick 70.3 -> 74.5 %, picks/100 chars 5.52 -> 4.83 at
w=1. Holdout at w=1: 41 fewer / 9 more (all 9 one sentence, 吃過→遲過),
clean-toneless and toneless +2.7 pp, toned personas unchanged. Common
Voice zh-TW (400 sentences, independent of both): toned +0/-0, toneless
+21/-4 (屍體, 事件, 蠻, 理智), picks/100 chars 10.38 -> 9.44. Shipped as
`toneless_homophone_weight = 1.0` in the Lexicon. Golden gates MATCH (they
decode without homophone.bin). Limit: the table only counts pairs whose
second word has a same-reading homophone, so words confusable only across
tones (當機/黨籍) have no pairs; a recount over HPLT keyed on toneless
readings is the next step for this class.

Finding (toneless re-split, 2026-10-14, same tools). Trigger: toneless
input lets a rare multi-syllable word take the place of two common ones
(齲齒 for 去吃, 青棒 for 請幫, 黨籍 for 當機): their unigram scores are
close (齲齒 -14.2 vs 去 -6.4 + 吃 -7.9) and only the typed tone separates
them. Hypothesis: over toneless syllables, candidates that split them into
other words (same text length, no extra repair) can join the class, so the
table's 去|吃 context decides. Expected risk: the table only holds pairs
whose second word has a same-reading homophone, which single characters
almost always have and many words lack, so the class is biased toward
splitting. Dev sweep (`MISSTYPE_TONELESS_SEGMENT_WEIGHT`, on top of the
cross-tone class): w=0.25 14 fewer / 7 more, w=0.5 23/20, w=1 43/56, w=2
53/212 (the bias). Holdout at 0.25: 35 fewer / 0 more, clean-toneless +2.7
pp; Common Voice toneless +6/-1 (享有→想有), toned +0/-0. Shipped as
`toneless_segment_weight = 0.25`. Both toneless classes together vs the
2026-10-14 typing baseline: clean-toneless no-pick 66.0 -> 71.4 %, picks
per 100 chars 5.83 -> 4.98; toned personas unchanged.

Finding (toneless-built table, 2026-10-14). Trigger: after the two toneless
classes, most remaining clean-toneless misses were pairs the table never
counted: `build` kept a pair only if its second word shared a *toned*
reading with another word, so words confusable only across tones (當機/黨籍,
幾點/祭典) had none. Rebuilt locally from the same four pinned HPLT shards
with `build --ambiguity toneless` (second word ambiguous once tones are
dropped; a superset). Exporting that pairs file with `--ambiguity reading
--top-pairs 200000` reproduces the shipped table bit for bit, so the
pipeline is faithful. Toneless exports vs the shipped table (typing_eval
picks per case; Common Voice 400 sentences): 200k dev 44/0 but holdout
30/49 (it keeps only 71.8 % of the old pairs: 再/在, 燈/等, 看劇 lost); 300k
dev 43/9, holdout 30/0, CV toned +1/-0, toneless +3/-1; 400k dev 63/14,
holdout 35/10, CV toned +1/-2. The 300k table is exactly the old 200k pairs
plus 100k cross-tone ones, so it is the smallest export that loses no old
coverage: shipped (2.4 MB, +0.8 MB). With it the re-split class takes more
weight (multi-character words now have pairs, less split bias): dev 0.4
29/0, 0.5 33/13, 0.8 52/20; holdout at 0.4 8/3, CV toneless +4/-0, toned
+0/-0. Shipped 0.4. Per-key latency with 400k pairs is p95 4.7 ms; the
86 ms seen earlier was CPU contention, not table size. Against the #87
baseline, all three steps: clean-toneless no-pick 66.0 -> 73.5 %, picks per
100 chars 5.83 -> 4.38 (-25 %); clean (toned) 89.8 -> 90.5 %, 1.53 -> 1.38.

Finding (learned picks and syllable splits, 2026-10-14, `typing_eval.py
--learning`). Measure: one engine per persona types dev, dev again and then
holdout with learning carried, each pass against the same keys on a fresh
engine. Toned input remembers perfectly (clean repeat 1.28 -> 0.00 picks per
100 chars, 13 fewer / 0 more). Toneless input remembered most (clean-toneless
4.04 -> 0.39) but learning broke sentences it had right: after 他是一直貓 was
fixed by picking 它是 (key ㄊㄚㄕ, toneless and boundary-free), 他說要買新手機
became 它是我要買新手機, because the +6 learned bonus made the ㄊㄚ ㄕ ㄨㄛ split
beat ㄊㄚ ㄕㄨㄛ. The pick taught a word, not how to split the keys.
Hypothesis: learned (context-free) word bonuses may reorder candidates of
the split that wins without them, but must not choose the split. Change:
candidates carry their learned bonus; after merging the splits of a pending
run, candidates from another split than the best unlearned one lose it
(`learning_keeps_syllables`, `MISSTYPE_LEARN_ACROSS_SPLITS=1` restores the
old behaviour). Result: clean-toneless repeat 0.39 -> 0.20 with 32 fewer /
0 more (was 2 more), first pass 0 more (was 1), transfer 6/3 (was 7/4);
toneless and partial-tones repeat 1 more -> 0; clean unchanged; no change
without learned picks (typing baseline 0/0, golden gates MATCH, replay
MATCH). Open: a learned short word can still split a longer word elsewhere
(learned 程式 makes 工程師 into 供程式). Tried and not shipped: let a learned
word move word boundaries only where learned words cover the whole
unlearned word they disagree with (出國|旅行 over 處|過濾|性 yes, 程式 over
工程師 no). Transfer over the four personas went from 15 fewer / 10 more to
11 fewer / 6 more: the same net, a new toned regression (部分→部份), so no
gain. Counting context-rule bonuses in the split rule as well cost repeat
memory (partial-tones 19 -> 18 fewer), so only context-free words are
counted.

Finding (word-backed split of a valid tone run, 2026-10-14,
`typing_eval.py`, working tree based on `4d5c1fd`). Added the missing
`clean-partial-tones` control: no key/tone errors, independently seeded 50 %
tone omission, alongside the existing noisy partial-tone persona. Its dev
keys `w8rupsu0-4gj3njo` and `g-m,-4gj3b4` ended as 他今年二屬歲 and
十二月二數日, unreachable by selection. `gj3` is already a valid ㄕㄨˇ,
so `repairComplete` never offered ㄕ + ㄨˇ. Hypothesis: keep the atomic
reading and also offer a dictionary-backed split, retaining the tone on the
tail. No frequency or repair-weight changes. Tried and rejected: splitting
all valid runs (one noisy dev sentence became uncorrectable), then all
apical-initial runs (clean dev p95 rose from 0.43 to 1.99 ms). Kept only an
apical initial plus the remaining keys when a two-syllable dictionary word
supports them with no key/tone repair (`split_valid_tone_runs`, dev-only
`MISSTYPE_NO_TONE_RUN_SPLITS=1` disables it for A/B).

Same keys before/after, ReleaseFast, sequential `--jobs 1`, 346 independent
synthetic sentences expanded into 7,200 cases (2 seeds, 8 personas, three
mixed-English methods): 2 fewer-pick cases / 0 more, both formerly
unreachable number sentences now correct without selection. Dev: 3,616
cases, 2/0; holdout: 3,584, 0/0 (confirmation, not a generalization gain).
Chinese clean-partial no-pick 81.8 -> 82.1 %, unreachable 0.9 -> 0.5 %;
dev alone 82.8 -> 83.4 %, unreachable 0.7 -> 0 %. Fully toned and toneless
control accuracy/picks unchanged. Per-key p95: clean 0.39 -> 0.50 ms,
clean-toneless 3.28 -> 3.22, clean-partial 3.18 -> 3.23, noisy partial
3.25 -> 3.23; small overhead on clean toned input, maxima remain noisy.
Offline candidate example: 二屬 -16.100515 -> 二十五 -11.493356,
zero repairs/unresolved; the atomic candidate survives at the same score.

Checks: Zig unit/behavior suites, Linux Debug/ReleaseFast + C ABI + fcitx5
and IBus C1-C15, wasm and Python checks. Exact golden gate unchanged;
parity reviewed 14 lower-ranked records (top-1/top-5 quality unchanged).
Four replay goldens reviewed: 30/30/34/32 candidate lists changed, plus
two candidate-count fields for 400/487; first candidates, preedit text,
commits and raw evidence unchanged. The macOS replay shell wrapper lost
DYLD_LIBRARY_PATH through its timer script; ran the same native replay
driver directly with the library path and compared all four transcripts.
Fixture: `tests/fixtures/partial-tone-number.md`. Baseline refreshed with
the new control. Limit: character-only splits and non-apical valid runs
remain unexpanded; this fixes a narrow recall gap, not most homophone ties.
The new control also exposes existing learning damage, including
吃過 -> 出國 on the first pass; independent real typing is still unmeasured.

Finding (grouped offline calibration, 2026-10-14, `tools/calibrate_decoder.py`,
experiment only, product defaults unchanged). Fixed nine profiles before
evaluation: word penalty 0.25/0.5/0.75, all three context weights multiplied
together by 0.75/1/1.25. Chinese dev only, 145 sentences x 8 personas x
2 seeds, 2,320 cases; all variants of a sentence in one of five SHA-256
folds. Select on the other four folds, guarding every persona's coverage
and every clean control's top-1, then evaluate the excluded sentences.
All folds chose word penalty 0.75 with unchanged context weights: 18 fewer
pick cases / 0 more, picks 386 -> 356, unreachable unchanged at 259.
Clean p95 0.51 -> 0.53 ms; clean-toneless 3.46 -> 3.47; clean-partial
3.40 -> 3.53; noisy partial 3.76 -> 3.81 (offline, ReleaseFast, serial).

Freeze that choice and check existing holdout (regression set, already seen
in previous experiments, not a new blind test): 3,584 cases including mixed
English, 55 fewer / 19 more. Clean-toneless no-pick 69.8 -> 68.5 % and picks
4.73 -> 4.93/100 chars; two mixed-English cases newly uncorrectable.
Rejected the parameter change; retained word penalty 0.5. No second choice
was made against holdout. Fixture `tests/fixtures/word-penalty-calibration.md`
records 我先去洗澡 -> 我先取消. A language-weight change can also open the
repair track when the initial top ceases to be clean, so score calibration
and hypothesis search are coupled; that gate's causal contribution remains
to be ablated. The tools retain binary/data/generator hashes and local
per-case results; no personal files or network services used. Two protocol
tests cover sentence leakage, coverage/control guards and default tie breaks;
the Python suite now has 94 passing tests. Next: an independently reserved
test set, then a smoothed/backoff word model with calibrated phonetic costs;
do not keep optimizing weights against these already familiar sentences.

Finding (repair-search gate ablation, 2026-10-14). The previous weight
experiment suggested that a scoring change also opened new search. Added
`repair_requires_no_clean` (disabled by default, developer-only
`MISSTYPE_REPAIR_REQUIRES_NO_CLEAN=1`): require no complete zero-repair
candidate in the initial beam before expanding extra repair segmentations.
At fixed word penalty 0.75, 我先取消 disappears; 我想去洗澡 remains first
(-33.989695) and the exact 我先去洗澡 second (-34.000084). An eight-entry
unit fixture reproduces the contribution of search independently of the
remaining ranking failure; invalid `scl` still gets repaired to 你好.

Paired same-order dev batches at unchanged product penalty 0.5 (3,616
cases, 2 seeds, all eight personas and mixed methods): fewer/more picks
0/0, correction keys and coverage unchanged. Chinese CER 8.07 -> 8.08 %,
preview churn 1,772 -> 1,792. Per-key p95 clean 0.53 -> 0.53 ms,
clean-toneless 3.50 -> 3.48, clean-partial 3.49 -> 3.46, noisy partial
3.84 -> 3.83 (offline ReleaseFast; timing noise not a speed claim).
An initial comparison with the older full baseline showed two extra
correction keys, but these vanished in the paired comparison and are not
attributed to the gate. No selection benefit: retain only as a disabled
developer ablation; product settings and baseline unchanged. Calibration
clears this shell flag. The beam is still score-pruned, so this does not
fully decouple evidence search from language ranking.

Before any new word-model evaluation, reserved 200 external Common Voice
25 zh-TW short sentences in `tools/eval/external_v1.json` (commit `6ec8187`):
exclude the first 2,000 unique readable source-ID-ordered sentences and all
known synthetic evaluation text, then fixed salted hash selection. Source,
lexicon, text and pronunciation hashes pinned; no candidate results read.
Generated TSV stays local; `tools/reserve_eval.py` regenerates it and refuses
to change a frozen manifest. This is fresh text for model selection, not
human typing or HPLT-decontaminated text; dictionary-derived pronunciations
also need audit. Source/limitations in `docs/offline-evaluation.md`.

Checks: host Zig behavior suites, Linux core/C ABI/fcitx5/IBus conformance,
wasm, 11 CLI tests, 96 Python tests. Default decoder/parity/all four replay
goldens MATCH with no updates. Existing sensitive/unrelated traces untouched.
Next model experiment must be fixed on dev before consuming the reserved
external test; do not use the new sample to tune the gate.

Pilot (triage, NOT a finding yet, `--jev-mode trust`, n=5, threshold 0.6
read post-hoc): one boolean on offline top-1 ("候選1是最正確的嗎")
separates 10/10 — right top-1 trusts 0.82+ (hide-panel), wrong top-1
0.10–0.52 (show-panel), 293–598 ms, one question per pause. Partially
right long-toneless lands 0.52, i.e. the meter tracks graded correctness,
not just binary. If this holds on the wider keynoise battery with a FROZEN
threshold, the honest Jev job is interruption triage (drive panel
auto-show), never reranking: a miss-show is status quo, a miss-hide is a
regression vs today, so the threshold must bias toward showing. Remote use
stays explicit opt-in per repo policy; nothing wired into the IME yet.

Battery (`tools/lm_trust_battery.py`, frozen 0.6, 4 probes x 6 configs x
10 seeds = 240, ~$0.005): hits=213, miss_show=0, miss_hide=27 -> DO NOT
WIRE. trust|correct floor holds beautifully (mean 0.91, min 0.81, n=108 —
the meter never doubts a right top-1), but trust|wrong reaches 0.96: the
meter measures fluency, not correctness, so fluent-but-wrong ties (dada
sub/swap cells) hide the panel exactly where the user needs it most. Dump
(`--dump-misses`) shows it is worse than subtle ties: trusted top-1s at
0.60–0.87 include literal Bopomofo fallback (會ㄅˊ會, ㄏㄨㄟㄅˋ無會,
打ㄨㄉㄟˋ, 測字一蝦) from realistic single-key typos — a trust gate blind
to visible garbage is unusable, not just unhelpful. Same
root cause as every prior falsification, one level up. No threshold rescue
claimed here (tuning on this battery would be overfitting; a new threshold
needs fresh seeds). Standing order: triage stays an offline meter until a
replacement signal separates fluent-wrong from fluent-right.

Follow-up (evidence-aware harness, 5 cases x 3 reps, `tools/lm_choose.py`):
the original Jev call accidentally passed an empty evidence string, so the
model only saw candidate text. The harness now sends the raw key stream,
pinned-dictionary Zhuyin readings with attached tones, offline rank/score and
repair metadata, plus optional explicitly supplied context or matching local
phrase-learning entries; it also reports candidate recall separately. On the
corrected top-8 run, recall was 2/5 and
all 15 Jev picks stayed at offline top-1 (0 flips, 0 worsens). This confirms
the missing-evidence bug was real, but adding evidence alone does not resolve
the remaining fluent homophone ties or candidates absent from the beam.

Prompt sweep (`tools/jev_prompt_sweep.py`, 3 variants x 3 reps on 3 synthetic
cases): structured, hard-constraint, and contrastive instructions were all
stable and identical on the contextual holdout — the rank-8 `打對` tie stayed
at rank 1 despite context describing an input-method test. A synthetic
learned preference for the full `打對` phrase moved all 9 trials to rank 8
under every variant, with no regressions. Prompt wording is therefore not the
useful lever; an explicit user signal is.

Rich-context follow-up (4 variants x 3 reps on 4 synthetic cases): the state
also included per-character phonetic alignment, changed positions, and the
decoder contract. This added metadata did not move the generic contextual
holdout: all 12 calls stayed at rank 1. A second holdout with explicit
action-versus-size intent moved the rank-8 `打對` candidate once under the
structured prompt; two structured calls completed (one moved to rank 8 and one
stayed at rank 1), while the third hit the fixed timeout and abstained. The
hard-constraint, contrastive, and rich-audit arms stayed at rank 1. The learned
preference still moved all 12 of its calls to
rank 8. Across 48 calls there were 0 WORSE results; gateway calls generally
completed in roughly 0.3–0.5 s, with one fixed 120 s timeout. More JSON is not
the fix: useful semantic context can help, but the signal must explicitly
describe the intended sense and the conservative prompt can suppress it.

Local Jev replacements (2026-09-27, `--backend jev-local`, 12 synthetic cases
x 1 rep, M3 24 GB, loopback only): the same Choice job (`jev_choice_job`, the
state and criteria sent to hosted Jev) was POSTed to open-weight
Jev-compatible servers. Hypothesis: a local model keeps hosted Jev's
0-WORSE safety within an IME-sized deadline, so there is no request to pay
for. Falsified on both. Laya `laya-multilingual` (322M encoder, MPS): 0
flips, 6 WORSE (including the `不大` control -> `布大`), confidences mostly
0.3–0.5, 120–600 ms warm. jev-local with Qwen2.5-3B-Instruct HF logprob
scorer: 2 flips (辨識, 做作業), 4 WORSE (大對 -> 大堆 x3, 大錢包 -> 大前包),
11–80 s per request (one forward pass per option, no KV reuse). For
reference, the WIP candidate-only `ollama-logprobs` qwen2.5:1.5b arm gave 1
flip / 6 WORSE / 1 abstain at ~0.1 s (it does not see phonetic evidence, so
it is not an apples-to-apples comparison). Hosted Jev stays the only
voter that never regressed. Nothing is wired into the IME; the local path
remains a tools-only experiment. Setup notes: jev-local defaults to a
deterministic stub scorer (`JEVLOCAL_SCORER=hf` is required), its `[hf]`
extra omits `accelerate`, and both servers bind `0.0.0.0` by default, so
run them with a loopback host.

## M5 — macOS Input Method adapter: learning and candidate window

User phrase learning v1 has landed (default on, opt-out in Preferences;
local only; superseded 2026-09-27 by word-level + context learning, store
v2 — see M5 item 9): an
explicitly picked candidate committed on a single pure-Zhuyin run is
recorded locally and boosted next time (+6 / +1 per repeat / cap +10).
Falsified with `--decode --user-lexicon`: one 妳好 record flips top-1
(#4 → #1, 9 syllables, decode stays <1 ms, offline source). v1 limits:
pure runs only (mixed/latin/space-separated spans skip), commits with a
pending tail skip, segment-lock heads never train, 500-entry LRU cap.
Measure with: `MisstypeIME --decode "<keys>" --user-lexicon <path>`.

### M5 roadmap — candidate window v1 landed, refinements queued

v1 shipped: single-row `IMKCandidates` panel auto-shows on >1 candidate;
Tab/Up/Down step, Return commits, click selects, Escape hides. Thesis
holds — the panel stays out of the way when top-1 is right.

Queued from typing feedback (falsify each with a manual check, keep the
window out of the critical path):

1. Panel direction + sync (resolved with a custom window): `IMKCandidates`
   proved undrivable — `selectCandidateWithIdentifier:` returns YES and
   moves nothing, synthesized stepping events only beep (both verified in
   the file trace). Replaced by an owned borderless `CandidatesPanel`
   (vertical list, caret-following, click-to-pick); highlight is single
   source of truth by construction. Remaining polish: single-column vs
   current rows styling, Spotlight-level edge cases.
2. Digit selection (landed, superseded by item 3 below): Shift+2..8 selects without committing (same as
   click/Tab; typing on commits via the sticky pick), active only while the
   window is up so digits stay phonetic otherwise. Shift+1 stays ！ —
   candidate #1 needs no shortcut.
3. Letter-row selection (landed 2026-09-27, manual check pending): the
   window still auto-shows while typing, but its key labels are dim and the
   selection keys (Preferences, default `asdfghjk` — one page of 8) pick
   only in selection mode: after Down/Up/Tab, or in the syllable cursor's
   list. Picking, Esc, or typing any other key leaves the mode; the first
   Esc keeps the text. Shift+digit no longer picks: the Shift row is the
   full-width layer ＠＃＄％︿＆＊（）＋｛｝～ (大千 convention). Original
   design note: switch to `asdfghjkl;`
   selection keys, user-configurable string like McBopomofo's
   `candidateKeys` preference. Conflict analysis: those keys ARE Zhuyin
   initials, so modeless auto-show + letter-select cannot coexist — pair
   this with a Tab-first-show invocation model: the window appears only on
   explicit Tab, and only then do letter keys select; Esc or typing outside
   the key set resumes composing. This retires Shift+digit entirely
   (digits return fully to phonetic/punct) and ends the last Shift
   conflict. Falsify with: Tab → `a` picks #1 without committing; `m`
   with window closed still types ㄇ.
   Page turning needs candidates beyond the visible 8: widen the beam only
   after measuring that missing truths (不打/嗎) rank within reach —
   otherwise paging just flips through junk.
   Update (measured, landed): width-16 keeps 不打 #14, 嗎 #9, 打對 #8 at
   ~50 ms for 26 syllables, so the beam widened to 16 and the panel shows
   a window of 8 around the selection — Tab/arrows/digits walk the full
    list, footer shows `n / m`. Update (landed): Left/Right never page (they
    move the syllable cursor); PageUp/PageDown, and `-`/`=` while in
    selection mode, flip a page keeping the row (clamped, wrapping at the
    ends). Manual check pending: Fn+↑/↓ on laptop keyboards.
    Panel frame hugs content (rows or preedit header, 300pt cap) with x
    sticky per visible session and y bottom-anchored to the caret line —
    resizes ease instead of snapping; height fits shown rows (plus the
    preedit header) with a page-footer reserve. Direction is fixed above the
    caret (never covers typed text), flipping below only when clipped.
    Junk below #12 (策是/測是…) is the documented price; truths deeper
    than 16 stay out of reach by design.
    Update (measured, landed): per-reading entries 3 → full trie (daily
    chars buried by frequency become reachable — 鍵 sat at #22 under
    ㄐㄧㄢˋ, invisible to paging and learning alike). Decode walks 4 per
    node on multi-syllable spans (+20% latency: dada 32→39 ms, 26-syl
    71→86 ms; full walk measured 3x, rejected) and the full node on
    single-syllable spans (~0.3 ms, no lattice to explode), so ㄐㄧㄢˋ pages
    間建見件健漸監鍵… instead of repair junk; 12-point top-1 battery
    byte-identical. Segment lists: single-span cap 64 (homophone browser),
    multi-span 16; panel pages up to 64.
4. English switching: a lone Shift tap mid-composition now opens/closes a latin run
   instead of committing (2026-09-29; manual check pending). Shift-hold Latin appends inline and Shift+Space
   toggles exist; collect the exact broken cases (mode indicator? CapsLock?
   toggle state after commit?) before changing behavior.
5. Punctuation (v1+v2 landed + pin-continue): CJK table in `Sources/MisstypeCore/Punctuation.swift`
   (，的那 Shift+`,`/`.`/`/`/`;`/`1`, 「」『』 on quote/bracket keys,
   、· on `\`, ； on Ctrl+`;`, —— on Shift+`-`). Zhuyin-position keys stay
   phonetic so syllable-initial ㄝㄡㄥㄤㄦ keep working; separators pin the
   current pick and continue (commit is Return's job); Cmd shortcuts never
   hijacked. Follow-up: … needs a conflict-free key (Option layer).
6. Seamless mixed input (v1 landed): backtick toggles a latin run — letters   append verbatim (`L:`-marked keys, case preserved), spaces stay inside
   multi-word runs (`` `hello world` ``), punct/Return end the run (digits stay
   in it since 2026-10-04; see the bug note below), one commit at the end. No Shift toggle, no pause:
   `` `hello world`su3cl3 `` → `hello world你好`. Guessing is impossible by
   construction (bare keys stay Zhuyin), so `hello`-as-keys still decodes
   Chinese — auto-detect with English scoring: measured v1 in `MisstypeCore`
   (`decodeMixed`, see "Mixed Chinese/English without a switch" below), not
   yet wired to `InputSession`; digits-inside-latin stays future work.
7. Preferences (v1 landed): UserDefaults-backed `MisstypePrefs`
   (fuzzyRepair / toneTolerance / candidateKeys-reserved), read live per
   keystroke, editable from the input-menu Preferences panel or
   `defaults write`. Strict tone = explicit tones must match exactly
   (toneless still decodes); fuzzy off = no edit rescue. Falsify by
   toggling mid-session: behavior changes on the next key, no relaunch.
   Jev prefs landed alongside (default off, offline baseline preserved):
   `jevEnabled` master switch, `jevRichContext` richer-context gate,
   `jevApiKey` gateway key (or AI_GATEWAY_API_KEY env), `jevModel`.
   The adapter threads `JevConfig.canAttempt` through every decode entry
   point with presence-only logging. (Correction 2026-09-27: a debounced
   remote Choice request DID ship behind that gate and moves the highlight
   when enabled with a key — the triage verdict covered panel auto-hide,
   not this path. It waited for a settled run.) Removed 2026-10-09 with
   Jev: launching the IME deletes the four Jev keys, including any stored
   gateway key.
8. Segment lock v1 + Rime alignment targets: RETIRED as Opt+Right (falsified
   in the file trace: toneless input beeped, fully toned input committed
   exactly like Return — the only case it served was toned-head plus
   pending-tail). Replaced by the syllable cursor: plain Left/Right walk
   back over the converted span, the panel shows that word's options,
   Tab/digit/click/Return pin the pick (session-only, never disk) and move
   on; any edit returns to end, Return still commits once. Rime alignment
   so far: offline-first ✓, candidateKeys pref stored ✓, segmented lock-in
   via pins ✓ (soft — no early partial insertText yet); per-segment paging
   + span cursor beyond the pure-run gate stay future (the cursor needs a
   fully-resolved top-1 — repaired welcome, raw fallback out — with
   validated alignment; mixed/space-separated spans keep
   whole-span paging).
9. Cursor selection v2 (2026-09-27, `tools/cursor_replay.py`, 21 synthetic
   sentences x toned/toneless, real 112k lexicon). Hypothesis: listing every
   word that covers the cursor (McBopomofo-style, longest first) reaches the
   expected text more often than the aligned-word list. Three findings:
   (a) the cursor was dead on toneless input — the IME rebuilt syllables
   from the composition, where a space-terminated toneless run is ONE fused
   syllable, so the length check rejected every such sentence and Left only
   beeped; candidates now carry their decoded `syllables`. (b) Decoder bug:
   `repairComplete` emitted tail lengths shortest-first, so a one-symbol
   tail (ㄟ 欸) filled the caller's top-6 and the real final syllable was
   never decoded (大都欸, 作一誒, 很主恩, 不錯喔, 體議案, 中一奧); round-robin
   by tail length fixed toneless top-1 8/21 -> 12/21 with keynoise (27 rows)
   and the LM fixtures unchanged except 大都欸 -> 大對. (c) Covering options
   reach 21/21 in both styles vs 19/21 toned / 20/21 toneless for the
   aligned list (做作業, 已經寄出 need a different boundary), at a cost:
   worst list position 12–13 vs 5–10 (one case per style on page 2; score
   ordering was far worse, per-syllable ordering a wash). Picks now keep
   earlier picks outside the new span (`UserLexicon.pin(_:over:)`): without
   that, 錢包 after 帶錢 reverted 帶 -> 大 and the two pins cycled. Words
   stay inside their Zhuyin run (`run(containing:)`). Manual IME check
   pending; the end-of-span panel still lists whole sentences.
   Follow-up: the set grew to dev 40 / holdout 40 (readings derived from
   the pinned lexicon; holdout is confirm-only). Reading-only session pins
   paid per occurrence, so one 吃 pick re-segmented 晚餐想吃什麼 into
   灣吃安詳吃什麼 and pinning 做 rewrote both ㄗㄨㄛ (做做業); pins are now
   positional (run + run-local offset + readings). Dev reachable 40/40 in
   both styles. Holdout, aligned -> covering: reachable 40/40 both, picks
   toned 12 -> 12 and toneless 27 -> 25, worst rank 7 -> 5 and 11 -> 6.
   Remaining top-1 misses are context homophones the unigram table cannot
   separate (再/在 x4, 帶/大, 吃/持, 老師/老實, 上線/上限, 月/說) plus
   first-tone losses under the weak space-tone policy (喝/和, 約/說, 交/教).
   Learning was inert for sentences: commit recorded whole-composition
   readings -> whole text, but decode boosts only dictionary words
   (測試一下會不會打對 learned x3 still decoded 大對; the word 打對 fixed it
   and generalized). Learning is now word-level (`learnedWords`: pinned 2+
   syllable picks, words changed by a sentence pick, one-word input).
   `cursor_replay.py --learning` (dev teaches a temp lexicon): dev top-1
   52 -> 67/80, dev picks 35 -> 17; holdout top-1 50 -> 53/80 with 0 lost.
   Single chars inside sentences stay unlearned (再/在 needs context keys).
   Space as strong first tone + live conversion (user decision: space means
   ˉ as in RIME/鼠鬚管, and continuous typing must not need space to
   convert). Toned top-1 dev 29 -> 32, holdout 29 -> 31, 0 lost (喝一杯,
   約在, 喝水, 老師說, 這張); toned picks dev 13 -> 8, worst rank 12 -> 4.
   Toneless is now typed without the trailing space and converts live:
   identical to the old space-to-convert results; keynoise unchanged.
   Context learning (user decision): single-char picks are stored as
   "previous word|readings" -> text and boost only after that word. With
   `--learning`: dev top-1 after teaching 67 -> 78/80 (words only vs words
   + context), dev picks after 17 -> 2; holdout 52 -> 55/80, 0 lost —
   context rules are specific, so they neither transfer nor harm. Store
   bumped to v2; v1 files (mostly inert whole sentences) load empty.

Live-conversion stability (2026-09-27, user report after install: already
converted characters fell back to Bopomofo). `tools/live_trace.py` replays
each synthetic sentence key by key through `--live-trace` (the IME's
`livePreview`) and counts reverts (Han -> Bopomofo) and churn (a settled Han
char changes). Clean typing never reverted; the cause was a tone key or
Space closing a run whose last syllable is invalid (眼睛 + ㄐ + Space):
`repairComplete` found no valid tail and the whole run fell back to one
unresolved reading (ㄧㄢㄐㄧㄥㄐ). The clean lead now converts and only the
invalid tail goes to decode (repaired if possible, else raw); runs of <= 4
keys keep their whole-syllable repair. Replay unchanged, keynoise one row
better (swap CER 1.067 -> 0.933). Remaining: churn 38/1738 keystrokes
toned, 78/1168 toneless (e.g. 我進體 -> 我今天).

Mixed-tone flip (2026-10-06, user report: 如果 turned into 如故喔 once a
long sentence kept growing). Keys from the IME debug log replayed through
`--session-trace` (now takes ⌫/⏎/arrow glyphs and copies of the user's
learned state): ㄖㄨㄍㄨㄛˇ + ㄐㄧㄡㄓㄜㄧㄤㄧ␣ + ㄓˊ, no user state needed.
Each fused run's `repairComplete` options come round-robin, so ㄍㄨ|ㄛˇ is
listed before ㄍㄨㄛˇ; `decodeComposition` multiplied the runs' options
in arrival order with a 6/12 cap, and the third complete syllable cut the
list to the first head option only, so ㄍㄨㄛˇ never reached decode and
喔 won with a tone repair. The product now keeps the cheapest 12 by clean
split cost (ties in the old order). Toned/toneless replay and live_trace
unchanged; every-third-syllable-toned top-1 168 -> 174/240 (6 fixed, 0
lost: 最及嗯 -> 最近, 名你按 -> 明年, 與誒 -> 約, ...), decode p95 17.1 ->
12.9 ms. Learning had recorded the bad split (如故|ㄛ -> 喔): the log
shows Left/Right then Return on each word, and Return on a focused word
pinned it as an explicit pick even though nothing changed. Only pins that
change their span's text (and list picks off the top row) train now;
confirmations stay session pins.

Settling accepted text (2026-09-27, user report: long input listed
sentence alternatives that only varied old text before a ，, while the
part being typed was cut off). Earlier runs, and words ending 3+
syllables before the end of the run being typed, settle automatically:
character-level pins (word-level ones froze 這 as a one-char word and
blocked the later merge into 這部 -> 這不電影), kept apart from explicit
picks (never learned; explicit picks override them per run), and
candidates that break a pin drop out of the list. `live_trace.py
--settle K`: K=1 wrecks accuracy (toneless final dev 23 -> 8); K=2 loses
one holdout sentence; K=3 keeps dev identical, holdout toned 31 = 31,
toneless 21 -> 22, and 4-sentence ，-joined inputs identical. Panel
windows longer than a row now keep the end nearest the cursor.
2026-10-14: one-character words settle 4 back instead of 3. Transient
splits leave single characters behind (處|過濾 while typing 出國旅行)
that the 3-back rule froze. clean-toneless dev 224 -> 230/290, 59 cases
need fewer picks and 6 need more; the list shows variants of old text one
syllable longer (docs/development.md, 單字詞延後沉澱).

Heterophone weighting (2026-09-27, user report: typed ㄗㄢˋ, got 暫):
not a fuzzy slip — BPMFBase lists 暫 under both ㄓㄢˋ and the variant
ㄗㄢˋ, and `prepare_lexicon.py` gave every reading the char's whole
count. It now ports McBopomofo cook.py: heterophony1 keeps the count,
heterophony2/3 drop 0.693 log10 per rank, unlisted readings sit at the
-6.8 log10 floor (618 entries move; 長 ㄓㄤˇ alone relies on phrases like
成長). Replay, no sentence lost: toned top-1 dev 32 -> 33, holdout
31 -> 33 (散步, 下個月, 吃辣 fixed); toneless dev 23 = 23, holdout
21 -> 22. ㄗㄢˋ now lists 贊 讚 暫 (贊/讚 0.29 apart; learning settles it).
Shift+Return commits the keys as typed, for 注音文 made of valid
syllables (a lone ㄗ decodes to 資).

Long-composition latency and chunked auto-commit (2026-09-29, user report:
the UI gets laggy as a composition grows, and Backspace sometimes eats a
whole run). Cause: `livePreview` re-decodes the entire composition on every
key, so cost grows with length; profiling put it in Swift's Unicode-
normalizing String ==/< on long sentence text inside the beam's `add` and in
O(n) `utf16.count` calls. Two changes. (1) Output-identical decoder speedup
(240 replay cases byte-identical): reject hopeless candidates by score before
building them, compare text as UTF-8 bytes, cache prefix lengths — toned 250
keys 155 -> 48 ms per key, toneless 160 keys 1060 -> 380 ms. (2) Chunked
auto-commit: past 24 syllables the settled head commits in whole-word chunks
while the last 12 keep composing (`tools/session_latency.py`, 12 sentences as
one composition, real lexicon): final text unchanged, toned mean 17.2 -> 4.0
ms (p95 53 -> 9), toneless mean 169 -> 46 ms (p95 418 -> 83, max 548 -> 107).
Backspace: toneless words typed continuously fuse into one body when a single
tone or Space finally closes them, and Backspace removed the whole body; it
now removes one decoded syllable. Limits: auto-commit waits while an explicit
pick, pin, cursor or open list exists (their learning would otherwise be
lost) and while the head has repairs or unresolved syllables; a committed
chunk can no longer be revised by the IME (Backspace past the tail deletes
it in the app). Manual check pending: chunk boundaries in real apps (marked
text redraw), feel of the 24-syllable default, and whether it needs a
Preferences control.

Smart quotes, symbol menu, modern vocabulary (2026-09-29, user request).
`'` now pairs itself inside the composition (「 opens, 」 closes while one is
unclosed; Shift+`'` does the same for 『』; `[` `]` still type 『 』 directly).
Only the composition is inspected, so a 「 already committed to the app is
not seen. Symbol menu: typing a mark opens the candidate list with its group
(`Punctuation.groups`: ，、；：, 。．…, quotes and brackets as separate open
and close groups so a swap never flips direction, dashes, dots, and one
group per Shift-row symbol — currency, math, ※★ …). The typed mark is row 1;
Tab/Up/Down swap it live and arm the selection keys, which pick; Esc keeps
what shows; any other key accepts it and acts normally; panel click picks.
`…` now has a home (the period group). No ASCII choices: they would collide
with physical key labels in the raw key stream. Manual check pending: panel
noise after every comma, and whether Up/Down should open the menu without
Tab. Lexicon: 預設 already ranked first alone; a 86-word modern probe list
found 14 missing words (貼文, 預覽, 截圖, 資料夾, 表單, 推播, 貼圖, 迷因, 按讚,
轉貼, 外送, 掃碼, 行動支付, 表情符號), now in `local_phrases.tsv`; the 240
replay cases are byte-identical. Same-reading rivals still lose as rank 2
(克服/客服, 便是/辨識, 城市/程式, 藍芽/藍牙, and toneless 同志/通知, 短線/斷線,
癌症/驗證) — real homophone ties for learning, not a scoring bug.

Learned single characters leaked into sentences (2026-09-29, user report:
預設 came out as 育設 / 與設文字). Reproduced with the user's own store
(`--decode --user-lexicon`): a single earlier pick `ㄕㄜ -> 設` (+6) outweighed
the word 預設 (about 3 points ahead), because word-level learning keys
toneless-joined readings and applied to every span of that reading. Sentence
single chars are meant to be learned by context rules only (下次|ㄗㄞ -> 再).
Fix: a learned one-syllable bonus is paid only when the whole input is that
one syllable. Both reports decode 預設 again; the learning battery
(`cursor_replay.py --learning`) is unchanged: dev top-1 63 -> 79/80, picks
19 -> 1, holdout 58 -> 61, 0 lost. Regression test:
`testLearnedSingleCharDoesNotBeatAWordInsideASentence`. Side effect to watch:
a user who only ever types one character and wants it learned inside longer
input must rely on context rules, which need a preceding word.

## Next steps (queued 2026-10-02)

State: the macOS Zhuyin IME is close to daily use and the Linux fcitx5 port
passes the same conformance scenarios (C1–C15). Open work, in the order it
should be taken:

1. **Linux desktop acceptance (L6).** Type in a real fcitx5 session (docs/
   linux-port.md). The headless suite cannot see client-side problems such as
   marked-text styling (the macOS caret bug was exactly that). Done when the
   L6 checklist passes on one X11/Wayland desktop.
2. **Port touch/spatial fuzzy decoding to `MisstypeCore`.** *(v1 and
   the lattice version landed 2026-10-04, see "Touch fuzzy port" below; open:
   wiring into `InputSession`/a touch surface, fixed-cost floor.)* Coordinate-aware neighbor hypotheses from raw `(x, y)`, the
   versioned `full-split-1` layout and the `tools/noise.py` jitter measurements
   started in `src/misstype` (M2/M3); the layout, mapper and a beam-based
   `decodeTouch` now live in `Sources/MisstypeCore/Touch.swift`.
3. **Measure against a conventional keyboard.** *(Break-even target computed
   2026-10-04, see "Keyboard comparison" above: taps must spread within
   ~0.07-0.10; the human tap-spread measurement is what is missing.)* The gate in AGENTS.md for any
   hardware work: task completion time, backspaces, interruptions (see
   Measures), on the Swift decoder.
4. **Linux user-dictionary editor.** The file is plain text; a `misstype-dict`
   command (list / add / remove) or an fcitx5 config page. Low risk.
5. **Personalization from use.** *(Keyboard half started 2026-10-06: the
   decoder takes per-user substitution costs, learned from Backspace re-types,
   picks and reverts. The replay beats generic on unseen sentences. It is off
   by default: a macOS Settings toggle, and `ChannelLearning` on the fcitx5
   settings page. See "Personal channel model"
   below.)* Per-key tap
   distributions learned from confirmed taps (a 2-D Gaussian per key replaces
   the fixed `1 - 1.5d` weight), then per-user repair costs from Backspace
   re-types. Labels come only from explicit signals (Backspace re-type, an
   explicit pick), with decay and a cap like `UserLexicon`'s +10; falsify on a
   synthetic user with a fixed tap offset, replayed offline. Parameters stay
   local, exportable and clearable. Needs the touch baseline below first.
6. **Pairing / calibration onboarding (idea, deferred by the user
   2026-10-04).** A first-run flow that has the user tap a few known targets
   to fit their key offsets and hand position before typing. Do it when custom
   hardware pairing is actually being built; it is the natural seed for the
   per-key distributions in item 5.
7. **Hide gesture for the user dictionary** (only if wanted): a key on the
   highlighted candidate that writes a `!` exclusion line. The file format and
   decoder already support exclusions; only the gesture is missing.

**Parked: porting the core to Rust (decision 2026-10-02: stay on Swift for
now).** Revisit when a target Swift serves badly is real — web (wasm),
Android, Windows, or a mobile keyboard with a tight memory limit — or when the
~71 MB static Foundation in `libMisstypeCAPI.so` hurts distribution. Go was
rejected (runtime and GC inside IME/mobile processes; the gain over Swift is
mostly a size win, not speed). Zig is the lightweight alternative (tiny
toolchain, fast builds, native C ABI) but pre-1.0. Notes for whoever does it:
- Cheap checks first, in Swift: drop full Foundation from `MisstypeCore`
  (`FoundationEssentials`) and re-measure the Linux library size; profile
  `tools/bench.py` / `tools/session_latency.py` (p95 for a 25-syllable
  sentence) before blaming the language.
- Smallest experiment: port only the decoder (trie, `decode`,
  `decodeComposition`, `decodeSegments`) plus the `CoreTests` that exercise it,
  run on the real lexicon; require identical top candidates on the fixtures
  and a clear latency win before porting `InputSession`.
- The contract that makes a port safe already exists: the C ABI
  (`misstype.h`) and conformance scenarios C1–C15 are language-neutral, and
  the fcitx5 addon would not change. Alignment, caret and mark ranges are
  UTF-16 offsets (macOS marked text), so a UTF-8 language needs explicit
  conversion at those points.
- Web would ship as wasm in a Web Worker with a prebuilt binary trie instead
  of `lexicon.tsv` (cached in IndexedDB); the touch prototype is the natural
  first web surface since it needs raw `(x, y)`. Do the touch-fuzzy port
  (step 2) in whichever language the decoder will live in, to avoid porting it
  twice.

Done and recorded: user dictionary and its Linux parity (architecture.md,
decode policy 9), styled marked text for IMK (the candidate window shows rows
only; AGENTS.md).

### Touch fuzzy port (2026-10-04)

`TouchLayout` (`full-split-1`, same table as `touch.py`), `TouchMapper`
(distance-ranked neighbors, weight `max(0.1, 1 - 1.5d)`) and
`LexiconDecoder.decodeTouch` landed in `MisstypeCore`. Mapper parity with Python
is locked by golden values from `nearest_key` (`TouchTests`); the recorded
`touch-*.jsonl` fixtures replay to the same keys and decode to 你好 / 早上好.
Design: a beam of at most 16 key sequences per phrase, each charged
`spatialScale x (d - d_nearest)` per non-nearest tap, each decoded through the
shipping `decodeSegments`; a tone tap stays exact and tone keys are never
substitutes for Zhuyin taps (Python parity, an open lever).

Measurement (`TouchNoiseSweepTests`, real McBopomofo lexicon, seeded
uniform-disk jitter, top-1 exact match). Arms: A nearest key; B nearest key +
today's keyboard edit repair; D spatial hypotheses + repair. 30-50 seeds/cell,
spatialScale 10:

| probe (taps) | r | A | B (today) | D (spatial) |
|---|---|---|---|---|
| ni-hao (6) | 0.08 | 70% | 77% | 93% |
| ni-hao | 0.10 | 33% | 47% | 82% |
| zao-shang-hao (9) | 0.10 | 20% | 37% | 80% |
| wo-shi-xue-sheng (11) | 0.08 | 57% | 67% | 97% |
| wo-shi-xue-sheng | 0.10 | 10% | 20% | 57% (80% at beam 64) |
| dada (29) | 0.08 | 33% | 50% | 77% |
| dada | 0.10 | 0% | 3% | 20% |

Findings. (1) Hypothesis holds in the 0.08-0.12 band: spatial hypotheses beat
the keyboard repair that ships today by +15 to +45 pp and exact input is
untouched (r = 0: D equals B on 120/120 and 200/200 traces). Python's absolute
rates are not comparable: its decoder is a 9-phrase fixture table, the Swift
decoder is open-vocabulary over 112k entries, so the right reference is B.
(2) `spatialScale` wants to be small (5 = 10 > 20 > 40 > 80): distance should
only break near-ties, the language score carries the rest. (3) The beam is the
limit on long phrases and does not scale: beam 64 lifts wo-shi-xue-sheng r=0.10
57% -> 80% at ~4x latency, beam 256 83% at ~17x. Release-build latency at beam
16 is 4-23 ms for 6-11 taps at r <= 0.10 but 99 ms for the 29-tap sentence, so
the next step is not a wider beam but putting the per-tap costs inside the
decoder's per-syllable alternatives (lattice) instead of enumerating key
sequences. r >= 0.15 stays out of reach, as in the Python sweep.
#### Lattice integration (same day)

`decodeTouch` now prices spatial hypotheses inside each syllable's reading
options (a slice of n taps offers the readings of its 24 cheapest key
combinations; edit repair also runs on the 4 cheapest, in a second pass that
fires only when the first leaves repairs or unresolved text) and lets the
decoder's own beam weigh them. The beam version stays as `decodeTouchBeam` for
comparison. Top-1, 30 seeds/cell, release build, scale 10, real lexicon
(`Lat+R` is the default; its first version did not repair spatial combos and
lost short phrases whose tone tap landed on a Zhuyin key, which needs one
swap AND one deletion in the same slice):

| probe (taps) | r | B (today) | Beam | Lattice | Beam ms | Lattice ms |
|---|---|---|---|---|---|---|
| ni-hao (6) | 0.10 | 47% | 83% | 80% | 7 | 6 |
| ni-hao | 0.15 | 20% | 67% | 53% | 47 | 9 |
| zao-shang-hao (9) | 0.12 | 13% | 47% | 53% | 32 | 14 |
| zao-shang-hao | 0.15 | 7% | 20% | 33% | 35 | 16 |
| wo-shi-xue-sheng (11) | 0.10 | 23% | 57% | 87% | 48 | 32 |
| wo-shi-xue-sheng | 0.12 | 7% | 33% | 73% | 80 | 37 |
| wo-shi-xue-sheng | 0.15 | 0% | 10% | 47% | 115 | 40 |
| dada (29) | 0.10 | 3% | 20% | 37% | 100 | 86 |
| dada | 0.12 | 0% | 0% | 13% | 132 | 90 |

Findings. (1) The lattice wins from ~10 taps up (+30 to +40 pp over the beam,
+50 to +65 over today's keyboard repair) at lower latency, and exact input is
still untouched (r = 0: identical to B on 120/120 traces). (2) On 6-tap
phrases the beam is up to 14 pp better at r = 0.15 (small cells: 30 seeds, so
4 traces); repair on 8 combos recovers 7 of them but costs latency and hurts
the 29-tap probe, so the default stays 4. (3) Cost has a fixed floor: the
29-tap sentence takes 35 ms at r = 0 (beam: 20 ms) because every slice prices
24 combinations even when the taps are exact. Cheap next lever: skip spatial
combos when the nearest-key reading is clean and the tap is well inside its
key. (4) 29 taps at r >= 0.12 is still out of reach; that is a limit of the
evidence (each tap is 1 of ~5 keys, errors compound), not of the search.
Run: `MISSTYPE_TOUCH_SWEEP=1 swift test -c release -Xswiftc -enable-testing
--filter TouchNoiseSweepTests` (needs `python3 script/prepare_lexicon.py`
first; knobs in the test's header comment).

#### Keyboard comparison: break-even target (2026-10-04, no human data)

The AGENTS.md gate needs human measurements (completion time, backspaces,
interruptions) that do not exist yet. What can be computed now is the target a
real measurement has to hit: `TouchNoiseSweepTests.testBreakEven` compares a
physical-keyboard typist (each Zhuyin key slips to its nearest neighbor with
probability p, decoded as today with edit repair) against a touch typist (tap
spread r, lattice decoder). Mean sentence top-1 over the four probes, 40 seeds:

| touch + lattice, tap spread r | 0.04 | 0.06 | 0.08 | 0.10 | 0.12 | 0.14 |
|---|---|---|---|---|---|---|
| sentence top-1 | 100% | 99% | 84% | 68% | 53% | 38% |

| keyboard + repair, slip rate p | 1% | 2% | 4% | 8% |
|---|---|---|---|---|
| sentence top-1 | 94% | 89% | 82% | 71% |

Reading: touch matches a 4%-slip keyboard at r ~ 0.08, an 8%-slip one at
r ~ 0.10, and a careful 1%-slip typist (94%) at r ~ 0.07. So the touch surface
is competitive on decoded accuracy only if real taps spread within roughly
0.07-0.10 of the key centre (normalized units, uniform-disk model); at 0.12
and above it loses to a mediocre keyboard even with the lattice. Caveats: the
keyboard model has only neighbor slips (no transposition or omission, which
the keyboard repair also handles, so it flatters neither side), taps are
isotropic in normalized units while a real surface is not square (on a
10 x 7 cm pad, r = 0.08 is ~6 mm vertically), and accuracy is only one of the
three gate measures: speed and interruptions are untouched by this.

Real measurement protocol (needs no personal text, ~2 minutes per person):
show a known target key, record the tap `(x, y)` with the target key id,
repeat each of the 41 keys a few times on each surface, then report per
person the RMS and 95th-percentile distance from the key centre in normalized
units and in millimetres. Compare with the 0.07-0.10 band above. The same
trace is the seed for per-key tap distributions and for a pairing /
calibration onboarding (next-steps items 5 and 6).

### Mixed Chinese/English without a switch (2026-10-04)

Question: can bare keys be read as English when that is clearly what was
typed, with typo repair, without hurting Chinese? Source of English words:
hermitdave/FrequencyWords `en_50k` (2018, pinned, checksum-verified; CC BY-SA
4.0 content, licence note in `third_party/FrequencyWords/LICENSE.md`; picked
over the Google 10k list because that one carries LDC research-only terms,
and over SCOWL because SCOWL has no counts and needs a build). 46,717
lowercase a-z words after filtering; `script/prepare_lexicon.py` writes
`.cache/frequencywords/english.tsv` (never committed).

Design (`Sources/MisstypeCore/MixedDecode.swift`): candidate English spans are
substrings (>= 3 letters) of consecutive letter keys that spell a word, or
sit one edit (substitution, insertion, deletion, adjacent swap) from a word
of >= 5 letters (symmetric-delete index). Every non-overlapping subset of up
to 3 spans, including none, is decoded through the shipping `decodeSegments`
(latin runs already split Zhuyin runs there) and priced
`word ln p - 6 x edits - switchPenalty`; the best total wins, so the English
reading must beat the Chinese reading of the same keys on score. Bare keys
stay Zhuyin by default.

Measurement (`MixedSweepTests`, real lexicons; 200 mixed inputs = Chinese
piece + English word + Chinese piece, 600 pure-Chinese inputs of 3-6 lexicon
words, 150 typo'd words; toned / toneless typing):

| switch penalty | mixed top-1 | pure Chinese falsely switched | typo'd English top-1, fuzzy on | fuzzy off |
|---|---|---|---|---|
| 0 | 100% / 96% | 0% / 1% | 78% / 75% | 0% / 0% |
| 2 | 100% / 96% | 0% / 0% | 80% / 78% | 0% / 0% |
| **4 (default)** | 100% / 96% | 0% / 0% | 80% / 78% | 0% / 0% |
| 6 | 92% / 90% | 0% / 0% | 80% / 78% | 0% / 0% |
| 8 | 92% / 90% | 0% / 0% | 80% / 76% | 0% / 0% |

Findings. (1) Yes, offline: no false switches in 600 pure-Chinese inputs from 2
up, clean English words are found 100% / 96%, and one-letter typos are
repaired 80% / 78% (nothing without the fuzzy layer). (2) The collision risk
the design feared (short words such as the / you / for) did not show up:
English words rarely spell valid Chinese key runs, because Zhuyin runs are
syllable-shaped (initial + final) while English letter runs are not. (3) The
cost is latency: `decodeMixed` takes 48 ms vs 18 ms for a plain decode of the
same mixed input (release build), plus 350 ms once to build the index for
46k words. Fine for a finished phrase; running it per keystroke needed pruning
first (only when a letter run of >= 3 keys exists, cache spans per key
prefix). Re-measured per key on the Zig core in a session (2026-10-09, `tools/mixed_latency.py`, 12 dev sentences with a spliced English word): toneless mixed input 4.5 ms mean, 15.6 ms p95, 21 ms max with `mixedEnglish` on (2.6 ms off); Chinese-only toneless 0.9 ms; toned mixed 0.9 ms; English adopted 12/12. Only six long English words, one machine. (4) Limits of the evidence: the negatives are random lexicon-word
sequences, not real prose; the positives use 18 words and 5 Chinese pieces;
typos are one slip in words of 6+ letters; the 20% typo misses and the 4%
toneless misses are not yet classified; no uppercase, digits, or hyphenated
words. Treat it as a validated mechanism, not a quality claim.

#### Wired into `InputSession` (same day)

`InputSession.refresh` now runs `applyEnglish` after the live preview: the
English reading is inserted as the top candidate when it beats the Chinese one
by 3 points on top of the switch penalty (`MixedDecoding.autoMargin`), listed
second when within 8 below it (`suggestWindow`), and absent otherwise. The
word list loads off-thread (`InputEngine.loadEnglishLexicon`, ~330 ms index)
from `english.tsv` beside the lexicon; no file, no change. Setting:
`SessionSettings.mixedEnglish` (core/Linux default on when the file exists,
macOS `MisstypeMixedEnglish` default **off**, Settings toggle "Recognize English
words while typing"). Bare Zhuyin/tone/space keys only: once a latin run or
punctuation is in the composition the pass stays out. English readings are
"complete" candidates (`completeTexts`): they show no raw tail and are kept
out of settled/positional pins, the syllable cursor, chunked auto-commit and
learning, because their run indexes do not match the composition's own.

Measured on the shipping path (`testSessionPath`: live preview +
`applyEnglish`, real lexicons, 200 mixed / 200 typo'd / 600 pure-Chinese
inputs, toned / toneless):

| | top-1 | in top 4 | adopted automatically |
|---|---|---|---|
| clean English | 92% / 90% | 100% / 99% | 92% / 92% |
| one-letter typo | 80% / 77% | 86% / 82% | 95% / 97% |
| pure Chinese | - | - | **0% / 0%** (English *suggested* in 0.7% / 4.7%) |

Two things this run corrected. A first gate that only ran the pass when the
Chinese reading showed trouble (repairs, unresolved text, raw tail) lost 18
points of recall (clean English 82% / 80%) because words like you / for spell
valid Chinese syllable pairs, so it was dropped. Span-level pruning replaced
it: each span is scored alone against the Chinese reading and only survivors
are combined, and the plain Chinese score is computed once.

Cost, release build, per live refresh: toned inputs 7-10 ms vs 1 ms without the
pass; toneless mixed inputs 111-134 ms vs 34-44 ms, i.e. a visible hiccup per
keystroke while an English span is in the composition. That is why the macOS
default is off. Pure Chinese costs 2-11 ms (a span scan). Worth doing before
turning it on by default: reuse hypotheses across keystrokes (the composition
grows by one key), and run the pass off the main thread.

Not done: a Linux conformance scenario (the C1-C13 harness has no word list
installed, so the fcitx5 suite is unaffected; coverage is `MixedSessionTests`);
real-typing quality, which needs actual mixed text typed by a person.

Run: `MISSTYPE_MIXED_SWEEP=1 swift test -c release -Xswiftc -enable-testing
--filter MixedSweepTests` after `python3 script/prepare_lexicon.py`.

### Digits inside a latin run (2026-10-04, user-reported bug)

After English was started with a lone Shift tap (or the backtick), the number
row still produced Zhuyin: `abc123` became `abcㄅㄉˇ`, because a digit ended the
run and 3/4/6/7 are tone keys. Digits are now literal text inside a latin run
(`KeyEvent.Key.digitLabel`, `Composition.appendLatin` accepts ASCII digits);
Shift+digit stays the full-width symbol layer. Behavior change: a tone key can
no longer be used to drop back to Zhuyin from a latin run; the toggle that
opened it (backtick, lone Shift tap) closes it, and punctuation still ends it.
Global 中/英 mode was never affected in the core (digits pass through,
`LatinDigitTests`); if the number row misbehaves there on macOS the cause is
in the IMK adapter or the client app, not the session.
Tests: `LatinDigitTests` (incl. the Shift-tap case), `testBacktickLatinRun`.

### English reverted to Zhuyin text after the next key (2026-10-04, user-reported)

Reproduced with a per-key preedit trace on the real lexicons. Three causes,
all in the first wiring of the mixed pass:

1. **Punctuation.** `applyEnglish` required the composition to be bare
   Zhuyin/tone/space keys, so the moment a punctuation literal (Shift+`,` ->
   ，) joined it the whole English reading vanished and the letters went back
   to being Zhuyin: `你好python` -> `你好嗯支持次欸四，`. The pass now carries
   punctuation, earlier latin keys and spaces through unchanged.
2. **Capitalized words.** `Python` typed as Shift+p then `ython` is one latin
   key plus bare keys, never matched (`你好P字垂死`). A span may now start with
   leading latin keys, provided at least one key is bare; the capital is kept.
3. **The key just typed disappeared.** The live preview left the
   syllable being typed raw, the mixed text did not, and fuzzy matching read
   `pythonv` as a typo of `python`, swallowing the `v` of the next Chinese
   syllable. Mixed readings now show the raw tail (and commit it), and a
   different extra letter after a whole word is no longer a typo (a doubled
   one, `pythonn`, still is). Scoring moved to the live-preview basis too: each key left
   raw costs `MixedDecoding.rawKeyCost` (5), otherwise an unresolved tail was
   charged to both readings and cancelled the English advantage.

Shipping-path numbers did not change (clean English 92% / 90% adopted, pure
Chinese 0% adopted), refresh cost fell slightly (95 vs 111 ms toneless).
Tests: `MixedSessionTests` (punctuation then more Chinese, capital, raw tail).

### Personal channel model (2026-10-06)

A noisy-channel decoder has two halves: the language model (is this text
likely) and the channel model (how does this person mistype). Learning
(`UserLexicon`) and the user dictionary personalize only the first. The repair
tiers price every user the same: a phonetic confusion such as ㄣ/ㄥ costs 5.0,
which in our natural-log units means a slip rate of about e^-5, or 0.7%.

Hypothesis: for a user who systematically types ㄥ for ㄣ, a cheaper personal
ㄥ→ㄣ repair recovers their slips without flipping genuine ㄥ input. It is
falsified if no cost gains more than it loses.

Mechanism: `ChannelModel` (typed key → intended key → cost), set as
`LexiconDecoder.channel`, follows the same overlay contract as
`contextBigrams`. nil (the default) gives byte-identical decode. A personal pair
replaces the generic cost for that pair only. It is directional, rides along
with every syllable like the phonetic confusions, and is clamped at
`ChannelModel.floor` (0.5) so exact input always keeps a margin. Nothing sets
it yet.

Oracle sweep (`ChannelSweepTests`, real lexicon): the synthetic user types
every ㄣ as ㄥ. Probes are the most frequent reading per side (300) and the 80
`cursor_replay` sentences. Only probes whose exact typing already decodes
top-1 are counted. "Recovered" is the share of slipped ㄣ probes decoded
right; "kept" is the share of exact ㄥ probes still right.

| group, mode | generic 5.0 recovered | at 2.3 | at 1.2 | kept at 1.2 |
|---|---|---|---|---|
| words 2-4, toned | 65.7% | 96.3% | 99.0% | 100% |
| words 2-4, toneless | 49.8% | 85.1% | 95.9% | 100% |
| sentences, toned | 83.9% | 96.8% | 96.8% | 100% |
| sentences, toneless | 59.1% | 81.8% | 90.9% | 100% |
| single chars, toned | 8.8% | 22.0% | 42.9% | 86.5% |
| single chars, toneless | 0% | 21.1% | 36.8% | 76.2% |

Not falsified wherever there is context. In words and sentences the pair
recovers most slips and no exact ㄥ probe flipped at any cost down to 0.5. A
lone character is a real trade-off with nothing to break the tie: at 1.2,
仍→人, 風→分, 寧→您 and so on flip. There the right cost depends on how often
this user actually slips, which is the reason to learn the cost rather than
fix it. Read as a log-odds, a 10% slip rate is cost ~2.3 and 30% is ~1.2.
Latency: toned decoding is unchanged; toneless sentences go from 13.9 to about
17 ms per decode at 1.2, because more repaired paths survive the beam.

Learning half (landed 2026-10-06, off by default). This is two learners adapting to each
other: the system adapts to the user, and the user adapts to the system's
habits. The rule is that the system follows the user, but more slowly than the
user changes (user decision 2026-10-06).

- Estimate: a pair's cost is -ln(slips / opportunities), smoothed toward the
  generic 5.0 and clamped to [learned floor, 5]. Opportunities come from
  committed syllables.
- Time decay: counts are exponentially decayed (a half-life in typed
  syllables, not wall time). A habit the user has dropped therefore fades
  back to the generic cost instead of "correcting" input that is now right.
- Signal weights. The strongest signal is a reverted repair: the user picks
  the exact-reading text over a repair the system made (typed ㄕㄥ, got 深,
  picked 升). It means the system over-corrected, so it is weighted well
  above one observation, against the slip side. A Backspace re-type of one
  key inside a syllable counts as one slip. A repaired commit that is never
  reverted counts only weakly, because it may simply be unnoticed.
- Degenerate loop (sloppier typing → looser costs → sloppier typing):
  learned costs never go below a learned floor of 1.2, about a 30% slip rate,
  which is above the decoder's 0.5. Exact input therefore always stays
  stronger evidence than a learned habit, and the user keeps the ability to
  type precisely as a fallback. This is a default to revisit with real data.
- Stability: costs move by a bounded step and only between compositions,
  never mid-typing, so a frequent word's top-1 does not jump under the
  user's compensating habits.

Implementation: `ChannelLearner` in `ChannelModel.swift`, owned by
`InputEngine` (`channelLearner`, persisted at `channelLearnerURL`, nil = memory
only). It is on only when both `SessionSettings.channelLearning` (default
off) and `userLearning` are on; off means the decoder overlay is nil. Evidence
is gathered at learning-grade commits (no raw tail, not raw, not an English
reading), not at chunked auto-commits:

- intended keys per committed syllable, from `LexiconDecoder.readings(of:)`;
- one-key substitutions the committed text repaired: weight 1 when the user
  picked it, 0.25 when it only went unchallenged;
- Backspace re-types: the keys before a Backspace streak against the keys
  once they are back at that length, counted only when exactly one symbol key
  changed;
- reverts: the top candidate before the first explicit pick used a repair on
  a syllable that the committed text spells exactly as typed. Each revert
  cancels 3 slips.

Constants: half-life 3000 syllables, prior 50 opportunities at the generic
rate, learned floor 1.2, step 0.2 per commit toward cheaper and 1.0 toward
generic. The store holds keys and counts, never text.

Replay (`ChannelLearningSweepTests`): the synthetic user types the 40 dev
sentences 6 times. Each ㄣ is typed as ㄥ at the given rate, and 30% of slips
are noticed at once (Backspace, retype). Otherwise the user picks the right
sentence when it is in the list, else commits. Word learning is on in both
arms. Afterwards, the 40 holdout sentences, never typed in training, are typed
with every ㄣ slipped, and only the first-pass preview is scored. 5 seeds per
arm.

| user | learned ㄥ→ㄣ cost | holdout slipped first-pass, generic → learned | exact ㄥ kept |
|---|---|---|---|
| never slips | none | 71.4% → 71.4% | 77.8% → 77.8% |
| slips 10% | 3.0-4.5 | 71.4% → 82.9% | unchanged |
| slips 30% | 2.3-3.0 | 71.4% → 90.5% | unchanged |
| slips 60% | 1.7-1.9 | 71.4% → 90.5% | unchanged |
| 30%, then 4x as long at 0% | none (decayed back) | 71.4% → 71.4% | unchanged |

Not falsified. The learned cost tracks the slip rate. It generalizes to
sentences never typed in training, which word learning cannot do. No exact
ㄥ holdout sentence flipped (the 77.8% ceiling is the decoder's own exact-input
miss rate on that set). A user who never slips learns nothing, and a dropped
habit decays back to generic. The 60% user is still above the floor after 6
epochs: that is the bounded step working as intended.

Adapters (2026-10-06): macOS has Settings → Learning → "Learn my typing
slips (experimental)". It is off by default, disabled while phrase learning is
off, and lists learned pairs with their approximate slip rate next to a Clear
button. The store is `channel_model.json` beside `user_phrases.json`. The C ABI
gains appended functions (path, enable, clear, pair count; the settings struct
is unchanged), covered by a `tests/capi/smoke.c` scenario. fcitx5 persists to
`$XDG_DATA_HOME/misstype/channel_model.json` and enables learning with
`MISSTYPE_CHANNEL_LEARNING=1`. The macOS pane was not built or checked on a
Mac.

Not done:
- Real typing. The synthetic user slips one fixed pair and corrects
  perfectly.
- The touch half: per-key tap distributions, which need a touch surface
  wired to `InputSession`.

The replay takes ~8 minutes in a release build because every keystroke
refreshes the session.

Run: `MISSTYPE_CHANNEL_SWEEP=1 swift test -c release -Xswiftc -enable-testing
--filter 'ChannelSweepTests|ChannelLearningSweepTests'` after
`python3 script/prepare_lexicon.py`. Tests: `ChannelModelTests` (learner:
bounded steps, floor, reverts, decay, persistence; evidence; session
re-type).

### Repair strength (2026-10-06)

Issue #21: typists differ, so the user picks how readily keyboard slips are
repaired: off, light, standard (the default, unchanged), strong
(`RepairStrength`, macOS Settings → Decoding picker; fcitx5
`MISSTYPE_REPAIR_STRENGTH`). The personal channel model learns which pairs
one user swaps. This setting is the user's overall prior, chosen by hand.

Hypothesis: shifting every generic repair tier by a log-space offset trades
exact-input accuracy against slip recovery. Falsified if offset 0 is best or
tied at every slip rate.

Measured with `RepairStrengthSweepTests`: 80 cursor_replay sentences on the
real lexicon, 6 seeds. Each symbol key slips with probability p into a
neighbor key, a swap with the next key, a dropped key, or a phonetic
confusion. Score: sentence top-1, offline decoder, release build. A
clean-input check types the 1000 most frequent single chars and 1000 words
(2-4 syllables) exactly and counts those an arm changes, out of the ones
standard gets right.

| arm | toned p=0/2/5/10/15% | toneless p=0/2/5/10/15% | ms (toned/toneless) | clean chars changed (toned/toneless) |
|---|---|---|---|---|
| standard (0, gated) | 87.5/76.7/63.1/37.3/24.8 | 63.8/54.2/41.5/25.6/15.6 | 0.5/9 | 0/0 |
| light (+2, gated) | 87.5/76.2/61.7/34.8/23.5 | 63.8/54.0/41.2/24.0/14.8 | 0.5/9 | 0/0 |
| strong (0, ungated, word-only) | 86.2/77.3/65.8/42.5/29.2 | 62.5/53.3/41.7/25.8/16.7 | 1/17 | 0/0 |
| rejected: -1, ungated, word-only | 86.2/77.9/66.7/44.2/31.0 | 61.2/52.1/41.7/25.4/17.9 | 1/18 | 8/8 |

No arm changed any of the clean words.

What the arms showed:
- The offset alone barely matters (about 2 pp either way; -1.5 gated was
  within 1 pp of standard). Neighbor, swap and drop repairs only run on
  syllables with no valid reading, so a slip that lands on another real
  syllable is never tried, whatever it costs. Strong therefore opens that
  gate (`LexiconDecoder.repairValidReadings`; insertion stays gated).
- Results for strong:
  - Toned input: +3 to +5 pp at 5-15% slips, for one lost sentence of 80 on
    clean input.
  - Toneless input: about neutral, at roughly twice the decode time.
- The first strong (offset -1, ungated anywhere) turned 好喔 into 好一 in
  real use. ㄛ and ㄧ are neighbor keys, and for a lone character only
  frequency argues for the repair. So valid-reading repairs are word-only
  (they may complete a multi-syllable word, never stand as one char), and
  the clean-input check was added because the sentence sweep had missed it.
  Offset -1 still changed 8 frequent chars (屋→一, 呢→了, 娘→年) through
  the always-on phonetic confusions, so strong keeps offset 0.
- Valid-reading repairs never land on user dictionary words (2026-10-14).
  A user word's weight (default 0) ranks it above built-in words on its
  own reading; it is not evidence of a slip. Toneless ㄅㄨ ㄕ ㄓㄜ ㄧㄤ ㄅㄚ
  became 不識之無樣把 with that idiom in the user dictionary: ㄓㄜ split
  into the real syllables ㄓ + ㄜ, ㄜ was repaired to its neighbor ㄨ (5.0),
  and weight 0 outweighed the exact path by far more. The word still
  wins on its own reading and through repairs of invalid readings.
- 好喔 typed ㄛ˙ still becomes 好啊 under strong. 喔 has no ㄛ˙ reading, so
  both readings are repairs (tone 4.0 vs the word 好啊 via ㄚ, 5.0).
- Light measured no gain here. Clean-input errors at standard are
  language-model misses, not false repairs, so there was nothing for light to
  win back. It is kept for typists who want what they type to win.

Not done: real typing at each level, and per-keystroke latency of strong on
long toneless runs.

Run: `MISSTYPE_REPAIR_SWEEP=1 swift test -c release -Xswiftc -enable-testing
--filter RepairStrengthSweepTests` (~10 min; `testSpotChecks` alone for the
reported phrases). Tests: `RepairStrengthTests` and the
`run_repair_strength` scenario in `tests/capi/smoke.c`.

## Settings window (2026-09-29)

- Settings window (landed 2026-09-29): the 360pt utility panel became a full `SettingsWindow` (SwiftUI, sidebar: General / Decoding / Learning / Jev Assist (removed 2026-10-09) / About; controls bind to the same `Misstype*` UserDefaults keys). UI strings go through `L()` with English keys and `Resources/{zh-Hant,zh-Hans,ja}.lproj/Localizable.strings`, following the system language; `tools/check_localizations.py` fails on missing or stale keys. Manual check pending: language switch, Clear learned phrases.

## First-choice quality and reranker headroom (2026-11-21)

Question: with no typos at all, how good is word choice on its own, and
when the first choice is wrong, is the intended sentence already among the
decoder's candidates? The typing personas mix typo repair with word choice,
and their dev/holdout sentences are worn by tuning, so neither answers it.

Tool: `tools/first_choice_eval.py` (new). It types each sentence cleanly,
toned and toneless, through `misstype-dev --decode` and reports exact
sentences, 1 − CER, per-word first choice (fewest-words dictionary
segmentation) and whether the sentence is in the first 8 / all 16 returned
candidates. `cv-legacy` is the 2,000-sentence Common Voice prefix that
`external_v1` already excludes, so the reserved set stays unspent. Readings
come from the pinned dictionary, not human typing. ReleaseFast, commit
`043a872`, offline, 4,924 decodes in 35 s:

| set (n) | mode | sentence | char | word | in top 8 | in top 16 | ms p95 |
|---|---|---|---|---|---|---|---|
| cv-legacy (2000) | toned | 74.8 % | 94.8 % | 91.9 % | 91.0 % | 93.0 % | 0.97 |
| cv-legacy (2000) | toneless | 53.4 % | 86.4 % | 80.3 % | 74.3 % | 77.5 % | 6.51 |
| corpus dev (226) | toned | 90.3 % | 98.4 % | 97.4 % | 99.6 % | 100 % | 1.00 |
| corpus holdout (236) | toned | 86.0 % | 97.9 % | 96.3 % | 99.2 % | 99.6 % | 0.73 |

Findings:

- The worn corpus flatters word choice by 11–15 points of exact sentences
  against unseen text; use `cv-legacy` for decisions about scoring.
- Headroom over our own candidates is large: +18 points toned and +24
  toneless between first choice and top 16. Most misses are scoring, not
  candidate generation; examples are context homophones (再/在, 得/的,
  已/以, 訂/定, 交/教) and sentence-level picks the word-frequency score
  cannot see. A sample of sentences a stronger word-pair model decodes
  correctly showed about 78 % (toned) already in our top 16; the rest were
  missing vocabulary (已讀不回, 橘線 and similar recent or place names).
- Direction, crediting the approach of statistical-engine-plus-reranker
  IMEs: (1) a corpus-trained word-pair (bigram) score over the existing
  lattice is the first lever, before any neural model; (2) a small
  reranker over the top 8–16 candidates is the second; (3) lexicon coverage
  of current vocabulary is a separate, smaller lever. Each is judged on
  `cv-legacy` first and confirmed once on `external_v1`.

Human typing calibration: `tools/keylog_calibrate.py` (new) reads the
macOS key trace (keycodes only) and reports tone habit, noticed slips by
kind (neighbour/far substitution, transposition, omission, insertion,
tone) and picks per composition. Noticed slips are a lower bound; unnoticed
errors need the intended text. The trace stopped being written when the
Swift core retired (2026-10-09), so only older logs can be read until a
consented, local key trace exists again in the Zig `Session`.

## Word-pair model on unseen text (2026-11-21)

Question: the 2026-10-14 word bigram pilot (`docs/offline-word-model.md`)
was judged only on the worn synthetic sets. Does it hold on unseen text, and
how much of it survives at a size an IME could load?

Checks on `cv-legacy` (`tools/first_choice_eval.py`, 2,000 sentences, clean
keys, exact-sentence first choice, baseline 74.8 % toned / 53.4 % toneless):

| model | size | weight | toned | toneless |
|---|---:|---:|---:|---:|
| 2026-10-14 count-pruned (200k pairs) | 4.1 MB | 0.5 | 76.6 | 53.7 |
| 2026-10-14 full pilot (40k pages) | 170 MB | 0.25 | 79.8 | 58.6 |
| 2026-10-14 full pilot (40k pages) | 170 MB | 0.5 | 81.8 | 62.5 |
| clean, 40k pages, gain-pruned 1.5M | 19.7 MB | 0.5 | 79.5 | 58.9 |
| clean, all 365k pages, gain-pruned 0.5M | 7.7 MB | 0.5 | 78.2 | 57.3 |
| clean, all 365k pages, gain-pruned 1.5M | 19.7 MB | 0.5 | 80.4 | 60.1 |
| clean, all 365k pages, gain-pruned 3M | 37.7 MB | 0.5 | **81.7** | **62.4** |
| same 3M | 37.7 MB | 0.75 | 81.2 | 63.2 |
| same 3M | 37.7 MB | 1.0 | 79.7 | 61.1 |

Findings:

- Contamination: the pilot's training text contained evaluation sentences
  verbatim (2,143 Han runs equal to a `cv-legacy` or corpus sentence in the
  first 40k pages; 19,453 in all 365k). `tools/word_lm.py --exclude` now
  drops such runs; the "clean" rows use it with the 2,462 sentences of both
  sets. The clean 40k-page model at 1.5M pairs is 0.9 / 1.2 points behind
  the clean all-page one, so the contaminated pilot's numbers overstate it
  by a few points at most.
- Corpus size matters: all four pinned shards (`--documents 0`, 439M target
  tokens, 35M pairs, 708 MB full model, 15 min and 5.9 GB peak to build)
  beat the 40k-page subset at equal pair budget.
- Pruning criterion matters more than budget: `tools/prune_word_lm.py
  --rank gain` keeps pairs by c(h,w) * ln(P(w|h) / backoff-only P(w|h))
  instead of raw count; at 200k pairs (4.1 MB) it beats count ranking
  (76.9 / 54.6 vs 76.6 / 53.7), and 3M gain-ranked pairs match the 170 MB
  pilot. Weight 0.5 stays the best overall.
- Real Sessions (`tools/typing_eval.py`, MSLM 3M at 0.5, against the same
  build without a model). Dev: zh exact 72.7 -> 79.6 %, picks per 100
  characters 2.95 -> 1.63, unreachable 11.2 -> 11.1 %; every clean persona
  improves and no persona's unreachable rate rises; two mixed shift-first
  groups lose one case each (partial-tones, sloppy). Holdout (run once):
  zh 70.0 -> 77.1 %, picks 3.43 -> 2.25, unreachable 10.8 -> 10.1 %;
  clean-toneless 68.3 -> 79.5 %; only the `work` category's unreachable
  moves (12.0 -> 12.2 %, one case) while its exact rate rises 55.2 -> 62.0 %.
- Cost: per-key p95 1.1 -> 3.2 ms (zh average), but up to 10 -> 53 ms for
  toneless mixed-English typing; max key 63 -> 144 ms. Developer CLI load
  26 -> 41 ms and RSS 60 -> 136 MB (the table is copied into the arena; an
  mmap would halve that). The decoder is fully offline.

Not done: no adapter loads the model, nothing is bundled, defaults are
unchanged. The table is derived from HPLT web text, whose licence for a
shipped derivative is still undecided (same open question as
`homophone.bin`). Next: cut the toneless/mixed latency tail, a compact
quantized format (4–5 bytes per pair instead of 12), then a fixed candidate
for one `external_v1` run.

Follow-up (same day): speed and a compact format.

- Search cost: with a model loaded the word-path search resolved both words
  by hash for every (entry, prefix) pair. It now resolves histories once per
  span start and targets once per entry, and skips an entry whose best
  possible score, (1 - weight) * lexicon score since log P <= 0, misses the
  beam. Results are identical (all 4,000 `cv-legacy` decodes and the typing
  dev summary); toneless decode p95 30.5 -> 12.4 ms, Session per-key p95
  14.6 -> 7.2 ms (dev, 3M v1 model).
- MSLM v2 (`tools/prune_word_lm.py --format v2`, read by `sparse_lm.zig`):
  per-history row offsets plus one u32 per pair (17-bit target ID, 15-bit
  ln direct mass in 1/1024-nat steps), backoffs recomputed after
  quantization so every distribution still sums to 1. 3M pairs: 37.7 ->
  14.1 MB with identical first choices on all 4,000 decodes; toneless
  decode p95 12.4 -> 7.6 ms (row search instead of a global one);
  developer CLI RSS 136 -> 89 MB (60 MB without a model). gzip saves little
  (14.1 -> 13.0 MB).
- 5M pairs in v2 (22.1 MB): `cv-legacy` 82.2 % toned / 64.5 % toneless.
  typing_eval against no model: dev zh exact 72.7 -> 80.6 %, picks per 100
  characters 2.95 -> 1.47, no persona's unreachable rate rises; holdout
  70.0 -> 78.7 %, picks 3.43 -> 1.92, unreachable 10.8 -> 10.1 %; two mixed
  clean groups lose cases on holdout (shift-after clean 16 -> 14 of 76,
  shift-first clean-partial-tones 56 -> 55). Per-key p95 5.2 -> 6.2 ms dev;
  single slowest key 40 -> 112 ms.

Licence note for an HPLT-derived table (sourced research summary, not legal
advice): the dataset card dedicates HPLT's packaging under CC0 and disclaims
rights in the underlying web text; aggregate word statistics are generally
treated as facts (US *Feist*, *Authors Guild v. Google*), and precedents
publish them openly (Google Books Ngram CC BY 3.0, wordfreq CC BY-SA 4.0,
McBopomofo counts MIT). Shipping it under the same CC0 notice as
`homophone.bin` (`third_party/HPLT/LICENSE.md`) is the likely path, with
the shard hashes and build recipe in `third_party/HPLT/sources.json`;
open: removal-request handling and whether rare pairs depend on single
sites.

## external_v1 spent on the frozen word-pair model (2026-11-21)

Frozen before the run: MSLM v2, 5M gain-ranked pairs, 22.1 MB, sha256
`c7929c9a4ceef0b74f5d1b7c98f4b97e331b8909d1758c96a20b0aae85332a53`,
weight 0.5, loaded from `word_model.bin` (commit 059f708). The model was
rebuilt with the 200 reserved sentences excluded from training as well:
314 HPLT runs matched them verbatim, so the old "overlap not checked"
limit was real. `tools/typing_eval.py --corpus` now runs any corpus file.

Clean first choice (`first_choice_eval.py --sentences`, 200 sentences):
toned 77.5 -> 83.5 %, toneless 56.0 -> 68.0 %.

Real Sessions (`typing_eval.py --set holdout --corpus
.cache/eval-reserve/external-v1.tsv`, 8 personas x 2 seeds, ReleaseFast):
zh exact 59.2 -> 66.2 %, picks per 100 characters 5.87 -> 4.47,
unreachable 12.8 -> 12.0 %; clean 77.0 -> 83.0 %, clean-toneless 55.5 ->
65.5 %, toneless 48.2 -> 56.8 %. Per-key p95 7.6 -> 9.7 ms, max 83 -> 51 ms.
Case level: clean controls 131 won / 30 lost; 3 newly unreachable
(嚴復合集 under two partial-tone personas, 天氣即時預報粉絲團 sloppy).
Per the protocol these block promotion pending diagnosis; the set is now
consumed, and its failures go to regression coverage, not tuning. A debug
build gave slightly different exact rates (66.8 %), so some Session paths
are timing-dependent; to investigate.

Follow-up (same day): the three newly unreachable external_v1 cases.
嚴復合集 (two partial-tone personas): with the model the top-1 is 嚴復|合輯;
picking 復合 re-decodes the cut word 嚴復 and the 嚴 becomes 眼/言, so the
corrector stalls. Tried: `UserLexicon.pin` keeping the displayed characters
of any word the pick cuts (count-0 pins, not learned). It fixes both
嚴復合集 cases, but on the typing sets without a model it is a net loss
(15 cases cheaper, 67 costlier, 11 newly unreachable such as 把書還給我,
where the cut word was itself wrong and must change). Rejected, not
committed. 天氣即時預報粉絲團 (sloppy): picking 即時 lets the rest of the
run re-decode (天氣 -> 土耳其), because explicit pins drop the run's settled
pins; the same happens without the model, which only recovers by a
different path. Both are pick semantics, not the word model; the model
stays developer-only until a pick rule passes the same gate.

Follow-up (same day): pick rule, left side only. A pick that cuts an
unpinned displayed word now keeps that word's characters *before* the pick
(count-0 pins: held, not learned) and lets characters after it re-decode;
pinned words keep both sides as before. Rationale: text left of a fix is
what the typist has accepted; text right of it may still be wrong (the
both-sides version stranded 把書還給我). Same-lexicon comparison against
HEAD, no model, 11,200 typing cases: 13 cheaper, 0 costlier, 0 newly
unreachable, exact unchanged. With the frozen model: dev/holdout no case
newly unreachable vs no model; external_v1 newly unreachable 3 -> 2
(嚴復合集 under clean partial tones fixed; partial-tones 嚴復合集 and
sloppy 天氣即時預報粉絲團 remain). Session replay goldens regenerated: 3
committed texts change, all closer to the intent (越來約快 -> 越來越筷 after
picking 筷). Unit test `a pick keeps the shown text before it ...`.

Note: `script/build_and_run.sh` regenerates `.cache/mcbopomofo/lexicon.tsv`;
the 10:35 IME install moved it from 112,439 to 130,736 entries (the #133
dictionary script), which also cleared the earlier decode-golden mismatch
and the debug/release exact-rate difference (the runs straddled it). Every
comparison here is paired on one lexicon; cv-legacy numbers above predate
it. Linux C1–C15 not run locally (Docker containers had no network).
Open from the model runs: it costs mixed-English no-switch clean cases
(你有IG嗎, 幫我review一下 toneless/partial tones).

Follow-up (same day): the last two external_v1 failures.
- 嚴復合集 (partial tones) was the panel typist, not the IME: after picking
  嚴復 the focus (嚴復|合輯) covers the error but lists 符合/合輯; 集 is one
  Right away. `misstype-dev`'s corrector walked one direction only; it now
  turns around once when the first direction finds nothing. typing_eval
  without a model: 1 case newly reachable, none worse (baseline updated).
- 天氣即時預報粉絲團 (sloppy, with the model) is settling: at the 9th key
  the model prefers 土耳其技術 for a garbled prefix, three syllables later
  `UserLexicon.settled` pins 土耳其, and the full decode's 天氣 (still
  top-1 on the whole input) can no longer come back; picks cannot re-split.
  Known class, not fixed: settling a mid-typing re-split. Settling over two
  consecutive previews would not help (土耳其 stays top for 8 keys).
With the model, external_v1 zh: unreachable 12.0 -> 11.7 %, picks per 100
characters 6.09 -> 4.49, 1 case newly unreachable (this one); dev/holdout
none.

Follow-up (same day): mixed English with the word model. The model lost
mixed clean cases at the first Chinese word after English (你有IG媽,
幫我check以下): each Chinese run between English words was scored from
sentence start, and training split clauses at English, so 以下/媽 (common
openers) won. Fix: training keeps English words and numbers inside a clause
as one `<latin>` token; the decoder starts a run after a latin word there
(models without the symbol unchanged). Rebuilt 5M v2 model (sha256
ed726b21…, 22.1 MB, same exclusions). Against no model: mixed-holdout
exact 48.2 -> 53.7 %, picks per 100 characters 2.51 -> 1.60 (the previous
model: 50.0 % / 2.24); mixed-dev 55.8 -> 60.2 %, 1.35 -> 0.82; zh dev/holdout
as before; cv-legacy Chinese-only 80.4 / 63.2 % vs 80.5 / 63.0 %; no typing
case newly unreachable; external_v1 picks 6.09 -> 4.35, fix keys 4.04 ->
2.90, only the settling case unreachable. Installed locally for testing.

Found on the way, a bug without any model: with an inserted English
reading selected, Backspace deleted back to the previous tone key (a slip
plus a tone key after `python` lost the word, or the whole composition
when the Chinese before it was toneless). Fixed (one key), regression test
`Backspace on an English reading removes one key, not the run`.

Open: the English/Chinese switch margins predate the model; with it,
`bug` typed as bare keys loses to 這個日益是 (pickable), and 這台 now reads
這臺 (the dictionary's form).

## Missing vocabulary and corpus quality (2026-11-21)

Question: how many first-choice misses are words the dictionary lacks, and
can the HPLT counts supply them?

Misses on `cv-legacy` with the latin-aware model, by where the first wrong
character sits (a heuristic; scratch script, not committed): spelling
variant only (臺/台 and similar) 1.4 % toned / 1.6 % toneless of sentences;
inside a run of single-character dictionary words, where a missing word
shows up (熊讚, 多益, 神獸, 孫輩, 凱蒂貓, place and street names) 9.4 % /
14.5 %; elsewhere 8.7 % / 19.6 %. About half of the misses are in the
missing-word class (an upper bound: 沒再發生 counts too).

`tools/mine_words.py` (new) mines two-character words from a full model's
counts: pairs of single-character words with count, PMI and a one-sided
association share, readings from the characters' best entries, scores on
the dictionary scale by a fit of existing two-character words (score =
0.65 ln(freq) - 5.0, 52,880 words). Result: the top candidates are
Simplified-to-Traditional conversion errors (這里, 關系, 對于, 制造, 听到),
spam and adult terms; the Taiwanese words above are rare or absent (熊讚 4
times in 441M tokens, 已讀 32). Not usable without heavy review.

Corpus quality: about a third of HPLT zho_Hant text is machine-converted
from Simplified (one shard by documents' conversion markers: native 49 %,
converted 28 %, both 6 %, neither 17 % of text). `tools/word_lm.py
--drop-converted` skips any document with a marker (83,498 documents, 441M
-> 268M tokens). Same 5M v2 export, weight 0.5:

| | latin-aware, all text | without converted |
|---|---|---|
| cv-legacy toned / toneless | 80.4 / 63.2 % | 81.8 / 64.2 % |
| external_v1 picks / fix keys per 100 chars, newly unreachable | 4.35 / 2.90, 1 | 4.28 / 2.78, 0 |
| typing holdout picks per 100 chars | 1.93 | 2.15 |
| mixed-holdout picks | 1.60 | 1.73 |
| typing sets newly unreachable vs no model | 0 | 2 (sloppy) |

Cleaner wins on real unseen text and loses on the colloquial synthetic
sets: the converted mainland text carries casual speech the native part
(news, government, Hong Kong) lacks. Kept the all-text model installed. The
lever is casual Taiwanese text with a usable licence, which HPLT does not
provide; the Common Voice remainder (18,577 sentences) shares authors with
both test sets and is too small.

Follow-up (same day): Taiwan place names from government open data.
`tools/place_names.py` fetches the Ministry of the Interior road list
(全國路名資料, year 115) and every village through the NLSC code API
(7,871), Open Government Data License v1 (attribution), and builds 33,802
lexicon rows absent from the dictionary (27,052 roads, 6,565 villages, 181
districts, 4 cities; full names plus stems such as 裕農 and 翠屏), readings
from each character's best entry (15,988 rows contain a polyphone, not
reviewed), score -14 (the level of 三星鄉, 五股, 信義路).

Added to the dictionary alone they hurt: cv-legacy 80.4 / 63.2 % -> 77.2 /
54.5 % (295 sentences broken, 56 fixed), because the word model had never
seen them (UNK) and obscure road stems won (成見 -> 城件, 信任 -> 新仁,
文字 -> 塭仔). Retrained with the names in the segmentation lexicon
(`word_lm.py --extra-lexicon`, 141,157 words, so a new MSLM v3 packing:
18-bit targets, 14-bit q in 1/512-nat steps): 81.0 / 64.2 % (44 fixed, 13
broken, mostly name against name: 靜安/景安, 新海/辛亥). typing_eval
against the latin-aware model: neutral (2 cheaper, 11 costlier, no case
newly unreachable vs no model); external_v1 exact 67.1 -> 67.5 %, picks per
100 characters 4.35 -> 4.20, only the settling case unreachable. Installed
locally: `script/build_and_run.sh` appends `.cache/gov/places.tsv` to the
bundled supplement; nothing generated is committed. Before shipping: an
attribution notice, and a reading review of the polyphone rows.

## Personal learning with the word model (2026-11-21)

Question: does learning from picks still pay with the word model, and do
its fixed bonuses (tuned without a model) now fight the model's context?
`typing_eval.py --learning` (dev first, dev repeat, holdout transfer; one
engine carried vs fresh), installed model and place names, picks per 100
characters:

- Memory works: repeat 2.26 -> 0.30 (clean-toneless), 1.90 -> 0.36
  (toneless), 0.59 -> 0.06 (clean).
- Transfer is slightly negative (2.72 -> 2.77 clean-toneless; 3-5 sentences
  worse per persona): learned 說|ㄉㄜ -> 得 (dev has both 你說的對 and
  他說得對), 再/在, 周末 (the corpus spells both 週末 and 周末). These are
  contradictions in the synthetic corpus that any learner pays for; without
  the model transfer is neutral (11 fewer / 11 more), with it the model
  already gets most of them right, so learning has fewer to fix.
- Bonus strength: `MISSTYPE_LEARNED_SCALE` (developer hook,
  `Lexicon.learned_scale`, default 1, pins untouched). Summed picks over
  the three passes: scale 1 / 0.5 / 0.25: clean 1.83 / 1.77 / 1.83,
  clean-toneless 5.33 / 5.40 / 5.83, toneless 4.68 / 4.68 / 5.01, partial
  tones 2.90 / 2.90 / 3.20. A wash at 0.5, worse at 0.25: kept at 1.
- New vocabulary comes from the user: user-dictionary words the model has
  never seen (已讀不回, 小編) win alone and in a sentence (他已讀不回,
  今天小編發文 -> 發問 is a context miss, not the word) with the model on;
  the UNK floor does not block them.

Not measured: real typing (the personas are uncalibrated). Open: learning
multi-character words in context (only single characters learn a
previous-word context today), which would generalize where global word
bonuses leak.

## Context learning for multi-character words (2026-11-21)

Question: a picked word of two or more syllables is learned globally, while
single characters learn after the word before them. Does learning longer
words in context (the existing `previous|reading` rules, no file format
change) help? `user_lexicon.context_words` (developer switch
`MISSTYPE_CONTEXT_WORDS`): `global` (shipped), `both` (global plus a rule
after the previous word), `context` (rule only; global when no word precedes
it in the run). `typing_eval.py --learning` on clean, clean-toneless,
toneless and partial-tones, picks per 100 characters summed over first,
repeat and transfer passes:

| mode | with word model | without |
|---|---|---|
| global | 14.74 | 25.72 |
| both | 14.62 | 25.60 |
| context | 14.68 | 26.12 |

`context` alone loses generalization without the model (transfer improves 2-3
sentences per persona instead of 8-11). `both` wins 0.12 only through
repeats; its transfer pass is identical. It is effectively a doubled bonus
where the context matches: in the session replay goldens a random fuzz pick
(很玩才睡) then turns a later 很晚 into 很玩, and 寫城市 into 些城市. Too
small a gain for a behavior change; `global` stays. The synthetic corpus
has few multi-character picks, so this needs real typing to decide.

Follow-up (same day): place-name readings. `place_names.py build` took each
character's best-scored reading, which is wrong where the dictionary ranks a
colloquial reading first (和 ㄏㄢˋ, so 中和 was ㄓㄨㄥ-ㄏㄢˋ). It now emits one
row per combination of readings within 2 of each character's best score (at
most 4 per name): 33,802 names, 42,617 rows. The word model sees text only,
so it needs no retraining. cv-legacy 81.0 -> 81.1 % toned (可分為中和線
fixed, nothing broken), toneless unchanged; typing sets identical; external_v1
one sentence needs one more key (a list one row longer).

## Typo recovery lane (2026-12-02, issue #142)

Report: 怎麼辦 typed toneless came out 怎麼背安 and could not be picked back.
Reproduced as a stray ㄟ (`o`, next to `0`): `ypak1o0` reads ㄗㄣ ㄇㄜ ㄅㄟ ㄢ,
decodes 怎麼北岸 with zero repairs, and 怎麼辦 is in no candidate list. Then
looked for the general case. `tools/typo_reach.py` types the 400 most common
two- and three-character words through the Session with one error each and
lets the panel corrector (`keys<TAB>expected`) try to reach them. At
`761261a`:

| class | unreachable (of 400) |
|---|---|
| toned, toneless (controls) | 0, 1 |
| one wrong tone | 0 |
| stray neighbor key, toneless / toned | 357 / 260 |
| neighbor key replaced, toneless / toned | 376 / 272 |

Three separate causes, each its own fix:

1. A typo that still spells valid syllables (比方 for 地方, 北岸 for 辦):
   a clean reading exists, so the repair search never runs. Fix: a recovery
   lane (`Lexicon.recover`) re-decodes the winning split with repairs of
   valid readings on (32 options per syllable: with 16, ties broken by
   reading name cut ㄉㄧ after ㄅㄨ, ㄆㄧ, ㄇㄧ, so even Strong never offered
   地方), plus up to three variants with a likely stray syllable (a lone
   final key, or a one-character word in the winning reading) joined to its
   neighbor, decoded with the usual repairs. Up to three new readings go
   into the list in room of their own, never above the first candidate.
   The English pass and the touch beam decode without it (their scores are
   compared across hypotheses; with the lane, 他傳了一個link給我 lost its
   English candidate). `repair_requires_no_clean` turns it off too.
2. A first-syllable typo that spells nothing (ㄍㄛㄖㄣ for 個人):
   `livePendingCut` converted a long run only from a syllable that reads as
   typed, so the run stayed raw, the panel empty, and Return committed
   Zhuyin. Now one substitution, transposition or dropped key on two or more
   leading keys also converts the run (insertions do not, and a key typed
   three times running keeps 注音文 such as ㄋㄝㄝㄝ raw).
3. A last-syllable typo that spells nothing (最ㄑㄡ): the last three keys
   stay raw as a syllable in progress. Now trailing keys that cannot grow
   into any reading but read after one such edit convert with the run;
   ㄏㄏ after text stays raw. A Shift tap still re-reads the keys no clean
   reading covers (`Session.unread_tail`), or shift-after English (Switch⇧)
   regressed 2.8 points.

After (same sweep): stray 58 / 56, neighbor 127 / 77, controls and wrong
tones unchanged, no word newly unreachable. Many of the remaining neighbor
cases use grid neighbors the core does not model as repairs.

`typing_eval.py --set all` (11,200 cases) against the same-session run of
`761261a`: first choice unchanged or up everywhere (zh dev 72.7 -> 72.9 %,
holdout 70.0 -> 70.1 %), unreachable zh dev 11.2 -> 9.2 %, holdout 10.7 ->
9.2 %, toneless 14.8 -> 11.9 %, sloppy 46.2 -> 39.7 %; clean controls
unchanged. 160 cases need fewer picks, 1 more (藥吃了沒, one extra pick).
picks_100 rises (+0.2) because it counts only fixable sentences and the
newly fixable ones need a pick.

Cost: every keystroke pays one wider decode and the joins. Back to back on a
loaded machine, per-key p95: zh dev 8.9 -> 11.3 ms, clean-toneless 10.6 ->
14.4 ms, clean toned 1.5 -> 3.1 ms; on the 60 longest clean-toneless
sentences alone p50 2.2 -> 3.3 ms, p95 9.0 -> 12.5 ms. Tried and dropped:
re-segmenting the pending keys with fuzzy repair (two splits, about a third
of the lane's time, covered by the joins), a trailing window for the wide
decode (most of the cost is the decode itself, not the options), and 64
options (no gain over 32). Open: the lane's cost on long toneless runs.

Golden gates: decode.tsv unchanged. Parity: 295 keyboard cases gain 639
candidates, none lost or reordered, no first candidate changed, touch
unchanged. Replay transcripts (all four regenerated on Linux): lists grow
to 19; scripted Down presses now land on lane candidates in some steps.
Linux C1-C15 (fcitx5, IBus) pass. Issue #143 (a tone repair that cannot be
picked back) is not reproduced: one wrong tone in 400 words is always
reachable, and ㄋㄧˋㄏㄠˇ keeps 膩/逆 in both the list and the syllable
cursor; it needs the reporter's keys. Fixture:
`tests/fixtures/typo-reachability.md`.

## A learned slip landed on a user word (2026-12-02)

Report: typing 要改 (`ul4e93`, toneless `ule9`) kept turning into 爆改, which
no shipped resource contains. Replaying the key trace against copies of the
typist's state (kept outside the repository) needs two things together: a
user dictionary word 爆改 ㄅㄠˋ-ㄍㄞˇ without a weight (outranks every
built-in word) and a learned slip ㄧ-for-ㄅ (`u` -> `1`, cost 3.77 from
about 2.4 slips over 70 typed ㄅ). Either alone gives 要改. The preview read
要ㄍ, then 爆改 once 改 was typed. The guard that keeps repairs of a valid
reading off user words (不識之無, `isUserWord`) only covered the edit tiers;
learned slips and phonetic confusions ride along on valid readings and
bypassed it. Fix: `Option.on_valid` marks every repair of a syllable that
reads as typed, and the guard checks it. 爆改 still comes out when typed as
ㄅㄠ. `typing_eval` and the golden gates are unchanged (no user words
there); test: channel_test "a learned slip on a syllable typed right never
lands on a user word". `misstype-dev --channel` now turns slip learning on,
or the file was read and ignored.

Then the learner itself (same day, the typist's call: an accurate typist's
slips are passing, not habits). The slip learner trusted very little evidence.
In this state about 40 pairs sit below the generic cost 5 on 0.4-2.4
slips, including pairs that are not neighbors (ㄧ/ㄅ), because the rate is
per intended key and `prior_opportunities` is 50. An accurate typist's
one-off slips become standing repairs, and accepting the decoder's repair
with Return counts as more evidence (0.25 each).

Changed: a pair is learned only from about three recent net slips
(`min_slips` 2.5; evidence decays), only what the typist did counts (a
Backspace re-type or a picked repair; Return on the decoder's own repair no
longer adds 0.25), and evidence halves over 1,500 typed keys instead of
3,000. A saved file drops its under-evidenced costs on load and keeps the
counts. The reporter's file loses all of its about 40 pairs (none reached
2.5); 要改 stays without the user-word guard too, and 爆改 still comes out
for ㄅㄠ. No typing_eval persona learns slips, so the checks are the channel
tests (one-off slips, load pruning, Return evidence) and the replay of the
reporter's state. A real habit now needs about three re-types or picks
before the decoder repairs it more readily.

## A persona measured from a real key trace (2026-12-06)

Question: `typing_eval.py`'s personas are assumptions. What does a week of
the maintainer's real typing (opt-in key trace, keycodes only, kept under
`.cache/keylog/`, never committed) say, and does a persona built from it
reproduce those numbers?

Trace: 58k key presses over a week, 8,660 in Zhuyin compositions, 2,853
syllables, 1,082 compositions. `keylog_calibrate.py` now splits the tone
habit and stops counting one pattern as a slip:

- Tone habit: inside a composition 63 % of syllables end in a tone key, 16 %
  in Space (first tone), 21 % toneless; the last syllable before commit is
  toneless 36 %. Per multi-syllable composition 56 % are fully toned, 33 %
  mixed, 11 % fully toneless: tones are chosen per run, not per syllable.
  (An earlier self-report said "mostly toneless"; on the Mac it is mostly
  toned.)
- `tone-drop`: a tone deleted and replaced by the next syllable's initial
  (24 cases) is the typist going toneless on purpose. Earlier these counted
  as far-key substitutions; the noticed slip rate falls from 1.15 % to
  0.88 % of keys.
- Noticed slips: neighbour substitution 28 %, far substitution 29 %,
  omission 21 %, insertion 16 %, transposition 5 %, tone change 1 %. 94 % are
  fixed on the very next key. A candidate pick in 10 % of compositions, 6
  Escapes in the week.

Persona `measured`: partial tones drawn per run (all 0.56 / none 0.11 /
partial 0.33 with 0.3 omission), last syllable toneless 0.28 otherwise,
error 1.3 % per symbol key (tone and Space keys carry no slips in the
typist, so this matches 0.88 % of all keys), notice 0.9, the measured kind
mix with a new `substitute-far` kind (another Zhuyin key). Round trip
(corpus typed by the persona, read back by the calibrator): inner
63/16/21 %, last 52/12/36 %, runs 63/26/12 % (measured 56/33/11). Noticed
omissions are retyped in place by the typist, so the calibrator cannot see
them; the mix it reads back is only substitutions.

`typing_eval` (ReleaseFast, all sets, 2 seeds): every other persona
unchanged (0 pick changes; the persona draws only its own seeds).
`measured` on zh: exact 82.3 %, picks 2.56 per 100 characters, fix keys
0.74, unreachable 1.2 %; between `careful` (86.0 / 1.88 / 1.5) and
`average` (76.3 / 2.83 / 6.7), far better than `partial-tones` (66.9 / 3.60
/ 12.2), which overstated toneless syllables and slips. Decoder changes
should now report `measured` first. Limits: one typist, one week, Mac only;
unnoticed slips are invisible to the trace, so the error rate is a floor.

Follow-up (same day): which Fuzzy repair level suits which typist?
`typing_eval.py --repair-strength` (new; passes the setting to the typed
sessions), zh track, exact % / picks per 100 characters / unreachable %:

| persona | off | light (Gentle) | standard | strong |
|---|---|---|---|---|
| clean | 88.2 / 1.72 / 0.0 | 88.2 / 1.72 / 0.0 | 88.2 / 1.72 / 0.0 | 87.4 / 1.84 / 0.0 |
| clean-toneless | 71.5 / 4.55 / 1.0 | 71.5 / 4.55 / 1.0 | 71.5 / 4.55 / 1.0 | 70.2 / 4.74 / 1.2 |
| careful | 85.6 / 1.79 / 2.7 | 86.0 / 1.88 / 1.5 | 86.0 / 1.88 / 1.5 | 85.3 / 2.00 / 1.4 |
| measured | 81.7 / 2.50 / 2.5 | 82.3 / 2.56 / 1.2 | 82.3 / 2.56 / 1.2 | 81.6 / 2.65 / 1.5 |
| average | 72.0 / 2.47 / 15.0 | 75.9 / 2.83 / 7.2 | 76.3 / 2.83 / 6.7 | 77.7 / 2.77 / 5.7 |
| toneless | 60.3 / 4.55 / 16.9 | 62.4 / 4.79 / 12.0 | 62.4 / 4.81 / 11.9 | 62.6 / 5.00 / 10.1 |
| sloppy | 36.2 / 4.45 / 51.9 | 39.9 / 5.84 / 40.7 | 39.8 / 6.04 / 39.7 | 41.4 / 6.41 / 35.6 |

Gentle and Standard are nearly the same everywhere. Strong pays off only
from about 3 % slips per key (average, sloppy) and costs accurate typists
about a point of first choice plus twice the per-key p95 (measured 7.3 ->
12.9 ms). For the measured typist Standard (the default) is best; Off
leaves twice as many sentences unreachable. A habit-driven level would
therefore only need one decision: Strong or not, from the typist's own
noticed slip rate.

## Decoder and recovery lane speed (2026-12-08)

Question: the recovery lane (#144) added +27 % per-key p95 (dev 8.9 ->
11.3 ms, clean-toneless 10.6 -> 14.4 ms), and with the shipped word model a
loaded machine shows far worse: `typing_eval` (8 jobs) zh dev p95 33.9 ms,
clean-toneless 43.9 ms, keys over 1 s. Where does a key's time go, and how
much of it can go without changing any candidate?

Profile (macOS `sample`, ReleaseFast, model loaded, 2,904 zh traces of
`measured`, `clean-toneless` and `toneless`): the word model's `@log`/`@exp`
were about 1 % of samples. The cost was bookkeeping. About 38 % went to pin
lookups: settled pins make `locked` non-empty on nearly every key, so every
(entry, prefix) formatted "N@readings" twice and hashed it with the
canonical-equivalence hash, and a non-empty `locked` also lifts the per-node
entry cap, so every further entry of a node paid two linear `hasPin` scans
to learn it was not pinned. About 20 % went to `unicode.equal` in the beam
dedupes, which decoded both texts code point by code point up to the
first difference, and same-beam texts share most of their head. The recovery
lane was about half of all decode time (lane decode 37 s, join variants 17 s
of 94 s).

Changed (all in the core, `lexicon.zig`, `unicode.zig`, `word_model.zig`,
`sparse_lm.zig`; the C ABI and `misstype-dev` loaders):

1. Pins are resolved once per span (`PinLookup`): the exact and input
   maps, the `hasPin` suffix maps, and the positional "len@span" maps per
   prefix. Past the cap, a span with nothing pinned stops at the cap. A
   positional lookup is skipped only when no '@' key can match; that
   shortcut holds only when every key and the span are canonically stable.
2. Text equality: `unicode.equal` skips the shared byte prefix and starts at
   the scalar holding the first differing byte (same first differing pair).
   The decoder's dedupes (`Beam.add`, `Merger.insert`, `recover`) carry
   whether each text is canonically stable (`canonicalStable`: CJK, Zhuyin,
   ASCII), and then compare bytes, last 8 first.
3. Word model: entries carry their target ID (`Entry.lm`, resolved at load
   and for user dictionary words, pristine copies included, in either
   order); a decoded word carries it as the next word's history
   (`Candidate.lm_history`), replacing a UTF-16 slice, a hash and a
   141k-record search per prefix per span start. A 16K-slot memo of
   ln P(w | h) per decoder (`word_model.LogCache`, 256 KB) answers the pairs
   each key re-scores (every split, the lane, the previous key's text). It
   returns the computed value, so scores are bit-identical.
   Settled units by offset are an array instead of a hash map.
4. Loading: a model is validated once (`setWordModel` moves the parsed table
   onto its copy; the C ABI resource loader ran four validation passes, now
   one), and a model read from a file is adopted, not copied
   (`adoptWordModel`). Validation sums direct masses from a table of the 16K
   possible `exp(-q * step)` values. Word lookups start at an interpolated
   guess (hashes are near uniform).

Kept out, with the reason:

- Log-domain tables instead of `@log`/`@exp` on scoring: log(a * b) is not
  bit-equal to log a + log b and could flip near ties. The memo removes most
  of their cost and stays exact.
- Deferring the lane while the list is hidden (`auto_show_candidates` off,
  the macOS and fcitx5 default): without the lane the workload below takes
  8.8 s instead of 15.2 s (p95 0.95 vs 1.37 ms). But the hidden list
  is still in `View.candidates`, which the replay goldens record (the
  conformance and fuzz scripts run `autoshow=0`), the IBus/fcitx5 view
  signatures compare, and `typing_eval`'s typist reads before pressing
  Down. Making it lazy is a contract decision (a view without candidates
  while hidden), not a speedup.
- mmap of `word_model.bin`: validation touches every page, so RSS equals an
  adopted buffer, and a file truncated in place during an update would kill
  the IME with SIGBUS.
- Memoizing decodes by split within a key: 0 duplicate splits in 40,000
  compositions.
- A larger memo: 64K slots buy about 3 % for 4x the memory.

Same input, same output. `misstype-dev --session-batch` over the 2,904
traces, every field but timing (every key's view included): 0 differences,
with and without the model. `typing_eval` vs `tools/baseline/typing_eval.json`:
FEWER 0 / MORE 0, every quality column equal; with the model vs a same-day
baseline run of `584367e`, the same. `typo_reach.py`: 0/1/0/58/56/127/77
unreachable as before (with the model 0/0/0/72/55/118/77; every case
identical). `first_choice_eval.py` with the model: all 4,924 decodes
identical. Golden gates: decode.tsv 1,344, parity 43,791 records, all four
replay transcripts match. Linux (Docker): fcitx5 19 scenarios and IBus
C1-C15 pass.

Speed, single process, best of two, 2,420 zh sentences (seed 0 of
`measured`, `clean`, `clean-toneless`, `toneless`, `sloppy`; 42,620 keys),
back to back on this Mac (load average 17-19), per-key ms:

| config | build | p50 | p95 | p99 | max | total |
|---|---|---:|---:|---:|---:|---:|
| model | `584367e` | 0.58 | 8.41 | 16.60 | 128.6 | 80.4 s |
| model | this | 0.16 | 1.38 | 2.41 | 5.8 | 15.2 s |
| no model | `584367e` | 0.30 | 5.84 | 11.89 | 79.3 | 53.4 s |
| no model | this | 0.12 | 1.24 | 2.07 | 5.7 | 12.7 s |

Per persona with the model, p95 before -> after: measured 5.15 -> 0.88,
clean 3.58 -> 0.41, clean-toneless 12.17 -> 1.59, toneless 9.73 -> 1.64,
sloppy 10.73 -> 1.89. `typing_eval` (8 jobs on 4 performance cores, so its
latency columns include contention), zh dev p95: no model 11.26 -> 4.55,
model 33.86 -> 4.86; clean-toneless 14.90 -> 6.07 / 43.86 -> 7.63; measured
7.13 -> 3.07 / 19.70 -> 3.43. Its 1-2 s `ms_max` remains a load spike (load
average 26 during that run); single-process max is under 6 ms. Lane cost is
now below where it started: dev p95 4.6 ms against 8.9 before the lane.

Load: `misstype-dev` start to exit with the model 73.5 -> 64.0 ms (median of
25; without 31 ms either way), peak RSS 122.4 -> 103.7 MB. Through the C ABI
with the shipping bundle (`misstype_engine_new`, median of 15): 156 ->
119 ms, peak RSS 168.8 -> 150.1 MB. Without a model the entry IDs cost
+2.2 MB RSS (59.7 -> 62.0 MB; `Entry` 24 -> 32 bytes), also in the wasm build;
the pre-resolved IDs are worth 8-11 % of key time with the model. Offline,
no LLM.

Limits: one Mac under other load; the deferred lane above is open. The
replay gate `core-zig/bench/replay.sh` cannot load the dylib on macOS
(the `script/ci/time.sh` hop runs through SIP-protected bash, which drops
`DYLD_LIBRARY_PATH`; the same at `584367e`), so the four transcripts were
compared with the same steps run without that hop.

## Settling a mid-typing re-split (2026-12-08)

Question: the last open external_v1 case, 天氣即時預報粉絲團 (sloppy, seed 0,
keys `wu-furugm1lzpnwj0`, toneless, ㄦ for ㄢ in the first syllable), stays
unreachable with the model: at the 9th key the top is 土耳其技術, and the
final text 土耳其及時雨包粉絲團 although a fresh decode of all 17 keys puts
天氣即使預報粉絲團 first. Why does settling hold it?

Two splits read the garbled ㄊㄧㄦ: 天氣 as one mistyped ㄊㄧㄢ, 土耳其 as
ㄊㄧ (for ㄊㄨ) + ㄦ, three characters. Hypothesis 1, "a repaired word
should not settle": settling only words that are a clean reading of their
own syllables (the test chunked auto-commit already uses) left 土耳其
unsettled and the case still trapped. Falsified as stated; printing the
settled pins per key showed why: 及 (a clean ㄐㄧ) settled as `0#@3`, and
settled characters are pinned by UTF-16 offset in the run. Offset 3 is 及
only behind the three-character 土耳其; behind 天氣 it is 使. One pin worth
`pin_bonus` (1000), and the session's floor (top − 500) dropped every
candidate of the other split. Hypothesis 2: settle only the clean head of
each run (every word up to the first repaired or raw word), so a settled
character always has settled characters before it and its offset cannot
drift under a re-split. That frees the case: 天氣即使預報粉絲團 shown, one
pick (即時) reaches the target; seed 1 as before.
`Lexicon.settle_requires_clean` (default on; `MISSTYPE_SETTLE_REPAIRED`
restores the old rule).

typing_eval against the Point 1 baseline (same day, ReleaseFast, all sets,
2 seeds), with the model: 19 cases need fewer picks, 0 more; unreachable
dev 8.1 -> 8.0 %, holdout 7.3 -> 7.1 %, sloppy 37.5 -> 36.6 %; exact equal or
up everywhere; churn (shown-text rewrites) +3 of 3,819 on dev. Without
the model: 14 fewer, 2 more. One of the two became unreachable
(請把簡報寄給我, toneless): the shown sentence rows no longer listed the
target, so the typist walked the word cursor and picked 簡報 with a
selection key, and the text before it turned raw (ㄑㄨㄥㄅㄚㄐㄧㄢ包機過).
The same keys and gesture fail at `584367e` too: a pick in the cursor walk
re-decoded with the caret the walk parks on the cursor, and a
mid-composition caret ends a syllable, so ㄑㄨㄥㄅㄚㄐㄧㄢ became one raw
syllable (Return's confirm path already cleared the caret first). Fix:
`pinAdvance` clears the caret before its refresh; the refresh parks it
again. Unit tests: `only the clean head of a run settles`, `a selection key
in the word cursor decodes without the walk's caret` (fails without the
fix).

With both, against Point 1: model 20 fewer / 0 more picks (cat:long exact
71.3 -> 71.9 %, unreachable 15.9 -> 15.1 %, which includes the committed
context below); no model 15 fewer / 1 more (你要不要先休息一下再繼續,
sloppy: a repaired 休息 is no longer held and re-reads as 熟悉 at the last
key, one pick). Session replay goldens: conformance and probe scripts
unchanged; every diff is inside seeded fuzz cases (random keys), from the
settling rule alone (with the old rule all four transcripts match, the
pick fix and committed context change none): 41 of about 1,780 changed
lines are commits, the rest candidate lists and preedits where a repaired
head is no longer held. Regenerated. Linux: see the verification below.

## Committed context for the word model (2026-12-08)

Question: every composition was scored from sentence start (`<s>`), unless
a Latin word preceded it inside the same composition. A clause typed after
Return, or the rest of a long sentence after chunked auto-commit, lost the
word before it (再/在, 的/得, 以/已). Does the last committed word as the
first word's history help, and does it hurt a new sentence?

Change: `Session.before` (in memory only): the last word of what the
session committed in place (`<latin>` after English or digits), handed to
the decoder as `DecodeOptions.before` for the first run of the next
composition (later runs keep `<latin>`/sentence start by what precedes
them). It returns to sentence start on any key the app receives (a caret
move, Backspace into the document, English typing, shortcuts), Escape on a
composition, a commit ending in punctuation, raw Zhuyin or a symbol, Space
after Chinese, and `commit()`, which every adapter calls on focus out,
deactivation and client reset (macOS `commitComposition`, IBus
`drop_composition`, fcitx5 `flush`, wasm `reset` recreates the session).
The browser layer (`misstype-wasm/enable.js`) called `commit()` only with a
preedit; it now always does when leaving a field or on a pointer down.
No C ABI change. Word unknown to the model: sentence start.

Measure (`tools/context_eval.py`, new): every corpus and cv-legacy
sentence typed cleanly through the Session, toned and toneless, with the
model, context on vs `MISSTYPE_NO_COMMITTED_CONTEXT`. `split`: the sentence
as two commits split at the dictionary word boundary nearest its middle,
scored on the second part. `follow`: the previous (unrelated) row, Return,
then this sentence: the leak the context risks.

| kind | set | mode | off % | P(w|prev) % | boundary mix % |
|---|---|---|---:|---:|---:|
| split | corpus | toned | 96.6 | 96.8 (+1/-0) | 96.8 (+1/-0) |
| split | corpus | toneless | 85.2 | 88.6 (+15/-0) | 88.6 (+15/-0) |
| split | cv-legacy | toned | 89.0 | 90.3 (+34/-8) | 90.3 (+32/-6) |
| split | cv-legacy | toneless | 75.6 | 77.7 (+61/-20) | 77.7 (+56/-15) |
| follow | corpus | toned | 94.2 | 94.8 (+3/-0) | 94.6 (+2/-0) |
| follow | corpus | toneless | 83.3 | 83.8 (+4/-2) | 84.0 (+3/-0) |
| follow | cv-legacy | toned | 81.2 | 80.9 (+11/-18) | 81.3 (+9/-7) |
| follow | cv-legacy | toneless | 63.1 | 62.3 (+15/-31) | 63.0 (+10/-11) |

Plain P(w | committed word) helps clauses (請調整以下 -> 請調整一下, 明天在寫 ->
明天再寫, 我住在騎樓 -> 我住在七樓) but leaks into unrelated sentences
(店員 -> 電源 after 當了父母): hypothesis falsified as stated. The model
knows how likely a sentence ended after the word, so the first word is
scored P(w | word) + P(</s> | word) P(w | <s>) (normalized: the non-end
mass of P(· | word) plus the end mass spread over sentence starts). That
keeps the split gain (net +26 / +41 on cv-legacy either way) and removes
the follow loss (cv-legacy +2 / -1 net instead of -7 / -16). Adopted
(`Lexicon.committed_boundary`; `MISSTYPE_COMMITTED_PLAIN` for the plain
form). typing_eval types each sentence as one composition, so it sees the
context only through chunked auto-commit (sentences over 24 syllables):
cat:long with the model above. Without a model: byte-identical (golden
decode and parity match; replay transcripts unchanged by it). Unit tests:
`the word committed before a composition is its context`, `committed
context ends with focus loss, Escape, a passed key or punctuation`, `a
chunked auto-commit leaves its last word as the rest's context` (a 452-byte
MWLM fixture built by `word_lm.export`). Limits: a click inside the same
field with nothing composed reaches the core only if the client reports it
(GTK clients send an IM reset; IMK has no marked text to commit and may
send nothing), so on macOS the context can outlive such a click and score
the next word after the text before the old caret. A time limit was not
added: replay and evaluation run on synthetic clocks. Not measured on real
typing.

## Everyday Taiwanese readings on existing words (2026-12-08)

Question: which everyday Taiwanese readings does the McBopomofo data lack
for words it already has, and do they pay without costing anyone? Only
readings of existing words (no new surface text), so the word model, which
indexes text, needs no retraining: `Entry.lm` is resolved from the text.

Audit of `.cache/mcbopomofo/lexicon.tsv`: tone sandhi of 一 is already
there both ways for most words (一起 ㄧ/ㄧˋ, 一下 ㄧ/ㄧˊ; 28 idioms lack the
base ㄧ: not built), and neutral-tone words already carry their Taiwanese
full tones (朋友 ㄧㄡˇ, 東西 ㄒㄧ, 知道 ㄉㄠˋ). Tone-only differences are
reached by tone tolerance at a cost (不是 typed ㄅㄨˋ-ㄕˋ stays first at
-2.2). Real gaps are segmental: the single characters 這/那/哪 carry
ㄓㄟˋ/ㄋㄟˋ/ㄋㄟˇ but none of their words do (ㄋㄟˋ-ㄍㄜ˙ read 內個), 垃圾 has
only ㄌㄜˋ-ㄙㄜˋ, and 曝光 ㄅㄠˋ, 說服 ㄕㄨㄛ, 暫時/暫停 ㄗㄢˋ are missing; 不
words often have only the sandhi ㄅㄨˊ, not the citation ㄅㄨˋ many keys.

`script/prepare_lexicon.py --colloquial` (default all three; `""` gives
the old lexicon byte for byte): `fusion` (這/那/哪 + a measure word or
些/樣/邊/裡/兒/種…; a blanket rule would also hit 那斯達克, 那霸, 那我說),
`words` (reviewed rows, `Resources/colloquial_readings.tsv`), `bu`. A row
is scored ln 2 below the word's best reading. Measured with
`tools/colloquial_sentences.py` (new): the corpus and cv-legacy sentences
holding such a word, the word typed the colloquial way, through
`first_choice_eval.py --sentences` with the model (fusion 138, bu 57,
words 3 sentences; every other evaluation types dictionary readings and
can only show costs).

First try, rows capped below the reading's owner (攜帶 ㄒㄧㄝˊ-ㄉㄞˋ under
鞋帶): fusion toned 72.5 -> 92.0 % (+29 / -2), toneless 58.7 -> 81.9 %
(+33 / -1); bu toned 71.9 -> 82.5 % (+6 / 0); words toneless 1 -> 3 of 3.
On dictionary readings (cv-legacy + corpus, 4,924 decodes) two homophones
lost a sentence by context: 這次的內閣 -> 這次的那個 (toneless ㄋㄟㄍㄜ is
內閣's) and 桃源谷步道 -> 桃源谷不到. Capping below toneless owners too, or a
step of ln 4 or ln 10, changed neither (the word model decides them), so
rows were kept off any reading another word has, toned or toneless. That
drops 那個/那裡/哪裡 ㄋㄟ (內閣, 內裡), 不是/不要/不到 ㄅㄨˋ among 178 kept bu
rows, and 攜帶 (鞋帶), 尋找 (新招, 心照), 熟悉 (梳洗, 熟習): 342 rows
(fusion 158, words 6, bu 178).

| set (with the model) | before | after |
|---|---:|---:|
| colloquial fusion, toned / toneless | 72.5 / 58.7 % | 87.0 / 79.0 % (+22/-2, +28/-0) |
| colloquial bu, toned | 71.9 % | 75.4 % (+2/-0) |
| colloquial words, toneless (3) | 1 | 1 |
| cv-legacy + corpus, toned / toneless | 83.6 / 67.9 % | 83.6 / 67.9 %, 0 cases changed |
| typing_eval (12,600 cases), model / none | | 0 fewer, 0 more picks |

The two fusion losses are not homophones: in 試問這些成員 and 這個功用 the
fused word is now right and a neighbour (試問 -> 是問, 功用 -> 公用) moves
in context. Probes for the kept words, toned and toneless with the model:
把垃圾丟掉, 曝光, 說服 typed colloquially now come out right (before 拉基,
暴光, 說福). The capped variant buys 12 more fusion and 4 more bu sentences
for those two homophone losses; it stays a measured option, not shipped.
CI and release key their lexicon cache on the new data file too. Limits:
gains are measured on readings rewritten by rule from dictionary readings,
not on human typing; which typists say ㄓㄟˋ, and where, is not measured.

Verification for the three entries above (same day, this Mac, load
average about 5): latency on Point 1's workload (single process, seed 0 of
measured/clean/clean-toneless/toneless/sloppy over zh dev+holdout, 2,420
sentences, 42,620 keys), Point 1 build on the old lexicon against this one
on the new, four alternating runs, per-key p95 median (best): with the
model 1.37 (1.35) -> 1.41 (1.38) ms, total 14.6-15.6 -> 15.1-16.8 s;
without 1.23 (1.21) -> 1.23 (1.21) ms. The new lexicon alone moves
nothing measurable; the settle check reads only words that can settle
(same output, every view, on 3,768 traces). typo_reach: every class
unchanged with and without the model. first_choice_eval (dictionary
readings): all 4,924 decodes identical. Golden gates: decode.tsv
unchanged; parity regenerated (16 records, one jittered touch phrase,
ranks 8-15, where 暫停 ㄗㄢˋ-ㄊㄧㄥˊ now enters); replay regenerated (the
settling diffs above, plus from the lexicon 2 probe cases with a list or
mid-word preedit change and fuzz cases), Debug and ReleaseFast both match.
`tools/baseline/typing_eval.json` updated (15 fewer / 1 more picks, above).
Linux (Docker, `script/linux/test_all.sh`): fcitx5 23 and IBus 20 scenario
passes including C1-C15, no failure. `script/check.sh --deep` passes but
for the replay step's dylib hop on macOS (noted above). Offline, no LLM.

## Everyday vocabulary and Kneser-Ney backoff for the word model (2026-12-08)

Question: two open items share one rebuild. The supplement had 15 words,
and casual Taiwanese vocabulary was the first open item in `status.md`.
The word model backs off to add-one unigram frequency, so a pruned pair
falls back to how often a word occurs, not how freely it combines. Can
new words plus a better lower order (no format, no runtime change) lift
unseen first choice and typing effort at the same per-key cost?

Vocabulary. 539 everyday words across domains (drinks and shops, transit,
work and leave, health, school, online shopping, social media, games,
gadgets, home) were checked against `.cache/mcbopomofo/lexicon.tsv`, the
supplement and the place names: 168 missing. Counted in the shards (native
and converted documents apart), then dropped: compositional phrases (辛苦了,
真的假的, 很扯, 熱拿鐵), most brand and agency names (蝦皮, 健保署), and words
counted mostly in converted text (小七, 卡頓). Recent Taiwan words with
few or no counts (網紅, 已讀不回, 魯蛇) were kept, at the floor below. 109
words (110 rows) remain, with readings from the dictionary's own words, hand-reviewed for
polyphones (載具 ㄗㄞˋ, 連假 ㄐㄧㄚˋ, 重訓 ㄓㄨㄥˋ, 調班 ㄉㄧㄠˋ, 噓文 ㄒㄩ),
and each was checked for a toned or toneless reading another word owns.
Scores are a frequency fit, score = 0.605 ln(freq) - 5.731 (88,991 dictionary
words of 2-4 characters against their counts in the shards, residual sd
0.98), floored at -14.5. The floor against the plain fit (down to -17.8):
same cv-legacy and typing, everyday probe 77.9 / 47.4 -> 81.1 / 51.6 %. One
toned collision was kept: 多益 / 多億 (ㄉㄨㄛ-ㄧˋ); in native text 多益
occurs 3,447 times against 533 and follows 2.9x as many words, so the
control sentence 這次多億的投資 now reads 多益 first, 多億 one pick away.

Corpus. `tools/word_lm.py --split-converted` counts documents with a
conversion marker into a second full model in the same pass (native 267.4M
tokens, converted 172.9M from 83,498 documents; 11 min, 5.3 GB peak), and
`tools/prune_word_lm.py --source A --source B --weights` sums them weighted.
Segmentation now includes `place_names.tsv` and the new supplement, so every
new word has counts (none is UNK). The exclusion list adds every 4+
character Han run inside an evaluation sentence (2,788 lines, 22,573 runs
dropped).

Probes (`first_choice_eval.py --sentences`, written for this, not in the
repository): 95 everyday sentences that use the new words, and 18 controls
that use the existing words they could hijack (廉價, 後衛, 化為, 季節, 多億 ...).

Sweep, one variable at a time, 5M gain-ranked pairs, weight 0.5, against the
Point 2 model. cv-legacy is exact sentences toned / toneless; typing is
`typing_eval` all sets, 2 seeds, case-level vs Point 2 (cases with fewer -
more picks: exact sentences, summed picks, newly unreachable / newly
reachable):

| variant | cv-legacy | probe new | typing exact, picks | unreach. lost/won |
|---|---:|---:|---:|---:|
| Point 2 model | 81.1 / 64.2 | 53.7 / 27.4 | | |
| E1 vocabulary only (abs 0.75 + add-one) | 81.2 / 64.7 | 67.4 / 45.3 | +15, -15 | 0 / 1 |
| E2 + KN continuation lower order | 81.9 / 65.2 | 77.9 / 50.5 | +49, -57 | 4 / 6 |
| E3 modified KN D1/D2/D3 (0.63/1.15/1.51) + KN | 81.8 / 65.4 | 78.9 / 50.5 | +5, -13 | 3 / 5 |
| E4 modified KN + add-one | 81.3 / 64.6 | 68.4 / 46.3 | +4, -7 | 0 / 1 |
| E5 modified KN + 50/50 KN/add-one | 81.7 / 65.1 | 77.9 / 50.5 | +22, -30 | 2 / 4 |
| E6 abs + 50/50 mix | 81.5 / 65.0 | 76.8 / 50.5 | +35, -44 | 2 / 5 |
| E7 abs + KN, converted x 0.3 | 82.2 / 65.7 | 81.1 / 52.6 | +38, -51 | 4 / 6 |
| E8 abs + mix, converted x 0.3 | 82.3 / 65.8 | 80.0 / 51.6 | -2, -4 | 4 / 4 |
| E9 abs + KN, converted x 0.6 | 82.2 / 65.5 | 80.0 / 51.6 | +53, -65 | 5 / 7 |
| E9 at 6M pairs (26.8 MB) vs E9 | 82.2 / 65.5 | 81.1 / 51.6 | -25, +22 | 1 / 1 |
| E9, no (h, `<unk>`) pair | 82.5 / 65.6 | 81.1 / 51.6 | +41, -49 | 3 / 9 |
| **shipped**: that + `</s>`/`<unk>`/`<latin>` keep their add-one share | **82.3 / 65.4** | **80.0 / 51.6** | **+55, -63** | **3 / 9** |

Findings:

- The lower order is the lever, the discounts are not. Kneser-Ney
  continuation (a word's share of distinct histories, not of tokens) gains
  about a point on cv-legacy in either mode. Modified-KN discounts add
  nothing over one 0.75: gain pruning to 5M pairs already drops most count-1
  and count-2 pairs, where D1/D2 differ. Falsified for this budget.
- Converted documents: dropping them (2026-11-21) helped unseen text and hurt
  casual typing. Weight 0.6 keeps most of both; 0.3 buys cv-legacy and costs
  typing. More pairs no longer pay (6M lost on typing), so a trigram side
  table has no clear case at this budget: not built.
- The KN variants made 4-5 sloppy cases unreachable. Traced: 這個很重要
  (sloppy, keys `5kekcp5j/8l`) ends 這個很重㛺㕭, two Extension-A
  characters outside the segmentation vocabulary that score as `<unk>`.
  KN lowers bound single characters (熬 lives in 熬夜) as designed, and the
  retained (h, `<unk>`) pairs, the mass of every unknown word at once, then
  win garbled spans. Hypothesis 1, the pseudo-count δ = 1 gives unseen words
  too much: δ = 0.1 and 0.01 change no typing case. Falsified. Hypothesis 2,
  keep no pair to `<unk>`: lost 5 -> 3, won 7 -> 9. Adopted (the exporter-side
  stand-in for P(`<unk>`) / |OOV types|, which would be a core change).
- Committed context (2026-12-08 entry above), `follow` on cv-legacy toned:
  the feature's own net went from +2 to -6 cases. Hypothesis: KN starves
  `</s>`, whose lower-order share fell to 2 % of add-one, and the boundary
  mix reads P(`</s>` | word). Giving `</s>`, `<unk>` and `<latin>` back
  their add-one share left the leak as it was (-6). Falsified. In absolute
  terms nothing regressed: the context-on rates are all above Point 2's
  (table below); the model without context improved more than with it. The
  symbol share was kept because it improved typing (+41 -> +55 exact, -49
  -> -63 picks) at -0.2 points of cv-legacy.

Shipped model: MSLM v3, 5,000,000 pairs, 22.8 MB as before, sha256
`a138df4b…`. Build in `third_party/HPLT/sources.json`. Before (Point 2:
the committed context and colloquial readings) -> after, all on the same
lexicon, ReleaseFast, this Mac:

| measure (with the model) | Point 2 | Point 3 |
|---|---:|---:|
| cv-legacy exact, toned / toneless | 81.1 / 64.2 % | 82.3 / 65.4 % |
| corpus dev + holdout, toned / toneless | 94.4 / 84.0 % | 94.4 / 84.4 % |
| everyday probe (95), toned / toneless | 53.7 / 27.4 % | 80.0 / 51.6 % |
| probe controls (18), toned / toneless | 88.9 / 66.7 % | 88.9 / 61.1 % (多億) |
| colloquial fusion (138), toned / toneless | 87.0 / 79.0 % | 87.7 / 80.4 % |
| colloquial bu (57), toned / toneless | 75.4 / 66.7 % | 75.4 / 75.4 % |
| context `split` cv-legacy on, toned / toneless | 90.3 / 77.7 % | 90.8 / 78.4 % |
| context `follow` cv-legacy on, toned / toneless | 81.3 / 63.0 % | 82.2 / 64.2 % |
| typo_reach unreachable, stray / stray-toned / neighbor / neighbor-toned | 72 / 55 / 118 / 77 | 70 / 55 / 118 / 78 |

`typing_eval` with the model (exact % / picks per 100 characters /
unreachable %); every quality column is from one run, latency is separate:

| group | Point 2 | Point 3 |
|---|---:|---:|
| measured | 89.7 / 1.37 / 1.2 | 89.7 / 1.35 / 1.2 |
| clean | 94.4 / 0.83 / 0.0 | 94.6 / 0.80 / 0.0 |
| clean-toneless | 83.7 / 2.49 / 0.2 | 84.5 / 2.32 / 0.2 |
| average | 83.0 / 1.82 / 6.5 | 83.2 / 1.80 / 6.4 |
| toneless | 72.6 / 2.94 / 10.2 | 73.1 / 2.86 / 10.0 |
| sloppy | 47.0 / 4.20 / 36.5 | 47.1 / 4.17 / 36.3 |
| zh dev | 82.1 / 1.68 / 7.9 | 81.9 / 1.70 / 7.8 |
| zh holdout | 79.8 / 2.15 / 7.1 | 80.7 / 2.01 / 7.1 |
| mixed-dev | 61.1 / 0.88 / 33.3 | 60.4 / 0.98 / 33.3 |
| mixed-holdout | 54.8 / 1.62 / 35.5 | 56.9 / 1.27 / 35.5 |

Case level: 55 more exact, 63 fewer picks, 3 newly unreachable (sloppy:
你的座位在哪裡 and 我們一起努力 seed 0, 我今天早上忘記帶錢包所以沒吃早餐 seed 1;
a garbled syllable whose typo alternative the lane no longer lists) and 9
newly reachable (使用者回報閃退 toneless now reachable through 閃退). Not
zero, so the item stays open. Without the model (the supplement loads
everywhere, the web demo too): 25 cases need fewer picks, 0 more, 0 newly
unreachable, exact +11 (不要爆雷 first, no longer 暴雷); cv-legacy 73.4 /
52.4 -> 73.5 / 52.5 %; typo_reach unchanged. `tools/baseline/typing_eval.json`
updated.

Speed, single process, Point 1's workload (seed 0 of measured, clean,
clean-toneless, toneless, sloppy over zh dev + holdout; 2,420 sentences,
42,620 keys), alternating runs, load average 10-35: per-key p95 1.38 / 1.40
ms (Point 2) and 1.40 / 1.37 ms (Point 3), p99 2.5 ms, max 5.8 ms (one 12 ms
spike under load); without the model 1.22 ms either way. Same format, same
size, same lookups: none expected, none seen.

Golden gates: decode.tsv unchanged. Parity regenerated: 4 of 43,791
records' cases, all inserted-key touch phrases (今天/今年 garbled), where 集運
enters at ranks 2-5; no top-1 moves. Replay regenerated (Debug, ReleaseFast
matches): conformance C1-C15 unchanged; the `english words` probe lists
太指考 at ranks 18-19, and in seeded random-key fuzz cases a fixed selection
index lands on the neighbour, changing 2 committed strings of garbage.
With the Point 2 supplement, 400/487 matches the old transcript exactly, so
the rows alone cause the diff. Linux (Docker): fcitx5 19 scenarios, IBus 20
including C1-C15, all pass. Offline, no LLM.

Limits: the probes are written by the maintainer's assistant, not typed by
people. The vocabulary is one pass of judgment, not a frequency list of
Taiwanese chat (HPLT has little; 網紅 occurs 13 times in 440M tokens, 已讀不回
never). The unigram floor rests on that. The three sloppy cases stay open.

## A typed tone key against a more frequent word one tone away (2026-12-08)

Report: 字元 typed with its tones (ㄗˋㄩㄢˊ, `y4m06`) came out 資源 (ㄗ
ㄩㄢˊ). Replay: `misstype-dev --decode y4m06` ranked 資源 -13.308 (one tone
repair) over the exact 字元 -13.363. 資源 is 4.05 more likely in the
lexicon, and a tone mismatch cost 4.0 whichever key ended the syllable.

Hypothesis: a tone key (ˊˇˋ˙) is deliberate, so a word on another tone
should need a larger frequency lead; the `measured` persona, calibrated from
the maintainer's keys, gets 0.2 % of tones wrong. Falsifier: raising the
cost loses more pick cases than it wins.

`typing_eval.py --baseline` (12,600 cases, ReleaseFast):

| tone mismatch cost | fewer / more pick cases | clean exact | measured exact / picks_100 |
|---|---|---|---|
| 4.0 (before) | - | 88.4 % | 82.4 % / 2.50 |
| 5.0 for every tone | 25 / 51 | 88.6 % | 82.5 % / 2.51 |
| 5.0 after a tone key, 4.0 after Space | 25 / 17 | 88.6 % | 82.5 % / 2.50 |
| 6.0 after a tone key, 4.0 after Space | 29 / 18 | 88.6 % | 82.6 % / 2.48 |

With the cost raised for every tone, most losses were Space before English:
toneless 我們用 Slack typed `m/ ⇧Slack` reads Space as first tone, and
用 (ㄩㄥˋ) then lost to 庸. Space also separates syllables from English and
punctuation, so it is weaker evidence than a tone key and keeps 4.0. With
that split, the 17 losses are all injected wrong-tone typos (average,
partial-tones, careful: 在 typed ㄗㄞˇ now shows 載); the wins are clean
input (記得帶傘 no longer 帶三, 這個bug我明天修, 我不太懂你的意思 with partial
tones) and three previously unreachable cases. Chose 5.0, the smaller step;
6.0 adds 4 wins and 1 loss and makes 晚安 with a wrong tone unreachable.

`tools/typo_reach.py`: one wrong tone in 400 words stays 0 unreachable;
stray-toned 56 -> 57, neighbor-toned 77 -> 76. `y4m06` now gives 字元
(資源 -14.308 drops to third).

Golden gates regenerated on Linux: decode.tsv 32 of 84 cases change list
order (tone-repaired readings move down), no top-1 changes. Parity: candidate
order in toned cases. Replay (all four transcripts; PRs replay 100 cases, main 400): lists one row longer
where a repaired reading left the cut, and scripted Down presses landing on
the reordered rows; later cases differ only through what those picks taught
the shared engine (movie toned picked 殿影, so movie toneless then shows 殿).
Offline, no LLM; per-key cost unchanged (one constant).

## Bracket keys type 「 」 (2026-12-08)

User request: 「」 should come before 『』. `[` `]` typed 『 』 and the
symbol menu puts the typed mark first, so 『 headed the list. They now type
「 」, as in the macOS Zhuyin IME, and the menu after `[` starts with 「;
『 』 stay on Shift+`'` (paired like `'`) and second in the menu. Session
replay transcripts regenerated on Linux: only the transcripts of seeded fuzz
cases that press `[` or `]` change. Linux C1-C15 pass.

## English list on first use, word model mapped from the file (2026-12-11)

Question: how much of the engine's resident memory is data the user never
touches, or data that could stay file-backed? Measured with macOS
`/usr/bin/time -l` ("peak memory footprint", the figure Activity Monitor
shows as Memory), ReleaseFast `misstype-dev --session-batch` on one key line,
shipped resources:

| Loaded | Peak footprint |
|---|---|
| lexicon.tsv only | 58.9 MB |
| + every resource except the word model | 98.0 MB |
| + word model at weight 0.5 (the app) | 139.7 MB |
| the same without english.tsv | 106.5 MB |

The English list (46,717 words) builds a deletion index of about 33 MB at
engine start, though macOS leaves mixed English off by default. The word
model is a 22 MB file copied onto the heap; its table already reads the
bytes in place, so a read-only private mapping keeps those pages
file-backed and out of the footprint.

Change: `Engine.english_path` replaces loading at start; `englishLexicon()`
builds the list the first time mixed English needs it, one attempt per
engine, and the C ABI builds it as soon as settings turn mixed English on,
so the first key afterwards does not pay for it. `storage.mapBytes` maps
word_model.bin (macOS, iOS, Linux, BSDs; elsewhere it is read onto the heap
as before) and `Lexicon.adoptMappedWordModel` unmaps it with the lexicon.
Hosts that hand over bytes (`misstype_engine_load_english`, the wasm build)
are unchanged.

Result, same binary flags, outputs compared with `ms` removed:

| Path | Before | After |
|---|---|---|
| misstype-dev, load, mixed English off | 139.7 MB | 84.8 MB |
| misstype-dev, 1,341 sentences, mixed English off | 155-174 MB | 107-109 MB |
| misstype-dev, 1,341 sentences, mixed English on | 174 MB | 150-153 MB |
| C ABI (`replay`, conformance script, shipped resources incl. model; mixed English on) | 153.8 MB | 132.6 MB |

Session output over 1,341 full-sentence key lines is identical with mixed
English off and on; the C ABI conformance transcript is identical; session
replay (400 cases, seed 1) matches its golden file. CPU time over the 1,341
lines was within run-to-run noise (load from parallel builds; 17-23 s user
before, 17-22 s after). A file replaced in place while mapped would fault;
the app bundle is replaced by rename, which keeps the old inode.

Not done here: the lexicon itself (59 MB from a 5.2 MB TSV) and the
place-name rows the model brings in are the larger share now.

## Compact Chinese lexicon storage (2026-12-11)

Question: `lexicon.tsv` is 5.2 MB on disk (131,061 entries), yet ReleaseFast
`misstype-dev --session-batch` peaks at 59.9 MiB (62.8 MB) on `lexicon.tsv`
alone, 97.5 MiB with the rest of the shipping resources minus `word_model.bin`,
and 140.9 MiB with `word_model.bin` at weight 0.5. Where does the ~60 MB go,
and how much can be cut without changing any decode output?

Measured baseline breakdown at `7b00a8e` (`misstype-index-memory`, inspecting
live container capacities and `ArenaAllocator` slab usage):

| component | `lexicon.tsv` only (131,061 entries, 123,181 nodes) | `+ local_phrases + place_names + toneless` (173,802 entries, 175,561 nodes) |
|---|---:|---:|
| Abandoned realloc/rehash buffers & padding in `self.arena` | 30.45 MB (50.6 %) | 40.15 MB (49.1 %) |
| Live `node.entries` (`ArrayList(Entry)`, 32 B/slot) | 16.48 MB (4.19 used + 12.29 slack) | 22.68 MB (5.56 used + 17.12 slack) |
| Live `nodes` array (`Node` = 56 B) | 8.96 MB (`cap=160,058`) | 13.45 MB (`cap=240,090`) |
| Live `children` hash map (`u64 -> u32`, 13 B/slot) | 3.41 MB (`cap=262,144`) | 3.41 MB (`cap=262,144`) |
| Entry UTF-8 text bytes | 0.90 MB | 1.31 MB |
| Live `toneless_entries` (24,850 entries) | 0.00 MB | 0.80 MB |
| **Total written in `self.arena` (`queryCapacity` 90.31 MB)** | **60.21 MB** | **81.79 MB** |

Over 90 % was structural overhead and arena waste: growing `nodes`, `children`
and per-node `ArrayList`s inside an `ArenaAllocator` abandoned every prior
buffer; 88,713 of 97,267 non-empty nodes hold a single entry yet each allocated
a minimum-capacity `ArrayList(Entry)`; `Node` carried an optional
`toneless_entries` list on every node though only depth-1 nodes use it; and
`applyToneless` leaked its temporary `overrides` hash maps into `self.arena`.

Changed (`core-zig/src/lexicon.zig`; C ABI, `english.zig`, `word_model.zig` and
loader paths untouched):

1. Sort-built BFS CSR trie: `Lexicon.create` parses TSV rows into one transient
   `RawRow` array (32 B/row, pre-sized by newline count, freed before
   returning), sorts in place by packed `u128` reading path (shorter prefixes
   first) and `Entry.better` within each node, and builds exact-sized arrays
   directly from `gpa` in two linear scans: `child_start` (`[]u32`),
   `node_reading` (`[]u16`, sorted per parent; linear scan up to 16 children,
   binary search above), `root_child` (`[]u32`, O(1) depth-1 lookup),
   `entry_start` (`[]u32`), `entry_score` (`[]f64`, bit-exact),
   `entry_text_off` (`[]u32`), and contiguous `text_buf` (`[]u8`).
2. `entry_lm` (`?[]u32`) is allocated lazily inside `resolveModelIds` only when
   a word model is installed (0 bytes without one; +0.70 MB with place names).
3. `applyToneless` parses its `overrides` map in a freed scratch arena and
   packs rescored single-syllable entries into `toneless_start`/`toneless_score`/
   `toneless_entry` referencing base entry indices (sharing `text_buf` and
   `entry_lm`).
4. `applyUserDictionary` stores touched/new nodes and edges in `user_arena`
   (`user_nodes`, `user_children`) without mutating the compact base arrays;
   clearing restores the built-in lexicon in O(1).
5. Pre-size the ~1,400-entry reading tables in `self.arena` for large lexicons
   (`arena_bytes` 60.21 -> 0.42 MB).

Evaluated and kept out:

- `f32` entry scores: breaks bit-identical `f64` scores (`tests/golden/decode.tsv`);
  keeping `f64` costs only 1.05 MB (1.39 MB with place names).
- Precompiled mmapped binary lexicon: once resident data is 4.13 MB
  (`lexicon.tsv`) / 5.88 MB (full Chinese) and TSV build drops to 26–36 ms,
  a binary format would add build/packaging complexity across macOS/Linux/WASM,
  SIGBUS update hazards, and separate handling for optional `place_names.tsv`
  and `entry_lm` for at most ~3.7 MB of resident RAM.
- Bit-packing `RawRow` from 32 B to 24 B: saves only ~1 MB of transient load
  memory at the cost of a fallback path for synthetic inputs.

Measurements (ReleaseFast, macOS arm64, alternating `7b00a8e` vs this build):

| measure | before (`7b00a8e`) | after | delta |
|---|---:|---:|---:|
| Resident Lexicon (`index-memory`, `lexicon.tsv` only) | 60.21 MB | 4.13 MB | -93.1 % |
| Resident Lexicon (`index-memory`, `+ local + places + toneless`) | 81.79 MB | 5.88 MB | -92.8 % |
| Peak footprint, `lexicon.tsv` only (3-line `--session-batch`) | 59.9 MiB (62.8 MB) | 18.2 MiB (19.1 MB) | -69.6 % |
| Peak footprint, `lexicon.tsv` only (load-only, 0 lines) | 55.0 MiB (57.7 MB) | 14.1 MiB (14.8 MB) | -74.3 % |
| Peak footprint, full resources minus `word_model.bin` | 97.5 MiB (102.3 MB) | 55.5 MiB (58.2 MB) | -43.1 % |
| Peak footprint, full resources + `word_model.bin` (0.5) | 140.9 MiB (147.8 MB) | 82.6 MiB (86.7 MB) | -41.4 % |
| Load time (`--decode su3cl3`, median of 9), `lexicon.tsv` only | 59.8 ms | 54.8 ms | -8.4 % |
| Load time (`--decode su3cl3`, median of 9), full + `word_model` | 118.1 ms | 115.7 ms | -2.0 % |
| Lexicon build time (`index-memory`), `lexicon.tsv` / full Chinese | 41.3 / 66.4 ms | 25.8 / 36.4 ms | -38 / -45 % |

Per-key decode latency (`misstype-dev --session-batch`, 2,636 sentences /
46,847 keys from `typing_corpus.tsv` seed 0 across `measured`, `clean`,
`clean-toneless`, `toneless`, `sloppy` + mixed `measured`, `word_model.bin` at
0.5, two alternating runs): before p50 0.221 / 0.235 ms, p95 2.184 / 2.415 ms,
total 25.90 / 29.52 s; after p50 0.181 / 0.226 ms, p95 1.847 / 2.346 ms,
total 21.38 / 27.83 s (faster from L1/L2 locality of the flat CSR trie).

Verification: `zig build test` passes (with added edge-case tests for empty
lexicons, unattested-only readings and toneless user overlays); golden gates
pass with zero golden regeneration (`compare.sh` 1,344 candidates, `parity.sh`
43,863 records, all four replay transcripts `400/1`, `400/487`, `100/1`,
`100/487` verified directly past the macOS SIP `DYLD_LIBRARY_PATH` strip in
`script/ci/time.sh`); `typing_eval.py --baseline` reports 0 fewer / 0 more
picks across 12,600 cases; full 2,636-sentence `--session-batch --show` JSON
diff with `word_model.bin` (0.5) has 0 differences across all 46,847 keys;
`tests/wasm_test.mjs` passes (10/10, 55 exports match ABI 3). Offline, no LLM.

## Both memory changes together (2026-12-11)

The English list on first use with the mapped word model, plus the compact
lexicon, measured against `7b00a8e` on the same machine, shipped resources
with the word model at 0.5, peak footprint:

| Path | Before | After |
|---|---|---|
| misstype-dev, load, mixed English off | 139.7 MB | 26.2 MB |
| misstype-dev, 1,341 sentences, mixed English off | 168.8 MB | 41.1 MB |
| misstype-dev, 1,341 sentences, mixed English on | 169.3 MB | 88.4 MB |
| C ABI (`replay`, conformance script; mixed English on) | 139.0 MB | 58.7 MB |

Session output with per-key views (`--show`) is identical over the 1,341
lines in both modes; time over them 10.1-10.3 s before, 9.7-10.0 s after.
Goldens: decode.tsv, parity and all four replay transcripts match;
`typing_eval` 0 fewer / 0 more picks. The English deletion index (~34 MB)
is now the largest piece when mixed English is on.

## N-best rerank ceiling (2026-12-11)

Question: on clean typed input with the shipped 5M-pair word bigram
(`Resources/word_model.bin`, MSLM v3, 22.83 MB, weight 0.5), first-choice exact
accuracy on `cv-legacy` is 82.55 % toned / 65.40 % toneless while the intended
sentence appears in the decoder's top 16 for 95.20 % / 89.00 % (all returned up
to 19: 95.30 % / 89.30 %; gap 12.65 / 23.60 pp in top-16). How much of that gap
can an offline n-gram reranker over the decoder's own top-16 recover, with what
model, and at what size and latency?

Method:
- Tools: `tools/nbest_rerank.py` (Python 3.11+, stdlib only; `mmap` + `struct`
  readers for MSLM v1/v2/v3 and MSTL v1) and `tools/trigram_lm.py` (32-bucket
  disk-partitioned HPLT trigram counter and Kneser-Ney MSTL v1 exporter; 8m 16s,
  2.79 GB peak RSS for 139.6M unique trigrams). No `core-zig/src/` changes.
- Candidates: all 4,924 clean decodes (`corpus` dev 226, holdout 236,
  `cv-legacy` 2,000, toned and toneless) dumped once with
  `misstype-dev --decode KEYS --align` (ReleaseFast, `25002c4`, shipped
  resources + `word_model.bin` at 0.5). Reranking scores `candidates[:16]`
  using the decoder's own `--align` word boundaries (re-segmenting with the
  HPLT segmentation lexicon gave the same accuracy at 2x latency: 1.38 vs
  0.68 ms).
- Recovery-lane guard: `core-zig/src/lexicon.zig` clamps typo-recovery lane
  candidates (`repairs > 0`) to `top1.score - 0.001` with the invariant that
  they never displace a cleaner top-1 (266 of 2,000 `cv-legacy` toneless cases
  have a shorter repaired candidate sitting 0.001 below top-1). The reranker
  enforces `repairs <= top0.repairs` so rerank deltas never promote a clamped
  recovery deletion over a clean reading.
- Convex score replacement: for `repairs == 0`, the decoder score is
  `0.5 * S_lex + 0.5 * S_shipped - 0.5 * n_words`. Subtracting `0.5 * S_shipped`
  recovers `S_lex` cleanly so reranking evaluates
  `(1 - w_lm) * S_lex + w_lm * S_new - 0.5 * n_words + w_eos * ln P(</s> | tail) + w_unk * n_unk`.
  At `w_lm = 0.5`, `S_new = S_shipped`, `w_eos = w_unk = 0`, this reproduces
  the baseline with 0.00 diff on every set.
- Training corpus & exclusions: the four pinned HPLT `zho_Hant` shards
  (`267,446,433` native + `172,876,435` converted tokens; 83,498 converted
  docs, weighted `1, 0.6`; 2,494 excluded sentences and 4+ char Han runs from
  `typing_corpus.tsv` + `cv-legacy` -> 22,259 runs dropped; `.cache/eval-reserve/`
  was never read or used).
- Weights were tuned strictly on `corpus:dev` + `cv-legacy`; `corpus:holdout`
  was evaluated once on the frozen configurations below.

Results (exact sentence % toned / toneless; rerank latency is pure Python
stdlib per 16-candidate list via mmap, single thread):

| experiment / model | size (MB) | weights (`w_lm`, `w_eos`, `w_unk`) | cv-legacy % (T / TL) | corpus dev % (T / TL) | corpus holdout % (T / TL) | rerank ms mean / p50 / p95 |
|---|---:|---|---:|---:|---:|---:|
| Baseline: shipped 5M bigram (MSLM v3) | 22.83 | 0.5, 0, 0 | 82.55 / 65.40 | 95.58 / 85.84 | 93.22 / 83.05 | 0.27 / 0.25 / 0.39 |
| Top-16 oracle ceiling | — | — | 95.20 / 89.00 | 100.0 / 99.56 | 100.0 / 99.58 | — |
| **Exp 1**: unpruned bigram `abs+kn` (28.4M pairs, v1 / v3 eq.) | 343.0 (116.4 v3) | 0.5, 0, 0 | 83.45 / 67.00 | 97.35 / 86.28 | 94.07 / 84.75 | 0.30 / 0.28 / 0.43 |
| Exp 1 + bigram EOS (`abs+kn`) | 343.0 (116.4 v3) | 0.55, 0.5, 0 | 83.95 / 68.50 | 96.90 / 88.94 | 92.80 / 83.47 | 0.30 / 0.28 / 0.43 |
| **Exp 2a**: full KN trigram `kn-mkn` (28.4M bi + 95.8M tri) | 877.82 | 0.5, 0, 0 | 84.85 / 69.00 | 96.90 / 89.82 | 94.92 / 87.71 | 1.27 / 0.93 / 3.12 |
| Exp 2a + trigram EOS (`kn-mkn`) | 877.82 | 0.5, 0.5, 0 | 85.55 / 70.15 | 96.90 / 91.15 | 95.76 / 88.14 | 1.27 / 0.93 / 3.12 |
| **Exp 2b**: full trigram `raw-mkn` (28.4M bi + 95.8M tri) | 877.82 | 0.5, 0, 0 | 85.00 / 69.15 | 96.90 / 89.38 | 94.49 / 88.56 | 0.66 / 0.60 / 1.04 |
| Exp 2b + trigram EOS (`raw-mkn`) | 877.82 | 0.5, 0.5, 0 | 85.55 / 70.30 | 96.90 / 91.15 | 95.34 / 88.14 | 0.66 / 0.60 / 1.04 |
| **Exp 3a**: side-table `ambig-1M` (+11.9 MB payload on 5M bi) | 14.15 (+22.8) | 0.5, 0, 0 | 83.60 / 66.90 | 95.13 / 86.73 | 94.07 / 85.59 | 0.47 / 0.44 / 0.70 |
| Exp 3a + trigram EOS | 14.15 (+22.8) | 0.5, 0.5, 0 | 83.80 / 67.75 | 95.13 / 87.61 | 94.07 / 83.90 | 0.47 / 0.44 / 0.70 |
| **Exp 3b**: side-table `mkn-2M` (+21.3 MB payload on 5M bi) | 23.60 (+22.8) | 0.5, 0, 0 | 83.75 / 67.15 | 95.58 / 87.61 | 93.64 / 85.59 | 0.49 / 0.45 / 0.76 |
| Exp 3b + trigram EOS | 23.60 (+22.8) | 0.5, 0.5, 0 | 83.95 / 67.95 | 95.58 / 88.50 | 94.07 / 84.75 | 0.49 / 0.45 / 0.76 |
| **Exp 3c**: standalone `bi10m-mkn-2M` (10M bi + 2M tri) | 64.01 | 0.5, 0, 0 | 84.20 / 67.55 | 96.90 / 88.94 | 92.80 / 85.17 | 0.49 / 0.46 / 0.74 |
| Exp 3c + trigram EOS | 64.01 | 0.5, 0.5, 0 | 84.50 / 68.45 | 96.90 / 89.82 | 93.22 / 84.75 | 0.49 / 0.46 / 0.74 |
| **Exp 3d**: standalone `bifull-mkn-5M` (28.4M bi + 5M tri) | 167.51 | 0.5, 0.5, 0 | 84.95 / 69.55 | 97.35 / 89.82 | 95.34 / 86.86 | 0.68 / 0.56 / 1.22 |
| **Exp 3e**: standalone `bifull-mkn-10M` (28.4M bi + 10M tri) | 216.85 | 0.5, 0.5, 0 | 84.90 / 70.10 | 96.90 / 90.27 | 94.92 / 86.86 | 0.74 / 0.59 / 1.40 |
| **Exp 4a**: shipped 5M bi + EOS + `<unk>` penalty (0 extra MB) | 22.83 | 0.5, 0.5, -1 | 83.05 / 66.60 | 95.58 / 86.73 | 92.80 / 81.78 | 0.27 / 0.25 / 0.39 |
| **Exp 4b**: `bi10m-mkn-2M` + EOS + `<unk>` penalty | 64.01 | 0.5, 0.5, -1 | 84.60 / 68.60 | 96.90 / 89.82 | 93.22 / 84.75 | 0.49 / 0.46 / 0.74 |
| **Exp 4c**: full `raw-mkn` + EOS + `<unk>` penalty (best overall) | 877.82 | 0.5, 0.5, -1 | **85.60 / 70.55** | **96.90 / 91.15** | **95.34 / 88.14** | 0.59 / 0.56 / 0.90 |

Findings:
- **Unpruned bigram ceiling (Exp 1) is small.** Lifting the 5M-pair cap to all
  28.4M pairs (5.7x pairs, 116 MB compact) adds only +0.90 / +1.60 pp on
  `cv-legacy` without EOS (+0.85 / +1.69 holdout), recovering ~7 % of the
  top-16 gap. `mkn` discounts tie `abs` 0.75 (`83.95 / 68.40` vs `83.95 / 68.50`
  with EOS), and KN continuation unigrams still beat add-one ML by +0.4 pp
  toned. The shipped 5M bigram already captures ~90 % of the bigram lever.
- **Full KN trigram (Exp 2) more than doubles the gain, then hits a ~24 %
  ceiling.** Without EOS it adds +2.45 / +3.75 pp over baseline (+1.55 / +2.15
  over Exp 1; holdout +1.27 / +5.51). With `0.5 * ln P(</s> | w_{k-1}, w_k)`
  and `w_unk = -1` (Exp 4c) it reaches **85.60 / 70.55 %** (+3.05 / +5.15 pp
  over baseline; holdout **95.34 / 88.14 %**, +2.12 / +5.08 pp) — recovering
  **24.1 % toned / 21.8 % toneless** of the top-16 gap. Backing off trigrams
  to standard MKN bigrams (`raw-mkn`) slightly edges out KN continuation
  bigrams (`kn-mkn`, 70.30 vs 70.15 toneless; both 85.55 toned), confirming a
  trigram side-table can back off to a standard bigram table without penalty.
- **Trigram pruning (Exp 3) has a long tail, and mixed bigram+trigram beats
  pure bigram iso-size.** At ~44 MB total, shipped 5M bigrams + 2M trigrams
  (`side-mkn-2M`, +21.3 MB payload: `83.75 / 67.15` no EOS) beats a pure 10M
  bigram (42.8 MB: `83.15 / 65.80`) by +0.60 / +1.35 pp. At 64 MB,
  `bi10m-mkn-2M` (`84.20 / 67.55`, or `84.60 / 68.60` with EOS + `<unk>`) beats
  both a pure 15M bigram (62.8 MB: `82.95 / 65.85`) and a 214 MB 20M-trigram
  side-table over 5M bigrams (`84.05 / 67.45`). Filtering to tonelessly
  ambiguous targets (`--ambiguous-only`, 59k/141k words) helps at 500k–1M
  trigrams (+0.20 / +0.30 pp at 1M) but saturates at 2M due to split bias.
  Keeping >= 80 % of Exp 2's full-trigram gain requires `bifull-mkn-5M`
  (167.5 MB: `84.95 / 69.55` with EOS, holdout `95.34 / 86.86`).
- **Cheap commit-time features (Exp 4):**
  - `0.5 * ln P(</s> | tail)`: on the shipped bigram, gains +0.40 / +1.05 pp on
    `cv-legacy` but **regresses `corpus:holdout` (-0.42 / -1.27)** because
    single-word sentence endings over-penalize casual short clauses. On a
    trigram (`P(</s> | w_{k-1}, w_k)`), it improves both `cv-legacy`
    (+0.55 / +1.15) and `corpus:holdout` (toned +0.85).
  - `w_unk = -1.0` per `<unk>` word (zero extra bytes): monotonic +0.05–0.10
    toned / +0.15–0.25 toneless across every model with zero holdout loss,
    preventing rare OOV Extension-A/B chars (`實體𡍲松`, `𠞩出`) from
    inheriting the aggregate `<unk>` class mass.
  - `w_words` and `w_single`: neutral (existing `word_penalty = 0.5` is
    already at the optimum).
- **Latency:** pure Python stdlib rerank over 16 candidates takes 0.27 ms mean
  (bigram) to 0.49 ms (64 MB pruned trigram) to 0.59–0.66 ms (878 MB mmap
  trigram; cold page faults push first pass to 1.27 ms). In Zig, the same
  ~16 * 10 binary-search lookups would be well under 0.05 ms.
- **Examples (`full-raw-mkn`, `w_lm=0.5, w_eos=0.5, w_unk=-1`, `cv-legacy`
  toned +81/-20, toneless +142/-36):**
  - Fixed: `張老先生是張家的大家常 -> 大家長`, `台中捷運侷限 -> 台中捷運橘線`,
    `今天早上沒在發生了 -> 沒再發生了`, `巴非特五十年智慧合夥人 -> 巴菲特…`,
    `美提個有五個選項 -> 每題各有五個選項` (toneless also: `北京就是透明的 ->
    背景…`, `電量台灣 -> 點亮台灣`, `透過測站人的獨到眼光 -> 策展人…`).
  - Newly broken: `更了解這個長期計畫 -> 長期計劃`, `記憶冠軍 -> 技藝冠軍`,
    `跳跳糖跳回去 -> 跳跳堂跳回去`, `下雨天穿不防水布鞋很難受 -> 布斜很難受`,
    `明天再寫 -> 明天在寫` (toneless also: `連入睡的表情都是笑著的 -> 臉如水…`).
- **Why 9.6 / 18.5 pp remains unrecovered in top-16:** inspecting the 193
  remaining in-top-16 toned misses on `cv-legacy`, 24 (1.2 pp) are pure
  orthographic variants (`計畫/計劃`, `臺灣/台灣`), and the rest are pronoun
  gender (`他/她`), rare proper nouns (`嶺口交流道`, `九濱公路`), and
  long-range sentence semantics (`十六歲就能懂的投資祕訣 -> 懂得`,
  `如果讀者渴望親臨現場 -> 可望`, `騙老師這題我會了 -> 片老師`) beyond a
  3-word window. An n-gram reranker is bounded to ~+3 / +5 pp even at 878 MB;
  recovering the rest requires a neural/causal LM reranker or personal context.
  Offline, no LLM.

## Trigram rerank in the core (2026-12-12)

Shipped the Kneser-Ney word trigram N-best reranker (`bi10m-mkn-2M`, 10M
bigrams + 2M trigrams across 941,926 contexts, `MSTL v1`, 64.01 MB) in the
Zig core (`core-zig/src/trigram_lm.zig`, `word_model.zig`, `lexicon.zig`).
Reranking reorders the decoder's top-16 candidate list in `Lexicon.decode` and
`Lexicon.decodeComposition`, so preview and committed text are always identical.
It replaces the lattice's bigram LM contribution `w * S_lattice` with
`w * S_trigram` (`w = 0.5`), uses the same left context (`before`: committed
word with boundary mixing, `<latin>`, or `<s>`), leaves the sentence-end weight
at `0` (so Chinese runs before English are not treated as sentence ends), and
keeps the recovery-lane guard (`c.repairs > top.repairs` or `c.recovered`
never moves above top-1). Loaded read-only via `storage.mapBytes` like
`word_model.bin`; old `MSLM` v1–v3 files still load unchanged; absent or
malformed files change nothing; the wasm/web demo does not load it.

Model build: rebuilt cleanly with `tools/nbest_rerank.py exclude` (2,494
excluded runs, sha256 `092f7aff7bbbd815898e151bcdb304d0eafa6b0cbf8046ed62985db12e566f3d`)
and `tools/trigram_lm.py count` + `export` (`--weights 1,0.6 --discounts mkn
--bi-mode raw --bi-budget 10000000 --budgets 2000000`, 139,589,474 unique
trigrams, 267,446,433 native + 172,876,435 converted tokens, 83,498 converted
docs, 22,259 excluded runs, 64,012,316 bytes, sha256
`485238804999763e0b7033963b0c7b11971eab71f5485e5116415b5c064df649`). Never read
`.cache/eval-reserve/`. Offline, no LLM.

### Parity check (`Zig` vs `tools/nbest_rerank.py`)

Comparing Config A (`MSLM v3` 5M lattice + `MSTL v1` 64 MB reranker) against
`tools/nbest_rerank.py eval --mode replace --w-lm 0.5 --w-eos 0.0` on all
4,924 dumped `cv-legacy` + `corpus` cases (toned and toneless):
- **4,920 / 4,924** identical top-1 text (`max_score_diff = 1.42e-14`).
- The 4 differences are all `c.recovered == true` candidates with
  `repairs == top.repairs` (already clamped to `top.score - 0.001` by
  `Lexicon.recover`; `--decode --align` does not expose `recovered` to Python),
  which Zig keeps below top-1 per the recovery-lane invariant. All 4 are misses
  on both sides, so exact sentence % is identical to the last decimal.

### Config A vs Config B

- **Before**: shipped 5M `MSLM v3` `word_model.bin` (22.83 MB).
- **Config A** (two files, 86.84 MB): 5M `MSLM v3` lattice + 64.01 MB `MSTL v1` reranker.
- **Config B** (one file, 64.01 MB, **shipped**): single `MSTL v1` replacing
  `Resources/word_model.bin` — the lattice uses its 10M bigrams and the reranker
  adds its 2M trigrams.

Config B is within 0.05 pp of A on toned `cv-legacy`, +0.10 pp ahead on
toneless `cv-legacy` (+0.45 pp top-N recall), ties or beats A on every
`typing_eval` group (+2 net fewer picks), saves 22.83 MB on disk, loads ~35 ms
faster (64–72 ms vs 104 ms), and uses 1.3 MB less memory footprint. **Shipped B.**

### First-choice quality (`tools/first_choice_eval.py --sets corpus,cv-legacy`, `w = 0.5`)

| Set & mode | n | Before sent / word / @N % | Config A sent / word / @N % | Config B sent / word / @N % | B − Before (sent) |
|---|---:|---:|---:|---:|---:|
| `cv-legacy` toned | 2000 | 82.55 / 94.59 / 95.30 | 84.20 / 95.29 / 95.30 | **84.15** / 95.28 / 95.35 | +1.60 pp |
| `cv-legacy` toneless | 2000 | 65.40 / 86.84 / 89.30 | 67.55 / 87.69 / 89.30 | **67.65** / 87.85 / 89.75 | +2.25 pp |
| `corpus:dev` toned | 226 | 95.58 / 98.79 / 100.0 | 96.90 / 99.23 / 100.0 | **96.90** / 99.23 / 100.0 | +1.32 pp |
| `corpus:dev` toneless | 226 | 85.84 / 95.60 / 100.0 | 88.94 / 96.59 / 100.0 | **88.94** / 96.59 / 100.0 | +3.10 pp |
| `corpus:holdout` toned | 236 | 93.22 / 98.19 / 100.0 | 92.80 / 98.07 / 100.0 | **92.80** / 98.07 / 100.0 | -0.42 pp |
| `corpus:holdout` toneless | 236 | 83.05 / 94.22 / 99.58 | 85.17 / 95.02 / 99.58 | **85.17** / 95.02 / 99.58 | +2.12 pp |

### Real-session typing (`tools/typing_eval.py --set all`, `w = 0.5`, 12,600 cases)

| Group | n | Exact % (Before / A / B) | Picks/100 (Before / A / B) | Unreach % (Before / A / B) | Per-key p95 ms (Before / A / B) | Per-key max ms (Before / A / B) |
|---|---:|---:|---:|---:|---:|---:|
| `zh \| dev` (`ALL \| dev`) | 4230 | 81.8 / 83.6 / **83.6** | 1.70 / 1.35 / **1.35** | 7.8 / 7.9 / **7.9** | 4.34 / 4.14 / **3.91** | 103.6 / 128.4 / 139.8 |
| `zh \| holdout` (`ALL \| holdout`) | 4482 | 80.7 / 81.1 / **81.1** | 2.01 / 1.95 / **1.96** | 7.1 / 7.1 / **7.1** | 3.72 / 3.52 / **3.46** | 75.0 / 123.6 / 223.0 |
| `zh \| clean` | 968 | 94.6 / 94.8 / **94.8** | 0.80 / 0.74 / **0.74** | 0.0 / 0.0 / **0.0** | 1.30 / 1.26 / **1.24** | 32.6 / 26.2 / 33.3 |
| `zh \| clean-toneless` | 968 | 84.5 / 86.8 / **86.8** | 2.32 / 1.96 / **1.96** | 0.2 / 0.2 / **0.2** | 5.76 / 5.31 / **5.24** | 75.0 / 123.6 / 91.5 |
| `zh \| measured` | 968 | 89.7 / 90.6 / **90.6** | 1.35 / 1.19 / **1.19** | 1.2 / 1.2 / **1.2** | 2.91 / 2.78 / **2.58** | 24.8 / 18.7 / 27.3 |
| `zh \| toneless` | 968 | 73.1 / 75.1 / **75.1** | 2.86 / 2.52 / **2.50** | 10.0 / 10.1 / **10.2** | 6.05 / 5.68 / **5.49** | 67.9 / 115.5 / 102.4 |
| `zh \| sloppy` | 968 | 47.1 / 48.9 / **48.9** | 4.17 / 3.68 / **3.70** | 36.3 / 36.4 / **36.2** | 6.98 / 6.58 / **6.05** | 55.1 / 128.4 / 223.0 |
| `ALL \| mixed-dev` | 2052 | 60.8 / 60.8 / **60.8** | 0.91 / 0.92 / **0.91** | 33.3 / 33.3 / **33.3** | 5.46 / 4.90 / **4.71** | 307.1 / 184.9 / 175.0 |
| `ALL \| mixed-holdout` | 1836 | 56.9 / 55.7 / **55.7** | 1.28 / 1.47 / **1.47** | 35.5 / 35.5 / **35.5** | 4.26 / 3.87 / **3.82** | 182.1 / 201.6 / 281.4 |
| `mixed:no-switch \| mixed-dev` | 684 | 73.8 / 73.8 / **73.8** | 0.99 / 0.99 / **0.99** | 18.3 / 18.3 / **18.3** | 13.13 / 11.41 / **11.35** | 307.1 / 184.9 / 175.0 |
| `mixed:no-switch \| mixed-holdout` | 612 | 70.8 / 69.9 / **69.9** | 1.45 / 1.56 / **1.56** | 18.3 / 18.3 / **18.3** | 11.15 / 8.98 / **9.54** | 182.1 / 201.6 / 281.4 |
| `mixed:shift-first \| mixed-dev` | 684 | 83.2 / 83.0 / **83.2** | 0.94 / 0.96 / **0.94** | 8.2 / 8.2 / **8.2** | 0.97 / 1.08 / **0.93** | 16.5 / 21.3 / 22.9 |
| `mixed:shift-first \| mixed-holdout` | 612 | 79.1 / 77.8 / **77.8** | 1.07 / 1.23 / **1.23** | 11.9 / 11.9 / **11.9** | 1.38 / 1.19 / **1.23** | 25.2 / 13.9 / 47.3 |

Pick deltas across all 12,600 cases:
- **Config A**: `zh` **168 FEWER / 62 MORE** (+106 net); `mixed` **0 FEWER / 22 MORE**.
- **Config B**: `zh` **172 FEWER / 65 MORE** (+107 net); `mixed` **1 FEWER / 22 MORE**.
- **Mixed investigation**: `mixed-dev` has 0 regressions (`+1 FEWER`, `0 MORE`).
  In `mixed-holdout` (only 34 unique sentences), 21 of the 22 `MORE PICKS`
  cases are a single toneless sentence-start 2-char phrase: `這台Mac很好用` →
  `這太Mac很好用` (`5kw9` decodes to `這太` over `這台` even with no English
  because HPLT has more `<s> 這 太 ...` than `<s> 這 台 ...`; toned personas
  stay exact). The 22nd case is one garbled typo on `請加我的LINE`. Mixed
  English switching, `<latin>` context, and reachability are unaffected.

Examples (`typing_eval`, Before → Config B):
- **Fixed**: `我晚點在回你 → 我晚點再回你`, `我把錢包望在家裡 → 我把錢包忘在家裡`,
  `我不太喜歡吃啦 → 我不太喜歡吃辣`, `晚安住你好猛 → 晚安祝你好夢`,
  `他的了第一名 → 他得了第一名`.
- **Newly broken**: `他跑得很快 → 他跑的很快`, `這週的進度有點落後 → 這周的進度有點落後`,
  `這個問題很急 → 這個問題很及`, `我們三點見 → 我們三點間`,
  `這台Mac很好用 → 這太Mac很好用`.

### Memory (`/usr/bin/time -l`, `misstype-dev --session-batch`, 2,100 typing-corpus sentences)

| Configuration | File size on disk | Peak footprint (mixed off / on) | Max RSS (mixed off / on) | Wall time (mixed off / on) |
|---|---:|---:|---:|---:|
| Before (`MSLM v3`) | 22.83 MB | 45.6 / 144.3 MB | 69.8 / 168.4 MB | 10.07 / 14.91 s |
| Config A (`MSLM v3` + `MSTL v1`) | 86.84 MB | 48.3 / 143.6 MB | 136.5 / 231.8 MB | 10.59 / 15.44 s |
| Config B (single `MSTL v1`, shipped) | 64.01 MB | **47.0 / 151.3 MB** | 112.4 / 216.6 MB | 10.48 / 16.52 s |

Mapped clean file pages add only +1.4 MB to peak memory footprint (mixed off).

## Compact English index, bounded session arenas, and startup cleanup (2026-12-13)

Hypothesis: `EnglishLexicon` grows two `StringHashMapUnmanaged` tables inside
an `ArenaAllocator` and stores 16-byte slices for 296k delete keys and 333k
postings (84.9 MB in `misstype-index-memory`, dominating memory when mixed
English is enabled); `Session` resets its alternating decode arenas with
unbounded `.retain_capacity`, letting one long toneless run pin tens of MB
indefinitely; `loadDecoder` still reads and copies `homophone.bin` (2.4 MB)
even when `word_model.bin` replaces it; and `trigram_lm.Table` calls `@exp`
on every quantized lookup. Fixing all four should cut peak memory footprint
substantially and reduce per-key latency with zero behavior change.

Changes:
- `core-zig/src/english.zig`: sort-built flat CSR `EnglishLexicon` allocated
  directly from `gpa` (`word_buf`, `word_off`, `word_score`, `word_by_lex`,
  sorted 64-bit `del_hash`, `del_post_start`, 1-byte `del_pos`, `u32`
  `postings` in exact file order; no stored delete-key string buffer and no
  abandoned rehash slabs).
- `core-zig/src/session.zig`: cap arena retention on reset (`retain_with_limit`
  256 KB while active, 64 KB on `clear`, after duping committed preview text
  into `result_arena`).
- `core-zig/src/capi.zig`, `core-zig/src/dev.zig`: skip loading `homophone.bin`
  when a word model replaces it (unless `MISSTYPE_HOMOPHONE_IN_SEARCH` is set).
- `core-zig/src/trigram_lm.zig`: 2.5 KB L1-resident split lookup table
  (`exp_hi[64] * exp_lo[256]`) for quantized direct/backoff probabilities.
- `core-zig/src/dev.zig`, `tools/first_choice_eval.py`: add `--decode-batch`
  so `first_choice_eval.py` loads the lexicon/model once per worker (73.4 -> 1.2 s).

Measurements (ReleaseFast, Apple M3, `Resources/word_model.bin` 64.01 MB at
weight 0.5, single-process `misstype-dev --session-batch` over 2,420 zh
dev+holdout traces / 42,620 keys, and C ABI `replay` on `conformance.txt`):

| Measure | Before (`4f50d97`) | After | Delta |
|---|---:|---:|---:|
| `EnglishLexicon` (`misstype-index-memory`) | 84.90 MB (106.1 ms) | **6.27 MB (57.6 ms)** | -92.6 % |
| Load-only footprint / RSS (mixed off) | 24.40 / 89.54 MB | **21.99 / 87.11 MB** | -2.41 MB |
| Batch zh peak footprint (mixed off / on) | 57.90 / 144.11 MB | **30.69 / 45.83 MB** | -47.0 / -68.2 % |
| Batch zh max RSS (mixed off / on) | 124.67 / 224.74 MB | **97.03 / 127.37 MB** | -27.6 / -97.4 MB |
| C ABI `replay` peak footprint / RSS (mixed on) | 61.60 / 126.89 MB | **28.98 / 94.32 MB** | -53.0 % |
| Per-key p50 / p95 / max (mixed off, ms) | 0.148 / 1.346 / 7.910 | **0.143 / 1.337 / 5.369** | faster |
| Per-key p50 / p95 / max (mixed on, ms) | 0.155 / 1.956 / 46.117 | **0.152 / 1.920 / 35.127** | faster |

Verification: `zig build test` passes; `compare.sh` matches 1,344/1,344 exact
candidates bit for bit; `first_choice_eval.py` (4,924 decodes) has 0.0 diff;
`typing_eval.py --set all` (12,600 cases, with word model) reports 0 FEWER /
0 MORE picks. Offline, no LLM.

## Decoder recall, OOV `<unk>` fix, and score-preserving right-boundary reranking (2026-12-13)

Hypotheses tested on the existing `Resources/word_model.bin` (64.01 MB `MSTL v1`,
`w = 0.5`) before touching the corpus or lexicon:
1. **OOV `<unk>` probability inversion**: in `word_model.bin`, `p_low(<unk>)`
   carries the aggregate share of all OOV tokens (`ln P = -4.18`, higher than
   common characters like `的` at `-6.17`), boosting rare Extension-A OOV chars
   above in-vocabulary homophones. Keeping `entry.score` for OOV words
   (`target_id == unk_id`) fixes this and tightens the beam ceiling for OOV
   entries.
2. **Toned single-character recall starvation**: `decode_entries_per_node = 4`
   gives toneless syllables ~16 single-char candidates across ~4 tone variants,
   but toned syllables only 4. On `cv-legacy | toned`, 86/93 out-of-top-N
   misses were single characters ranked > 4 (e.g. `急` rank 7 under `ㄐㄧˊ`).
   Raising the cap to 12 only for clean toned single syllables (`tone != null`
   and `option.correction == 0`) when a word model is active should recover
   single-char recall with negligible latency cost.
3. **Score-preserving right-boundary rerank (`<latin>`, punctuation, `</s>`)**:
   previously `rerank_eos_weight > 0` broke `mixed:no-switch` because adding
   negative `ln P(</s> | ...)` lowered multi-segment mixed runs relative to
   pure-Zhuyin splits, and runs before Latin (`這台Mac很好用`) never scored
   `P(<latin> | w_{k-1}, w_k)`. Adding `after = .latin | .punct` right-boundary
   scoring and `rerank_eos_weight = 0.35`, then lifting eligible candidates in
   each run by `best_before_right - best_eligible`, preserves exact relative
   reranking within the run while keeping its top score invariant against
   competing mixed-English splits.
4. **Cached `Span.lm` in trigram rerank**: storing each decoded word's resolved
   LM ID on `Span` avoids re-hashing and binary-searching the 141k-word table
   in `rerankTrigrams`.

Also tested and **rejected**:
- **Lattice trigram search**: integrating trigram lookups into `decodeOptions`
  scored 0.2 pp lower on `cv-legacy | toned` (84.0 vs 84.2 at `w = 0.5`) and
  slowed toneless p95 by +0.7 ms (`2.64 -> 3.30 ms`). Kept post-hoc top-16
  trigram reranking.
- **Unlisted heterophone empirical rescoring from `BPMFMappings.txt`**:
  raising unlisted heterophones (`得 ㄉㄜ˙`, `長 ㄓㄤˇ`, etc.) from
  `HETEROPHONE_FLOOR` regressed `cv-legacy` by -0.1 to -0.3 pp and did not fix
  `他跑得很快` (which segments as 3-word `他|跑得|很快` vs 4-word `他|跑|的|很快`;
  the regression came from `(跑, 的, 很快)` in the 2012 web-novel corpus).
  Reverted.

Changes: `core-zig/src/candidate.zig` (`Span.lm`), `core-zig/src/word_model.zig`
(`Table.unknownId`), `core-zig/src/lexicon.zig` (OOV `<unk>` fallback,
`decode_clean_single_cap = 12` for clean toned single syllables with a word
model, `DecodeOptions.after`, score-preserving right-boundary rerank, cached
`Span.lm`), `core-zig/src/capi.zig` & `core-zig/src/dev.zig`
(`default_rerank_eos_weight = 0.35` when a trigram word model loads), and unit
tests in `core-zig/src/tests/core_test.zig`.

Measurements (ReleaseFast, Apple M3, unchanged 64.01 MB `word_model.bin` at
`w = 0.5`, `eos = 0.35`):

| Metric | Baseline (`4f50d97`, `w=0.5, eos=0`) | Step 2 (`w=0.5, eos=0.35`) | Delta |
|---|---:|---:|---:|
| `cv-legacy` toned (sent / word / @N) | 84.2 / 95.3 / 95.3 % | **85.7 / 95.8 / 97.5 %** | +1.5 / +0.5 / +2.2 pp |
| `cv-legacy` toneless (sent / word / @N) | 67.7 / 87.8 / 89.8 % | **68.3 / 88.1 / 90.2 %** | +0.6 / +0.3 / +0.4 pp |
| `corpus:dev` toned / toneless | 96.9 / 88.9 % | **96.9 / 89.8 %** | +0.0 / +0.9 pp |
| `corpus:holdout` toned / toneless | 92.8 / 85.2 % | **93.2 / 85.2 %** | +0.4 / +0.0 pp |
| `typing_eval` `zh \| dev` exact / picks | 83.6 % / 1.35 | **84.0 % / 1.30** | +0.4 pp / -0.05 |
| `typing_eval` `zh \| holdout` exact / picks | 81.1 % / 1.96 | **81.2 % / 1.94** | +0.1 pp / -0.02 |
| `typing_eval` `zh \| clean` / `clean-toneless` | 94.8 / 86.8 % | **95.0 / 87.2 %** | +0.2 / +0.4 pp |
| `typing_eval` `ALL \| mixed-dev` exact / picks | 60.8 % / 0.91 | **62.7 % / 0.68** | +1.9 pp / -0.23 |
| `typing_eval` `ALL \| mixed-holdout` exact / picks | 55.7 % / 1.47 | **57.0 % / 1.32** | +1.3 pp / -0.15 |
| `typing_eval` `mixed:no-switch` dev / ho | 73.8 / 69.9 % | **75.4 / 70.9 %** | +1.6 / +1.0 pp |
| `typing_eval` `mixed:shift-first` dev / ho | 83.2 / 77.8 % | **86.3 / 79.4 %** | +3.1 / +1.6 pp |
| `typing_eval` picks delta (12,600 cases) | — | **130 FEWER / 35 MORE** | +95 net |
| `bench_zh` p50 / p95 / p99 / max (mixed off, ms) | 0.148 / 1.346 / 2.394 / 7.910 | **0.150 / 1.365 / 2.340 / 5.434** | p99/max faster |
| `bench_zh` p50 / p95 / p99 / max (mixed on, ms) | 0.155 / 1.956 / 5.172 / 46.117 | **0.158 / 1.901 / 5.032 / 35.084** | faster |
| `bench_zh` peak footprint (mixed off / on) | 57.90 / 144.11 MB | **30.84 / 50.59 MB** | -46.7 / -64.9 % |

Verification: `zig build test` (333/333 pass); `compare.sh` (1,344/1,344),
`parity.sh` (43,863/43,863), and `replay.sh` (48,081/48,081) match goldens bit
for bit (`clean_single_cap` and `rerankTrigrams` activate only with a word
model). Offline, no LLM.

## Pure Tier-0 modern Taiwan MSTL v2 corpus and lexicon supplement (2026-12-13)

Hypothesis: the shipped `word_model.bin` was counted from the first four HPLT
shards (`00000`–`00003`, mostly ~2012 crawls with ~39 % Simplified-to-Traditional
converted web novels and Hong Kong sites), leaving modern Taiwanese vocabulary
and phrasing under-represented. Filtering 32 pinned 2022 (`cc22`) HPLT 2.0
`zho_Hant` shards (`01460`–`01645`, strictly excluding `01650` and 3,494 eval
sentences / 27,361 Han runs) down to pure Tier-0 native Taiwan domains (zero
converted documents, 422.0M tokens, 138.5M unique trigrams), rescuing 1,559
missing modern Taiwan words from pinned `third_party/McBopomofo`
`BPMFMappings.txt` into `Resources/local_phrases.tsv`, and switching to a more
compact 2-level CSR `MSTL v2` format (8M bigrams + 2.5M trigrams = 55.01 MB vs
64.01 MB `MSTL v1`) should improve Taiwanese accuracy while shrinking disk size.

Experiments and rejected ideas:
- **Pure Tier-0 (`--weights 1,0`) vs mixed Tier-1 (`--weights 1,0.5`)**:
  fractional weight `0.5` caused `np.rint` banker's-rounding artifacts on
  count-of-counts (`d3[2] = -0.2832`) and lost 0.9–1.2 pp across `cv-legacy`
  and the held-out 2023 Taiwan dev split (`tw_news` / `tw_chat`, 500 sentences
  each from excluded shard `01650`). Pure Tier-0 native Taiwan gives exact
  integer counts and clean MKN discounts `d2=(0.6490, 1.1164, 1.4723)`,
  `d3=(0.7665, 1.2173, 1.4296)`.
- **Raising lattice `w_lm` from `0.50` to `0.65`**: regressed `mixed-holdout`
  by -2.6 pp by shifting Chinese vs English scores. Kept lattice `w_lm = 0.50`
  and added a score-preserving `rerank_trigram_weight = 0.58` inside
  `rerankTrigrams` (guarded by `before != .latin`).
- **Lifting `w * (s_tri - s_lat)` away in `rerankTrigrams`**: removed the
  trigram backoff penalty on spurious Chinese decodes of English words,
  dropping `mixed:no-switch | mixed-dev` by -4.6 pp. Kept
  `base_score += w * (s_tri - s_lat)` and lifted only the extra trigram weight
  `(w_tri - w) * s_tri` plus right-boundary terms.
- **Calibrating `Resources/place_names.tsv` from Taiwan corpus counts**:
  regressed `cv-legacy` by -0.2 pp (`87.4 -> 87.2 %`) because rare village
  names fell too low. Reverted; kept `place_names.tsv` untouched.
- **No-LM `local_phrases.tsv` collision check**: adding 2-char `這部` (`-11.7`),
  `這台` (`-12.0`), and `凱基` (`-13.465`) caused 34 no-LM `typing_eval`
  regressions because the 2-char span deduplicated away `[這][部]`/`[這][台]`
  and bypassed `homophone.bin`'s 2-span bonus (`homophoneClass`), while exact
  `ㄎㄞˇ-ㄐㄧ` (`凱基`) intercepted a tone-3 slip on `開機`. Raising `這部`
  to `-10.6` and `這台` to `-11.5`/`-12.2` and removing `凱基` brought no-LM
  `typing_eval --fail-on-regression` back to **0 FEWER / 0 MORE picks** across
  all 12,600 cases while preserving full with-LM accuracy.

Measurements (55.01 MB `MSTL v2` alone, before neural reranker):
- `first_choice_eval` `ALL` toned `87.1 -> 88.2 %`, toneless `72.4 -> 74.1 %`;
  `cv-legacy` toned `85.7 -> 87.2 %`, toneless `68.3 -> 71.1 %`.
- Held-out 2023 Taiwan dev split (excluded shard `01650`, 500 each): `tw_news`
  toned `73.0 -> 80.2 %` (+7.2 pp), `tw_chat` toned `75.8 -> 78.6 %` (+2.8 pp).

## Embedded pure-Zig int8 character Transformer reranker (`MSNM v1`) and latency optimization (2026-12-13)

Hypothesis: remaining single-character homophone errors (`藥/要`, `署/數`,
`建置/建制`, `她/他`, `他跑得很快`) require longer character-level semantic
context beyond word trigrams. A compact 3.65 MB per-row int8 4-layer causal
character Transformer (`d=256, L=4, H=4, ff=640`, 3.56M params, 2-level tied
adaptive softmax `V = 4608 = 512 + 64×64`, clause-isolated causal RoPE
attention) trained on the same pinned HPLT Taiwan shards (Stage 1: 16k steps
general Taiwan -> `val_loss 4.0189`, `ppl 55.64`; Stage 2: 6k-step fine-tune
on 330.3M pure Tier-0 native Taiwan tokens -> `val_loss 3.9800`, `ppl 53.51`)
and embedded directly inside `Resources/word_model.bin` (`MSTL v2` header
`flags |= 2`, total **58.66 MB**, still 5.35 MB smaller than `main`'s 64.01 MB)
should deliver a large accuracy jump while staying at or below `main`'s per-key
p95 latency and memory footprint.

Implementation and speed optimizations (`core-zig/src/neural_lm.zig`,
`trigram_lm.zig`, `word_model.zig`, `lexicon.zig`, `english.zig`, `capi.zig`,
`dev.zig`, `tools/train_char_lm.py`, `tools/trigram_lm.py pack`):
- **Pure-Zig `MSNM v1` engine (`neural_lm.zig`)**: zero external runtime
  dependencies; 16-wide portable SIMD `matvecI8` plus ARM64 `.dotprod` `sdot`
  fast path (bit-exact unit test against scalar); vectorized `rmsNorm`,
  `quantizeAct`, `logSumExp`, and attention; 256-node persistent f16
  prefix-trie KV-cache (`need_logp = false` skips output projection on prefix
  characters).
- **2-pass right-boundary EOS & mixed-English guards (`lexicon.zig`,
  `english.zig`)**: Pass 1 scores `body_logp` (`w_nn = 0.40`, `margin = 3.2`,
  `max_cands = 5`) with zero leaf Transformer passes; Pass 2 runs `<eos>`/`<latin>`
  (`w_nn_eos = 0.15`) only when >=2 candidates stay within 1.5 nats. Skips
  `rerankNeural` on `<= 2`-syllable tails after `.latin` (`review一下`), treats
  `.latin` prefix as `<bos>`, and sets `.rerank_neural = false` on discarded
  split probes in `english.zig` `mixedPass` (reranking only surviving winners).
- **Bit-identical lattice & table speedups**: `LogCache.slots = 1 << 15`,
  branchless `csel` binary search in `trigram_lm.zig`, `need_span_key` guard,
  `max_prefix_score` pre-filter, `model_history` register memo, and branchless
  trie `child()` lookup.
- **Shared defaults (`Lexicon.applyDefaultModelWeights`)**: called identically
  by `capi.zig` and `dev.zig`, auto-installing embedded `MSNM v1` zero-copy on
  `MSTL v2` adoption (`w_lm = 0.50`, `w_eos = 0.35`, `w_tri = 0.58`,
  `w_nn = 0.40`, `w_nn_eos = 0.15`).

Final measurements vs `main @ 4f50d97` (ReleaseFast, Apple M3, exact app-parity
env `MISSTYPE_RESOURCES`, `MISSTYPE_WORD_LM`, `MISSTYPE_WORD_LM_WEIGHT=0.5`,
offline, deterministic, no LLM):

| Metric | Baseline (`4f50d97`) | Final (`58.66 MB` MSTL v2 + MSNM v1) | Delta |
|---|---:|---:|---:|
| `Resources/word_model.bin` on disk | 64.01 MB | **58.66 MB** | -5.35 MB (-8.4 %) |
| Runtime assets (`.cache/res/`) on disk | 74.59 MB | **69.30 MB** | -5.29 MB (-7.1 %) |
| `first_choice_eval` `ALL` toned (sent / char / @N) | 86.1 / 97.5 / 96.2 % | **90.7 / 98.3 / 98.0 %** | +4.6 / +0.8 / +1.8 pp |
| `first_choice_eval` `ALL` toneless (sent / char / @N) | 71.3 / 92.9 / 91.6 % | **78.3 / 94.9 / 93.3 %** | +7.0 / +2.0 / +1.7 pp |
| `first_choice_eval` `cv-legacy` toned / toneless | 84.2 / 67.7 % | **89.6 / 75.8 %** | +5.4 / +8.1 pp |
| `first_choice_eval` `corpus:dev` toned / toneless | 96.9 / 88.9 % | **95.6 / 91.2 %** | -1.3 / +2.3 pp |
| `first_choice_eval` `corpus:holdout` toned / toneless | 92.8 / 85.2 % | **95.3 / 87.3 %** | +2.5 / +2.1 pp |
| Held-out 2023 `tw_news` toned / toneless (vs Step 2) | 73.0 / 46.4 % | **83.0 / 58.6 %** | +10.0 / +12.2 pp |
| Held-out 2023 `tw_chat` toned / toneless (vs Step 2) | 75.8 / 56.0 % | **82.2 / 66.2 %** | +6.4 / +10.2 pp |
| `typing_eval` `zh \| dev` exact / picks / fix | 83.6 % / 1.35 / 0.43 | **83.6 % / 1.36 / 0.36** | +0.0 pp / -0.07 fix |
| `typing_eval` `zh \| holdout` exact / picks / fix | 81.1 % / 1.96 / 0.53 | **82.9 % / 1.64 / 0.41** | +1.8 pp / -0.32 picks |
| `typing_eval` `zh \| clean` / `clean-toneless` / `measured` | 94.8 / 86.8 / 90.6 % | **95.2 / 88.2 / 91.6 %** | +0.4 / +1.4 / +1.0 pp |
| `typing_eval` `ALL \| mixed-dev` exact / picks | 60.8 % / 0.91 | **62.3 % / 0.74** | +1.5 pp / -0.17 |
| `typing_eval` `ALL \| mixed-holdout` exact / picks | 55.7 % / 1.47 | **56.7 % / 1.26** | +1.0 pp / -0.21 |
| `typing_eval` `mixed:no-switch` dev / ho | 73.8 / 69.9 % | **74.3 / 70.6 %** | +0.5 / +0.7 pp |
| `typing_eval` `mixed:shift-first` dev / ho | 83.2 / 77.8 % | **86.3 / 78.8 %** | +3.1 / +1.0 pp |
| `typing_eval` picks delta (12,600 cases, with LM) | — | **370 FEWER / 235 MORE** | +135 net |
| `typing_eval` picks delta (12,600 cases, no LM) | — | **0 FEWER / 0 MORE** | 0 regressions |
| `bench_zh` p50 / p95 / p99 / max (mixed off, ms) | 0.148 / 1.346 / 2.394 / 7.910 | **0.157 / 1.336–1.344 / 2.361 / 5.675** | faster p95/p99/max |
| `bench_zh` p50 / p95 / p99 / max (mixed on, ms) | 0.155 / 1.956 / 5.172 / 46.117 | **0.168 / 1.860 / 4.868 / 37.311** | -4.9 % p95 |
| `bench_zh` peak footprint (mixed off / on) | 57.90 / 144.11 MB | **45.14 / 77.41 MB** | -22.0 / -46.3 % |
| `bench_zh` max RSS (mixed off / on) | 124.67 / 224.74 MB | **91.17 / 128.50 MB** | -26.9 / -42.8 % |
| C ABI `replay` peak footprint / RSS (`conformance.txt`) | 61.60 / 126.89 MB | **28.11 / 84.50 MB** | -54.4 / -33.4 % |

All six golden files (`decode.tsv`, `parity.tsv.gz`, `replay_{100,400}_{1,487}.txt.gz`)
were regenerated and reviewed (40 lines changed in `decode.tsv`, mainly `這份`
from the Taiwan phrase supplement). Offline, deterministic, no LLM.

## Installed IME memory audit and decode scratch-arena bounds (2026-12-13)

Hypothesis: profiling the live installed `MisstypeIME` process (`6309a4a`) via
`proc_pid_rusage`, `footprint`, `vmmap`, and `heap -s` showed 34.5 MB steady /
54.8 MB peak physical footprint (`DefaultMallocZone` 26 MB dirty+swapped with
30 % fragmentation, plus 2.66 MB of CoreAnimation backing surfaces for 42 layers
from `CandidatesPanel`'s eager 4×10 button grid), while scripted `MisstypeIME
--session-trace` peaked at 27.14 MB (short trace) and 37.03 MB (40-key toneless
trace) and `bench_zh` peaked at 45.09 MB mixed off / 74.14 MB mixed on. Four
root causes explain the gap above the ~9.3 MB steady-state Zig tables:
1. `capi.zig`, `dev.zig`, and `Engine.englishLexicon` heap-read 8.2 MB of TSVs
   (`lexicon.tsv`, `place_names.tsv`, `local_phrases.tsv`, `toneless.tsv`,
   `english.tsv`) via `storage.read`, overlapping with `Lexicon.buildCompact`'s
   5.6 MB `RawRow` buffer and final compact arrays and fragmenting the malloc
   zone at launch.
2. `Lexicon.adoptMappedWordModel` allocated `word_model.LogCache` (512 KB)
   inside `Lexicon.arena` (already 422 KB), triggering a 1,104 KB arena slab
   with ~580 KB of unused slack.
3. `Merger.merge` (`decodeComposition` / `recover`, up to 18+ splits) and
   `english.zig`'s `Hypotheses.compute` (`mixedPass`) allocated every temporary
   lattice beam and discarded `extend()` string directly into the session's
   decode arena without resetting between splits/probes, causing +17 to +40 MB
   spikes on long toneless runs.
4. `Session.clear` left idle arenas at 64–256 KB per client controller, and
   `main.swift` eagerly constructed `CandidatesPanel` with all 4 grid columns
   (40 `NSButton`s and ~400 constraints) at launch even when `autoShowCandidates`
   and grid layout are off.

Changes (zero decode behavior change):
- `core-zig/src/storage.zig`, `capi.zig`, `dev.zig`, `session.zig`: add
  `storage.TextFile.open` (read-only `mmap` with UTF-8 validation and heap
  fallback) and use it for the shipping TSVs (`lexicon.tsv`, `local_phrases.tsv`,
  `toneless.tsv`, `place_names.tsv`, `english.tsv`).
- `core-zig/src/lexicon.zig`, `neural_lm.zig`: allocate `word_model.LogCache`
  directly from `gpa`; size `Evaluator`'s `h_final_buf` and RoPE tables to the
  loaded model dimensions (`d`, `head_dim / 2`); add reusable `decode_scratch`
  and `mixed_scratch` arenas reset between splits/probes (`retain_with_limit`
  1 MB / 256 KB) and copy only surviving candidates into the caller's arena
  with beam-cutoff pruning in `Merger.insert`.
- `core-zig/src/english.zig`: run `Hypotheses.compute` in `decoder.mixed_scratch`
  and copy only the `<= 2` kept candidates per subset into `h.arena`.
- `core-zig/src/session.zig`: lower `arena_idle_limit` to 16 KB and release
  `pick_arena` and the inactive decode arena on `Session.clear`.
- `Sources/MisstypeIME/main.swift`, `CandidatesPanel.swift`: create
  `CandidatesPanel` lazily on first candidate display, and construct grid
  columns 1–3 only when grid layout is enabled.

Measurements (ReleaseFast, Apple M3, `Resources/word_model.bin` 58.66 MB at
`w = 0.5`; live GUI automation not run, installed app measured idle/live and
via headless `--session-trace`):

| Metric | Baseline (`6309a4a`) | After Step 1 | Delta |
|---|---:|---:|---:|
| Live installed `MisstypeIME` steady / peak footprint | 34.52 / 54.8 MB | *(not reinstalled)* | — |
| `MisstypeIME --session-trace` short 28-key fp / RSS | 27.14 / 90.94 MB | **19.66 / 83.44 MB** | -7.48 MB (-27.6 %) |
| `MisstypeIME --session-trace` 40-key toneless fp / RSS | 37.03 / 100.83 MB | **17.97 / 83.34 MB** | -19.06 MB (-51.5 %) |
| `misstype-dev` 1-trace load fp / RSS (mixed off) | 23.23 / 79.50 MB | **15.92 / 74.39 MB** | -7.31 MB (-31.5 %) |
| `bench_zh` peak footprint (mixed off / on) | 45.09 / 74.14 MB | **27.98 / 32.25 MB** | -37.9 / -56.5 % |
| `bench_zh` max RSS (mixed off / on) | 102.47 / 131.56 MB | **85.34 / 89.67 MB** | -17.1 / -41.9 MB |
| `bench_zh` p50 / p95 (mixed off, ms) | 0.156 / 1.326 | **0.158 / 1.359** | +0.03 ms |
| `bench_zh` p50 / p95 (mixed on, ms) | 0.165 / 1.839 | **0.167 / 1.829** | faster |
| C ABI `replay` (`conformance.txt`) peak fp / RSS | 28.11 / 84.50 MB | **22.81 / 79.17 MB** | -5.30 MB (-18.9 %) |

Verification: `zig build test` passes; `swift test` 9/9 pass; `first_choice_eval`
(4,924 decodes) 0.0 diff; `typing_eval --set all` (12,600 cases) 0 FEWER /
0 MORE picks vs `6309a4a`. Offline, deterministic, no LLM.

## Contrastive homophone fine-tuning for `MSNM v1` (2026-12-13)

Hypothesis: `MSNM v1` was trained solely with causal next-character
cross-entropy (`tools/train_char_lm.py`), so it never observes the actual
same-reading alternatives proposed by the lattice or how its log-probabilities
combine with `MSTL v2`. Fine-tuning the exact same 3.65 MB per-row int8 4-layer
causal character Transformer (`d=256, L=4, H=4, ff=640`, 0 bytes growth on disk
or in memory) with a fused listwise contrastive objective over lattice-proposed
alternatives on pure Tier-0 Taiwan text (toned, partial-tone, and toneless)
should sharpen single-character homophone disambiguation and toneless accuracy
at zero runtime cost.

Method (`tools/train_contrastive_lm.py`):
- Generated 350,100 natural-distribution contrastive training tuples strictly
  from our own pinned Tier-0 Taiwan HPLT shards (35 % toned, 25 % partial-tone,
  40 % toneless; eval/dev/holdout sentences and shard `01650` excluded). Each
  row contains the reference sentence and up to 12 lattice-proposed
  alternatives with their `MSTL v2` base scores.
- Fused listwise objective:
  `L = L_fused + lambda_lm * L_lm + alpha_pure * L_pure`, where `L_fused`
  trains the combined score `s_base + w_nn * s_nn` (`w_nn = 0.40`, label
  smoothing `0.04`), `L_pure` trains standalone neural ranking (`alpha_pure =
  0.15`), and `L_lm` anchors causal next-character log-likelihood on the true
  sentence (`lambda_lm = 0.25`).
- 1,000 steps, batch size 64, AdamW cosine LR `1.5e-4 -> 5e-6`, exported to
  per-row int8 `MSNM v1` and repacked into `Resources/word_model.bin`
  (`58,657,484` bytes, +0 B vs `6309a4a`).

Rejected ablations:
- **Training-time distillation from an open 7B causal LLM (Apache-2.0)**: lifted
  formal news (`tw_news` toned `83.0 -> 83.6 %`, `corpus:dev` `95.6 -> 97.8 %`)
  but pulled down colloquial Taiwan text (`tw_chat` `82.2 -> 81.4 %`) and
  `cv-legacy` toneless (`77.2 -> 76.4 %`) due to Mainland-heavy pretraining
  priors and perplexity drift (`50.9 -> 57.6`). Rejected; zero third-party
  teacher weights or outputs are used in the shipped model.
- **Hard-negative oversampling (pure Tier-0, no teacher)**: oversampling hard
  toned misses also skewed posterior calibration on colloquial text (`tw_chat`
  `82.2 -> 81.4 %`). Rejected in favor of the natural corpus distribution.
- **Stronger LM anchor (`lambda_lm = 0.50`, `lr = 8e-5`)**: the causal LM term
  (`~1.98`) swamped the fused contrastive loss (`~0.55`), under-training
  toneless discrimination (`first_choice_eval` `ALL` toneless `78.8 %` vs
  `79.4 %`). Rejected.
- **Weight-space model soups** (averaging contrastive, strong-anchor, and base
  checkpoints): slightly trailed the single natural-distribution checkpoint.
  Rejected.

## Forgiving input (wrong-key recovery, partial-tone, toneless) and lattice speedups (2026-12-13)

Hypothesis: under sloppy input (single-key typos, partial tones, toneless),
four core bottlenecks limited first-choice accuracy:
1. `repairs` checked `scored.list.items.len == 0` instead of whether a
   zero-correction option existed, so a wrong-tone fallback (`correction = 1`)
   suppressed key-edit repairs on invalid syllables, while deleting `index == 0`
   of a tone-terminated run could eat a standalone syllable at the start of a
   partial-tone split.
2. `repairComplete` collapsed invalid 2–3 key typos that split into two valid
   1-key syllables, dropping atomic single-syllable repairs (`u-6` -> `延`,
   `sum3` -> `你`).
3. `recover()` candidates were never rescored by `rerankTrigrams` or
   `rerankNeural` and were always clamped below `best_clean - 1e-3`, so a
   one-key typo that accidentally spelled valid nonsense syllables could never
   reach top-1 even when the language models overwhelmingly favored the
   repaired sentence (`25.9 %` top-1 on single-key substitution on our
   1,500-sentence public dev set).
4. Clean toneless recall was capped at 4 options per syllable, and single-char
   runs before `.latin` (`先backup`) could be flipped by digit-dominated
   `<latin>` training prefixes (`限100`) inside `rerankNeural`.

Changes (`core-zig/src/{lexicon.zig,candidate.zig,dev.zig}`,
`core-zig/src/tests/recovery_test.zig`):
- **3A (`repairs`)**: gate edit repairs on `clean_empty` (no zero-correction
  option) while keeping `no_base` for brute-force insertion and
  `slotCompletions`; when `!no_base and clean_empty`, price edits above
  wrong-tone (`neighbor_cost = 6.5`, `swap_cost = 6.0` vs tone `5.0`) so
  wrong-tone remains preferred unless edit context wins; raise `del_cost = 8`
  when deleting `index == 0` of a tone-terminated run whose leading key is a
  valid syllable.
- **3B (`repairComplete`)**: keep atomic single-syllable repairs alongside
  multi-syllable splits for `keys.len <= 3`.
- **3C (Calibrated LM-backed recovery promotion)**: add `Candidate.promotable`
  (padding bit, 0 extra bytes) and `Lexicon.recover_promote_margin = 5.0`
  (`MISSTYPE_RECOVER_PROMOTE_MARGIN`). With a word model and `split.len >= 3`,
  same-length 1-repair recovery candidates are rescored through both
  `rerankTrigrams` and `rerankNeural` (`promo_min_score = top_score - 2.0`),
  then `finalizeRecovered()` promotes a candidate only if `score - margin >
  best_clean` (`margin = 5.0` toned, `9.0` when any syllable is toneless), else
  clamps it below `best_clean - 1e-3`.
- **3D (Toneless recall + mixed `<latin>` guard)**: raise
  `decode_clean_toneless_cap` from `4` to `6` (kept at `4` inside `recover()`,
  configurable via `MISSTYPE_TONELESS_CAP`), and guard 1-syllable runs in
  `rerankNeural` when `before != .word and after != .punct`.
- **Bit-identical lattice speedups**: `PinLookup` fast flags (`has_plain_keys`,
  `has_non_positional_at`, `max_at_offset`, `any_active`) for `span_no_boost`
  pruning and unsettled-tail fast skips; monotonic entry upper-bound `break`;
  hoisted `entry_ceiling` with descending-prefix `break`; `hasChildren` skip in
  `decodeOptions`; `O(1)` `!fuzzy` fast path in `segmentations()`.

Rejected ideas:
- Per-`Merger` `alt_cache` in `lexicon.zig`: added +1.7 MB footprint and
  +0.09 ms p95 from arena duping/hashing; reverted.
- Extending the `del_cost = 8` guard to 2+1 partial-tone splits: broke
  punctuation-dismissal recovery (`jit4` -> `握到了。`); reverted.

Combined Step 1 + 2 + 3 measurements vs `6309a4a` (ReleaseFast, Apple M3,
`MISSTYPE_RESOURCES`, `MISSTYPE_WORD_LM`, `MISSTYPE_WORD_LM_WEIGHT=0.5`,
offline, deterministic, no LLM):

| Metric | Baseline (`6309a4a`) | Final (`exp/climb-ranking-2`) | Delta |
|---|---:|---:|---:|
| `Resources/word_model.bin` on disk | 58.66 MB | **58.66 MB** | +0 B |
| `first_choice_eval` `ALL` toned / toneless | 90.7 / 78.3 % | **91.0 / 79.4 %** | +0.3 / +1.1 pp |
| `first_choice_eval` `corpus:dev` toned / toneless | 95.6 / 91.2 % | **97.3 / 93.8 %** | +1.7 / +2.6 pp |
| `first_choice_eval` `corpus:holdout` toned / toneless | 95.3 / 87.3 % | **96.2 / 88.6 %** | +0.9 / +1.3 pp |
| `first_choice_eval` `cv-legacy` toned / toneless | 89.6 / 75.8 % | **89.7 / 76.8 %** | +0.1 / +1.0 pp |
| Public forgiving dev (1,500 sents) `toned` | 85.7 % | **85.9 %** | +0.2 pp |
| Public forgiving dev `partial_25` (25 % tones dropped) | 72.4 % | **74.0 %** | +1.6 pp |
| Public forgiving dev `toneless` | 68.2 % | **69.9 %** | +1.7 pp |
| Public forgiving dev `typo_sub1` (1 wrong key, sent / char) | 25.9 / 79.6 % | **73.4 / 95.9 %** | +47.5 / +16.3 pp |
| Public forgiving dev `typo_mixed1` (1 mixed typo, sent / char) | 50.3 / 86.3 % | **74.4 / 95.5 %** | +24.1 / +9.2 pp |
| Public forgiving dev `typo_tone1` (1 wrong tone, @1 / @5) | 77.3 / 89.4 % | **77.1 / 89.7 %** | -0.2 / +0.3 pp |
| `typing_eval` `zh \| dev` exact / picks / fix / unreach | 83.6 % / 1.36 / 0.36 / 7.8 % | **86.8 % / 0.91 / 0.25 / 7.3 %** | +3.2 pp / -0.45 picks |
| `typing_eval` `zh \| holdout` exact / picks / fix / unreach | 82.9 % / 1.64 / 0.41 / 7.2 % | **85.2 % / 1.33 / 0.33 / 6.6 %** | +2.3 pp / -0.31 picks |
| `typing_eval` `zh \| clean` / `clean-partial` / `clean-toneless` | 95.2 / 92.4 / 88.2 % | **96.7 / 93.9 / 90.5 %** | +1.5 / +1.5 / +2.3 pp |
| `typing_eval` `zh \| average` / `partial-tones` / `toneless` / `sloppy` | 83.2 / 78.5 / 76.7 / 50.2 % | **89.2 / 82.1 / 79.8 / 53.5 %** | +6.0 / +3.6 / +3.1 / +3.3 pp |
| `typing_eval` `ALL \| mixed-dev` / `mixed-holdout` | 62.3 / 56.7 % | **62.4 / 56.8 %** | +0.1 / +0.1 pp |
| `typing_eval` picks delta (12,600 cases, with LM) | — | **259 FEWER / 9 MORE** | 28.8:1 ratio |
| `typing_eval` picks delta (12,600 cases, no LM) | — | **44 FEWER / 13 MORE** | `zh \| average` +2.1 pp |
| Interleaved A/B `bench_zh` p95 (mixed off / on, ms) | 1.458 / 1.463 | **1.381 / 1.402** | -5.3 / -4.2 % |
| Interleaved A/B `bench_zh` peak fp (mixed off / on) | 48.00 / 49.16 MB | **26.73 / 26.27 MB** | -44.3 / -46.6 % |
| Standalone idle `bench_zh` peak fp (mixed off / on) | 45.09 / 74.14 MB | **26.58 / 27.56 MB** | -41.1 / -62.8 % |
| `MisstypeIME --session-trace` 28-key / 40-key toneless fp | 27.14 / 37.03 MB | **19.55 / 19.75 MB** | -28.0 / -46.7 % |
| C ABI `replay` (`conformance.txt`) peak fp | 28.11 MB | **22.58 MB** | -19.7 % |

Golden files (`parity.tsv.gz`, `replay_{100,400}_{1,487}.txt.gz`; `decode.tsv`
unchanged) and `tools/baseline/typing_eval.json` were regenerated and reviewed;
`recovery_test.zig` adds regression coverage for all three forgiving-input
repairs (338/338 `zig build test` pass). Offline, deterministic, no LLM.

## Taiwan CC BY 4.0 corpus n-gram interpolation under `MSNM v1` (2026-12-13)

Hypothesis: interpolating Taiwan-specific CC BY 4.0 unigram/bigram corpus
statistics (government press releases, Legislative Yuan gazettes, court rulings,
law database, PTT, Plurk, zh-TW Wikipedia) mixed 70/30 with libchewing's CC BY
4.0 `static_lm.arpa` into `MSTL v2`'s unigram and bigram tables—while keeping
the exact 153,491-word vocabulary, 8,000,000-bigram budget, 2,500,000 trigrams,
and embedded 3.65 MB int8 `MSNM v1` reranker—improves top-16 candidate recall
and first-choice ranking at zero size, memory, or latency cost.

Gate 1 (oracle recall on `first_choice_eval`, `fbcdd12` baseline, ReleaseFast,
full `MSTL v2 + MSNM v1` at `w_lm = 0.5`; `@32` measured with a temporary
`beam_width = 32` build):
- **Toned**: `ALL` (n=2,462) `@1 = 91.02 %`, `@4 = 96.51 %`, `@16 = 98.01 %`
  (`@32 = 98.42 %`); `corpus:dev` `97.35 / 100.00 / 100.00 / 100.00 %`;
  `corpus:holdout` `96.19 / 100.00 / 100.00 / 100.00 %`; `cv-legacy`
  `89.70 / 95.70 / 97.55 / 98.05 %`.
- **Toneless**: `ALL` `@1 = 79.45 %`, `@4 = 89.07 %`, `@16 = 93.38 %`
  (`@32 = 95.04 %`); `corpus:dev` `93.81 / 98.67 / 100.00 / 100.00 %`;
  `corpus:holdout` `88.56 / 97.88 / 99.58 / 99.58 %`; `cv-legacy`
  `76.75 / 86.95 / 91.90 / 93.95 %`.
- Verdict: **PASS** — toneless recall@16 sits at `91.90 %` on `cv-legacy` /
  `93.38 %` overall (well below 99 %), and `MSTL v2` supplies ~58 % of the
  fused score before `MSNM v1`.

Method (`tools/mix_word_lm.py`, run with `python3 -I`; attribution in
`THIRD_PARTY_NOTICES.md` and `third_party/`):
- Strictly uses CC BY 4.0 aggregate count tables (`all-c4.tsv`, `start-*.tsv`,
  `end-*.tsv`) and CC BY 4.0 `static_lm.arpa`; never ingests LGPL word lists or
  CC BY-ND readings. Every token is mapped strictly by FNV-1a 64-bit hash onto
  our existing 153,491-word `MSTL v2` vocabulary (105,509 unigrams and
  10,116,020 raw>=2 bigrams matched from the Taiwan stats; 84,650 unigrams and
  1,418,566 bigrams from `static_lm.arpa`).
- Balanced Taiwan register weights (~26 % Plurk, ~35 % PTT, ~16 % LY,
  ~16 % News+Press, ~6 % Wiki, ~1 % Law/Judicial) blended 70/30 with
  `static_lm.arpa`, Kneser-Ney continuation unigrams, scale-invariant absolute
  discounting (`D = 0.75`), `min_raw = 5` (keeping BOS/EOS tables and full
  weighted row denominators), linear interpolation `alpha = 0.50` (unigrams,
  strictly over words with `u_E > 0` so unattested lexicon phrases and special
  tokens keep exact base mass) and `beta = 0.35` (bigrams, keeping `<latin>`
  and `<unk>` transitions untouched and pinning `<latin>` pairs from the 8M
  gain-ranked pruning budget).
- Exact same file size (`58,657,484` bytes, +0 B), exact same `MSNM v1`
  trailer, zero Zig core changes.

Rejected ablations (dev/holdout only):
- **Joint-probability and log-linear bigram mixing**: both regressed toneless
  first-choice accuracy (`-0.57` to `-0.85 pp`, McNemar `p = 0.029`).
- **True unigram denominator `max(ck_uni, row_wc)`**: over-discounted `d_ck`
  due to OOV followers and punctuation boundaries, hurting toneless (`-0.12` to
  `-0.28 pp`).
- **Unweighted / natural source weights (Plurk=1x)**: lost colloquial Taiwan
  gains (`typing_eval` `80 FEWER / 107 MORE`, `zh | toneless -0.4 pp`,
  `mixed-holdout -0.7 pp`).
- **Dropping BOS/EOS (`start-*.tsv`, `end-*.tsv`)**: lost `-0.25 pp` toneless.
- **No `min_raw` floor (`min_raw = 2`) or low `beta = 0.10..0.25`**: low-count
  Plurk pairs multiplied by 4–10x spiked above backoff (`傳給 -> 我媽` raw=3),
  hurting `mixed-dev` (`-1.2 pp`); raising `min_raw = 5` removed those spikes
  while keeping the full colloquial lift, whereas `min_raw >= 8`, two-tier
  `beta_new <= 0.15`, or tight trust-region clipping (`tau <= 2.0`) over-pruned
  tail bigrams and regressed `zh | toneless` (`-0.4` to `-0.8 pp`).

Measurements vs `fbcdd12` (ReleaseFast, Apple M3, `MISSTYPE_RESOURCES`,
`MISSTYPE_WORD_LM`, `MISSTYPE_WORD_LM_WEIGHT=0.5`, offline, deterministic,
no LLM):

| Metric | Baseline (`fbcdd12`) | Final (`exp/climb-ranking-3`) | Delta |
|---|---:|---:|---:|
| `Resources/word_model.bin` on disk | 58,657,484 B | **58,657,484 B** | +0 B |
| `first_choice_eval` `ALL` toned (`@1 / @4 / @8 / @16`) | 91.02 / 96.51 / 97.28 / 98.01 % | **91.31 / 96.83 / 97.36 / 98.05 %** | +0.28 / +0.32 / +0.08 / +0.04 pp (17W/10L, p=0.248) |
| `first_choice_eval` `ALL` toneless (`@1 / @4 / @8 / @16`) | 79.45 / 89.07 / 91.75 / 93.38 % | **79.61 / 89.24 / 92.20 / 93.50 %** | +0.16 / +0.16 / +0.45 / +0.12 pp (28W/24L, p=0.678) |
| `first_choice_eval` `corpus:dev` toned / toneless (`@1`) | 97.35 / 93.81 % | **98.23 / 95.13 %** | +0.88 / +1.33 pp |
| `first_choice_eval` `corpus:holdout` toned / toneless (`@1`) | 96.19 / 88.56 % | **97.03 / 88.56 %** | +0.85 / 0.00 pp (char +0.15 / +0.07 pp) |
| `first_choice_eval` `cv-legacy` toned / toneless (`@1`) | 89.70 / 76.75 % | **89.85 / 76.80 %** | +0.15 / +0.05 pp (`@8` +0.10 / +0.55 pp) |
| `first_choice_eval` MSTL-only (`w_nn=0`) `ALL` toned / toneless | 88.99 / 76.24 % | **89.36 / 76.89 %** | +0.37 / +0.65 pp (toneless 46W/30L, p=0.085) |
| Seeded forgiving eval (1,462 sents) `toned` / `partial_25` / `toneless` | 92.41 / 90.01 / 82.42 % | **92.89 / 90.56 / 82.83 %** | +0.48 / +0.55 / +0.41 pp |
| Seeded forgiving eval `typo_sub1` / `typo_mixed1` / `typo_tone1` (`@1`) | 63.27 / 72.23 / 83.58 % | **64.09 / 72.44 / 83.86 %** | +0.82 / +0.21 / +0.28 pp |
| `typing_eval` `zh \| dev` / `holdout` exact % (with LM) | 86.8 / 85.2 % | **87.5 / 85.8 %** | +0.7 / +0.6 pp |
| `typing_eval` `zh \| clean` / `clean-partial` / `clean-toneless` | 96.7 / 93.9 / 90.5 % | **97.3 / 95.0 / 90.9 %** | +0.6 / +1.1 / +0.4 pp |
| `typing_eval` `zh \| average` / `partial-tones` / `toneless` / `sloppy` | 89.2 / 82.1 / 79.8 / 53.5 % | **89.8 / 82.9 / 80.1 / 54.1 %** | +0.6 / +0.8 / +0.3 / +0.6 pp |
| `typing_eval` `mixed:no-switch` `mixed-dev` / `mixed-holdout` (CER) | 74.4 / 70.6 % (7.31 / 8.84 %) | **74.3 / 70.6 % (6.91 / 8.94 %)** | -0.1 / 0.0 pp (dev CER -0.40 pp) |
| `typing_eval` `ALL \| mixed-dev` / `mixed-holdout` | 62.4 / 56.6 % | **61.7 / 56.7 %** | -0.7 / +0.1 pp (dev CER -0.1 pp) |
| `typing_eval` picks delta (12,600 cases, with LM / no LM) | — | **120 FEWER / 69 MORE** (LM); **0 / 0** (no LM) | +51 net fewer-pick cases |
| Interleaved A/B `bench_zh` p50 / p95 / p99 (mixed off, ms) | 0.140 / 1.309 / 2.090 | **0.138 / 1.305 / 2.062** | -0.004 ms p95 |
| Interleaved A/B `bench_zh` p50 / p95 / p99 (mixed on, ms) | 0.150 / 1.621 / 4.298 | **0.149 / 1.625 / 4.353** | +0.004 ms p95 (noise) |
| Interleaved A/B `bench_zh` peak fp (mixed off / on, MB) | 27.00 / 34.28 | **26.97 / 35.31** (rep2: 34.80 vs 34.91) | -0.03 MB mixed off |

Verification: `zig build test` passes, golden gates (`compare.sh`, `parity.sh`,
`replay.sh`) MATCH with zero changes, `swift test` 9/9 pass, Python unittest
94/94 pass, `typing_eval --baseline tools/baseline/typing_eval.json` (no LM)
0 FEWER / 0 MORE. Offline, deterministic, no LLM.

## Where the next sentence gain might come from (2026-12-14)

Research only, on `cdee2a3`. No shipped model, runtime or defaults changed.
Hypotheses for a small falsification run were that scoring 16 within 8 nats
would buy ≥0.5 pp at first choice, and that a bigger student could recover
the cost of pruning. Both failed here. The strongest signal was the change
in which of the **already close** alternatives an offline teacher preferred.

### Recoverable errors

ReleaseFast on Apple Silicon, model weight 0.5, offline. Strict ranks on
226 dev + 236 holdout + 2,000 cv-legacy sentences per mode. The full
returned list can exceed 16 through recovery. Six toneless targets past
rank 16 explain the difference from the tool's @N. Of 214 / 502 first-choice
misses, 166 / 342 had rank 2–16. Rank 2 alone accounted for 104 / 148,
ranks 2–4 for 136 / 237. Regardless of segmentation, 139 / 223 differed
at just one character.

Each column below is toned / toneless. Categories are exclusive, evaluated
in table order using both actual Zig alignments. Same keys without repairs
are a proxy for homophones, including tone collisions on bare input.

| First applicable difference | Dev | Holdout | CV | All | Capacity to test |
|---|---:|---:|---:|---:|---|
| Length | 0/0 | 0/2 | 0/7 | 0/9 | Syllable split and edit likelihood |
| Only 臺/台 | 0/0 | 0/0 | 17/23 | 17/23 | Local orthography preference |
| Only pronouns | 2/1 | 1/0 | 21/19 | 24/20 | Referent or user preference, often ambiguous |
| Only 的/得/地 or 在/再 | 0/1 | 1/4 | 4/4 | 5/9 | Short grammatical context |
| Different word boundaries | 0/3 | 1/4 | 44/64 | 45/71 | Joint word and character evidence across the split |
| Same boundaries, one character, zero repairs | 2/4 | 4/11 | 55/123 | 61/138 | Local contrastive scoring with right context |
| Same boundaries, one character with repair | 0/0 | 0/0 | 6/1 | 6/1 | Relative edit and LM costs |
| Other same-boundary substitutions | 0/2 | 0/5 | 8/64 | 8/71 | Whole-word alternatives and phrase coverage |
| Total | 4/11 | 7/26 | 155/305 | 166/342 | |

Two overlapping diagnostics keep the structural labels separate from
inferences about the cause.

* Manual review identified at least 20 / 32 changes in names (places,
  people, titles, historical names, excluding pure 臺/台). These are
  candidates for named-phrase priors. Presence at rank 2–16 proves the
  string was available, but says little about its availability as one token.
* Of the 61 / 138 clean single substitutions, 36 / 82 had context beyond
  two words either side. Cropping the input to that window left the wrong
  alternative ahead in 34 / 79, reversed the pair in 2 / 2 and lost one
  member in 0 / 1. Cropping changes sentence boundaries too. This tests
  current sensitivity, and cannot establish how many require distant clues.

### Resource and quality screen

Every accuracy cell is strict @1 / @4 / @16 in percent. Bytes include the
neural trailer. The short timing screen replayed every 11th line starting at
zero of the existing synthetic `bench_zh.tsv` (SHA-256 prefix `b402dddbc860b`),
220 sessions, 3,859 keys, mixed off, fresh process per run. Forward and
reverse order, baseline at both ends. Peak is the largest macOS
`/usr/bin/time -l` peak memory footprint in decimal MB, p95 is the median
of run p95s from `--session-batch -` per-key ms. Baseline p95 ranged from
1.396 to 1.686 ms. Small differences here are inconclusive. The 7B teacher
is a separate offline diagnostic and has no deployable per-key measurement.

| Probe | Toned | Toneless | Bytes | Peak MB | p95 ms |
|---|---|---|---:|---:|---:|
| Base, 8M / 2.5M | 91.31 / 96.83 / 98.05 | 79.61 / 89.24 / 93.50 | 58,657,484 | 27.56 | 1.429 |
| Neural weight 0 | 89.36 / 96.55 / 98.05 | 76.89 / 88.95 / 93.50 | 58,657,484 | 26.15 | 1.425 |
| Neural weight 0.8 | 91.06 / 96.63 / 98.05 | 79.29 / 88.51 / 93.50 | 58,657,484 | 27.02 | 1.470 |
| Cap 16, margin 8 | 91.35 / 96.99 / 98.05 | 79.61 / 89.68 / 93.70 | 58,657,484 | 26.59 | 1.503 |
| Cap 3, margin 2 | 91.10 / 96.51 / 98.05 | 79.41 / 88.63 / 93.50 | 58,657,484 | 27.67 | 1.518 |
| Label-only continuation | 91.31 / 96.87 / 98.05 | 80.02 / 89.32 / 93.50 | 58,657,484 | 26.98 | 1.424 |
| Distilled continuation | 91.27 / 96.87 / 98.05 | 80.06 / 89.36 / 93.50 | 58,657,484 | 26.54 | 1.495 |
| 8M / 2M | 91.15 / 96.87 / 98.05 | 79.49 / 89.28 / 93.50 | 55,603,228 | 26.98 | 1.452 |
| 8M / 1M | 91.31 / 96.71 / 98.05 | 79.24 / 88.91 / 93.50 | 48,187,636 | 27.25 | 1.443 |
| 7M / 1.75M | 91.02 / 96.71 / 98.01 | 79.16 / 88.95 / 93.46 | 49,847,540 | 27.00 | 1.472 |
| 5M / 1.25M | 90.41 / 96.30 / 97.93 | 78.11 / 88.67 / 93.22 | 38,137,052 | 27.07 | 1.500 |
| 3M / 0.75M | 90.25 / 96.02 / 97.77 | 77.29 / 88.10 / 92.93 | 26,156,972 | 26.79 | 1.452 |
| 2M / 0.5M | 90.01 / 95.86 / 97.73 | 76.52 / 86.88 / 92.28 | 20,035,772 | 26.48 | 1.422 |
| 7M / 1.75M + grown | 90.74 / 96.71 / 98.01 | 79.20 / 88.83 / 93.46 | 53,830,900 | 27.08 | 1.618 |
| 3M / 0.75M + grown | 90.09 / 96.06 / 97.77 | 77.86 / 87.77 / 92.93 | 30,140,332 | 26.53 | 1.612 |
| Compact combination | 91.10 / 96.67 / 98.05 | 79.85 / 88.79 / 93.50 | 55,603,228 | 26.90 | 1.466 |
| Offline teacher on base lists | 92.12 / 96.83 / 98.05 | 83.02 / 89.64 / 93.50 | training only | — | — |

### What to spend the next training run on

1. **Close alternatives at fixed cost.** Production scores up to five clean
   candidates within 3.2 nats, plus eligible recovery paths. With a cached
   Apache-2.0 Qwen2.5-7B-4bit teacher (MLX snapshot `fd815ff0a73b`), add
   0.5 times the log probability of the sentence plus 。 after 臺灣： to the
   final score. Reorder only eligible slots among the first five within 3.2,
   same length and repair count as the winner. Across 3,305 distinct scored
   strings this fixed 35 and broke 15 toned, fixed 108 and broke 24 toneless.
   This is an offline signal. Teacher pretraining overlap with public text
   is unknown. No teacher output on evaluation rows went into training.
2. **Keep the bigram search, trim trigrams first.** The pruning probe
   approximates frequency by model probability and ranks direct masses by
   expected log gain over backoff, preserving Latin bigrams. It recomputes
   backoff and removes empty contexts. Keeping all bigrams and 1M trigrams
   saved 10.47 MB at a cost of 0 / 0.37 pp. Reducing both to 3M / 0.75M
   saved 32.50 MB but cost 1.06 / 2.32 pp. A smaller mapped file cut RSS
   (87.79 to 54.53 MB in the latter screen) with little footprint benefit.
   At 3M / 0.75M, spending 3.98 MB more on the grown student recovered
   0.57 pp toneless at +0.16 ms p95 and lost another 0.16 pp toned. It
   would need substantially more training to judge its eventual accuracy.
3. **Defer wider scoring.** At cap 16 and margin 8 the first-choice
   changes were 1 win / 0 losses toned and 1 / 1 toneless. Toneless @4
   and @16 did improve. This changes the final scoring budget only.
   Promotable repairs can come from outside 16. Scoring partial paths
   inside the search remains untested.

Training was local with cached MLX 0.32.5, mlx-lm 0.32.2 and Python 3.12.
The shipped step-1000 float checkpoint (SHA-256 prefix `d58b103ebce3`,
matching int8 export `b49a114a4727`) and 12k training-only teacher lists
(`cc70a90d4a57`, earlier Tier-0 run, document-start scoring without the
Taiwan prefix) were available. These lists predate the latest interpolation.
After exclusions, length ≤15, at most three candidates, teacher argmax
matching the reference, 7,565 rows remained. Each run sampled identical
batches, seed 42, 128 steps × 32, AdamW 2e-5, fused listwise cross-entropy.
The control used hard labels on this same teacher-filtered sample.
Distillation mixed in 40% teacher probabilities at temperature 1.5. The
grown run expanded four layers to eight and FF 640 to 1024, retaining
old weights and zeroing added residual outputs. All exports were per-row
int8. The two small continuations differ by just one correct sentence per
mode. A gain from the soft labels is unproven.

**Next falsifiable trial.** Mine 100k fresh top pairs on excluded-from-eval
Taiwan training clauses with the current base and neural gates. Score both
with the same Taiwan-prefixed teacher as the diagnostic. Include agreements
and disagreements, keep natural mode frequencies, and record teacher false
promotions. Train the existing four-layer model to predict the teacher's
change in pair margin, with a hard-label control, a causal LM anchor and
identical batch order. First require a gain on held-back training shards
over that control. Transferring a quarter to half of the diagnostic net
gain would mean +0.2–0.4 pp toned and +0.85–1.7 pp toneless at fixed
inference cost. This is a planning target, with zero transfer plausible.
Then try removing low-gain trigram contexts and skipping confident calls
separately. Require paired full replays, no recovery losses and lower
footprint and latency before considering adoption.

### Compact combination and replay

The compact run used 8M / 2M, the small distilled continuation, cap 4,
margin 2.6. It fixed 7 and broke 12 toned, fixed 21 and broke 15 toneless.
On all 2,420 synthetic sessions (42,620 keys, one serial pass per setting)
mixed-off p95 was 1.342 → 1.373 ms and peak footprint 28.98 → 29.67 MB.
Mixed-on p95 was 2.506 → 1.796 ms and footprint 36.16 → 36.39 MB. The
mixed-on baseline was unusually slow, so no speedup claim. Reject.

`typo_reach.py --words 400` had zero reachability flips in 2,800 cases.
`probe_forgiving.py` reuses the earlier public development edit generator
on the 462 corpus sentences plus first 1,000 cv-legacy rows, seed 42.
This variant keeps 25% of tones in partial input. The exact December 13
1,462-row noise generator was unavailable, so compare only within this run.
First choices correct out of 1,462 were 1,358 → 1,354 toned, 1,253 → 1,252
partial, 1,211 → 1,212 toneless, 1,189 → 1,184 neighbor substitutions,
1,190 → 1,187 mixed edits and 1,225 → 1,222 wrong tones.

Full `typing_eval.py` with the model, 12,600 cases, had 34 newly exact
and 95 newly wrong, 37 fewer-pick / 99 more-pick cases, 4 newly reachable
and 3 newly unreachable. Chinese dev / holdout fell from 87.5 / 85.8 to
87.4 / 85.3%, clean-toneless from 90.9 to 90.7%, toneless from 80.1 to
80.0%, partial-tones from 82.9 to 81.9%.

Reproduce with the pinned lexicon and English TSVs, local phrases and place
names in `.cache/res`, and the usual local cv-legacy source. Model generation
requires NumPy. The last commands also require MLX and the local training
inputs above, which stay outside Git. Substitute the local paths in the
environment. The baseline and pruning probes need no training data.

```sh
script/require_lfs.sh
(cd core-zig && "$(../script/zig/bootstrap.sh)" build dev -Doptimize=ReleaseFast)
export MISSTYPE_RESOURCES="$PWD/.cache/res" MISSTYPE_WORD_LM_WEIGHT=0.5
export MISSTYPE_WORD_LM="$PWD/Resources/word_model.bin"
python3 tools/first_choice_eval.py --save .cache/base.json
python3 tools/probe_ranking.py .cache/base.json --dump .cache/nbest
python3 tools/probe_forgiving.py
MISSTYPE_NEURAL_MARGIN=8 MISSTYPE_NEURAL_MAX_CANDS=16 \
  python3 tools/first_choice_eval.py --save .cache/wide.json
python3 tools/probe_prune.py .cache/p3.bin 3000000 750000
MISSTYPE_WORD_LM="$PWD/.cache/p3.bin" python3 tools/first_choice_eval.py --save .cache/p3.json
python3 tools/probe_ranking.py .cache/base.json --compare .cache/wide.json .cache/p3.json
python3 tools/nbest_rerank.py exclude --out .cache/exclude.txt
HF_HUB_OFFLINE=1 python3 tools/probe_teacher.py "$SNAPSHOT" .cache/base.json .cache/nbest
python3 tools/probe_distill.py "$CHECKPOINT" "$VOCAB" "$TEACHER_TSV" .cache/exclude.txt .cache
python3 tools/probe_prune.py .cache/compact.bin 8000000 2000000 --neural .cache/kd.msnm
export MISSTYPE_WORD_LM="$PWD/.cache/compact.bin"
export MISSTYPE_NEURAL_MAX_CANDS=4 MISSTYPE_NEURAL_MARGIN=2.6
python3 tools/first_choice_eval.py --save .cache/compact.json
python3 tools/probe_forgiving.py
```


## Toneless-first distillation into `MSNM v1` (2026-12-14)

Hypothesis: mining ~100k fresh in-gate close-candidate lists from pure Tier-0
Taiwan training clauses under the current interpolated `MSTL v2 + MSNM v1`
decoder (weighted >2:1 toneless over toned, including partial-tone input,
preserving all shipped misses, false promotions, and teacher disagreements),
scoring them offline with the Taiwan-anchored Apache-2.0 Qwen2.5-7B-4bit
teacher (`ln P_7B(candidate + "。" | "臺灣：")`), and training the exact same
3.65 MB int8 4-layer `MSNM v1` student for thousands of steps with listwise
KD + MWER + a pure Tier-0 causal LM anchor can recover >=1.0 pp toneless
accuracy at zero size, memory, or latency cost—and beat a step-matched
hard-label control.

### Data mining and strict exclusion (`tools/distill_mine.py`)

- Source: 16 pure Tier-0 native Taiwan HPLT shards (`t0_01460`..`t0_01630` for
  training; disjoint shard `t0_01640` held back as a natural-distribution
  validation set). Clause lengths 4–15 pure Han characters.
- Exclusions: built from `tools/eval/typing_corpus.tsv` (556 sentences),
  `tools/cursor_replay.py` (80 sentences), all rows of Common Voice
  `validated_sentences.tsv` (20,786 sentences, covering `cv-legacy` and
  `external_v1`), and the prior `exclude.txt` (3,494 runs): 23,939 exact
  strings, 37,131 8-character sliding-window substrings, and 6,442 6–7
  character substrings. Both reference text and every candidate string in
  every mined N-best list were filtered (1,700 exact, 195 8-gram, 401
  6–7-char, and 23 candidate-level rejections; 498 cross-shard/val-overlap
  deduplications). Independent post-mine audit confirmed **0 exact hits and
  0 8-character overlaps** across all 262,765 training candidate slots vs all
  2,556 evaluation texts (3,408 8-grams).
- Two-pass mining on 450,000 decoded training clauses (175,448 in-gate where
  `rerankNeural` fires on >=2 clean candidates within 3.2 nats, top-5) kept
  105,944 unique lists (first 100,000 teacher-scored):
  - **100,000 training lists**: 55,105 toneless (55.1 %), 25,381 partial-tone
    (25.4 %, 15–55 % tones kept), 19,514 toned (19.5 %); **toneless:toned =
    2.82:1**; includes 35,449 shipped misses (4,500+ neural false promotions
    where base was right and shipped MSNM v1 was wrong) and 20,811 pure
    teacher disagreements (all retained).
  - **4,209 natural held-back validation lists** (`t0_01640`, un-oversampled):
    2,472 toneless, 1,083 partial-tone, 654 toned; 905 shipped misses, 127
    false promotions.

### Offline 7B teacher scoring (`tools/distill_teacher.py`)

- Local cached Apache-2.0 `mlx-community/Qwen2.5-7B-4bit` snapshot
  `fd815ff0a73b` (`HF_HUB_OFFLINE=1`, training time only, never shipped).
- Compiled fixed-shape (`N=96`) packed prefix-trie scorer with precomputed
  `"臺灣："` KV cache (verified `mean_diff = 0.011` nats vs standard forward,
  8.9 lists/s, 22.0 cand/s, 92 % fill; 262,091 unique strings scored).
- On the 4,209 natural held-back validation lists, `base + 0.50 * teacher`
  lifted accuracy over shipped `MSTL v2 + MSNM v1` from 81.50 -> 86.24 %
  toned (+4.74 pp), 77.01 -> 84.86 % partial (+7.85 pp), and 78.36 -> 84.51 %
  toneless (+6.15 pp); ensembling the frozen shipped Taiwan student with the
  teacher (`base + s_old + 0.80 * teacher`) reached 87.46 / 85.96 / 84.99 %.

### Training recipe and student vs control (`tools/distill_train.py`)

- Architecture: exact `MSNM v1` (`vocab=4608, d=256, L=4, H=4, ff=640`,
  3,651,092 bytes per-row int8), initialized from the shipped float checkpoint
  (`char_lm_v2f_step1000.safetensors`, SHA-256 prefix `d58b103ebce3`).
- Key findings across ablations (all evaluated at exact production
  `w_nn = 0.40`):
  - High LR (`1.5e-4`) or weak LM anchor (`lambda_lm = 0.25`) drifted
    perplexity (`55.4 -> 66.5`), hurting toned (`-0.49 pp`).
  - High soft-KD weight (`beta_kd = 0.80–0.90`) prevented oversampled-miss
    pronoun collapse (`他 -> 她`) and kept `lm_ppl` tight (`55.5–56.7`),
    reaching `+0.89–0.93 pp` toneless (`p = 0.0005–0.0008`), while pure
    hard-label controls overfitted oversampled misses (crashing `corpus:dev`
    toned by `-3.5 to -4.0 pp` and `mixed-holdout` by `-1.7 pp`).
  - **Final winning recipe (`exp7_distill`, 4,500 steps, batch 64, AdamW
    cosine `7e-5 -> 3e-6`, warmup 250, seed 42)**: balanced ensemble-teacher
    listwise KD (`beta_kd = 0.45`, `F_T = s_base + 0.45 * s_old + 0.55 * t`,
    `temp_fused = 1.25`), MWER (`alpha_mwer = 0.25`), 50/50 pure listwise
    KD + CE (`alpha_pure = 0.30, temp_pure = 1.8`), Tier-0 causal LM anchor
    (`lambda_lm = 0.35`, keeping `lm_ppl = 56.07` vs baseline `55.43`), and
    slight margin calibration (`w_nn_train = 0.36, w_eos_train = 0.14` for
    runtime `0.40 / 0.15`). Step 3,000 packed into `Resources/word_model.bin`
    via `tools/trigram_lm.py pack`.
- Learning curves (`.cache/exp7_distill_curve.jsonl` vs matched
  `.cache/exp7_control_curve.jsonl`, identical data, batch order, LR, MWER,
  and LM anchor):
  - On held-back shard `t0_01640`, both climbed smoothly from step 0
    (`78.12 %`, `ppl = 55.43`): at step 3,000, `distill` reached `79.16 %`
    with `val_kl = 0.2834` and tight `lm_ppl = 56.07`, whereas `control`
    drifted to `lm_ppl = 58.19` (`58.89` at step 4,500) with higher `val_kl =
    0.2975`.
  - On real evaluation (`first_choice_eval` ALL at `w_nn = 0.40`, and
    `typing_eval` 12,600 cases), `exp7_distill` decisively beat `exp7_control`:
    - `first_choice_eval` ALL (step 3,000): `distill` `91.51 %` toned /
      `80.79 %` toneless (`37W/8L`, 4.63:1 ratio, `p = 0.000015`) vs `control`
      `91.15 %` toned (`-0.36 pp` vs student) / `80.75 %` toneless (`49W/21L`,
      2.33:1 ratio; `corpus:dev` collapsed `98.2 -> 94.7 %` toned and
      `95.1 -> 92.9 %` toneless due to `他 -> 她` prior shift).
    - `typing_eval` (12,600 cases, with LM): `distill` **75 FEWER / 44 MORE**
      picks (net `+31`, exact `+65/-43`, `mixed` `0.0` delta) vs `control`
      **115 FEWER / 147 MORE** picks (net `-32`, exact `+109/-145`,
      `zh | dev -1.4 pp`, `ALL | mixed-holdout -1.7 pp`).

### Optional trigram pruning decision

Tested post-hoc trigram pruning (`tools/probe_prune.py`) paired with the
distilled student (`exp7_distill_step3000.msnm`):
- `8M / 2.5M` (58.66 MB, unpruned): `91.51 %` toned / **`80.79 %` toneless**
  (`+1.18 pp`, `37W/8L`, `p = 0.000015`); `typing_eval` **75 FEWER / 44 MORE**,
  `mixed-holdout` `56.7 %` (`0.0`).
- `8M / 2.0M` (55.60 MB, `-3.05 MB`): `91.43 %` toned / `80.63 %` toneless
  (`+1.02 pp`, `36W/11L`, `p = 0.0003`), **but** regressed `typing_eval`
  `mixed-holdout` by `-0.9 pp` (`mixed:no-switch -1.3 pp`) and went net
  negative on picks (`71 FEWER / 73 MORE`).
- `8M / 1.0M` (48.19 MB, `-10.47 MB`): `91.39 %` toned / `80.26 %` toneless
  (`+0.65 pp`, below the `+1.0 pp` target).
- **Verdict**: pruning **not shipped**; keep exact 58,657,484-byte `8M / 2.5M`
  `MSTL v2` with the distilled `MSNM v1` trailer.

### Final measurements (`1569a70` -> `exp/climb-ranking-4`)

ReleaseFast, Apple M3, `MISSTYPE_WORD_LM=Resources/word_model.bin`,
`MISSTYPE_WORD_LM_WEIGHT=0.5`, default `MISSTYPE_RESOURCES`, offline,
deterministic, no runtime LLM:

| Metric | Baseline (`1569a70`) | Distilled (`exp/climb-ranking-4`) | Delta |
|---|---:|---:|---:|
| `Resources/word_model.bin` on disk | 58,657,484 B | **58,657,484 B** | +0 B |
| `first_choice_eval` `ALL` toned (`@1 / @4 / @16`) | 91.31 / 96.83 / 98.05 % | **91.51 / 96.83 / 98.05 %** | +0.20 pp (11W/6L, p=0.332) |
| `first_choice_eval` `ALL` toneless (`@1 / @4 / @16`) | 79.61 / 89.24 / 93.50 % | **80.79 / 89.48 / 93.50 %** | **+1.18 pp** (37W/8L, **p=0.000015**) |
| `first_choice_eval` `corpus:dev` toned / toneless (`@1`) | 98.23 / 95.13 % | **97.79 / 95.58 %** | -0.44 / +0.44 pp |
| `first_choice_eval` `corpus:holdout` toned / toneless (`@1`) | 97.03 / 88.56 % | **96.61 / 91.10 %** | -0.42 / **+2.54 pp** |
| `first_choice_eval` `cv-legacy` toned / toneless (`@1`) | 89.85 / 76.80 % | **90.20 / 77.90 %** | +0.35 / **+1.10 pp** (28W/6L, p=0.0002) |
| `probe_forgiving` (1,462 sents) `toned` / `partial_25` / `toneless` | 1358 / 1253 / 1211 | **1357 / 1259 / 1226** | -1 / +6 / **+15** |
| `probe_forgiving` `typo_sub1` / `typo_mixed1` / `typo_tone1` (`@1`) | 1189 / 1190 / 1225 | **1193 / 1194 / 1227** | +4 / +4 / +2 |
| `typo_reach --words 400` (2,800 cases, 7 classes) | 0/0/0/56/32/112/68 | **0/0/0/56/32/112/68** | 0 flips |
| `typing_eval` `zh \| dev` / `holdout` exact % (picks/100) | 87.5 (0.85) / 85.8 (1.24) | **87.5 (0.82) / 86.3 (1.16)** | +0.0 (-0.03) / **+0.5 (-0.08)** |
| `typing_eval` `zh \| clean-toneless` / `toneless` | 90.9 (1.31) / 80.1 (1.71) | **92.1 (1.07) / 81.1 (1.48)** | **+1.2 (-0.24) / +1.0 (-0.23)** |
| `typing_eval` `zh \| clean-partial-tones` / `partial-tones` | 95.0 (0.67) / 82.9 (1.20) | **95.5 (0.62) / 83.4 (1.13)** | **+0.5 (-0.05) / +0.5 (-0.07)** |
| `typing_eval` `zh \| clean` / `average` / `measured` / `sloppy` | 97.3 / 89.8 / 94.2 / 54.1 % | **96.9 / 89.8 / 94.2 / 54.0 %** | -0.4 / 0.0 / 0.0 / -0.1 pp |
| `typing_eval` `ALL \| mixed-dev` / `mixed-holdout` | 61.7 / 56.7 % | **61.7 / 56.7 %** | 0.0 / 0.0 pp |
| `typing_eval` `mixed:no-switch` `mixed-dev` / `mixed-holdout` | 74.3 / 70.6 % | **74.3 / 70.6 %** | 0.0 / 0.0 pp |
| `typing_eval` picks delta (12,600 cases, with LM / no LM) | — | **75 FEWER / 44 MORE** (LM); **0 / 0** (no LM) | +31 net fewer-pick cases |
| Interleaved A/B `bench_zh` p50 / p95 / p99 (mixed off, 42.6k keys × 3) | 0.1389 / 1.3143 / 2.0564 ms | **0.1376 / 1.3067 / 2.0719 ms** | -0.0076 ms p95 |
| Interleaved A/B `bench_zh` p50 / p95 / p99 (mixed on, 42.6k keys × 3) | 0.1481 / 1.6035 / 4.2719 ms | **0.1468 / 1.5961 / 4.2150 ms** | -0.0074 ms p95 |
| Interleaved A/B `bench_zh` max peak fp (mixed off / on) | 29.87 / 35.19 MB | **28.31 / 33.90 MB** | -1.56 / -1.29 MB |

## Minimal toneless slip recovery (2026-12-14)

Hypothesis: stripping the rejected protected-beam prototype
([`docs/slip-beam.md`](slip-beam.md)) down to only its two recovery-lane
pieces — (1) calibrated recovery promotion on pure mostly-toneless runs
(`>= 5` syllables, `<= 1` explicit tone, word model active, allowing
shorter-by-1 join promotion with a `+6.0`-nat length-normalization offset) and
(2) a 1-edit recovery cap (`top.repairs + 1`, including join variants) plus
isolated-syllable `slotCompletions` (`fill_slot` on lone 1-char words) —
improves toneless slip first choice and correction effort with no protected
beam slots, no right-context lookahead, and no regressions on clean toneless,
toned, partial, mixed English, `typo_reach`, latency, memory, or model bytes.

Protocol ([`docs/slip-recovery.md`](slip-recovery.md), pre-registered at
`f15223f`): built a new sealed v2 confirmation split (`1,024` docs, `347`
domains, seed `501215`, SHA-256 `796e3ffb...`) from unused HPLT 2.0 `zho_Hant`
shard `01655` (`12ca1581...`), domain-disjoint from all 1,287 v1 domains and
6-gram-disjoint from 2,711,466 excluded windows. Verified
`MISSTYPE_SLIP_RECOVERY=0` byte-identical to baseline on all 11,520 v1
validation decodes and 1,280 sessions. Compared pre-declared `m6` vs `m9` on
v1 validation only (`m6`: `+89` `bare/neighbor @1` vs `+55` for `m9`, both
`0/0` clean/toned/partial), locked `m6`, and evaluated sealed v2 once.

Measurements (ReleaseFast arm64, `MISSTYPE_WORD_LM=Resources/word_model.bin`
compact 56,345,056 B, weight `0.5`, offline, deterministic, no runtime LLM):

- **Sealed v2 confirmation (`N = 1,024` docs / row)**:
  - `bare/neighbor @1`: `325 -> 458` (`+133`, `133W/0L`, McNemar `p = 1.84e-40`, cleared `>= +52` / `p < 0.01`).
  - `bare/transpose @1`: `383 -> 527` (`+144`, `144W/0L`, `p = 8.97e-44`).
  - `bare/delete @1 / @16`: `56 -> 106` (`+50`, `50W/0L`, `p = 1.78e-15`) / `77 -> 139` (`+62`, `63W/1L`, `p = 7.05e-18`).
  - `bare/insert @1`: `235 -> 480` (`+245`, `245W/0L`, `p = 3.54e-74`).
  - `bare/clean`: `714 / 806 / 865 -> 714 / 806 / 865` (`0W/0L`).
  - All 12 `toned/*` and `partial/*` rows: `0W/0L` at `@1`, `@4`, `@16`.
  - v2 sessions (`2,048` mixed-enabled bare clean + neighbor): unreachable
    `487 -> 386` (`-101`), picks `1,099 -> 1,022` (`-77`), fix keys
    `18,214 -> 16,988` (`-1,226`), false English switches `9 -> 9` (`+0`).
- **`typing_eval` (12,600 cases, 2 seeds, model on)**: `zh` exact
  `7,569 -> 7,645` (`76W/0L`, `p = 2.65e-23`, picks/100 `0.994 -> 0.914`,
  `40` fewer / `0` more both-reached picks, unreachable `601 -> 566`, `0`
  exact losses on any persona); `mixed` `0W/0L` across all 9 personas and 3
  methods (`2,307` exact, `1,334` unreachable). No-LM `typing_eval`: `0/0` vs
  baseline.
- **`typo_reach` (2,800 cases)**: `0W/0L` across all 7 classes.
- **Interleaved fresh-process A/B (`bench_zh`, 42,620 labels, 5 reps × 2)**:
  batch 2 median p95 `1.6594 -> 1.6192 ms` (`-40.2 us`) mixed off and
  `1.9603 -> 1.9482 ms` (`-12.1 us`) mixed on; peak median `+0.00 / -0.12 MB`;
  `+0` model bytes.
- **Verdict**: **Accepted** and shipped in `core-zig/src/lexicon.zig` (`slip_recovery = true`, `slip_promote_margin = 6.0`).

### Toneless gap diagnosis and balanced toneless LM calibration (2026-12-14, rejected)

See [`docs/toneless-gap.md`](toneless-gap.md). Paired toned-vs-bare diagnosis
on `1,664` spent dev docs (`v1-val` 640 + `v2` 1,024) isolated `243` gap rows
(`139` in `@16`, `6` in recovery `17–19`, `98` absent: `69` beam-pruned inside
caps, `23` cut by entry caps, `6` lost in merge; `43/139` never scored by MSNM).
Exact MSTL v2 lookup showed `78.7%–79.6%` bigram/trigram coverage (`0%` OOV),
indicating static `0.50 * entry.score` unigram double-counting in the lattice
rather than missing word-model context.

Pre-registered `<= 2` configs (`af3ba2e`), refined on dev (`38d9ac8`) to guard
`pure_run`, non-Latin boundaries, `len >= 4`, and primary-split-only `cap = 12`,
verified `MISSTYPE_TONELESS_LM=0` byte-identical on `29,952` dev decodes and
`3,328` sessions, locked `tlm-cap12` on dev (`+52` vs `+40` `bare/clean @1`,
`+58` vs `+36` `@16`), and evaluated once on a new sealed `v3` split (`1,024`
docs, `753` domains, unused HPLT shard `01651`, seed `501216`, SHA-256
`a10262e5...`):

- **Sealed `v3` confirmation (`N = 1,024`)**:
  - `bare/clean @1`: `713 -> 727` (`+14`, `+1.37%`, `26W/12L`, `p = 0.03355`) —
    **missed** pre-registered `>= +21` (`>= +2.0%`) and `p < 0.01`.
  - `bare/clean @16`: `879 -> 905` (`+26`, `28W/2L`, `p = 8.68e-7`).
  - Bare slips `@1`: `neighbor` `+38` (`50W/12L`, `p = 1.21e-6`), `transpose`
    `+19` (`37W/18L`), `delete` `+8` (`11W/3L`), `insert` `+11` (`31W/20L`).
  - All 12 `toned/*` and `partial/*` rows: `0W/0L`.
  - v3 sessions (`2,048`): unreachable `379 -> 373` (`-6`), picks `1,064 -> 963`
    (`-101`), fix keys `16,474 -> 13,983` (`-2,491`), switches `12 -> 12` (`+0`).
- **`typing_eval` (`12,600`, model on)**: `zh` `7,645 -> 7,674` (`49W/20L`,
  `p = 0.000636`, unreachable `566 -> 557`), `mixed` `0W/0L`, all 18 personas
  `wins >= losses`.
- **`typo_reach` (`2,800`)**: `0` losses (`stray` `2W/0L`).
- **Interleaved A/B (`bench_zh`, `5` reps, ReleaseFast arm64)**: median p95
  `+43.4 us` (`+3.38%`) mixed off / `+108.6 us` (`+6.93%`) mixed on; peak
  `+0.00 / -0.18 MB`; `+0` model bytes.
- **Verdict**: **Rejected** under pre-registered stop rules. Reverted
  `core-zig/` to baseline and preserved patch/scripts under
  `tools/probes/toneless-gap/`.

### Toneless LM-scored beam pruning and batched MSNM rerank reach (2026-12-14, rejected)

See [`docs/toneless-search.md`](toneless-search.md). Tested two hypotheses on
eligible pure toneless runs (`word_model` active, `pure_run`, `recover`,
non-Latin boundaries, `len >= 4`, zero explicit tones) without re-running Part
8's `tlm-cap12` weight shift:

- **H1 (rerank reach)**: bit-identical batched prefix-trie MSNM (`scoreBatch`
  in `neural_lm.zig`, level-by-level BFS batching up to 4 sibling trie nodes
  per int8 weight read with exact uncached-node KV cache check) scoring top-10
  candidates within `6.0` nats (`rm = 2.0`).
- **H2 (LM-scored pruning)**: decoupled `prune_score` in `decodeOptions` /
  `Merger` (`prune_lm = 0.90`, `sameText` breaking `prune_score` ties by
  `score`) on the top-2 splits using pre-resolved MSTL v2 trigrams
  (`resolveCtx` / `logTriWithCtx` in `trigram_lm.zig`) and `cap = 10` on the
  primary split and cached bigrams on split 2, while preserving baseline
  `w = 0.50` / `w_tri = 0.58` final word-LM scoring.

Pre-registered (`148354d`), explored 5 configs on combined spent dev (`v1-val`
+ `v2` + `v3`, `2,688` docs), verified `MISSTYPE_TONELESS_SEARCH=0`
byte-identical on `48,384` dev decodes and `5,376` sessions, locked `h1h2-fast`
on dev (`ab0e3bd`: `+50` `bare/clean @1` [`71W/21L`, `p = 1.62e-7`], `+87 @16`
[`96W/9L`, `p = 1.63e-19`], `+39/+37/+14/+66` bare slips, `0W/0L` toned/partial),
and evaluated once on a new sealed `v4` split (`1,024` docs, `493` domains,
unused HPLT shard `01660`, seed `501217`, SHA-256 `07cdb398...`):

- **Sealed `v4` confirmation (`N = 1,024`)**:
  - `bare/clean @1`: `688 -> 704` (`+16`, `+1.56%`, `26W/10L`, `p = 0.01133`) —
    **missed** pre-registered `>= +21` (`>= +2.0%`) and `p < 0.01`.
  - `bare/clean @4 / @16`: `793 -> 827` (`+34`) / `866 -> 898` (`+32`,
    `38W/6L`, `p = 9.43e-7`).
  - Bare slips `@1`: `neighbor` `+12` (`24W/12L`), `transpose` `+7` (`20W/13L`,
    `@16 +16`), `delete` `+4` (`6W/2L`), `insert` `+29` (`38W/9L`, `p = 2.49e-5`).
  - All 12 `toned/*` and `partial/*` rows: `0W/0L`.
  - v4 sessions (`2,048`): unreachable `388 -> 391` (`+3`), picks `1,137 -> 1,064`
    (`-73`), fix keys `16,843 -> 15,738` (`-1,105`), switches `13 -> 13` (`+0`).
- **`typing_eval` (`12,600`, model on)**: `zh` `7,645 -> 7,684` (`51W/12L`,
  `p = 7.46e-7`, `picks/100` `0.914 -> 0.859`, unreachable `566 -> 562`),
  `mixed` `0W/0L`, all 18 personas `wins >= losses`.
- **`typo_reach` (`2,800`)**: `0W/0L` across all 7 classes.
- **Interleaved A/B (`bench_zh`, `5` reps, ReleaseFast arm64)**: median p95
  `+47.75 us` (`+3.72%`) mixed off / `+109.83 us` (`+7.00%`) mixed on; peak
  med `-1.80 / +0.34 MB`; `+0` model bytes.
- **Verdict**: **Rejected** under pre-registered stop rules. Reverted
  `core-zig/` to baseline and preserved patch/scripts under
  `tools/probes/toneless-search/`.

### Confirmatory v5 replication of locked `h1h2-fast` (2026-12-14, rejected)

See [`docs/toneless-confirm.md`](toneless-confirm.md). Single-hypothesis
confirmatory replication of Part 9's locked `h1h2-fast` patch
(`tools/probes/toneless-search/toneless-search.patch`, applied byte-for-byte
with zero tuning) on a larger sealed `v5` split (`2,048` docs, `509` domains,
cap `170` / max `134`, seed `701219`, union of unused HPLT 2.0 `zho_Hant`
shards `01670` + `01675`, domain-disjoint from `v1`–`v4`, SHA-256
`c50d530e...`; pre-registered at `517fac6`, once-lock `.cache/ranking-v5/v5.started`
created `2026-12-14 18:32:21 +0800`):

- **Sealed `v5` confirmation (`N = 2,048`, `36,864` decodes, `4,096` sessions)**:
  - `bare/clean @1`: `1,375 -> 1,397` (`+22`, `+1.07%`, `51W/29L`, McNemar
    `p = 0.01832`) — **missed** pre-registered `>= +31` (`>= 1.5%`) and
    `p < 0.01` primary bar.
  - `bare/clean @4 / @16`: `1,571 -> 1,625` (`+54`, `+2.64%`) /
    `1,695 -> 1,768` (`+73`, `+3.56%`, `82W/9L`, `p = 7.089e-16`).
  - Bare slips `@1`: `neighbor` `+29` (`48W/19L`, `p = 0.0005216`), `transpose`
    `+13` (`42W/29L`, `@16 +23` `p = 0.00219`), `delete` `+10` (`14W/4L`,
    `p = 0.03088`), `insert` `+74` (`88W/14L`, `p = 2.775e-14`), `wrong` `0/0`.
  - All 12 `toned/*` and `partial/*` rows: `0W/0L`.
  - v5 sessions (`4,096`): unreachable `746 -> 737` (`-9`), picks
    `2,309 -> 2,189` (`-120`), fix keys `33,474 -> 32,354` (`-1,120`), false
    English switches `25 -> 25` (`+0`).
- **`typing_eval` (`12,600`, ReleaseFast)**: default/model-off `0W/0L` vs
  `tools/baseline/typing_eval.json`; model-on paired `zh` `7,645 -> 7,684`
  (`51W/12L`, `p = 7.46e-7`, `unreachable 566 -> 562`, all 9 `zh` personas
  `wins >= losses`), `mixed` `0W/0L` (`fix 0.438 -> 0.436`).
- **`typo_reach` (`2,800`)**: `0W/0L` across all 7 classes.
- **Interleaved A/B (`bench_zh`, `5` reps, ReleaseFast arm64)**: median p95
  `1.287 -> 1.389 ms` (`+102.2 us`, `+7.94%`) mixed off / `1.571 -> 1.681 ms`
  (`+110.4 us`, `+7.03%`) mixed on; peak med `-0.97 / +0.97 MB` (max
  `-2.18 / +0.21 MB`).
- **Verdict**: **Rejected** under the pre-registered stop rule. Reverted
  `core-zig/` to `e463141`, preserved patch at
  `tools/probes/toneless-search/toneless-search.patch` and scripts under
  `tools/probes/toneless-confirm/`. Confirms H2 beam pruning reliably lifts
  `bare/clean @16` (`+3.56%`, `p = 7.09e-16`), but frozen MSNM v1 over the
  wider window converts only `~30%` of that rescue into `@1` (`+1.07%`).

### Toneless top-K candidate ordering on top of `h1h2-fast` (2026-12-14, rejected on latency)

See [`docs/toneless-order.md`](toneless-order.md). Single-hypothesis trial
targeting top-K candidate ordering (`K <= 10`) on top of Part 9/10's
`h1h2-fast` search against production `e463141` with `Resources/word_model.bin`
frozen. Component-score diagnosis (`49e81cc`) on combined spent dev (`v1-val`
640 + rebuilt `v3-dev` 1,024 + rebuilt `v4-dev` 1,024 + `v5` 2,048 = `4,736`
docs; `v2` absent offline) isolated two causes of Part 10's `@16 -> @1` gap:
(1) `h1h2-fast`'s raised MSNM weights (`w_nn = 0.55`, `w_neos = 0.20`) drove
`89.4%` (`42/47`) of its `@1` losses, and (2) `96.7%` of static `entry.score`'s
drag on `@2..@4` references came from context-free unigram frequency
(`best_uni_sum`), not polyphone reading priors (`reading_prior = entry.score -
best_uni`).

Pre-registered (`070009d`) on a new sealed `v6` split (`2,048` docs, `613`
domains capped at `8`, rule A text-disjoint across HPLT 2.0 `zho_Hant` shards
`01680` + `01685` [`01690` unused], seed `801223`, SHA-256 `d5531e42...`),
explored 5 real Zig configs on dev, verified off-switch byte parity
(`MISSTYPE_TONELESS_SEARCH=0` vs `e463141` across `85,248` dev decodes /
`9,472` sessions; `MISSTYPE_TONELESS_ORDER=0` vs `h1h2-fast`), locked
`cfg3-clean-poly-prod` (`07131cb`: clean-anchored dual lift `REC=0`, `best_uni`
`0.50 -> 0.15`, `reading_prior` `0.50 -> 0.75`, production `w_tri = 0.58, w_nn
= 0.40, w_neos = 0.15`; dev `bare/clean @1 +137`, `185W/48L`, `p = 3.69e-20`),
created `.cache/ranking-v6/v6.started` (`2026-12-14 22:01:36 +0800`), and
evaluated sealed `v6` once:

- **Sealed `v6` confirmation (`N = 2,048`, `36,864` decodes, `4,096` sessions)**:
  - `bare/clean @1`: `1,391 -> 1,449` (**`+58`**, `+2.83%`, `90W/32L`, McNemar
    `p = 1.449e-7`) — **PASS** primary bar (`>= +31`, `p < 0.01`).
  - `bare/clean @4 / @16`: `1,589 -> 1,675` (`+86`, `+4.20%`) / `1,702 -> 1,774`
    (`+72`, `+3.52%`, `81W/9L`, `p = 1.279e-15`).
  - Bare slips `@1`: `neighbor` `+18` (`31W/13L`, `p = 0.00956`), `transpose`
    `+47` (`65W/18L`, `p = 2.105e-7`), `delete` `+17` (`21W/4L`,
    `p = 0.0009105`), `insert` `+22` (`40W/18L`, `p = 0.005355`), `wrong` `0/0`.
  - All 12 `toned/*` and `partial/*` rows: `0W/0L` — **PASS**.
  - v6 sessions (`4,096`): unreachable `777 -> 781` (`+4 <= +10`), picks
    `2,208 -> 2,029` (`-179`), fix keys `32,813 -> 30,274` (`-2,539`), false
    English switches `16 -> 16` (`+0`) — **PASS**.
- **`typing_eval` (`12,600`, ReleaseFast)**: default/model-off `0W/0L` vs
  `tools/baseline/typing_eval.json`; model-on paired `zh` `7,645 -> 7,649`
  (`47W/43L`, `p = 0.752`, zero persona regressions `p < 0.05`, `zh/sloppy`
  `14W/4L` `p = 0.0309`), `mixed` `0W/0L` (`fix 0.438 -> 0.436`) — **PASS**.
- **`typo_reach` (`2,800`)**: `0W/0L` across all 7 classes.
- **Interleaved A/B (`bench_zh`, ReleaseFast arm64) — FAIL Threshold 5**:
  - Dev pre-lock (`5` reps): `mixed_off` `+7.36%` (`+95.5 us`), `mixed_on`
    `+4.66%` (`+84.7 us`, paired `+134.9 us`), peak `-0.36 / +1.28 MB`.
  - Confirm run 1 (`5` reps): `mixed_off` `1.3775 -> 1.4953 ms` (`+117.8 us`,
    `+8.55%`), **`mixed_on` `1.7908 -> 2.0133 ms` (`+222.5 us`, `+12.42%` >
    `+10%`, paired `+219.8 us`)**, peak `+0.98 / +0.10 MB`.
  - Confirm check (`7` reps, noisy reps 1–4): `mixed_off` `-1.43%` (paired
    `+12.8 us`), **`mixed_on` `+32.97%` (`+576.5 us`, paired `+267.7 us`;
    quiet reps 0 & 6 still `+23.3%` and `+15.8%`)**, peak `+0.38 / +0.36 MB`.
- **Verdict**: **Rejected** under the pre-registered stop rule (Threshold 5).
  Reverted `core-zig/` byte-identical to `e463141` and preserved the locked
  patch at `tools/probes/toneless-order/toneless-order.patch` (SHA-256
  `16e81f7c...`). Root cause of the `mixed_on` p95 overrun: compressing
  `best_uni` (`0.50 -> 0.15`) inside `rerankTrigrams` shrank clean score
  margins without scaling `toneless_neural_margin = 6.0` / `right_margin = 2.0`,
  admitting extra MSNM evaluations on the p95 tail. Scaling those margins or
  applying the `best_uni`/`reading_prior` adjustment after the MSNM gate is the
  clear follow-up for a fresh evaluation split.

### Exact-parity speed optimization of locked Part 11 decoder (2026-12-15, ACCEPTED)

See [`docs/toneless-speed.md`](toneless-speed.md). Engineering optimization
pass targeting Part 11's locked `cfg3-clean-poly-prod` (`07131cb`) with strict
byte-identical output (zero changes to constants, thresholds, weights, scoring
formulas, or `Resources/`). Pre-registered at `859f7fc` (`2026-12-14 23:29:21
+0800`).

Stage and inner-loop profiling of `e463141` vs unoptimized `07131cb` on
`bench_zh` (`42,620` keystrokes, `mixed_off` and `mixed_on`) and `v1-val` bare
sessions (`23,790` keystrokes) showed that `decodeOptions` accounted for
`~85–88%` of runtime (`25.1` `decodeRaw` calls / `57,167` inner iterations per
keystroke in `mixed_on` `p93-97`), `applyEnglish` (`mixedPass`) took `555 us`
(`31.5%` of `mixed_on` `p93-97`; `eng_plain 289 us` + `eng_sub 254 us`), and
`PinLookup` spent `~77–122 us` because `"@<digits>"` settled-pin keys triggered
`has_non_positional_at = true`.

Frozen at `c47e312` (`2026-12-15 00:28:55 +0800`) with five exact optimizations:
(1) `PinLookup` settled-key (`@<digits>`) skip; (2) AoS `LogCache`, deduplicated
prefix LM/trigram histories, hoisted per-entry UTF-16/stability checks,
index-ordered `Beam` (`order: [16]u8`, zero 128B struct memmoves) +
zero-allocation `mayInsertConcat` pre-check before `extendWithUnits`; (3)
`PrefixBeamCache` (up to 4 snapshots, `len <= 20`) + `AltCache` across
uniform-config splits in `decodeComposition` and `recover` `variants`; (4)
bounded top-2 `Lexicon.RunCache` (`64` entries) for `mixedPass` + exact
same-input `Session.livePreview` memo; and (5) `neural_lm` batching up to
`B = 8` + 4-row `matmatI8` unrolling (`cache_cap = 256`).

- **Parity Gate A (dev) — PASS (`0` diffs)**: `85,248` dev decodes / `9,472`
  dev sessions (`v1-val`, `v3-dev`, `v4-dev`, `v5`) opt vs locked `0/0`;
  `MISSTYPE_TONELESS_SEARCH=0` vs `e463141` `0/0` across all `85,248` / `9,472`
  (`v1-val`, `v3-dev`, `v4-dev`, `v5`); `MISSTYPE_TONELESS_ORDER=0` vs
  `h1h2-fast` `0/0` on `v1-val` (`11,520` / `1,280`); `typing_eval` (`12,600`
  cases) `0` diffs model-off, model-on, and `SEARCH=0` (`FEWER/MORE PICKS: 0/0`
  vs `tools/baseline/typing_eval.json`); `typo_reach` (`2,800` cases) `0` diffs;
  `compare.sh` (`1,344`), `parity.sh` (`43,788`), all 4 `replay.sh` transcripts
  (`137,040` lines), `zig build test`, `zig build wasm`, `ctl_test.py` (`11`),
  `unittest` (`103`), and `tools/bench.py` (`6/6`) all pass with zero golden or
  baseline changes needed.
- **Parity Gate B (sealed `v6`, SHA-256 `d5531e42...`) — PASS (`0` diffs)**:
  after restoring shard `01655` (`12ca1581...`), rebuilt `v2 -> v3 -> v4 -> v5
  -> v3-dev/v4-dev -> v6` offline with every committed builder matching its
  committed SHA-256 byte-for-byte. Ran clean `git archive` ReleaseFast builds
  of `base` (`e463141`), `locked` (`07131cb`), and `frozen` (`c47e312`) once on
  `v6` via `tools/probes/toneless-speed/check_parity_b.py`: cross-checks exact
  (`base bare/clean @1 = 1391`, `locked @1/@4/@16 = 1449 / 1675 / 1774`),
  **`0 / 36,864`** decode diffs (exact-body and rank) and **`0 / 4,096`**
  session diffs. Part 11's sealed `v6` accuracy/safety/session result (`+58/2,048`
  `bare/clean @1`, `90W/32L`, `p = 1.449e-7`; all 12 `toned`/`partial` `0W/0L`)
  carries over unchanged.
- **Once-only Latency & Peak Memory Gate (`15` interleaved fresh-process reps,
  `bench_zh`, ReleaseFast arm64; `00:29:27–00:46:42`, `uptime` start `3.50
  10.97 10.46`, end `3.02 5.62 6.99`; maintainer's brief `00:30–00:32`
  disk-wide `find` overlapped ~reps 1–3, kept as-is with no re-run) — PASS**:
  - `mixed_off`: median p95 `1.370417 -> 1.359459 ms` (**`-10.958 us`**,
    **`-0.80%`**, paired med **`-66.292 us`**, `14/15` reps faster), median peak
    `27.493 -> 26.051 MB` (**`-1.442 MB`**, max `-5.521 MB`).
  - `mixed_on`: median p95 `1.633791 -> 1.470167 ms` (**`-163.624 us`**,
    **`-10.01%`**, paired med **`-196.500 us`**, `15/15` reps faster), median
    peak `34.571 -> 36.701 MB` (**`+2.130 MB`**, max `+1.655 MB`).
- **Verdict**: **ACCEPTED**. Kept default-on in `core-zig/` at `c47e312` with
  both off switches (`MISSTYPE_TONELESS_ORDER=0`, `MISSTYPE_TONELESS_SEARCH=0`),
  zero golden or `typing_eval` baseline changes needed, and replayable patch
  preserved at `tools/probes/toneless-speed/toneless-speed.patch`.





## Toned homophone errors: ranking or search? (accuracy series Part 13, 2026-12-15)

Diagnosis only, on `fa4a59e`. No decoder, model or default changed.
Question: when a clean toned sentence committed with Return (no picks) is
wrong, is the reference among the candidates but outranked (ranking), or
missing (search / lexicon)? The sealed v6 figures quoted for this question
(`@1/@4/@16 = 1449/1675/1774`) are `bare/clean`, i.e. toneless. This entry
measures toned input on dev data only. v6 was not run.

Setup: ReleaseFast `misstype-dev` on Apple Silicon, app resources with
`MISSTYPE_WORD_LM=Resources/word_model.bin`, weight 0.5, offline (no LLM).
4,274 sentences: rebuilt `v3-dev` + `v4-dev` (2,048 HPLT web clauses), typing
corpus `dev` rows (226, synthetic chat/work, worn by tuning) and CV-legacy
(2,000). Each case was committed through `--session-batch`, then decoded under
four configurations: `nowm` (no word model), `nonn` (word model + trigram
rerank, `MISSTYPE_NEURAL_WEIGHT=0`), `app`, and `wide` (MSNM window 16
candidates / 100 nats). References absent from the `app` list were replayed
with `--replay`. Tools: `tools/probes/homophone-diag/`.

| Set | n | Commit exact | decode @1 / @4 / @16 |
|---|---:|---:|---:|
| v3-dev | 1,024 | 878 (85.7 %) | 881 / 956 / 981 |
| v4-dev | 1,024 | 885 (86.4 %) | 890 / 962 / 995 |
| corpus dev | 226 | 220 (97.3 %) | 221 / 226 / 226 |
| cv-legacy | 2,000 | 1,798 (89.9 %) | 1,804 / 1,922 / 1,952 |

Stage @1 over all 4,274 sentences: `nowm` 3,105 (72.6 %) → `nonn` 3,688
(86.3 %, +647/−64) → `app` 3,796 (88.8 %, +134/−26 against `nonn`). `wide`
reached 3,798 (+137/−27 against `nonn`), so a wider MSNM window adds two
sentences. This matches the 2026-12-14 result that scoring 16 candidates
within 8 nats does not pay.

**493 wrong commits (11.5 %).** By how many characters differ: 1 char 355,
2 chars 102, 3 chars 24, 4+ 12. By kind:

| Kind | Count | Share |
|---|---:|---:|
| Other single-character substitutions | 275 | 55.8 % |
| Two differing characters | 101 | 20.5 % |
| Only orthographic variants (臺台 43, 周週…) | 49 | 9.9 % |
| Three or more differing characters | 36 | 7.3 % |
| Only pronouns (他她它, 你妳) | 32 | 6.5 % |

Where the reference sits, all errors / excluding pronoun- and variant-only (412):

| Reference | All 493 | Excl. 412 |
|---|---:|---:|
| Decode top right, Session commit wrong | 29 (5.9 %) | 27 (6.6 %) |
| Rank 2–4 | 261 (52.9 %) | 205 (49.8 %) |
| Rank 5–16 | 86 (17.4 %) | 85 (20.6 %) |
| Rank 17+ (recovery lane) | 3 (0.6 %) | 2 (0.5 %) |
| Absent from the list | 114 (23.1 %) | 93 (22.6 %) |

Absent references are almost never missing from the lexicon. Replay reached
113 of 114 with picks: 60 with one, 36 with two, 15 with three and 2 with
more. Only 4 appeared in another configuration's list. So the paths are in
the lattice but drop out of the 16-best: a pruning and N-best diversity
problem, not missing words. One was unreachable, a rare
literary sentence.

Which stage loses an in-list reference (379):

| Stage | Count | Share |
|---|---:|---:|
| MSNM rescored it and still preferred the wrong one | 229 | 60.4 % |
| Outside the MSNM window (rank > 5 or > 3.2 nats); wide window does not fix | 94 | 24.8 % |
| Session commit differs from a correct decode top | 29 | 7.7 % |
| MSNM flipped a correct word-model pick | 20 | 5.3 % |
| Word model flipped a correct lexicon pick, outside the window | 5 | 1.3 % |
| Outside the window; wide window fixes | 2 | 0.5 % |

Top − reference margins over in-list errors (nats, p25 / median / p75):
`nowm` 0.32 / 1.40 / 2.44, `nonn` 0.75 / 1.64 / 3.01, `app` 0.72 / 2.15 /
3.98. For the 229 cases inside the window, the median margin after MSNM is
1.51 nats, and 73 are within 1 nat. Of the 94 outside the window, the
median `nonn` margin is 4.2 nats. The reranker sees most fixable cases but
does not score them well enough. Its window is not the bottleneck.

The Session keeps an early prefix choice that a full-sentence decode would
revise: 67 commits differ from the decode top, 14 with the commit right, 29
with the decode right (步行約略十分鐘 → 不行…, 在進行 → 再進行, 患上 → 換上)
and 24 with both wrong.

Register. These are wrong commits over cases, with host classes assigned
by regex (`diag.py`, heuristic):

| Register | Wrong / n | Exact | In-list / absent |
|---|---:|---:|---:|
| blog/other | 175 / 1,209 | 85.5 % | 136 / 39 |
| gov/edu/org | 47 / 335 | 86.0 % | 36 / 11 |
| commerce/listing | 43 / 311 | 86.2 % | 30 / 13 |
| news/magazine | 20 / 193 | 89.6 % | 17 / 3 |
| read speech (CV-legacy) | 202 / 2,000 | 89.9 % | 154 / 48 |
| chat (synthetic corpus dev) | 6 / 226 | 97.3 % | 6 / 0 |

Web text is clearly weaker than the synthetic chat set. That set has been
tuned against, so the gap overstates the register effect. Within web text,
news is not the weak part here: blogs and other pages are.

Most common single-character confusions (reference → commit), from corpus
text: 臺→台 43, 她→他 21, 妳→你 7, 它→他 7, 再→在 7, 做→作 6, 事→是 5,
周→週 5, 作→做 5, 須→需 5. 37 of the 49 variant-only errors are in
CV-legacy, where the source writes 臺.

Context (`context.py`). For 2,030 of the 2,048 web sentences, the clause
before them in the source document was recovered from shards 01651 / 01660
(read-only). Each sentence was then typed in one Session as previous clause
⏎ sentence ⏎. Today's committed context reads the last committed word. Against
the sentence typed alone (1,747 exact), it fixed 12 and broke 22. The same
trace with `MISSTYPE_NO_COMMITTED_CONTEXT` matched the alone result, so the
context itself caused these changes. It fixed 0 of 11 pronoun-only errors.
A one-word left context is therefore not a lever for these errors. Richer
host text-before-caret would need a new mechanism this probe cannot measure.

Latency of the measurement runs (8 jobs): `app` full-sentence decode p50
0.62 ms, p95 2.71 ms; Session per-key p50 0.19 ms, p95 0.97 ms. Wall time
was 4.9 s for 4,274 sessions, 0.7 / 0.5 / 0.3 / 2.1 s for the `app` / `nonn`
/ `nowm` / `wide` decodes, and 2.5 s for 114 replays. `diag.py` took 11.6 s
in total and `context.py` 17 s, including the first shard scan.

**Recommendation for Part 14: ranking, i.e. a stronger MSNM scorer and its
training.** The gains below are rough guesses on this dev mix, not
measurements:

- Reranker scale-up / training on the existing window: the ceiling is the
  292 non-pronoun, non-variant references at ranks 2–16, 6.8 pp of toned
  exact. The current MSNM nets +108 (+2.5 pp) over the word model, and 229
  misses are already inside its window. A model that recovers 15–30 % of
  the ceiling gives about +1 to +2 pp. Keep the window at 5 / 3.2: widening
  it is worth +2 sentences.
- Search / N-best diversity: 93 references (2.2 pp) are in the lattice but
  not in the 16-best. Making them reachable only helps if the reranker
  then picks them. Expect about +0.3 to +0.8 pp, best attempted after the
  reranker.
- Host text-before-caret context: the one-word version is net −10 on 2,030
  sentences and fixes no pronouns. The pronoun-only ceiling is 32 cases
  (0.75 pp). Expect ≤ +0.5 pp, unproven; last.
- Lexicon coverage: 1 unreachable case, so nothing to gain here.
- Cheap side items, outside Part 14's main track: the Session commit
  differs from a correct full decode in 29 cases against 14 the other way
  (about +0.35 pp net if the commit followed the final decode). 臺/台 (49,
  1.1 pp) is an orthography convention, so it is a setting or data choice,
  not a homophone model problem.

## Training the reranker on the decoder's own lists (accuracy series Part 14, 2026-12-15, negative)

Research only, on `6974f58`. No model, default or core code changed;
`Resources/word_model.bin` is the shipped 56,345,056-byte file.
Hypothesis (from Part 13): the reranker (`MSNM v1`) already rescores the
reference in 60 % of toned in-list misses and loses by a median 1.5 nats, so a
reranker trained on the decoder's actual close candidates, or a larger one,
recovers 15–30 % of the rank 2–16 ceiling (+1 to +2 pp toned first choice).
Falsified if no variant gives a clear net gain on dev-A.

Setup. ReleaseFast `misstype-dev`, app resources, word model weight 0.5,
offline, no LLM. Dev metric: the Part 13 mix (4,274 toned sentences, Session
commit with Return, no picks), split by sentence hash into dev-A (3,217, used
for every selection) and dev-B (1,057, held back). dev-B was printed once for
the shipped model while checking the harness (936 / 1,057) and never for a
candidate. No v6, no shard 01690, no v7 split built (no candidate was frozen).
Tools: `tools/probes/reranker-14/`, `tools/reranker_train.py`,
`tools/distill_mine.py` (new `--natural --append-ref --mode-weights
--toneless-window`), `tools/train_char_lm.py import_msnm` (dequantizes a
shipped `.msnm`; re-export is byte-identical, so training can continue from
Part 4's `exp7_distill_step3000`, whose float weights were not kept).

Training data. 262,082 natural in-gate lists (toned 119,503 / partial 50,836 /
toneless 91,743, average 4.8 candidates, exact pre-neural scores; references
outside the window but in the clean 16-best appended) from Tier-0 shards
`t0_01460`..`t0_01630`, excluding the dev texts, the typing corpus, cursor
replay sentences and all Common Voice sentences (exact, 6–7 char and 8-gram).
Candidates differing from the reference only by a pronoun or 臺台-type variant
were dropped from the loss (38,654), leaving 250,123 lists. Validation:
8,428 natural lists from held-back `t0_01640`.

| Run | Reranker | Objective | dev-A exact (3,217) | vs shipped |
|---|---|---|---:|---:|
| shipped | d256 L4, 3.65 MB | Part 4 | 2,845 (88.44 %) | — |
| weight 0.3 / 0.5 / 0.6 / 0.8 | shipped | runtime `MISSTYPE_NEURAL_WEIGHT` | 2,841 / 2,840 / 2,842 / 2,829 | +5/−9, +2/−7, +11/−14, +16/−32 |
| r1 s1500 / s2500 / s4000 | shipped → fine-tune | listwise CE + KL to start + LM anchor | 2,847 / 2,847 / 2,844 | +8/−6, +8/−6, +6/−7 |
| big LM only | d320 L8 ff1024, 10.2 MB | causal LM, 14k steps (ppl 48.96 vs 55.64 shipped stage 1) | 2,822 (87.72 %) | +22/−45 |
| r2 s1000 / s3000 | big → fine-tune | listwise CE + LM anchor | 2,842 / 2,841 | +29/−32, +27/−31 |
| r2 s3000 at weight 0.5 / 0.6 | big | same | 2,846 / 2,846 | +33/−32, +36/−35 |
| p1 s1000 / s2000 / s3000 | shipped → fine-tune | pairwise margin on one-character competitors within 4 nats of the word-model score + 0.2 listwise CE + KL to start + LM anchor | 2,842 / 2,843 / 2,842 | +7/−10, +7/−9, +7/−10 |

Fixes concentrate where Part 13 said they would (for example r2 s1000: 19 of
29 at rank 2–4, 2 at 5–16), but every variant breaks about as many right
commits, almost all `core` (not pronoun or variant). MSNM fix/break against
`nonn` stayed between 91/19 and 101/18 (shipped 99/18).

Held-back validation lists (`t0_01640`, fused top-1, toned / partial /
toneless): shipped 78.43 / 78.59 / 84.02 %; r1 s4000 78.89 / 78.46 / 83.99;
r2 s3000 79.33 / 77.10 / 84.27 (partial −1.5 pp); p1 s2000 78.62 / 78.46 /
84.11, one-character pair accuracy 85.15 → 85.41 / 87.51 → 87.64 /
92.74 → 92.87 %. Gains of ≤ 0.9 pp on training-distribution lists did not
transfer to dev commits.

Forgiving input, p1 s2000 vs shipped (`forgiving.py`, slip generator of
`eval_recovery.py` on the 2,048 v3-dev / v4-dev clauses, seed 140014, @1):
toned clean +3 (9W/6L), partial clean +7 (11/4), bare clean +6 (14/8),
bare neighbor −2 (8/10), bare insert +10 (12/2, p = 0.013, one of 18 rows),
all other rows within ±5, @16 unchanged except ±1; bare sessions unreachable
725 → 718, picks 1,873 → 1,865, fix keys 26,907 → 26,727, English switches
24 → 24. These clauses include dev-B sentences; the numbers were not used to
select. Typing eval, goldens and web parity were not run: nothing ships.

Size and speed (random-weight shapes packed into `word_model.bin`,
`bench_zh` 127,860 keys, 3 interleaved rounds, mixed off): shipped 56.3 MB,
p50 / p95 / p99 0.127 / 1.31 / 2.01 ms, peak footprint 30.0 MB; d256 L8 58.7 MB,
0.132 / 1.39 / 2.16, 29.9 MB; d320 L6 60.7 MB, 0.131 / 1.39 / 2.22, 30.5 MB;
d320 L8 62.9 MB, 0.135 / 1.47 / 2.54, 31.2 MB. A larger reranker fits the
budget; it just did not pick better.

Training cost: mining 16 min (8 jobs); r1 4,000 steps 30 min; big LM 14k steps
2 h (cut at the 2-hour background limit, step-14,000 checkpoint used); r2
3,000 steps 1 h 20 min; p1 3,000 steps 28 min plus 6 min start scores (now
cached). MLX 0.32.5 via `uv`, Apple Silicon GPU, seed 42.

**Verdict: rejected.** With hard labels from the decoder's own lists, neither
a better-trained 3.65 MB reranker nor a 10 M-parameter one (better language
model by 12 % perplexity) changed how many toned dev sentences come out right;
they changed which. The 229 "MSNM sees it and loses" cases are not separable
by a stronger character LM alone at this data scale: the fixes and breaks are
the same kind of one-character homophone call, so what a model learns from
web text moves about as many right calls as wrong ones. Not tried here: a
teacher signal (Part 4's offline teacher is no longer on disk), document
context beyond the clause, and the Session commit side item (+0.35 pp ceiling,
out of scope).

## Return re-decides settled words (accuracy series Part 15, 2026-12-15)

Core change on `91ba759`: `Session.revisedCommit`, `Lexicon.commit_revise_margin`
(default 1.0 nat). No model, lexicon or C ABI change. Question (Part 13 side
item): why does Return with no pick commit text that a full decode of the same
keys would not choose (步行約略十分鐘 → 不行…, 再進行 → 在進行), and which rule
fixes those cases without losing the ones where the Session was right?

Setup as Part 13: ReleaseFast `misstype-dev`, app resources, word model at
weight 0.5, offline, no LLM, the same 4,274 toned dev sentences (rebuilt
`v3-dev` / `v4-dev`, typing corpus `dev`, CV-legacy) committed with Return.
dev-A (3,208) / dev-B (1,066) is a SHA-1 sentence split, a different hash from
Part 14's split. Tools: `tools/probes/session-commit-15/`.

**Mechanism: settled pins, and nothing else.** `Session.refresh` turns the top's
words 3+ syllables back (one-character words 4+) into 1000-nat character pins
(2026-10-14, so the list only varies near the cursor). An early word chosen
before the deciding context arrives stays locked. With the new dev switch
`MISSTYPE_NO_SETTLE`, the commit equals the decode top in all 3,208 dev-A cases
(baseline: 52 differ). `MISSTYPE_SETTLE_REPAIRED` (settling repaired words too)
leaves 50 differing (net −1). `docs/development.md` had already named the case on
2026-10-14 ("allow strong later evidence to override automatic pins, explicit
picks unchanged"), and this entry implements it.

Options considered. (1) Never settle: same commits as the decode (+23 / −12 on
dev-A), but the list and preview would vary over the whole sentence again,
the thing settling exists to stop. (2) Soft settling (a finite pin bonus) would
revise the preview while typing: the preview jumps on far-back text, and the
search over settled text widens on every key. (3) **Re-decide at commit**: the
preview stays settled while typing, and the commit is the "decode later" step.
It costs one decode at Return. Chosen.

Rule. At a commit with no pick, session pin, open list, syllable cursor, symbol
menu or caret, no raw tail and no English reading, re-decode the composition
with the settled pins of the run being typed released. Pins of earlier runs,
closed by punctuation, a space or Latin, stay. Commit the new top when it beats
the shown text by ≥ θ nats in that list. When the shown text is not in the new
list, keep it: on dev-A both such cases were right commits whose decode
differed only in the last 2–3 characters, which never settle (the pins had
only steered the beam). Selection objective, fixed before the sweep: dev-A
fixes − 2 × breaks, because a revised commit is text the typist never saw.

| θ (nats) | dev-A exact | fix / break | objective |
|---:|---:|---:|---:|
| off | 2,838 | — | — |
| 0 | 2,851 | +23 / −10 | 3 |
| 0.5 | 2,847 | +17 / −8 | 1 |
| **1** | **2,849** | **+13 / −2** | **9** |
| 1.5 | 2,847 | +10 / −1 | 8 |
| 2 | 2,846 | +9 / −1 | 7 |
| 3 | 2,843 | +6 / −1 | 4 |

Margins overlap: Session-right cases sit at 0.3–1.1 nats (one at 3.6), and
decode-right cases spread from 0.03 to 9 nats. No structural feature (position,
word length) separated them better on dev-A. θ = 1 was frozen and dev-B was
printed once: 943 → 944 (+1 / −0).

Part 13 dev set, before → after (all 4,274):

| | Before | After |
|---|---:|---:|
| Exact commits | 3,781 (88.47 %) | 3,793 (88.75 %) |
| Wrong commits | 493 | 481 |
| Decode right, commit wrong | 29 | 15 |
| Commit right, decode wrong | 14 | 12 |
| Both wrong, different | 24 | 12 |
| Fixes / breaks | | +14 / −2 |

That is +0.28 pp of the ~+0.35 pp ceiling Part 13 estimated, with 2 breaks
instead of the 14 that always committing the decode would cost.

Toneless, partial tones and slips (`variants.py`, the Part 14 slip generator,
seed 140014, on the 2,048 v3-dev / v4-dev clauses, Return with no picks,
off → on): +390 / −42 over 36,864 commits (18,830 → 19,178). Every row nets
positive: bare clean +34/−4, bare neighbor +47/−3, bare wrong tone +44/−9,
partial clean +26/−7, toned neighbor +74/−4, toned delete +30/−0, weakest
partial insert +2/−1. Settling holds more early mistakes when input is noisier,
so the gain is larger there. These clauses include dev-B sentences and were not
used to choose θ. The panel typist (bare clean + neighbor, 4,096 sessions):
unreachable 725 → 712, picks 1,433 → 1,433.

Sealed splits, reference only (θ already frozen; nothing chosen on them; toned,
app configuration): v1 test 851 → 856, v2 867 → 871, v3 875 → 880, v4 847 → 846
(+2/−3), v5 1,685 → 1,697, v6 1,690 → 1,696; all 8,192: 6,815 → 6,846
(+41 / −10, +0.38 pp). No shard 01690, no v7.

`typing_eval` (ReleaseFast, 12,600 cases). Its `exact` counts the preview
before any pick, so this change can only move `reached` / picks. Committed
baseline configuration (no word model): FEWER 0, MORE 1. The one case is
`partial-tones|0|老師說明天要考試`: the preview was right, and the lexicon-only
decode prefers 老實說 by 2.5 nats, so it now commits 老實說… and is unreachable
(the typist saw the right text). Five sloppy/toneless cases that were already
unreachable end on a different wrong text. Baseline updated, because the change
is intended. App configuration (word model 0.5, against a θ = ∞ run): FEWER 1
(`sloppy|1|晚餐想吃什麼`, unreachable → 0 picks), MORE 0, and dev/holdout
group rows unchanged.

Synthetic examples (app resources; `tests/fixtures/commit-revises-settled.json`):
他再三強調安全第一 (preview 他在三… at every key, now commits 他再三…), 及時回覆客戶的問題
(was 即時回復…). One synthetic break: 攻勢再猛也不怕 now commits 攻勢在猛…
(the full decode's choice). This is the cost the margin accepts. Neither example
moves without the word model.

Latency (`latency.py`, 3 interleaved rounds off/on, 4 jobs, machine load about
10): per key excluding Return p50 / p95 / p99 0.145 / 0.457 / 0.840 → 0.148 /
0.465 / 0.840 ms (noise). Return 0.001 → 0.181 / 0.588 / 1.005 ms: the extra
decode, about one ordinary key. All keys p50 0.137 → 0.150, p95 0.452 → 0.469.
Full-sentence decode in the same session: p50 0.355, p95 1.19, p99 1.61 ms.

Gates. `zig build test` (three new session tests on a synthetic lexicon:
revision, no revision after a pick, no revision under the margin); the golden
replay transcripts 100/1, 100/487, 400/1 and 400/487, `decode.tsv` and
`parity.tsv.gz` are byte-identical, so nothing was regenerated (the goldens run
without the word model, and no scripted session commits a released pin that
loses by ≥ 1 nat). `tools/web_parity/run.sh`: MATCH, 4,806 cases and 94,890
views identical, word model on both sides. `script/check.sh --deep`: all steps
ok except the pre-existing `doc paths` failure (`site/dist`, and
`tools/web_parity/README.md`, untouched). Linux in Docker
(`script/linux/test_all.sh`): core tests, C ABI smoke, fcitx5 (all 19
scenarios) and IBus (C1–C15, LR1–LR5) pass.

User-visible contract change. Return still commits the preview, except that
with no pick it may correct settled words of the run being typed. The typist
does not see that text before it lands. `docs/usage*.md` and
`docs/architecture.md` say so. `MISSTYPE_COMMIT_REVISE_MARGIN=inf` (dev) or
`commit_revise_margin = inf` restores the old commit exactly. There is no user
setting.

Follow-up (2026-12-16): user setting. Decision: keep commit revision, on by
default, and let users turn it off. `Settings.commit_revision` (default true)
gates `revisedCommit`. In the C ABI it is the named setting `commitRevision`
(`misstype_engine_set_setting`, kept by `misstype_engine_set_settings` like
`arrowsTurnPages`), so the settings struct layout is unchanged. Adapters:
macOS General → Typing "Correct earlier words when sending"
(`MisstypeCommitRevision`, ja / zh-Hans / zh-Hant strings); Linux
`CommitRevision` in `misstype.conf` (fcitx5 page, IBus engine and setup tool,
`misstypectl config`); wasm `commitRevision` (an `enable()` default, plus
`setSetting`); Obsidian uses the default. `misstype-dev --no-commit-revision`
turns it off for traces.

Off reproduces the pre-Part-15 Session exactly. ReleaseFast `91ba759` (as built)
and HEAD `--no-commit-revision` ran the same 109,804 `--session-batch --show`
traces, with and without the word model: the 4,274 Part 13 toned cases, the
36,864 slip / toneless / partial variants, and the 6,882 distinct typing_eval
key sequences, also with `--mixed-english`. Committed text differed in 0 cases
and per-key views in 0 cases. With the setting on, the same traces differ in
1,254 / 27 / 26 commits (word model) and 326 / 9 / 9 (no word model), as
measured above. Zig test `commit revision off commits exactly the preview`
covers the same thing on a synthetic lexicon.

## 2027-01-02: a run that turned back into Zhuyin, and toned words missing from the cursor list (#143)

Report: after a fuzzy tone correction the intended word sometimes cannot be
picked back; separately, the whole composition sometimes turns into Zhuyin and
never recovers.

Cause 1, Zhuyin. A pending toneless run is split with repairs allowed, but
once a tone, Space, punctuation or a caret ended it `repairComplete` accepted
only splits whose earlier syllables all read as typed. One typo more than
three keys from the end left no split, so the whole run became one unresolved
syllable, and with an unresolved syllable the word cursor is off too:
`rupwb0wu0fucpcl` showed 盡然天氣很好, and a further `3` showed
ㄐㄧㄣㄊㄖㄢㄊㄧㄢㄑㄧㄏㄣㄏㄠˇ. Fix: when no split has a readable lead and
live conversion converts the same keys (`livePendingCut`, so 注音文 such as
ㄏㄏㄏㄏˇ stays raw), split it with repairs, the ending tone on the last
syllable. With repair off nothing changes.

Cause 2, toned words. The cursor list keeps four words per multi-syllable
span, so four words, some one tone away, could push out a word typed in
exactly its own tones (閑適 behind 閒事, 顯示, 賢士, 閒適). Fix: up to four
more words per span that match every typed tone without repair
(`WordOption.as_typed`), listed in score order. First choices do not change.

Measured offline (ReleaseFast, word model on, no LLM):

| | before | after |
|---|---:|---:|
| 1,936 sentences with a typo then a tone, punctuation, Space or edit: five or more Zhuyin left on screen | 177 | 0 |
| 6,400 dictionary words typed fully toned, alone and mid-sentence: not listed anywhere | 17 | 4 |
| `typing_eval.py`, 12,600 cases | | 33 need fewer picks, 0 more |
| partial-tones persona: exact / unreachable | 83.7 / 9.7 % | 85.0 / 8.1 % |
| per-key p50 / p99, typo sentences | 0.24 / 5.3 ms | 0.28 / 5.7 ms |

English typed without a Shift tap is unchanged (738 of 780 probes). Goldens:
`decode.tsv` identical; 599 `parity.tsv.gz` candidate records in 48
noisy touch cases change (460 held raw Zhuyin before, 16 after; of 32 changed
first choices 26 were raw); the four replay transcripts regenerated (raw runs convert, the
cursor list grows, and sessions that pick by position then learn other words).

Still open: a pick cannot change where syllables are divided (叔伯 shown as
是吳博, 說 for 是我), and picking a word next to a syllable with no tone can
re-divide that neighbour (14 of 9,561 random picks).

## 2027-01-02: picking another division of the same keys

Report: 他是我的 typed without tones shows 他說的, and no pick gets 是我 back.

Cause. The cursor list holds words over the shown syllables, so once ㄕㄨㄛ is
read as one syllable 是我 (ㄕ|ㄨㄛ) is not in it. In `typing_eval` every clean
toneless sentence that picks could not fix was of this kind.

Hypothesis: listing other divisions of one to three shown syllables, and
holding the picked one, makes them reachable without changing any first
choice. Each division is read with three neighbors on each side and ranked
by that reading; up to four are listed, each with two more dictionary words
(the reading may be 是為 where 視為 is wanted).

Measured offline (ReleaseFast, word model on, no LLM) with the simulated
typist of `misstype-dev --session-batch`, chunked auto-commit off, on 1,496
public web sentences per style (a development set read before; not a fresh
test):

| sentences no pick fixes | before | after |
|---|---:|---:|
| no tones | 121 | 66 |
| of these, shown with the wrong number of characters | 77 | 23 |
| some tones | 41 | 25 |
| all tones | 20 | 19 |

No sentence became unfixable and no text before a pick changed. Where both
versions reach the sentence, correction keys rise 0.9 % (no tones), 1.2 %
(some) and 0.3 % (all), because the new rows push some characters down.
`typing_eval.py`: 0 cases need more picks; clean-toneless unreachable
1.0 -> 0.0 %. Left / Right on a word: p50 0.14 -> 1.1 ms, p95 0.3 -> 3.2 ms,
worst 13 ms; typing keys do no extra work.

5,265 random picks of the new rows: all show the picked text, none is lost at
Return, 4 (one sentence) are lost when later typing re-divides text before
them, since pins count characters from the start of the run.

Tried and dropped: holding the division of every ordinary pick (no more
sentences fixed, one lost); splitting the keys at the pick and dividing each
part on its own, which dropped good divisions elsewhere from the 12 kept.

Goldens: the four replay transcripts regenerated (in 400/1, one list gains
one row); `decode.tsv` and `parity.tsv.gz` identical. Of what is still
unreachable with no tones, 19 had a right preview that the n-gram commit
revision changed at Return; `misstype-dev` ran without the sentence judge and
the syllable encoder here, so that count does not describe the app (next
entry).

## 2027-01-02: what Return breaks, and picks that changed distant text

**Return, shipped models (judge and encoder on), same 1,496 sentences per
style.** Return fixes / breaks a sentence whose preview was wrong / right:
179 / 27 with no tones, 203 / 38 with some, 126 / 20 with all. A confidence
guard was not retried: it already failed twice on unseen data (it blocks more
fixes than breaks). New hypothesis: keep the shown character when Return only
swaps two spellings of one word (台臺, 作做, 份分). Set before the run: no style
may lose, and breaks must fall 20 %. On a second development set all-tones
lost 5 sentences and breaks fell about 10 %. Falsified; nothing changed.

**Picks.** A pick dropped the settled pins of its run, so the whole run was
decoded again and text far from the pick could change: picking 反 in
…一樣的飯自然 turned 強制 at the start into 槍枝. With no tones 54 of 1,503
picks broke characters left of the pick that were already right; to the right
about as many got worse as better. Fix: a pick holds the displayed text of its
run except two characters on each side (`Session.holdRest`). Typing on frees
the last three, an edit frees everything after it, and the held text right of
the pick may move by one character when the text beside the pick divides into
one more or fewer (`fitHeld`).

Two simulated typists, one fixing the first error and one the last
(development set, used to choose the margin; not a fresh test):

| typist, sentences | picks that broke text over 4 characters away | picks (both reach) | not reached |
|---|---:|---:|---:|
| first error, no tones | 226 -> 0 | 2,028 -> 1,970 | 100 -> 97 |
| last error, no tones | 238 -> 0 | 2,375 -> 2,254 | 95 -> 92 |
| first error, some tones | 78 -> 0 | 1,408 -> 1,352 | 30 -> 27 |
| last error, some tones | 88 -> 0 | 1,512 -> 1,443 | 30 -> 29 |
| first error, all tones | 47 -> 0 | 1,113 -> 1,076 | 4 -> 3 |
| last error, all tones | 54 -> 0 | 1,170 -> 1,123 | 4 -> 2 |

Fixing one error mid-sentence and then typing the rest, with or without a
Backspace: exact previews rise in all six groups (full 132 -> 142 of 290,
partial 149 -> 158 of 349, toneless 157 -> 161 of 460; with a Backspace
104 -> 106, 108 -> 109, 167 -> 171). With both changes of this day, the
`misstype-dev` typist cannot fix 63 toneless sentences (121 before), 20
partial (41) and 15 toned (20). `typing_eval.py`: 73 cases need fewer picks, 3
more, all with a stray or wrong key that the full re-decode used to absorb.
A pick now takes p50 41 / p95 55 / max 65 ms without tones (10 / 18 / 24
before, `fitHeld` decodes three times) and 7 / 15 / 28 ms with all tones
(3 / 5 / 12); typing keys after a pick 3.1 -> 3.7 ms p50 without tones.
