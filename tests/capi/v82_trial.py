"""Local only. Run with the path to the packaged MisstypeIME.app, no IMK launch."""
import ctypes as c
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

STRIPPED_WM_SHA256 = "f775609f15668e89baa1d1f206d31dbd1624454601f118e84f894cbc5c23c9a9"
ENCODER_SHA256 = "db78cda2c67bc992a6319f0cf5d6e334eb5e79c3a086aa7ceaadb3a0ba952ae2"


def check(app):
    contents = app / "Contents"
    exe = contents / "MacOS/MisstypeIME"
    resources = contents / "Resources"
    assets = resources / "V82"

    # Verify packaged assets: stripped word_model.bin, syllable encoder, and t83 judge only.
    assert hashlib.sha256((resources / "word_model.bin").read_bytes()).hexdigest() == STRIPPED_WM_SHA256
    assert hashlib.sha256((resources / "model94b.mssy").read_bytes()).hexdigest() == ENCODER_SHA256
    expected_v82 = {"t83v3.msed", "t83_p46.msex", "t83_own_0.95.msex", "skip.txt", "toneless_skip.txt"}
    actual_v82 = {p.name for p in assets.iterdir() if p.is_file()}
    assert actual_v82 == expected_v82, f"unexpected V82 files: {actual_v82}"

    keys = "5k4ek7ru,4au04ul4tj/6vup gk4ru4⏎"

    def trace(mode, revise, sequence=keys):
        result = subprocess.run(
            [exe, "--session-trace", sequence, "-MisstypeV82Mode", mode,
             "-MisstypeCommitRevision", revise, "-MisstypeUserLearning", "NO",
             "-MisstypeRepairStrength", "standard", "-MisstypeToneTolerance", "YES",
             "-MisstypeAutoCommitSyllables", "24", "-MisstypeKeyBindings", ""],
            check=True, capture_output=True, text=True, timeout=20,
        )
        rows = dict(line.split("\t", 1) for line in result.stdout.splitlines() if "\t" in line)
        return rows["decoder"], rows["final"]

    std_res = trace("standard", "YES")
    smart_res = trace("smart", "YES")
    assert std_res[0] == "standard" and len(std_res[1]) > 0, std_res
    assert smart_res == ("V82", "這個介面要重新設計"), smart_res
    for mode in ("smart", "standard"):
        assert trace(mode, "YES", "au/6wu0 ru04，j030 。⏎")[1] == "明天見，晚安。"
    off = trace("smart", "NO")
    assert off[0] == "standard" and off == trace("standard", "NO")

    # Switch repeatedly on one live engine, including partial/invalid assets, and verify
    # the syllable encoder stays active when the 8-layer judge is turned off or fails to load.
    library = c.CDLL(str(contents / "Frameworks/libMisstypeCAPI.dylib"))

    def bind(name, result, *args):
        fn = getattr(library, "misstype_" + name)
        fn.argtypes, fn.restype = args, result
        return fn

    ptr, text = c.c_void_p, c.c_char_p
    engine_new = bind("engine_new", ptr, text, text)
    engine_free = bind("engine_free", None, ptr)
    has_wm = bind("engine_has_word_model", c.c_int32, ptr)
    has_enc = bind("engine_has_syl_enc", c.c_int32, ptr)
    toggle = bind("engine_set_trial_reranker", c.c_int32, ptr, text)

    engine = engine_new(bytes(resources), b"")
    assert engine and has_wm(engine) == 1 and has_enc(engine) == 1
    try:
        with tempfile.TemporaryDirectory() as tmp:
            broken = Path(tmp)
            assert not toggle(engine, bytes(broken))
            assert has_enc(engine) == 1
            for asset in assets.iterdir():
                if asset.name == "t83_own_0.95.msex":
                    (broken / asset.name).write_bytes(b"bad")
                else:
                    (broken / asset.name).symlink_to(asset)
            assert not toggle(engine, bytes(broken))
            assert has_enc(engine) == 1
        for _ in range(4):
            assert toggle(engine, bytes(assets)) and has_enc(engine) == 1
            assert toggle(engine, bytes(assets)) and has_enc(engine) == 1
            assert toggle(engine, None) and has_enc(engine) == 1
            assert toggle(engine, None) and has_enc(engine) == 1
        assert toggle(engine, bytes(assets)) and has_enc(engine) == 1
    finally:
        engine_free(engine)

    # Fallback: stripped word_model.bin without model94b.mssy and without 8-layer judge.
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        for name in ("lexicon.tsv", "toneless.tsv", "local_phrases.tsv", "place_names.tsv", "english.tsv", "word_model.bin"):
            (d / name).symlink_to(resources / name)
        e2 = engine_new(bytes(d), b"")
        assert e2 and has_wm(e2) == 1 and has_enc(e2) == 0
        engine_free(e2)
        # Corrupted model94b.mssy falls back cleanly without failing engine init.
        (d / "model94b.mssy").write_bytes(b"MSSY\x01\x00\x00\x00corrupt")
        e3 = engine_new(bytes(d), b"")
        assert e3 and has_wm(e3) == 1 and has_enc(e3) == 0
        engine_free(e3)

    print("V82 + syllable encoder session traces, fallback, reload and teardown passed")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
