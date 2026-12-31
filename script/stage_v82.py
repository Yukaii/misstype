"""Stage verified macOS neural assets (8-layer judge, syllable encoder, stripped word model)."""
import hashlib
import pathlib
import shutil
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import strip_word_model_msed as swm  # noqa: E402

JUDGE_ASSETS = {
    "t83v3.msed": "bedf64acfb1c7ec00e9689901cc847071bba3bace8827fa977cbd51f1fab3e02",
    "t83_p46.msex": "38f00f619fd5057ba094e3976e39856d3fb0b0dc91ec2b4c2ee9109e5c645910",
    "t83_own_0.95.msex": "f0e07a623f816074e60db33ae25673004fabb6cb7d81128eca71bd85fd3520b6",
    "skip.txt": "fc1e8c783f37b6e1bc2826ad495cca100103e2cad24d937f8337bd27cdc5d3cd",
    "toneless_skip.txt": "b9482a79caef99382d99c469ef7b041ceade3a9a90b1c34e775b4da7c0a76c7c",
}
ENCODER_NAME = "model94b.mssy"
ENCODER_SHA256 = "db78cda2c67bc992a6319f0cf5d6e334eb5e79c3a086aa7ceaadb3a0ba952ae2"


def verify(path: pathlib.Path, digest: str) -> None:
    got = hashlib.sha256(path.read_bytes()).hexdigest()
    if got != digest:
        raise SystemExit(f"Unexpected asset {path.name}: sha256={got}, expected {digest}")


def main() -> None:
    source, resources = map(pathlib.Path, sys.argv[1:])
    assets = resources / "V82"
    if assets.exists():
        shutil.rmtree(assets)
    assets.mkdir(parents=True)

    # Derive the macOS word_model.bin without the embedded 10.37 MiB small MSED section.
    wm_path = resources / "word_model.bin"
    swm.strip_file(wm_path, wm_path)

    # Stage the native int8 syllable encoder alongside word_model.bin so loadDecoder auto-loads it
    # (and keeps it active even when Settings -> Decoding turns off the 8-layer judge).
    enc_dst = resources / ENCODER_NAME
    shutil.copyfile(source / ENCODER_NAME, enc_dst)
    verify(enc_dst, ENCODER_SHA256)

    for name, digest in JUDGE_ASSETS.items():
        dst = assets / name
        shutil.copyfile(source / name, dst)
        verify(dst, digest)


if __name__ == "__main__":
    main()
