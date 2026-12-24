# HPLT 2.0 (zho_Hant) — attribution for `homophone.bin`, `word_model.bin` and the V82 model

`Resources/homophone.bin` is a table of word-pair association statistics,
and `Resources/word_model.bin` a word bigram/trigram language model, both
computed from the Traditional Chinese part of the HPLT 2.0 cleaned corpus:
HPLT, *HPLT2.0_cleaned*, config `zho_Hant`, shards `train-00000` to
`train-00003` of 1722 (pinned with checksums in `sources.json`),
https://huggingface.co/datasets/HPLT/HPLT2.0_cleaned.

Cite: Burchell et al., "An Expanded Massive Multilingual Dataset for
High-Performance Language Technologies (HPLT)", ACL 2025 (the citation HPLT
asks for on the dataset card).

## What the corpus's terms say

Read from the dataset card on 2026-10-12:

- HPLT does not own the text the corpus was extracted from.
- HPLT licenses only the *packaging* of the data under CC0 1.0.
- Notice and take-down: a rights holder may write to
  hplt-datasets@ufal.mff.cuni.cz; HPLT removes the affected sources from its
  next release.
- Users are responsible for complying with the law that applies to their use
  (the card names the EU Copyright Directive 2019/790 and the GDPR).

So the CC0 grant covers HPLT's packaging, not the web pages inside it.

## What Misstype ships and how it is licensed

The file contains no corpus text. Each of its 300,000 entries is a 40-bit hash
of a pair of dictionary words (both from Misstype's own McBopomofo-derived
lexicon) and one signed byte, a quantized association strength. Neither the
sentences nor the pages can be reconstructed from it. The table is used only
to choose between homophones (自 / 字) that the decoder already considers
equally pronounced, including words that sound alike once no tone is typed
(喝 / 何).

Misstype asserts no rights over these aggregate statistics and dedicates
whatever rights it holds in `homophone.bin` to the public domain under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/). This is
separate from the MIT license of Misstype's code. It makes no claim about the
web pages the counts were drawn from, which remain their owners'.

`word_model.bin` holds no corpus text either: 64-bit hashes of dictionary
words with smoothed unigram probabilities and backoff weights, 8,000,000
(previous word, word) pairs and 2,500,000 (word, word, word) trigrams, each a
word ID and a quantized conditional probability, kept by how much they improve
prediction, plus an embedded 3.65 MB int8 character reranker and a 10.87 MB modified
Chinese ELECTRA discriminator. See the separate [Apache license and change
notice](../ChineseELECTRA/README.md) for the latter. Sentences cannot
be rebuilt from it. Before counting, any text run identical to one of Misstype's
evaluation sentences was dropped. Misstype dedicates whatever rights it holds in
the HPLT-derived parameters to the public domain under CC0 1.0, on the same terms
as `homophone.bin`. The shipped `word_model.bin` also interpolates CC BY 4.0
Taiwan corpus n-gram statistics (`third_party/ChiaKeyLexiconV2/LICENSE.md`) and
the CC BY 4.0 libchewing `static_lm.arpa` bigram model
(`third_party/libchewing/LICENSE.md`); retain those CC BY 4.0 attributions
wherever `word_model.bin` is distributed. Its vocabulary includes the place names
of `place_names.tsv` (`third_party/TaiwanOpenData/LICENSE.md`); the model carries
only hashes of them. Build steps and checksums: `sources.json`, `word_model`.

## The V82 model

The V82 sentence reranker (`V82/` in the macOS preview build, `models/v82/` in
the repository) starts from Chinese ELECTRA base, which is Apache-2.0
([notice](../ChineseELECTRA/README.md)). Misstype trained it further to choose
between candidate conversions. The training text was short clauses (up to 32
characters) from `.tw` pages in shards `train-00000` to `train-00003`, the
shards pinned in `sources.json`. Text a user typed was not used.

HPLT's CC0 grant covers its packaging, not those pages. Their owners did not
individually license them for this training, and Misstype claims no rights in
them. Whether such training needs permission differs between countries and is
not settled. Anyone redistributing the model should make their own assessment.

The files hold quantized network weights, a character vocabulary and exit
parameters, and no stored training clauses. The model scores candidates the
decoder already proposed; it does not generate text. We have not tested
whether training text can be recovered from the weights.

## Take-down

If HPLT removes sources, or a rights holder raises a legitimate objection,
the table is regenerated without the affected sources (the steps are in
`sources.json`) and a new version ships; the table is optional and the
decoder falls back to its unchanged behavior without it. Deleting
`homophone.bin` or `word_model.bin` from an install turns that feature off.

The same applies to the V82 model: a rights holder can open an issue at
https://github.com/Yukaii/misstype/issues. After a legitimate objection the
model is withdrawn from new releases or retrained without the affected
sources. Copies already downloaded cannot be recalled. Choosing Standard in
Settings → Decoding stops using it.
