# Chinese ELECTRA

The Chinese ELECTRA models by Yiming Cui, Wanxiang Che, Ting Liu, Bing Qin,
Shijin Wang and Guoping Hu (Harbin Institute of Technology and iFLYTEK
Research) are distributed under the [Apache License 2.0](LICENSE).
See [Chinese ELECTRA](https://github.com/ymcui/Chinese-ELECTRA) and
[Revisiting Pre-Trained Models for Chinese Natural Language Processing](https://aclanthology.org/2020.findings-emnlp.58/).

## Changes by Misstype

- [Small discriminator](https://huggingface.co/hfl/chinese-electra-180g-small-discriminator/tree/826a243f3f387450ef8d70de9c3d0706d8d8e924).
  Misstype adapted the model to rerank candidates for Traditional Chinese
  phonetic input, reduced the vocabulary and quantized the weights. The
  modified MSED v1 weights are embedded in `word_model.bin`.
- [Base discriminator](https://huggingface.co/hfl/chinese-electra-180g-base-discriminator/tree/693c1a7e58307777ad4cdf6b80b47c777c028572).
  The macOS 8-layer sentence judge `t83v3.msed` (replacing v0.8.0's
  `h8bv3.msed`) is a modified, distilled eight-layer model for scoring
  candidates together across full-tone, partial-tone, and toneless commits.
  Misstype continued training from the distilled v0.8.0 eight-layer weights
  (originally distilled from a 12-layer teacher derived from Chinese ELECTRA
  base), removed the embedding projection, and exported quantized weights in
  MSED v3 format. The two companion probes (`t83_p46.msex`, `t83_own_0.95.msex`)
  allow early exits after layers four and six. The training text came from
  HPLT 2.0 web pages; see [the source and its limits](../HPLT/LICENSE.md#the-macos-sentence-judge-and-syllable-encoder).

Note: the companion 4-layer syllable encoder (`model94b.mssy`) is trained from
random initialization and does **not** use Chinese ELECTRA weights.

The accompanying Apache license applies to the Chinese ELECTRA components.
Attributions for the other components of the word model are in the
[third-party notices](../../THIRD_PARTY_NOTICES.md).
