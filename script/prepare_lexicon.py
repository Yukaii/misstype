"""Build the native IME lexicon from pinned, checksum-verified source data.

Sources: McBopomofo (third_party/McBopomofo/sources.json) for readings and
scores; NAER 通用詞頻表 (third_party/NAER/sources.json) only to order single
chars for toneless input (toneless.tsv). Only build-time public dictionary
downloads; never uploads user input.
This is a Misstype frequency baseline, not McBopomofo's full LM compiler.
"""
import argparse
import hashlib
import json
import math
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


HETEROPHONE_STEP = 0.693147 * math.log(10)
HETEROPHONE_FLOOR = -6.8 * math.log(10)


def heterophone_score(score, rank):
    """Score of one reading of a heterophonic char (rank None = unlisted)."""
    if rank == 1:
        return score
    if score <= HETEROPHONE_FLOOR:
        shift = 3 if rank is None else (rank - 1)
        return score - HETEROPHONE_STEP * shift
    if rank is None:
        return HETEROPHONE_FLOOR
    return max(score - HETEROPHONE_STEP * (rank - 1), HETEROPHONE_FLOOR)


def apply_reading_order(entries, path):
    """Hand-reviewed single-syllable order: swap scores so `preferred`
    takes `displaced`'s place for that reading. Stale rows fail loudly."""
    if not path.exists():
        return
    for line in path.read_text(encoding='utf-8').splitlines():
        if not line or line.startswith('#'):
            continue
        reading, preferred, displaced = line.split('\t')
        a, b = (reading, preferred), (reading, displaced)
        if a not in entries or b not in entries:
            raise ValueError(f'reading_order.tsv row not in lexicon: {line!r}')
        if entries[a] < entries[b]:
            entries[a], entries[b] = entries[b], entries[a]


# Everyday Taiwanese readings McBopomofo lacks for words it has
# (docs/lab-notebook.md, 2026-12-08). Each category adds readings to
# existing words only, a step below the word's best reading and only on a
# reading no other word has (toned or toneless), so no homophone loses
# its reading; the word model indexes text, not readings, and needs no
# retraining.
COLLOQUIAL_STEP = math.log(2)
# `fusion`: 這/那/哪 + a measure word or demonstrative completion read with
# the 這一/那一/哪一 fusion (這個 ㄓㄟˋ-ㄍㄜ˙, 那些 ㄋㄟˋ-ㄒㄧㄝ, 哪些 ㄋㄟˇ-ㄒㄧㄝ).
# The single characters already carry these readings; their words did not.
FUSION = {'這': ('ㄓㄜˋ', 'ㄓㄟˋ'), '那': ('ㄋㄚˋ', 'ㄋㄟˋ'), '哪': ('ㄋㄚˇ', 'ㄋㄟˇ')}
FUSION_NEXT = set('個些樣邊裡兒種類次位件本篇家隻條部張段場份點天年回下陣句首支間台套片'
                  '塊筆趟堆群輛顆盒頁層批棵匹架局期集站區堂門封扇粒枝株盞艘頂季股具檔樁')
COLLOQUIAL_CATEGORIES = ('fusion', 'words', 'bu')


def colloquial_readings(entries, path, categories):
    """(reading, text) -> score rows to add; `entries` is not touched.
    `words`: the reviewed rows of Resources/colloquial_readings.tsv.
    `bu`: 不 words McBopomofo lists only with the sandhi ㄅㄨˊ, also with
    the citation ㄅㄨˋ that many typists key (tone tolerance already
    reaches them at a cost)."""
    best, owners = {}, {}
    for (reading, text), score in entries.items():
        best[text] = max(score, best.get(text, -math.inf))
        for key in (reading, toneless_base(reading)):
            owners.setdefault(key, set()).add(text)
    added = {}

    def add(reading, text):
        # Never on a reading another word already has, toned or toneless
        # (攜帶 read ㄒㄧㄝˊ-ㄉㄞˋ is 鞋帶's reading, 那個 read ㄋㄟㄍㄜ is
        # 內閣's): with the word model's context such a variant can take a
        # sentence the typist meant for the owner.
        if (reading, text) in entries:
            return
        if owners.get(reading, set()) - {text} or owners.get(toneless_base(reading), set()) - {text}:
            return
        added[(reading, text)] = best[text] - COLLOQUIAL_STEP

    for (reading, text) in list(entries):
        if len(text) < 2:
            continue
        first, *rest = reading.split('-')
        if 'fusion' in categories and text[0] in FUSION and text[1] in FUSION_NEXT and first == FUSION[text[0]][0]:
            add('-'.join([FUSION[text[0]][1], *rest]), text)
        if 'bu' in categories and text[0] == '不' and first == 'ㄅㄨˊ':
            add('-'.join(['ㄅㄨˋ', *rest]), text)
    if 'words' in categories and path.exists():
        for line in path.read_text(encoding='utf-8').splitlines():
            if not line or line.startswith('#'):
                continue
            text, reading = line.split('\t')[:2]
            if text not in best or len(reading.split('-')) != len(text):
                raise ValueError(f'colloquial_readings.tsv row not in lexicon: {line!r}')
            add(reading, text)
    return added


