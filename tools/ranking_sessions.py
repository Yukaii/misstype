"""Compare v1 Session regressions and benchmark locked configurations."""
import argparse
from collections import defaultdict
import json
import os
import random
from pathlib import Path

import first_choice_eval
import probe_forgiving
import probe_pipeline
import typing_eval
import typo_reach
from ranking_eval import MODELS, ROOT, manifest, pairs
from ranking_split import environment


def sessions(name):
    for key in list(os.environ):
        if key.startswith("MISSTYPE_"):
            del os.environ[key]
    os.environ.update(environment(MODELS[name]))
    binary = Path(".cache/compact" if name == "compact" else ".cache/base")
    typing_eval.BIN = first_choice_eval.APP_BIN = binary
    cases = typing_eval.build_cases(["dev", "holdout", "mixed-dev", "mixed-holdout"],
                                    2, list(typing_eval.ENGLISH_METHODS))
    typing_eval.run(cases, 6)
    summary, per_case = typing_eval.score(cases)
    typing_eval.save(ROOT / f"{name}.te", {"build": "fast"}, summary, per_case)
    rng = random.Random(7)
    z2k = typo_reach.misstype_dev.zhuyin_to_key()
    words = typo_reach.common_words(typo_reach.resources() / "lexicon.tsv", 400)
    rows = typo_reach.run([c for reading, text in words for c in typo_reach.typo_cases(reading, text, rng, z2k)], binary)
    (ROOT / f"{name}.reach").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
    probe_forgiving.main()


def compare(winner):
    def load(name):
        cases = json.loads((ROOT / f"{name}.te").read_text())["cases"]
        reach = [json.loads(s) for s in (ROOT / f"{name}.reach").read_text().splitlines()]
        return cases, reach
    before, old = load("base")
    assert (before, old) == load("compact")
    after, new = load(winner)
    assert before.keys() == after.keys() and len(before) == 12600
    groups = defaultdict(list)
    for key in before:
        track, persona, _, ref = key.split("|", 3)
        group = track.split(":")[0]
        for tag in {group, track, group + "/" + persona}:
            groups[tag].append((len(ref), before[key], after[key]))
    for tag, rows in sorted(groups.items()):
        def values(i):
            reached = [(row[0], row[i]) for row in rows if row[i]["reached"]]
            return (sum(row[i]["exact"] for row in rows),
                    round(100 * sum(r["picks"] for _, r in reached) / sum(n for n, _ in reached), 3),
                    round(sum(r["fix_keys"] for _, r in reached) / len(reached), 3),
                    len(rows) - len(reached))
        print(tag, len(rows), values(1), values(2),
              pairs([r["exact"] for _, r, _ in rows], [r["exact"] for _, _, r in rows]))
    print("picks fewer/more", sum(after[k]["picks"] < v["picks"] for k, v in before.items()),
          sum(after[k]["picks"] > v["picks"] for k, v in before.items()))
    for cls in typo_reach.CLASSES:
        print(cls, *(typo_reach.unreachable(rows)[cls] for rows in (old, new)),
              pairs(*[[r["reached"] for r in rows if r["cls"] == cls] for rows in (old, new)]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("task", choices=("run", "compare", "bench"))
    args = parser.parse_args()
    frozen = json.loads((ROOT / "locked.json").read_text())
    winner = frozen["winner"]
    assert manifest(winner) == frozen
    envs = {name: environment(MODELS[name]) for name in frozen["files"]}
    if args.task == "bench":
        probe_pipeline.RUNS = {
            name: (Path(".cache/compact" if name == "compact" else ".cache/base"),
                   {"MISSTYPE_WORD_LM": str(MODELS[name].resolve())})
            for name in envs}
        probe_pipeline.bench(False)
    else:
        if args.task == "run":
            for name in envs:
                sessions(name)
        compare(winner)
