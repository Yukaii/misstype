# ChiaKey Lexicon V2 corpus statistics — attribution

ChiaKey Lexicon contributors, *ChiaKey Lexicon V2*,
https://github.com/chiakich/ChiaKey-Lexicon-V2
(release tag `stats-2026.12.12b`, asset `v2-stats-2026.12.12b.tar.zst`,
pinned with SHA-256 in `sources.json`).

License: **CC BY 4.0** (https://creativecommons.org/licenses/by/4.0/legalcode).
Per the upstream repository `LICENSE` and `README.md`, corpus statistics
created by the project are licensed under CC BY 4.0.

## Scope of use

Misstype uses **only** the CC BY 4.0 aggregate n-gram count tables from the
statistics archive (`all-c4.tsv`, `start-*.tsv`, `end-*.tsv`). Misstype does
**not** ingest or redistribute any LGPL word lists (`libchewing-data`,
`rime-essay`) or CC BY-ND dictionary readings from the upstream repository.

## Changes made by Misstype

`tools/mix_word_lm.py` hashes each token onto Misstype's existing McBopomofo-
and TaiwanOpenData-derived vocabulary (dropping any out-of-vocabulary words),
applies balanced register weights, absolute discounting (`D = 0.75`,
`min_raw = 5`), mixes with the libchewing CC BY 4.0 language model at 30 %,
and interpolates the resulting unigram and bigram probabilities into
`Resources/word_model.bin` (keeping only 64-bit hashes and quantized
probabilities, no corpus text). Because `Resources/word_model.bin` adapts
CC BY 4.0 statistics, retain this attribution, the license link, and this
change description wherever `word_model.bin` is distributed. This data
attribution is separate from Misstype's MIT-licensed code.
