"""Local only. Run with the path to the packaged MisstypeIME.app, no IMK launch."""
import ctypes as c
from pathlib import Path
import subprocess
import sys
import tempfile


def check(app):
    contents = app / "Contents"
    exe = contents / "MacOS/MisstypeIME"
    resources = contents / "Resources"
    assets = resources / "V82"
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

    assert trace("standard", "YES") == ("standard", "這個界面要重新設計")
    assert trace("smart", "YES") == ("V82", "這個介面要重新設計")
    for mode in ("smart", "standard"):
        assert trace(mode, "YES", "au/6wu0 ru04，j030 。⏎")[1] == "明天見，晚安。"
    off = trace("smart", "NO")
    assert off[0] == "standard" and off == trace("standard", "NO")

    # Switch repeatedly on one live engine, including partial and invalid assets.
    library = c.CDLL(str(contents / "Frameworks/libMisstypeCAPI.dylib"))

    def bind(name, result, *args):
        fn = getattr(library, "misstype_" + name)
        fn.argtypes, fn.restype = args, result
        return fn

    ptr, text = c.c_void_p, c.c_char_p
    engine = bind("engine_new", ptr, text, text)(bytes(resources), b"")
    assert engine
    toggle = bind("engine_set_trial_reranker", c.c_int32, ptr, text)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            broken = Path(tmp)
            assert not toggle(engine, bytes(broken))
            for asset in assets.iterdir():
                if asset.name == "h8b_own_p46.msex":
                    (broken / asset.name).write_bytes(b"bad")
                else:
                    (broken / asset.name).symlink_to(asset)
            assert not toggle(engine, bytes(broken))
        for _ in range(4):
            assert toggle(engine, bytes(assets)) and toggle(engine, bytes(assets))
            assert toggle(engine, None) and toggle(engine, None)
        assert toggle(engine, bytes(assets))
    finally:
        bind("engine_free", None, ptr)(engine)
    print("V82 session traces, fallback, reload and teardown passed")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