def fetch_pinned(manifest_path, cache):
    """Download (once) and checksum-verify every file of a pinned manifest;
    returns the last file's cached path."""
    manifest = json.loads(manifest_path.read_text())
    repository = manifest['repository'].removeprefix('https://github.com/')
    cache.mkdir(parents=True, exist_ok=True)
    target = None
    for path, digest in manifest['files'].items():
        target = cache / Path(path).name
        if not target.exists():
            url = f"https://raw.githubusercontent.com/{repository}/{manifest['commit']}/{path}"
            data = urllib.request.urlopen(url, timeout=60).read()
            if hashlib.sha256(data).hexdigest() != digest:
                raise ValueError(f'checksum mismatch: {path}')
            target.write_bytes(data)
        if hashlib.sha256(target.read_bytes()).hexdigest() != digest:
            raise ValueError(f'cached checksum mismatch: {path}')
    return target


def load_word_frequency(path):
    """`word<TAB>per_million` (NAER 通用詞頻表 subset) -> probability."""
    table = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        fields = line.split('\t')
        if len(fields) == 2 and not line.startswith('#'):
            try:
                table[fields[0]] = float(fields[1]) / 1e6
            except ValueError:
                continue
    return table


def toneless_base(reading):
    return ''.join(c for c in reading if c not in 'ˊˇˋ˙')


def toneless_order(entries, general, ranked):
    """Toneless-input scores for single chars. Chars sharing a toneless
    base (ㄔ/ㄔˊ/ㄔˇ/ㄔˋ) trade score slots by standalone frequency: the
    group's score multiset is unchanged (word/char balance and repair costs
    keep their scale), only who holds which slot moves. Toneless input
    compares across tones, where McBopomofo's char counts (bound morphemes
    included: 持 via 支持) beat standalone use (吃). Secondary heterophone
    readings and chars missing from the table keep their scores. Returns
    only the changed (reading, text) -> score; `entries` is not touched, so
    toned input keeps the corpus order."""
    groups = {}
    for (reading, text), score in entries.items():
        if len(text) != 1 or '-' in reading or text not in general:
            continue
        rank = ranked.get(text, {}).get(reading, 1 if text not in ranked else None)
        if rank != 1:
            continue
        groups.setdefault(toneless_base(reading), []).append((reading, text))
    changed = {}
    for keys in groups.values():
        if len(keys) < 2:
            continue
        scores = sorted((entries[key] for key in keys), reverse=True)
        order = sorted(keys, key=lambda key: (-general[key[1]], -entries[key]))
        for key, score in zip(order, scores):
            if entries[key] != score:
                changed[key] = score
    return changed


