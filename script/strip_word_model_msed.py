"""Deterministically strip the embedded small MSED section from an MSTL v2 word model.

The repository stores one `Resources/word_model.bin` (with the 10.37 MiB small
4-layer MSED embedded for Web / Obsidian / non-encoder builds). Platforms that
ship the native syllable encoder (`model94b.mssy`) derive the stripped
43.72 MiB word model at packaging time and verify both input and output
SHA-256 digests so no second 44 MiB binary needs to live in Git LFS.
"""
from __future__ import annotations

import argparse
import hashlib
import struct
import sys
from pathlib import Path

HEADER_FMT = "<4sIIIIQQd"
HEADER_SIZE = struct.calcsize(HEADER_FMT)
FLAG_FLOAT32 = 1
FLAG_NEURAL = 2
FLAG_COMPACT_CTX = 4
FLAG_ELECTRA = 8
FLAG_COMPACT_3B = 16

SHIPPED_INPUT_SHA256 = "a3d7d23cbb043552174e29d420e166dc6b0e1eac20edfebff50b3ded55407993"
STRIPPED_OUTPUT_SHA256 = "f775609f15668e89baa1d1f206d31dbd1624454601f118e84f894cbc5c23c9a9"


def _mstl_body_end(raw: bytes | bytearray) -> tuple[int, int, int]:
    """Return (version, flags, offset_after_trigram_entries)."""
    if len(raw) < HEADER_SIZE:
        raise ValueError("word model shorter than MSTL header")
    magic, ver_flags, n, m_bi, n_ctx, m_tri, _tokens, _discount = struct.unpack_from(HEADER_FMT, raw, 0)
    if magic != b"MSTL":
        raise ValueError(f"bad word model magic: {magic!r}")
    ver = ver_flags & 0xFFFF
    flags = ver_flags >> 16
    if ver != 2:
        raise ValueError(f"expected MSTL v2, got v{ver}")
    if (flags & FLAG_ELECTRA) == 0:
        raise ValueError(f"word model has no embedded MSED section (flags={flags:#x})")
    ent_size = 3 if (flags & FLAG_COMPACT_3B) else 4
    pos = HEADER_SIZE
    pos += n * 16
    if m_bi > 0:
        pos += (n + 1) * 4
    pos += m_bi * ent_size
    if flags & FLAG_COMPACT_CTX:
        pos += (n + 1) * 4
        pos += n_ctx * 4
        n_bases = (n_ctx + 1 + 255) // 256
        pos += n_bases * 4 + (n_ctx + 1) * 2
    else:
        pos += n_ctx * 8
        pos += n_ctx * 4
        pos += (n_ctx + 1) * 4
    pos += m_tri * ent_size
    if pos > len(raw):
        raise ValueError("truncated MSTL table body")
    return ver, flags, pos


def strip_bytes(data: bytes) -> bytes:
    """Return MSTL v2 bytes with the trailing MSED v1 section removed and FLAG_ELECTRA cleared."""
    ver, flags, after_tri = _mstl_body_end(data)
    msed_off = data.rfind(b"MSED\x01\x00\x00\x00", after_tri)
    if msed_off < after_tri:
        raise ValueError("embedded MSED v1 magic not found after MSTL body")
    if flags & FLAG_NEURAL:
        if data[after_tri:after_tri + 4] != b"MSNM":
            raise ValueError("expected MSNM section before MSED")
    elif msed_off != after_tri:
        raise ValueError(f"unexpected bytes between MSTL body ({after_tri}) and MSED ({msed_off})")
    out = bytearray(data[:msed_off])
    new_flags = flags & ~FLAG_ELECTRA
    struct.pack_into("<I", out, 4, (new_flags << 16) | ver)
    return bytes(out)


def strip_file(
    src: Path,
    dst: Path,
    *,
    expected_in_sha256: str | None = SHIPPED_INPUT_SHA256,
    expected_out_sha256: str | None = STRIPPED_OUTPUT_SHA256,
) -> int:
    raw = src.read_bytes()
    if expected_in_sha256 is not None:
        got_in = hashlib.sha256(raw).hexdigest()
        if got_in != expected_in_sha256:
            raise SystemExit(f"Unexpected input {src.name}: sha256={got_in}, expected {expected_in_sha256}")
    stripped = strip_bytes(raw)
    if expected_out_sha256 is not None:
        got_out = hashlib.sha256(stripped).hexdigest()
        if got_out != expected_out_sha256:
            raise SystemExit(f"Unexpected stripped {dst.name}: sha256={got_out}, expected {expected_out_sha256}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(dst.suffix + ".tmp")
    tmp.write_bytes(stripped)
    tmp.replace(dst)
    return len(stripped)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("src", type=Path, help="input Resources/word_model.bin (with embedded MSED)")
    ap.add_argument("dst", type=Path, help="output stripped word_model.bin path")
    ap.add_argument("--no-verify-checksums", action="store_true", help="skip pinned SHA-256 checks")
    args = ap.parse_args()
    n = strip_file(
        args.src,
        args.dst,
        expected_in_sha256=None if args.no_verify_checksums else SHIPPED_INPUT_SHA256,
        expected_out_sha256=None if args.no_verify_checksums else STRIPPED_OUTPUT_SHA256,
    )
    print(f"stripped {args.dst}: {n:,} bytes")


if __name__ == "__main__":
    main()
