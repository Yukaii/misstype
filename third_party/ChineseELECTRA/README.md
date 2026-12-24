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
  The optional V82 model `h8bv3.msed` is a modified, distilled eight-layer
  model for scoring candidates together. Misstype trained it for homophone
  selection, removed the embedding projection and exported quantized weights
  in MSED v3 format. The two companion probes allow early exits after layers
  four and six. The training text came from HPLT 2.0 web pages; see
  [the source and its limits](../HPLT/LICENSE.md#the-v82-model).

The accompanying Apache license applies to the Chinese ELECTRA components.
Attributions for the other components of the word model are in the
[third-party notices](../../THIRD_PARTY_NOTICES.md).