def prepare_english(root):
    """`word<TAB>ln p` for lowercase a-z words of the pinned English list.
    Used only to recognize English typed without a mode switch."""
    source = fetch_pinned(root / 'third_party/FrequencyWords/sources.json',
                          root / '.cache/frequencywords')
    rows = []
    for line in source.read_text(encoding='utf-8').splitlines():
        fields = line.split()
        if (len(fields) == 2 and fields[0].isascii() and fields[0].isalpha()
                and fields[0].islower() and fields[1].isdigit()):
            rows.append((fields[0], int(fields[1])))
    total = sum(count for _, count in rows)
    target = source.with_name('english.tsv')
    target.write_text(''.join(f'{word}\t{math.log(count / total):.6f}\n' for word, count in rows))
    print(f'Prepared {len(rows):,} English words: {target}')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--word-frequency', type=Path,
                        help='word<TAB>per_million table (default: pinned NAER subset)')
    parser.add_argument('--out', type=Path, help='lexicon.tsv path (toneless.tsv beside it)')
    parser.add_argument('--colloquial', default=','.join(COLLOQUIAL_CATEGORIES),
                        help='comma list of colloquial reading categories to add '
                             f'({", ".join(COLLOQUIAL_CATEGORIES)}; "" for none)')
    args = parser.parse_args()
    cache = ROOT / '.cache/mcbopomofo'
    fetch_pinned(ROOT / 'third_party/McBopomofo/sources.json', cache)

    counts = {}
    for line in (cache / 'phrase.occ').read_text().splitlines():
        fields = line.split()
        if len(fields) == 2:
            counts[fields[0]] = float(fields[1])
    total = sum(counts.values()) + len(counts)
    # Heterophones (破音字): McBopomofo's cook.py gives a single char's full
    # frequency only to its heterophony1 reading; heterophony2/3 readings
    # drop 0.693 per rank, anything else sits at the floor. Its values are
    # log10, so in our natural-log units the step is 0.693*ln(10) and the
    # floor -6.8*ln(10). Without this every reading of 暫 (ㄓㄢˋ, and the
    # variant ㄗㄢˋ) carried the char's whole count and 暫 beat 讚 for ㄗㄢˋ.
    ranked = {}
    for rank in (1, 2, 3):
        for line in (cache / f'heterophony{rank}.list').read_text().splitlines():
            fields = line.split()
            if len(fields) == 2 and not line.startswith('#'):
                ranked.setdefault(fields[0], {})[fields[1]] = rank
    entries = {}
    attested_readings = set()
    for filename in ('BPMFBase.txt', 'BPMFMappings.txt'):
        for line in (cache / filename).read_text().splitlines():
            fields = line.split()
            if len(fields) < 2 or line.startswith('#'):
                continue
            text = fields[0]
            readings = fields[1:2] if filename == 'BPMFBase.txt' else fields[1:]
            if not all(all('\u3105' <= c <= '\u3129' or c in 'ˊˇˋ˙' for c in r) for r in readings):
                continue
            if not 1 <= len(readings) <= 8 or len(text) != len(readings):
                continue
            # Skip standalone Bopomofo, punctuation and unattested multi-char
            # phrases; keep every single-character reading in BPMFBase.txt so
            # rare or variant characters remain typeable.
            count = counts.get(text, 0)
            if (count <= 0 and filename != 'BPMFBase.txt') or all('\u3105' <= c <= '\u3129' for c in text):
                continue
            normalized = [r.replace('˙', '') + '˙' if '˙' in r else r for r in readings]
            reading = '-'.join(normalized)
            score = math.log((count + 1) / total)
            if len(text) == 1 and text in ranked:
                score = heterophone_score(score, ranked[text].get(readings[0]))
            entries[(reading, text)] = score
            if count > 0:
                attested_readings.update(normalized)
    apply_reading_order(entries, ROOT / 'Resources/reading_order.tsv')
    categories = {c for c in args.colloquial.split(',') if c}
    if categories - set(COLLOQUIAL_CATEGORIES):
        parser.error(f'unknown --colloquial category: {sorted(categories - set(COLLOQUIAL_CATEGORIES))}')
    colloquial = colloquial_readings(entries, ROOT / 'Resources/colloquial_readings.tsv', categories)
    entries.update(colloquial)
    print(f'Added {len(colloquial):,} colloquial readings ({",".join(sorted(categories)) or "none"})')
    general = load_word_frequency(args.word_frequency or fetch_pinned(
        ROOT / 'third_party/NAER/sources.json', ROOT / '.cache/naer'))
    toneless = toneless_order(entries, general, ranked)
    toneless_path = (args.out or cache / 'lexicon.tsv').with_name('toneless.tsv')
    toneless_path.write_text(''.join(f'{reading}\t{text}\t{score:.6f}\n'
                                     for (reading, text), score in sorted(toneless.items())))
    print(f'Prepared {len(toneless):,} toneless overrides: {toneless_path}')
    output = args.out or cache / 'lexicon.tsv'
    unattested = sorted({r for r, _ in entries if '-' not in r and r not in attested_readings})
    header = ('# unattested\t' + '\t'.join(unattested) + '\n') if unattested else ''
    output.write_text(header + ''.join(f'{reading}\t{text}\t{score:.6f}\n'
                                        for (reading, text), score in sorted(entries.items())))
    print(f'Prepared {len(entries):,} lexicon entries: {output}')
    prepare_english(ROOT)


if __name__ == '__main__':
    main()
