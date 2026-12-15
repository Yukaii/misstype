# Native/browser decoding parity

The browser editor and embed run the same Zig core as the desktop IMEs, built
for wasm32-wasi. `run.sh` checks that they also decode the same: it types the
synthetic `tools/eval/typing_eval` corpus (all personas, toned, toneless,
partial tones, typos, mixed English without Shift; about 4,800 sentences,
95,000 keys, each ending in Enter) into

- the native C ABI (`libMisstypeCAPI`, `misstype_engine_new` over a resource
  folder laid out like the app bundle), via `native.py`, and
- `misstype.wasm` through `packages/misstype-wasm` (`nativeAssets`, i.e.
  `misstype_engine_new_from_resources`), via `wasm.mjs`,

with the native engine's default settings and learning on, then compares the
full view after every key and every commit. `MATCH` means identical.

```sh
tools/web_parity/run.sh        # needs Node, Python 3 and the LFS word model
tools/web_parity/run.sh 300    # quick subset
tools/web_parity/run.sh --plugin   # wasm side: the Obsidian plugin's embedded assets
```

`--plugin` unpacks the assets embedded in the Obsidian plugin bundle
(`packages/obsidian-misstype`, `npm run build` first) with its own
`loadAssets`, adds the word model after checking it against the plugin's pin
(`plugin_assets.mjs`), and decodes with those bytes instead of the copied
resource folder.

What it guards:

- The engine setup: one `buildDecoder` in `capi.zig` behind both
  constructors (place names only with a usable model, homophone.bin only
  without, the same model weights).
- Floating point: `@log`/`@exp`/`@sin`/`@cos` call the target's C library,
  whose last bits differ between Apple libm, glibc and wasi-libc and flipped
  near-tied candidates. Decoder math goes through `core-zig/src/fmath.zig`.
