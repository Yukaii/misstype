"""Runs parity cases through the native C ABI (libMisstypeCAPI, what the
macOS and Linux IMEs link) and prints one JSON record per case."""
import argparse
import ctypes as C
import json
import sys
import tempfile
from pathlib import Path


class Event(C.Structure):
    _fields_ = [("kind", C.c_int32), ("label", C.c_char_p), ("text", C.c_char_p), ("modifiers", C.c_uint32),
                ("is_release", C.c_int32), ("native_code", C.c_int32), ("timestamp", C.c_double)]


class Result(C.Structure):
    _fields_ = [("consumed", C.c_int32), ("commit", C.c_void_p), ("beep", C.c_int32),
                ("mode_changed", C.c_int32), ("latin_toggled", C.c_int32)]


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--lib", type=Path, required=True)
    ap.add_argument("--resources", type=Path, required=True)
    ap.add_argument("--cases", type=Path, required=True)
    ap.add_argument("--no-learning", action="store_true", help="userLearning off on both sides")
    args = ap.parse_args()
    lib = C.CDLL(str(args.lib))
    lib.misstype_engine_new.restype = C.c_void_p
    lib.misstype_engine_new.argtypes = [C.c_char_p, C.c_char_p]
    lib.misstype_session_new.restype = C.c_void_p
    lib.misstype_session_new.argtypes = [C.c_void_p]
    lib.misstype_key_from_dom_code.argtypes = [C.c_char_p, C.c_char_p, C.POINTER(C.c_char_p)]
    lib.misstype_session_handle_into.argtypes = [C.c_void_p, C.POINTER(Event), C.POINTER(Result)]
    lib.misstype_session_view_json.restype = C.c_void_p
    lib.misstype_session_view_json.argtypes = [C.c_void_p]
    lib.misstype_string_free.argtypes = [C.c_void_p]

    def take(ptr):
        if not ptr:
            return ""
        s = C.string_at(ptr).decode("utf-8")
        lib.misstype_string_free(ptr)
        return s

    with tempfile.TemporaryDirectory() as tmp:
        # A fresh learned-phrase file: no personal state.
        engine = lib.misstype_engine_new(str(args.resources).encode(), str(Path(tmp) / "learned.json").encode())
        if not engine:
            print("native engine failed", file=sys.stderr)
            return 1
        if args.no_learning:
            lib.misstype_engine_set_setting.argtypes = [C.c_void_p, C.c_char_p, C.c_int32]
            lib.misstype_engine_set_setting(engine, b"userLearning", 0)
        has_model = getattr(lib, "misstype_engine_has_word_model", None)  # absent before 0.7.4
        if has_model is not None:
            has_model.argtypes = [C.c_void_p]
            print(json.dumps({"word_model": has_model(engine)}), flush=True)
        session = lib.misstype_session_new(engine)
        for line in args.cases.open(encoding="utf-8"):
            case = json.loads(line)
            views, commits = [], []
            for code, text, mods in case["keys"]:
                label = C.c_char_p()
                text_b = text.encode() if text else None
                kind = lib.misstype_key_from_dom_code(code.encode(), text_b, C.byref(label))
                ev = Event(kind, label.value if kind == 0 else None, text_b, mods, 0, -1, -1.0)
                res = Result()
                lib.misstype_session_handle_into(session, C.byref(ev), C.byref(res))
                commits.append(take(res.commit))
                views.append(json.loads(take(lib.misstype_session_view_json(session)) or "{}"))
            print(json.dumps({"id": case["id"], "views": views, "commits": commits}, ensure_ascii=False), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
