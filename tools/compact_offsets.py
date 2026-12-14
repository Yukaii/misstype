"""Reversibly transcode MSTL v2 context offsets. No recounting or requantization."""
import argparse
from array import array
from pathlib import Path
import struct
import sys

FLAG = 4 << 16
BLOCK = 256


def little(values):
    if sys.byteorder != "little":
        values.byteswap()
    return values


def encode(offsets):
    bases = offsets[::BLOCK]
    deltas = array("H")
    for i, value in enumerate(offsets):
        delta = value - bases[i // BLOCK]
        if not 0 <= delta <= 65535:
            raise ValueError(f"context {i} delta outside u16")
        deltas.append(delta)
    return little(bases).tobytes() + little(deltas).tobytes()


def decode(data, count):
    cut = 4 * ((count + BLOCK - 1) // BLOCK)
    bases = little(array("I", data[:cut]))
    deltas = little(array("H", data[cut:]))
    if len(deltas) != count or any(deltas[::BLOCK]):
        raise ValueError("invalid context block")
    values = array("I")
    for i, delta in enumerate(deltas):
        value = bases[i // BLOCK] + delta
        if value > 0xffffffff:
            raise ValueError("context offset overflow")
        values.append(value)
    return values


def transcode(data, expand=False):
    if len(data) < 44:
        raise ValueError("missing header")
    magic, vf, n, bi, nc, tri = struct.unpack_from("<4sIIIIQ", data)
    if magic != b"MSTL" or vf & ~(FLAG | (2 << 16)) != 2 or bool(vf & FLAG) != expand:
        raise ValueError("expected compact input" if expand else "expected flat quantized MSTL v2")
    start = 44 + n * 16 + (4 * (n + 1 + bi) if bi else 0) + 4 * (n + 1 + nc)
    count = nc + 1
    end = start + (4 * ((count + BLOCK - 1) // BLOCK) + 2 * count if expand else 4 * count)
    tail = end + 4 * tri
    neural = bool(vf & (2 << 16))
    if (neural and data[tail:tail + 4] != b"MSNM") or (not neural and tail != len(data)):
        raise ValueError("inconsistent payload length")
    raw = data[start:end]
    rows = decode(raw, count) if expand else little(array("I", raw))
    if rows[0] or rows[-1] != tri or any(x > y for x, y in zip(rows, rows[1:])):
        raise ValueError("invalid context offsets")
    packed = little(rows).tobytes() if expand else encode(rows)
    return data[:4] + struct.pack("<I", vf ^ FLAG) + data[8:start] + packed + data[end:]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("src", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--expand", action="store_true")
    args = parser.parse_args()
    source = args.src.read_bytes()
    target = transcode(source, args.expand)
    if transcode(target, not args.expand) != source:
        raise ValueError("round trip failed")
    with args.out.open("xb") as f:
        f.write(target)
    print(len(source), "->", len(target), "bytes, exact round trip")
