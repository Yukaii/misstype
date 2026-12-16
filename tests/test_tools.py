import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

TOOLS = Path(__file__).parent.parent / "tools"
FIXTURES = Path(__file__).parent / "fixtures"


def load_tool(name):
    spec = importlib.util.spec_from_file_location(name, TOOLS / f"{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


misstype_dev = load_tool("misstype_dev")
bench = load_tool("bench")
replay = load_tool("replay")
noise = load_tool("noise")
lm_rescore = load_tool("lm_rescore")
lm_choose = load_tool("lm_choose")
cursor_replay = load_tool("cursor_replay")
learned = load_tool("learned")
typing_eval = load_tool("typing_eval")
reserve_eval = load_tool("reserve_eval")
typo_reach = load_tool("typo_reach")
_spec = importlib.util.spec_from_file_location(
    "prepare_lexicon", TOOLS.parent / "script" / "prepare_lexicon.py")
assert _spec is not None and _spec.loader is not None
prepare_lexicon = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(prepare_lexicon)


class ToolTests(unittest.TestCase):
    def test_external_reservation_excludes_duplicate_legacy_and_known_sentences(self):
        rows = [("a", "舊評估句", "old"), ("b", "已知句子", "known"),
                ("c", "新評估句", "new"), ("z", "舊評估句", "duplicate")]
        selected = reserve_eval.sample(rows, {"已知句子"}, legacy=1, count=1)
        self.assertEqual(selected, [("c", "新評估句", "new")])
        self.assertEqual(selected, reserve_eval.sample(list(reversed(rows)), {"已知句子"}, 1, 1))
        with self.assertRaises(ValueError):
            reserve_eval.sample(rows, {"已知句子"}, legacy=1, count=2)

    def test_typo_reach_makes_one_typo_per_class(self):
        import random
        z2k = {"ㄋ": "s", "ㄧ": "u", "ㄏ": "c", "ㄠ": "l"}
        cases = typo_reach.typo_cases("ㄋㄧˇ-ㄏㄠˇ", "你好", random.Random(1), z2k)
        by_class = {cls: keys for cls, _, keys in cases}
        self.assertEqual("su3cl3", by_class["toned"])
        self.assertEqual("sucl", by_class["toneless"])
        self.assertEqual(set(typo_reach.CLASSES), set(by_class))
        # One edit each: a tone key swapped, a key added, a key replaced.
        self.assertEqual(len("su3cl3"), len(by_class["tone"]))
        self.assertNotEqual("su3cl3", by_class["tone"])
        self.assertEqual(len("sucl") + 1, len(by_class["stray"]))
        self.assertEqual(len("sucl"), len(by_class["neighbor"]))
        self.assertNotEqual("sucl", by_class["neighbor"])
        self.assertEqual(cases, typo_reach.typo_cases("ㄋㄧˇ-ㄏㄠˇ", "你好", random.Random(1), z2k))

    def test_cer_counts_character_edits(self):
        self.assertEqual(bench.cer("你好", "你好"), 0.0)
        self.assertAlmostEqual(bench.cer("你好", "你"), 0.5)
        self.assertEqual(bench.cer("", ""), 0.0)
        self.assertEqual(bench.cer("", "你"), 1.0)
        self.assertEqual(bench.levenshtein("kitten", "sitting"), 3)

    def test_group_of_splits_keyboard_and_touch_paths(self):
        self.assertEqual(bench.group_of("keyboard-ni.jsonl"), "keyboard")
        self.assertEqual(bench.group_of("touch-ni-hao.jsonl"), "touch")
        self.assertEqual(bench.group_of("notes.txt"), "other")

    def test_trace_input_translates_prototype_key_codes(self):
        events = [{"kind": "key", "code": c} for c in
                  ("SPACE", "BPMF:s", "BPMF:u", "BPMF:3", "SPACE", "LATIN:AI", "LATIN:!", "BPMF:SPACE")]
        # Leading and post-tone SPACE were separators; later SPACE is the key.
        self.assertEqual(misstype_dev.trace_input(events), ("keys", "su3AI！ "))

    def test_trace_input_reads_touch_taps(self):
        events = misstype_dev.load_trace(FIXTURES / "touch-ni-hao.jsonl")
        kind, taps = misstype_dev.trace_input(events)
        self.assertEqual(kind, "touch")
        self.assertEqual(taps[0], ("l", 0.5, 0.8))


@unittest.skipUnless(misstype_dev.BIN.exists(),
                     "needs misstype-dev: cd core-zig && zig build")
class ZigToolTests(unittest.TestCase):
    def test_replay_summarizes_a_trace(self):
        summary = replay.summarize(FIXTURES / "touch-ni-hao.jsonl")
        self.assertEqual(summary["text"], "你好")
        self.assertEqual(summary["path"], "touch")

    def test_bench_passes_on_the_fixed_fixture_set(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(bench.main([]), 0)

    def test_keymap_matches_dachen(self):
        self.assertEqual(misstype_dev.keymap()["s"], "ㄋ")
        self.assertEqual(misstype_dev.keymap()["3"], "ˇ")
        self.assertEqual(len(misstype_dev.keymap()), 37 + 4)

    def test_noise_is_deterministic_per_seed(self):
        first = noise.jitter_trace(["s", "u", "3"], 0.10, seed=7)
        self.assertEqual(first, noise.jitter_trace(["s", "u", "3"], 0.10, seed=7))
        self.assertNotEqual(first, noise.jitter_trace(["s", "u", "3"], 0.10, seed=8))

    def test_noise_radius_zero_taps_key_centers(self):
        self.assertEqual(noise.jitter_trace(["s", "u", "3"], 0.0, seed=1),
                         [("l", 0.5, 0.8), ("r", 0.88, 0.23), ("l", 0.7, 0.1)])

    def test_noise_clamps_to_the_surface(self):
        for _, x, y in noise.jitter_trace(["s", "y", "-"], 0.6, seed=3):
            self.assertTrue(0 <= x <= 1 and 0 <= y <= 1)

    def test_sweep_exact_input_always_decodes(self):
        rows = noise.sweep(noise.PROBES, [0.0, 0.10], seeds=8)
        self.assertEqual(len(rows), len(noise.PROBES) * 2)
        for row in rows:
            with self.subTest(probe=row["probe"], radius=row["radius"]):
                self.assertLessEqual(row["exact"], row["touch"])
                if row["radius"] == 0.0:
                    self.assertEqual(row["touch"], 1.0)

    def test_single_syllable_decode_uncapped_past_64(self):
        with tempfile.TemporaryDirectory() as directory:
            res = Path(directory)
            rows = [f"ㄩˋ\t{chr(0x4E00 + i)}\t-{5 + i / 10:.1f}" for i in range(80)]
            (res / "lexicon.tsv").write_text("\n".join(rows) + "\n", encoding="utf-8")
            (res / "toneless.tsv").write_text("", encoding="utf-8")
            (res / "english.tsv").write_text("", encoding="utf-8")
            out = misstype_dev.run("--resources", str(res), "--decode", "m4")
            texts = [line.split("\t", 1)[0] for line in out.splitlines()[1:] if line]
            self.assertIn(chr(0x4E00 + 79), texts)
            self.assertGreaterEqual(len(texts), 80)

    @unittest.skipUnless(
        (misstype_dev.ROOT / ".cache/mcbopomofo/lexicon.tsv").exists(),
        "needs prepared lexicon in .cache/mcbopomofo",
    )
    def test_prepared_lexicon_includes_yu_for_m4(self):
        with tempfile.TemporaryDirectory() as directory:
            res = Path(directory)
            cache = misstype_dev.ROOT / ".cache/mcbopomofo"
            (res / "lexicon.tsv").symlink_to(cache / "lexicon.tsv")
            if (cache / "toneless.tsv").exists():
                (res / "toneless.tsv").symlink_to(cache / "toneless.tsv")
            out = misstype_dev.run("--resources", str(res), "--decode", "m4")
            texts = [line.split("\t", 1)[0] for line in out.splitlines()[1:] if line]
            self.assertIn("鈺", texts)


    @unittest.skipUnless(
        (misstype_dev.ROOT / ".cache/mcbopomofo/lexicon.tsv").exists()
        and (misstype_dev.ROOT / "Resources/word_model.bin").read_bytes()[:4] == b"MSTL",
        "needs the prepared lexicon and the word model (git lfs pull)",
    )
    def test_return_commits_the_full_decode_over_a_settled_word(self):
        import os
        import subprocess
        fixture = json.loads((FIXTURES / "commit-revises-settled.json").read_text(encoding="utf-8"))
        root = misstype_dev.ROOT
        with tempfile.TemporaryDirectory() as directory:
            res = Path(directory)
            for f in (".cache/mcbopomofo/lexicon.tsv", ".cache/mcbopomofo/toneless.tsv",
                      ".cache/frequencywords/english.tsv", "Resources/local_phrases.tsv",
                      "Resources/homophone.bin", "Resources/place_names.tsv"):
                if (root / f).exists():
                    (res / Path(f).name).symlink_to(root / f)
            env = dict(os.environ, MISSTYPE_RESOURCES=str(res),
                       MISSTYPE_WORD_LM=str(root / "Resources/word_model.bin"), MISSTYPE_WORD_LM_WEIGHT="0.5")
            env.pop("MISSTYPE_COMMIT_REVISE_MARGIN", None)

            def commit(extra):
                out = subprocess.run([str(misstype_dev.BIN), "--session-batch", "-"], input=fixture["keys"] + "⏎\n",
                                     capture_output=True, text=True, check=True, env=dict(env, **extra)).stdout
                return json.loads(out)["final"]

            top = subprocess.run([str(misstype_dev.BIN), "--decode", fixture["keys"]], capture_output=True,
                                 text=True, check=True, env=env).stdout.splitlines()[1].split("\t")[0]
            self.assertEqual(top, fixture["commit"])
            self.assertEqual(commit({}), fixture["commit"])
            # Without the revision the settled preview is what commits: the
            # fixture still exercises the path.
            self.assertEqual(commit({"MISSTYPE_COMMIT_REVISE_MARGIN": "inf"}), fixture["settled_preview"])

    def test_shift_space_and_auto_space_fixture(self):
        fixture = json.loads((FIXTURES / "shift-space-auto-space.json").read_text(encoding="utf-8"))
        import os
        import subprocess
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "lexicon.tsv").write_text("\n".join(fixture["lexicon"]) + "\n", encoding="utf-8")
            env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
            env["MISSTYPE_RESOURCES"] = directory
            for case in fixture["cases"]:
                out = subprocess.run([str(misstype_dev.BIN), "--session-trace", case["keys"], *case["flags"]],
                                     capture_output=True, text=True, check=True, env=env).stdout
                final = next(line.split("\t", 1)[1] for line in out.splitlines() if line.startswith("final\t"))
                self.assertEqual(final, case["final"], case)


class MoreToolTests(unittest.TestCase):
    def test_parse_evidence_keeps_tones_attached(self):
        bases = {"ㄋㄧ", "ㄏㄠ", "ㄗㄠ", "ㄕㄤ"}
        evidence = lm_rescore.parse_evidence("su3cl4", bases)
        self.assertEqual(evidence, [
            {"base": "ㄋㄧ", "tone": "ˇ", "tone_key": "3"},
            {"base": "ㄏㄠ", "tone": "ˋ", "tone_key": "4"},
        ])

    def test_jev_state_keeps_raw_input_and_candidate_provenance(self):
        state = json.loads(lm_choose.build_jev_state(
            "su3cl4",
            [{"base": "ㄋㄧ", "tone": "ˇ", "tone_key": "3"}],
            ["你好", "泥好"],
            [{"rank": 1, "score": -1.0, "repairs": 0, "unresolved": 0},
             {"rank": 2, "score": -2.0, "repairs": 1, "unresolved": 0}],
            user_context="開場問候",
        ))
        self.assertEqual(state["phonetic_input"]["raw_keys"], "su3cl4")
        self.assertEqual(state["phonetic_input"]["syllables"][0]["tone"], "ˇ")
        self.assertEqual(state["candidates"][1]["repairs"], 1)
        self.assertEqual(state["user_context"], "開場問候")

    def test_jev_rich_state_exposes_alignment_and_contract(self):
        state = json.loads(lm_choose.build_jev_state(
            "su3",
            [{"base": "ㄋㄧ", "tone": "ˇ", "tone_key": "3"}],
            ["你", "泥"],
            [{"rank": 1, "score": -1.0}, {"rank": 2, "score": -2.0}],
            char_bases={"你": {"ㄋㄧ"}, "泥": {"ㄋㄧ"}},
            rich_context=True,
        ))
        self.assertTrue(state["decoder_contract"]["candidate_rank_is_offline_provenance"])
        self.assertTrue(state["candidates"][0]["phonetic_alignment"]["length_match"])
        self.assertTrue(state["candidates"][1]["phonetic_alignment"]["characters"][0]["base_match"])
        self.assertEqual(state["candidates"][1]["diff_from_candidate_1"],
                         [{"position": 1, "offline": "你", "candidate": "泥"}])

    def test_jev_choice_job_numbers_criteria_by_offline_rank(self):
        job = lm_choose.jev_choice_job(
            ["你好", "泥好"], [{"base": "ㄋㄧ", "tone": "ˇ", "tone_key": "3"}],
            "multilingual", raw_keys="su3cl4")
        pick = job["questions"]["pick"]
        self.assertEqual(pick["type"], "choice")
        self.assertEqual(pick["criteria"], {"1": "你好", "2": "泥好"})
        self.assertEqual(json.loads(job["state"])["phonetic_input"]["raw_keys"], "su3cl4")

    def test_choice_answer_abstains_outside_candidate_list(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(lm_choose.parse_choice_answer(
                {"choice": "2", "probabilities": {"1": 0.3, "2": 0.7}}, 2), (1, 0.7))
            self.assertEqual(lm_choose.parse_choice_answer(
                {"choice": "9", "probabilities": {"9": 1.0}}, 2), (None, 1.0))
            self.assertEqual(lm_choose.parse_choice_answer(
                {"choice": "你好"}, 2), (None, None))

    def test_local_jev_url_must_be_loopback(self):
        self.assertTrue(lm_choose.is_loopback_url("http://127.0.0.1:8000/v1/systemone"))
        self.assertTrue(lm_choose.is_loopback_url("http://localhost:8001/predict"))
        self.assertFalse(lm_choose.is_loopback_url("https://ai-gateway.vercel.sh/v4"))
        self.assertFalse(lm_choose.is_loopback_url("http://127.0.0.1.example.com/"))

    @unittest.skipUnless(misstype_dev.BIN.exists(), "needs misstype-dev")
    def test_cursor_replay_encodes_both_typing_styles(self):
        self.assertEqual(cursor_replay.encode("ㄋㄧˇ ㄏㄠˇ ㄇㄚ˙", toned=True), "su3cl3a87")
        self.assertEqual(cursor_replay.encode("ㄊㄚ ㄕㄨㄛ", toned=True), "w8 gji ")
        self.assertEqual(cursor_replay.encode("ㄋㄧˇ ㄏㄠˇ", toned=False), "sucl")
        for _, readings in cursor_replay.SEED:
            cursor_replay.encode(readings, toned=True)  # every symbol maps

    def test_cursor_replay_reads_sentences_from_lexicon_words(self):
        reverse = {"一下": ("ㄧ ㄒㄧㄚˋ", -8.5), "一": ("ㄧ", -4.0),
                   "下": ("ㄒㄧㄚˋ", -5.0), "了": ("ㄌㄜ˙", -5.3)}
        self.assertEqual(cursor_replay.readings_for("一下了", reverse), "ㄧ ㄒㄧㄚˋ ㄌㄜ˙")
        with self.assertRaises(ValueError):
            cursor_replay.readings_for("一X", reverse)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lexicon.tsv"
            path.write_text("ㄌㄜ˙\t了\t-5.3\nㄌㄧㄠˇ\t了\t-5.3\nㄧ-ㄒㄧㄚˋ\t一下\t-8.5\n",
                            encoding="utf-8")
            reverse = cursor_replay.load_reverse_lexicon(path)
        self.assertEqual(reverse["了"][0], "ㄌㄜ˙")
        self.assertEqual(reverse["一下"][0], "ㄧ ㄒㄧㄚˋ")

    def test_learned_splits_word_and_context_entries(self):
        store = {"version": 2, "entries": {
            "ㄉㄚㄉㄨㄟ": {"打對": {"count": 2, "updatedAt": 0}},
            "下次|ㄗㄞ": {"再": {"count": 9, "updatedAt": 0}}}}
        words, contexts = learned.rows(store)
        self.assertEqual(words, [("ㄉㄚㄉㄨㄟ", "打對", 2, 7.0)])
        self.assertEqual(contexts, [("下次", "ㄗㄞ", "再", 9, 10.0)])

    def test_cursor_replay_parses_binary_output(self):
        stdout = ("entries=1 user=0\n大對\t-7.0\trepairs=0 unresolved=0\n"
                  "replay aligned picks=- ranks=\n"
                  "replay startAtCursor picks=1 ranks=0 learned=ㄉㄚㄉㄨㄟ=打對\n")
        outcomes = cursor_replay.parse_replay(stdout)
        self.assertEqual(outcomes["aligned"],
                         {"picks": None, "ranks": [], "learned": [], "top1": "大對"})
        self.assertEqual(outcomes["startAtCursor"]["picks"], 1)
        self.assertEqual(outcomes["startAtCursor"]["ranks"], [0])
        self.assertEqual(outcomes["startAtCursor"]["learned"], ["ㄉㄚㄉㄨㄟ=打對"])

    def test_user_preferences_are_scoped_to_matching_readings(self):
        payload = {
            "version": 1,
            "entries": {
                "ㄋㄧㄏㄠ": {
                    "妳好": {"count": 2, "updatedAt": 123.0},
                    "你好": {"count": 1, "updatedAt": 456.0},
                },
                "ㄅㄚ": {"吧": {"count": 99, "updatedAt": 789.0}},
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "phrases.json"
            path.write_text(json.dumps(payload, ensure_ascii=False))
            preferences = lm_choose.load_user_preferences(path, [
                {"base": "ㄋㄧ", "tone": None, "tone_key": None},
                {"base": "ㄏㄠ", "tone": None, "tone_key": None},
            ])
            malformed = Path(directory) / "malformed.json"
            malformed.write_text(json.dumps({"entries": []}))
            malformed_preferences = lm_choose.load_user_preferences(malformed, [])
        self.assertEqual(preferences, [
            {"text": "妳好", "count": 2},
            {"text": "你好", "count": 1},
        ])
        self.assertEqual(malformed_preferences, [])

    def test_prompt_variants_are_explicit_and_distinct(self):
        prompts = {
            name: lm_choose.phonetic_instructions(name)
            for name in lm_choose.PROMPT_VARIANTS
        }
        self.assertEqual(set(prompts), {"structured", "constraints", "contrastive", "rich-audit"})
        self.assertEqual(len(set(prompts.values())), 4)
        with self.assertRaises(ValueError):
            lm_choose.phonetic_instructions("missing")

    def test_heterophone_secondary_readings_drop(self):
        # 暫: ㄓㄢˋ is heterophony1; the unlisted variant ㄗㄢˋ must not keep
        # the char's full count (it outranked 讚 for ㄗㄢˋ).
        floor = prepare_lexicon.HETEROPHONE_FLOOR
        self.assertEqual(prepare_lexicon.heterophone_score(-9.5, 1), -9.5)
        self.assertEqual(prepare_lexicon.heterophone_score(-9.5, None), floor)
        self.assertAlmostEqual(prepare_lexicon.heterophone_score(-9.5, 2),
                               -9.5 - prepare_lexicon.HETEROPHONE_STEP)
        self.assertEqual(prepare_lexicon.heterophone_score(-15.0, 3), floor)

    def test_heterophone_score_preserves_order_below_floor(self):
        base = prepare_lexicon.HETEROPHONE_FLOOR - 1.0
        s1 = prepare_lexicon.heterophone_score(base, 1)
        s2 = prepare_lexicon.heterophone_score(base, 2)
        s3 = prepare_lexicon.heterophone_score(base, 3)
        sn = prepare_lexicon.heterophone_score(base, None)
        self.assertEqual(s1, base)
        self.assertGreater(s1, s2)
        self.assertGreater(s2, s3)
        self.assertGreater(s3, sn)

    def test_prepare_lexicon_retains_zero_count_bpmfbase_entries(self):
        import sys
        from unittest import mock

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cache = root / ".cache/mcbopomofo"
            cache.mkdir(parents=True)
            (root / "Resources").mkdir()
            (cache / "phrase.occ").write_text("你 10\n誒 5\n", encoding="utf-8")
            (cache / "heterophony1.list").write_text("誒 ㄝˊ\n", encoding="utf-8")
            for rank in (2, 3):
                (cache / f"heterophony{rank}.list").write_text("", encoding="utf-8")
            # 鈺: zero-count single char in BPMFBase must be kept;
            # 誒 ㄝˋ: count > 0 unlisted heterophone gets a low score yet stays attested;
            # ㄅ: standalone Bopomofo must still be skipped;
            # 罕詞: zero-count multi-char phrase in BPMFMappings must be skipped.
            (cache / "BPMFBase.txt").write_text(
                "你 ㄋㄧˇ 0\n鈺 ㄩˋ 0\n誒 ㄝˊ 0\n誒 ㄝˋ 0\nㄅ ㄅ 0\n", encoding="utf-8")
            (cache / "BPMFMappings.txt").write_text(
                "你好 ㄋㄧˇ ㄏㄠˇ\n罕詞 ㄏㄢˇ ㄘˊ\n", encoding="utf-8")
            freq = root / "freq.txt"
            freq.write_text("", encoding="utf-8")
            out = root / "out/lexicon.tsv"
            out.parent.mkdir()
            with mock.patch.object(prepare_lexicon, "ROOT", root), \
                 mock.patch.object(prepare_lexicon, "fetch_pinned", return_value=cache), \
                 mock.patch.object(prepare_lexicon, "load_word_frequency", return_value={}), \
                 mock.patch.object(prepare_lexicon, "prepare_english"), \
                 mock.patch.object(sys, "argv", ["prepare_lexicon.py", "--word-frequency", str(freq), "--out", str(out)]), \
                 contextlib.redirect_stdout(io.StringIO()):
                prepare_lexicon.main()
            lines = [line for line in out.read_text(encoding="utf-8").splitlines() if line]
            headers = [line for line in lines if line.startswith("# unattested\t")]
            self.assertEqual(headers, ["# unattested\tㄩˋ"])
            rows = {tuple(line.split("\t")[:2]) for line in lines if not line.startswith("#")}
            self.assertIn(("ㄋㄧˇ", "你"), rows)
            self.assertIn(("ㄩˋ", "鈺"), rows)
            self.assertIn(("ㄝˋ", "誒"), rows)
            self.assertNotIn(("ㄅ", "ㄅ"), rows)
            self.assertNotIn(("ㄏㄢˇ-ㄘˊ", "罕詞"), rows)

    def test_reading_order_swaps_only_the_reviewed_pair(self):
        entries = {("ㄉㄞˋ", "代"): -7.0, ("ㄉㄞˋ", "帶"): -7.6,
                   ("ㄉㄞˋ", "待"): -8.4, ("ㄏㄜ", "喝"): -9.2}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "order.tsv"
            path.write_text("# comment\nㄉㄞˋ\t帶\t代\n", encoding="utf-8")
            prepare_lexicon.apply_reading_order(entries, path)
            self.assertEqual(entries[("ㄉㄞˋ", "帶")], -7.0)
            self.assertEqual(entries[("ㄉㄞˋ", "代")], -7.6)
            self.assertEqual(entries[("ㄉㄞˋ", "待")], -8.4)
            # Idempotent: an already-preferred pair stays put.
            prepare_lexicon.apply_reading_order(entries, path)
            self.assertEqual(entries[("ㄉㄞˋ", "帶")], -7.0)
            path.write_text("ㄏㄜ\t呵\t喝\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                prepare_lexicon.apply_reading_order(entries, path)

    def test_colloquial_readings_add_variants_below_the_word(self):
        entries = {("ㄓㄜˋ-ㄍㄜ˙", "這個"): -7.0, ("ㄓㄜˋ-ㄕˋ", "這是"): -8.0,
                   ("ㄋㄚˋ-ㄍㄜ˙", "那個"): -8.0, ("ㄋㄟˋ-ㄍㄜˊ", "內閣"): -10.0,
                   ("ㄒㄧㄝˊ-ㄉㄞˋ", "鞋帶"): -14.0, ("ㄒㄧ-ㄉㄞˋ", "攜帶"): -11.5,
                   ("ㄋㄚˋ-ㄙ-ㄉㄚˊ-ㄎㄜˋ", "那斯達克"): -14.0,
                   ("ㄅㄨˊ-ㄕˋ", "不是"): -7.5, ("ㄅㄨˊ-ㄏㄨㄟˋ", "不會"): -8.0,
                   ("ㄅㄨˋ-ㄏㄨㄟˋ", "不會"): -8.0, ("ㄌㄜˋ-ㄙㄜˋ", "垃圾"): -9.0}
        before = dict(entries)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "colloquial.tsv"
            path.write_text("# comment\n垃圾\tㄌㄚ-ㄐㄧ\n攜帶\tㄒㄧㄝˊ-ㄉㄞˋ\n", encoding="utf-8")
            added = prepare_lexicon.colloquial_readings(entries, path, {"fusion", "words", "bu"})
            self.assertEqual(entries, before)  # nothing existing moves
            step = prepare_lexicon.COLLOQUIAL_STEP
            self.assertEqual(added, {("ㄓㄟˋ-ㄍㄜ˙", "這個"): -7.0 - step,
                                     ("ㄅㄨˋ-ㄕˋ", "不是"): -7.5 - step,
                                     ("ㄌㄚ-ㄐㄧ", "垃圾"): -9.0 - step})
            # Not added: 這是 has no measure word, 那斯達克 is a name, 不會 had
            # both tones, and a reading another word owns is left to it:
            # 攜帶 as ㄒㄧㄝˊ-ㄉㄞˋ is 鞋帶's, 那個 as ㄋㄟㄍㄜ toneless is 內閣's.
            self.assertEqual(prepare_lexicon.colloquial_readings(entries, path, set()), {})
            path.write_text("垃圾桶\tㄌㄚ-ㄐㄧ-ㄊㄨㄥˇ\n", encoding="utf-8")
            with self.assertRaises(ValueError):  # a word McBopomofo lacks
                prepare_lexicon.colloquial_readings(entries, path, {"words"})

    def test_shipped_colloquial_rows_are_well_formed(self):
        path = TOOLS.parent / "Resources" / "colloquial_readings.tsv"
        rows = [line.split("\t") for line in path.read_text(encoding="utf-8").splitlines()
                if line and not line.startswith("#")]
        self.assertTrue(rows)
        for text, reading in rows:
            syllables = reading.split("-")
            self.assertEqual(len(syllables), len(text), text)
            for syllable in syllables:
                self.assertTrue(all("ㄅ" <= c <= "ㄩ" or c in "ˊˇˋ˙" for c in syllable), text)

    def test_toneless_order_permutes_slots_within_a_base(self):
        entries = {("ㄔ", "吃"): -9.0, ("ㄔˊ", "持"): -7.0, ("ㄔˊ", "池"): -8.0,
                   ("ㄔˊ", "匙"): -12.0, ("ㄓ-ㄔˊ", "支持"): -8.5,
                   ("ㄉㄜ˙", "的"): -3.6, ("ㄉㄧˊ", "的"): -15.0}
        general = {"吃": 9e-4, "持": 5e-5, "池": 1e-4, "的": 5e-2, "支持": 1e-4}
        ranked = {"的": {"ㄉㄜ˙": 1, "ㄉㄧˊ": 2}}
        before = dict(entries)
        changed = prepare_lexicon.toneless_order(entries, general, ranked)
        self.assertEqual(entries, before)  # toned scores untouched
        # Same slots {-7, -8, -9}, reassigned by standalone frequency
        # (吃 > 池 > 持); 池 keeps its slot, so only two rows change.
        self.assertEqual(changed, {("ㄔ", "吃"): -7.0, ("ㄔˊ", "持"): -9.0})
        # Chars missing from the table, words, and secondary heterophone
        # readings keep their scores.
        self.assertNotIn(("ㄔˊ", "匙"), changed)
        self.assertNotIn(("ㄓ-ㄔˊ", "支持"), changed)
        self.assertNotIn(("ㄉㄧˊ", "的"), changed)

    def test_shipped_reading_order_rows_are_well_formed(self):
        path = TOOLS.parent / "Resources" / "reading_order.tsv"
        rows = [line.split("\t") for line in path.read_text(encoding="utf-8").splitlines()
                if line and not line.startswith("#")]
        self.assertTrue(rows)
        for reading, preferred, displaced in rows:
            self.assertNotIn("-", reading)
            self.assertEqual((len(preferred), len(displaced)), (1, 1))
            self.assertNotEqual(preferred, displaced)
        self.assertEqual(len({row[0] for row in rows}), len(rows))

    @unittest.skipUnless(misstype_dev.BIN.exists(), "needs misstype-dev")
    def test_typing_eval_typist_is_exact_without_errors_and_seeded(self):
        reverse = {"你好": ("ㄋㄧˇ ㄏㄠˇ", 1.0), "明天": ("ㄇㄧㄥˊ ㄊㄧㄢ", 1.0)}
        exact = typing_eval.Persona("exact", "all", 0.0, 0.0)
        toneless = typing_eval.Persona("bare", "none", 0.0, 0.0)
        rng = typing_eval.stable_rng("t")
        self.assertEqual(typing_eval.type_sentence("你好", reverse, exact, None, rng), ("su3cl3", 0))
        self.assertEqual(typing_eval.type_sentence("你好", reverse, toneless, None, rng), ("sucl", 0))
        # Mixed English: the three entry methods differ only in Shift taps.
        keys = {m: typing_eval.type_sentence("明天PR你好", reverse, exact, m, rng)[0]
                for m in typing_eval.ENGLISH_METHODS}
        self.assertEqual(keys["shift-first"], "au/6wu0 ⇧PR⇧su3cl3")
        self.assertEqual(keys["shift-after"], "au/6wu0 PR⇧⇧su3cl3")
        self.assertEqual(keys["no-switch"], "au/6wu0 PRsu3cl3")
        # Two English words share one Latin run: one tap in, one tap out.
        reverse["我在寫"] = ("ㄨㄛˇ ㄗㄞˋ ㄒㄧㄝˇ", 1.0)
        two = typing_eval.type_sentence("我在寫unit test", reverse, exact, "shift-first", rng)[0]
        self.assertEqual(two.count("⇧"), 1)
        # Errors are seeded by (persona, sentence, seed): same keys every run.
        sloppy = typing_eval.Persona("sloppy", "none", 0.5, 0.5)
        first = typing_eval.type_sentence("你好明天", reverse, sloppy, None, typing_eval.stable_rng("s", 1))
        again = typing_eval.type_sentence("你好明天", reverse, sloppy, None, typing_eval.stable_rng("s", 1))
        self.assertEqual(first, again)
        self.assertNotEqual(first[0], "sucl" + "au/wu0")

    def test_typing_eval_corpus_splits_auto_rows_stably(self):
        rows = typing_eval.load_corpus()
        self.assertGreater(len(rows), 300)
        self.assertTrue({r[0] for r in rows} <= {"dev", "holdout", "mixed-dev", "mixed-holdout"})
        self.assertEqual(rows, typing_eval.load_corpus())
        self.assertEqual(len({r[2] for r in rows}), len(rows))

    def test_typing_eval_cer_and_segments(self):
        self.assertEqual(typing_eval.cer("你好", "你好"), 0.0)
        self.assertAlmostEqual(typing_eval.cer("你好", "你"), 0.5)
        reverse = {"我們用": ("ㄨㄛˇ ㄇㄣ˙ ㄩㄥˋ", 1.0), "聯絡": ("ㄌㄧㄢˊ ㄌㄨㄛˋ", 1.0)}
        self.assertEqual(typing_eval.segments("我們用 Slack 聯絡。", reverse), [
            ("zh", "ㄨㄛˇ ㄇㄣ˙ ㄩㄥˋ"), ("space", " "), ("en", "Slack"), ("space", " "),
            ("zh", "ㄌㄧㄢˊ ㄌㄨㄛˋ"), ("punct", "。")])


if __name__ == "__main__":
    unittest.main()
