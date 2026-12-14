"""Trace actual inference lists. Only train rows can reach the local teacher."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import re
import subprocess

from ranking_split import BASE, MODES, PROBE, ROOT, environment, partition, stream


def batch(cases):
    keys = "".join(k + "\n" for _, k, _ in cases)
    run = subprocess.run([PROBE, "--decode-batch", "-"], input=keys, env=environment(BASE),
                         capture_output=True, check=True, text=True)
    blocks = run.stdout.rstrip("\n").split("\n\n")
    events = run.stderr.split("case\n")[1:]
    session = subprocess.run([".cache/base", "--session-batch", "-", "--mixed-english"],
                             input=keys, env=environment(BASE), capture_output=True,
                             check=True, text=True)
    rows = []
    for case, block, trace, mixed in zip(cases, blocks, events, session.stdout.splitlines(), strict=True):
        name, _, ref = case
        names = [line.split("\t")[0] for line in block.splitlines()[1:]]
        gated, eos, margin = [], {}, 0
        for event in trace.splitlines():
            kind, *args = event.split("\t")
            if kind == "body":
                word, base, recovered, lp = args
                gated.append([word, float(base), int(recovered), float(lp)])
            elif kind == "eos":
                eos[args[0]] = float(args[1])
            elif kind == "margin":
                margin = float(args[0])
            else:
                raise ValueError(kind)
        assert len(gated) <= 8 and all(not g[2] or margin for g in gated)
        rows.append(dict(name=name, ref=ref, final=names, gate=gated, eos=eos, margin=margin,
                         switch=bool(re.search("[a-zA-Z]", json.loads(mixed)["before_fix"]))))
    return rows


def main():
    cases = [case for row in partition("train") for case in stream(row, True)]
    with ThreadPoolExecutor(5) as pool:
        rows = [r for chunk in pool.map(batch, [cases[i::5] for i in range(5)]) for r in chunk]
    stats = Counter()
    with (ROOT / "lists.tsv").open("w") as out, (ROOT / "audit.jsonl").open("w") as audit:
        for row in rows:
            gate = row["gate"]
            ref = row["ref"]
            names = [g[0] for g in gate]
            final = row["final"]
            first = final[:1] == [ref]
            trainable = len(gate) >= 2 and ref in names
            stats[row["name"]] += 1
            stats["first"] += first
            stats["switch"] += row["switch"]
            stats["scored"] += bool(gate)
            stats["eos"] += bool(row["eos"])
            stats["recovery"] += any(g[2] for g in gate)
            stats["outside_gate_miss"] += not first and not trainable
            stats["absent"] += ref not in final
            stats["rankable"] += trainable
            stats["rankable_win"] += trainable and first
            print(json.dumps(row, ensure_ascii=False), file=audit)
            if trainable:
                # Teacher diagnostics use guard-adjusted pre-body scores.
                base = [g[1] - row["margin"] * g[2] for g in gate]
                target = names.index(ref)
                mode = MODES.index(row["name"].replace("prefix/", "").split("/")[0])
                print(mode, target, sorted(base, reverse=True).index(base[target]), final.index(ref),
                      *(f"{t}|{v}" for t, v in zip(names, base)), sep="\t", file=out)
    print(len(cases), dict(stats))


if __name__ == "__main__":
    main()
