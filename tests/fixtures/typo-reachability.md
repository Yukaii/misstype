# A typo must leave the intended text one pick away

Issue #142: 怎麼辦 typed toneless with a stray ㄟ between ㄅ and ㄢ (`o`
sits next to `0`) became 怎麼北岸 / 怎麼背安, and no candidate offered
怎麼辦. Synthetic keys, shipping resources (`MISSTYPE_RESOURCES` or the
built app bundle), no personal dictionary or learning store:

```sh
core-zig/zig-out/bin/misstype-dev --decode 'ypak1o0'
core-zig/zig-out/bin/misstype-dev --session-trace 'ypak1o0' --show-candidates
core-zig/zig-out/bin/misstype-dev --decode '1uz;'
core-zig/zig-out/bin/misstype-dev --session-trace 'eibp' --show
core-zig/zig-out/bin/misstype-dev --session-trace 'yjof.' --show
```

At `761261a` there are three separate ways a one-key typo becomes
unreachable by picking:

1. The typo still spells valid syllables (`ypak1o0` reads ㄗㄣ ㄇㄜ ㄅㄟ ㄢ,
   `1uz;` reads 比方 where ㄉ was meant). A clean reading exists, so the
   repair search never runs; 怎麼辦 and 地方 appear in no candidate list.
2. The typo is in the first syllable and spells nothing (`eibp`, ㄍㄛㄖㄣ
   for 個人). Live conversion converts a run only from a syllable that reads
   as typed, so the whole run stays raw Zhuyin, the panel is empty and
   Return commits ㄍㄛㄖㄣ, although `--decode eibp` finds 個人.
3. The typo is in the last syllable and spells nothing (`yjof.`, ㄑㄡ for
   ㄏㄡ). The last three keys stay raw as a syllable in progress, and Return
   commits 最ㄑㄡ.

Expected after the change: `ypak1o0` keeps 怎麼北岸 first and offers 怎麼辦
second; `1uz;` keeps 比方 first and offers 地方 second; `eibp` previews and
commits 個人; `yjof.` previews 最後. 注音文 stays raw (`cccc`, `s,,,,cl`, a
trailing ㄏㄏ), and a Shift tap still reads a raw-looking run as English.

The core tests (`core-zig/src/tests/recovery_test.zig`) cover each case on a
small synthetic lexicon. Measurements are in `docs/lab-notebook.md`
(typo recovery lane, 2026-12-02); `tools/typo_reach.py` repeats the
one-typo-per-word sweep.
