# libchewing static bigram language model (`static_lm.arpa`) — attribution

Chewing Project, *libchewing-data*,
https://codeberg.org/chewing/libchewing-data
(tag `v2026.12.10`, `dict/chewing_v4/static_lm.arpa`, pinned with SHA-256 in
`sources.json`).

License: **CC BY 4.0** (https://creativecommons.org/licenses/by/4.0/legalcode),
as declared in upstream `dict/chewing_v4/README.md`.

## Scope of use

Misstype uses **only** the CC BY 4.0 `dict/chewing_v4/static_lm.arpa` bigram
language model (trained on CC-100). Misstype does **not** ingest or
redistribute the LGPL dictionary word lists (`word.csv`, `tsi.csv`) from
`libchewing-data`.

## Changes made by Misstype

`tools/mix_word_lm.py` maps unigram and bigram probabilities from
`static_lm.arpa` strictly by 64-bit FNV-1a hash onto Misstype's existing
vocabulary, blends them at 30 % with the CC BY 4.0 Taiwan corpus statistics,
and interpolates the result into `Resources/word_model.bin` (hashed word IDs
and quantized probabilities only; no corpus text or word lists are stored).
Retain this attribution, the license link, and this change description
wherever `word_model.bin` is distributed. This data attribution is separate
from Misstype's MIT-licensed code.
