"""Unit tests for script/strip_word_model_msed.py (synthetic MSTL v2 bytes)."""
import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "script"))
import strip_word_model_msed as swm  # noqa: E402


def _make_synthetic_mstl(*, with_msnm: bool = True, with_msed: bool = True) -> bytes:
    n, m_bi, n_ctx, m_tri = 2, 0, 0, 0
    flags = swm.FLAG_COMPACT_CTX | swm.FLAG_COMPACT_3B
    if with_msnm:
        flags |= swm.FLAG_NEURAL
    if with_msed:
        flags |= swm.FLAG_ELECTRA
    header = struct.pack(swm.HEADER_FMT, b"MSTL", (flags << 16) | 2, n, m_bi, n_ctx, m_tri, 10, 0.75)
    words = b"\x00" * (n * 16)
    w1_off = b"\x00" * ((n + 1) * 4)
    ctx_bases = b"\x00" * 4
    ctx_deltas = b"\x00" * 2
    msnm = b"MSNM\x01\x00\x00\x00" + b"\x11" * 16 if with_msnm else b""
    msed = b"MSED\x01\x00\x00\x00" + b"\x22" * 32 if with_msed else b""
    return header + words + w1_off + ctx_bases + ctx_deltas + msnm + msed


class StripWordModelTest(unittest.TestCase):
    def test_strips_msed_and_clears_flag_deterministically(self):
        src = _make_synthetic_mstl(with_msnm=True, with_msed=True)
        out1 = swm.strip_bytes(src)
        out2 = swm.strip_bytes(src)
        self.assertEqual(out1, out2)
        ver_flags = struct.unpack_from("<I", out1, 4)[0]
        self.assertEqual(ver_flags & 0xFFFF, 2)
        self.assertEqual(ver_flags >> 16, swm.FLAG_COMPACT_CTX | swm.FLAG_COMPACT_3B | swm.FLAG_NEURAL)
        self.assertNotIn(b"MSED", out1)
        self.assertIn(b"MSNM", out1)
        self.assertEqual(len(out1), len(src) - 40)

    def test_rejects_model_without_msed_flag(self):
        src = _make_synthetic_mstl(with_msnm=True, with_msed=False)
        with self.assertRaises(ValueError):
            swm.strip_bytes(src)

    def test_strip_file_roundtrip_and_checksum_rejection(self):
        src = _make_synthetic_mstl(with_msnm=False, with_msed=True)
        with tempfile.TemporaryDirectory() as tmp:
            p_in = Path(tmp) / "in.bin"
            p_out = Path(tmp) / "out.bin"
            p_in.write_bytes(src)
            n = swm.strip_file(p_in, p_out, expected_in_sha256=None, expected_out_sha256=None)
            self.assertEqual(n, len(src) - 40)
            with self.assertRaises(SystemExit):
                swm.strip_file(p_in, p_out, expected_in_sha256="0" * 64, expected_out_sha256=None)


if __name__ == "__main__":
    unittest.main()
