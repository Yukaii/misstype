"""The sentinel is an ordinary offset even when it starts a new block."""
from array import array
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from compact_offsets import decode, encode, transcode


class OffsetTests(unittest.TestCase):
    def test_boundaries(self):
        for count in (1, 255, 256, 257, 258, 512, 513):
            rows = array("I", (i * 257 for i in range(count)))
            self.assertEqual(decode(encode(rows), count), rows)

    def test_range(self):
        with self.assertRaises(ValueError):
            encode(array("I", [0, 65536]))
        with self.assertRaises(ValueError):
            decode(struct.pack("<IHH", 0xffffffff, 0, 1), 2)
        with self.assertRaises(ValueError):
            decode(struct.pack("<IH", 0, 1), 1)

    def test_roundtrip(self):
        # Synthetic side table with no bigrams and an opaque neural trailer.
        header = struct.pack("<4sIIIIQQd", b"MSTL", 0x20002, 3, 0, 2, 3, 4, .75)
        prefix = header + bytes(3 * 16 + 4 * 4 + 2 * 4)
        tail = bytes(12) + b"MSNMpayload"
        flat = prefix + struct.pack("<III", 0, 1, 3) + tail
        packed = transcode(flat)
        self.assertEqual(transcode(packed, expand=True), flat)
        for bad in (packed, flat[:30], flat[:-12], prefix + struct.pack("<III", 0, 4, 3) + tail):
            with self.assertRaises(ValueError):
                transcode(bad)
