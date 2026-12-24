"""Copy only verified inference files into a new V82 app resource directory."""
import hashlib, pathlib, shutil, sys
source, resources = map(pathlib.Path, sys.argv[1:])
assets = resources / 'V82'
assets.mkdir()
def verify(path, digest):
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise SystemExit(f'Unexpected trial asset: {path.name}')
verify(resources/'word_model.bin', 'a3d7d23cbb043552174e29d420e166dc6b0e1eac20edfebff50b3ded55407993')
for name, digest in {
    'h8bv3.msed': '84cbc0afbfb90e02de04abc7430ad700f4ab708ac2bb0656f1d228f1421360ca',
    'h8b_p46.msex': 'b3c80e393d192146e0f6fdfa4905ea415ac545d42488abb1bacfebc61cbfca88',
    'h8b_own_p46.msex': '64a45cd1b5853f9dfdbdfbab05bb9911a9d228102cadeca7a162c6ab2277b9c2',
}.items():
    shutil.copyfile(source/name, assets/name)
    verify(assets/name, digest)
shutil.copyfile(source/'skip.txt', assets/'skip.txt')
verify(assets/'skip.txt', 'fc1e8c783f37b6e1bc2826ad495cca100103e2cad24d937f8337bd27cdc5d3cd')
