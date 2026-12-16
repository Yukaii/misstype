# misstype-wasm

Browser bindings for the Misstype Zhuyin WebAssembly engine. The package keeps
the decoder and its raw-session semantics in Zig while letting a site or app
choose its own editor and candidate UI.

Releases are published to npm from GitHub Actions with provenance
(`docs/release.md`, npm package). Until the first one lands, run `npm pack` in
`packages/misstype-wasm` from a repository checkout and install the resulting
tarball with `npm install /path/to/misstype-wasm-0.2.0.tgz`.

## Enable a whole website

`misstype-wasm/enable` (or the single-file `embed.js` the site build emits) turns the
decoder on for every text field on a page, with a candidate window and no
other code:

```html
<script type="module" src="https://your-host/misstype/embed.js"></script>
```

`embed.js` loads `misstype.wasm`, `lexicon.tsv`, `toneless.tsv`, `english.tsv` and `homophone.bin`
from its own folder, then handles `<textarea>`, text-like `<input>` and
`contenteditable` elements, including ones added later (password, email, number
and similar fields are left alone; opt a field out with `data-misstype="off"`).
For control instead of the automatic start:

```js
import { enable } from "misstype-wasm/enable";

const ms = await enable({
  assets: "/assets/",          // folder with the four asset files
  settings: { pageSize: 7 },   // pageSize, shiftToggle, returnConfirmsSelection, autoShowCandidates,
                               // userLearning (default on), channelLearning (default off),
                               // commitRevision (default on), autoSpace (default off)
  layout: "horizontal",        // candidate list: "vertical" | "horizontal"
  theme: "auto",               // "auto" | "light" | "dark"
  storageKey: "my-words",      // localStorage key for the user dictionary; null = memory only
  learningKey: "my-learned",   // learned phrases (slips go to "my-learned-slips"); null = memory only
});
ms.toggleEnglish();
ms.learned();                  // { phrases: [{ reading, text, count, updatedAt }], slips: [...] }
ms.forgetLearned(reading, text); ms.clearLearned(); ms.clearSlips();
ms.setSetting("userLearning", false);   // stop learning from picks
ms.destroy();                  // remove listeners and the window
```

Behaviour: consumed keys never reach the page; finished text is inserted with
`insertText` (undo and `input` handlers work); the pre-edit and candidates sit
in a shadow-DOM window at the caret; a lone Shift tap switches 中/英 with a flash
beside the cursor; Shift+←/→ marks a phrase and Enter files it in the user
dictionary and the candidates you pick on purpose are remembered (both saved
to `localStorage`; typing-slip learning is off unless you enable it). It does not touch fields in cross-origin
iframes (load the script inside the frame) and cannot help where the page has
its own key handling that runs before the capture phase.

### Hosting it in an app (0.3.0+)

For an editor with its own model and an on-screen keyboard (the Obsidian
plugin, `packages/obsidian-misstype`, uses all of these):

```js
const ime = await MisstypeWasm.fromBytes({ wasm, lexicon, toneless, english, homophone }); // bundled assets, no fetch
const ms = await enable({
  ime,                                          // skip loading by URL
  insert: (el, text) => myEditor.insert(text),  // finished text through your API; return false to use insertText
  onChange: (state) => keyboard.setEnglish(state.english),
});
ms.press("KeyS", "s", 0);         // an on-screen key; false = not taken, do its default yourself
ms.setTheme("dark");              // "auto" | "light" | "dark"
```

`press` targets the focused field even with `inputmode="none"` (which keeps
the system keyboard away). Mark your keyboard's container `data-misstype-ui`
so touching it does not commit the composition.

## Low-level API

Build or download `misstype.wasm` and the resources the desktop IMEs load
(`script/build_site_assets.sh` writes them all to `site/public/`), then load
them by URL. `nativeAssets(at)` names the whole set under one base; with it
the engine decodes exactly as the native one (`tools/web_parity`):

```js
import MisstypeWasm, { nativeAssets } from "misstype-wasm";

const ime = await MisstypeWasm.load({
  ...nativeAssets((name) => `/assets/${name}`),
  onProgress: (loaded, total) => console.log(`model ${loaded}/${total}`),
});
```

Every file but `misstype.wasm` and `lexicon.tsv` is optional and behaves as
in the native engine when absent: `word_model.bin` (word model plus neural
reranker, ~56 MB) replaces `homophone.bin`, which is only fetched without it;
`place_names.tsv` is used only with the model. The model is written once
into module memory and adopted there (`misstype_engine_new_from_resources`),
so wasm memory stays near 136 MB instead of growing past 250 MB.

ime.key("KeyS", "s");
ime.key("KeyU", "u");
ime.key("Digit3", "3");
ime.key("KeyC", "c");
ime.key("KeyL", "l");
ime.key("Digit3", "3");
console.log(ime.state().preedit); // 你好
ime.key("Enter", "\r");
ime.key("Enter", "\r");
console.log(ime.takeCommitted()); // 你好
```

`key()` accepts the browser `KeyboardEvent.code`, text, modifier bitmask, and
press/release phase. `state()` returns the JSON view used by the site's demo;
`pick()`, `commit()`, `reset()`, and the English/settings methods are available
for custom UI integration. The package does not send input to a server.

Modifier bits are Shift=1, Control=2, Alt=4, Meta=8, CapsLock=16; phase is
0 for keydown and 1 for keyup. `setSetting(name, value)` takes the names of
`misstype_engine_set_setting` in `misstype.h`: booleans `autoShowCandidates`,
`returnConfirmsSelection`, `shiftToggle`, `userLearning` (default on),
`channelLearning` (default off, experimental), `mixedEnglish` (default on;
English words are recognized from bare keys once `english.tsv` is loaded),
`autoSpace` (default off: a space where Chinese meets a Latin run opened by a
Shift tap, never next to punctuation or a space already typed),
`toneTolerance` and `commitRevision` (default on: with no pick, a commit may
correct an early word that the rest of the sentence reads differently, as the
desktop IME does; off = commit exactly what is shown); numbers `pageSize` (4–10), `autoCommitSyllables`,
`repairStrength` (0 off … 3 strong) and `shiftTapLimitMs`. It returns false
for an unknown name.

### The module is the desktop C ABI (0.4.0)

`misstype.wasm` is the same C ABI the macOS and Linux IMEs link
(`Sources/CMisstype/include/misstype.h`, ABI v3) compiled for wasm32-wasi:
`ime.exports` holds `misstype_engine_*`, `misstype_session_*` and friends, and
this class owns one engine (built from in-memory lexicons) and one session.
0.4.0 removes the browser-only `misstype_wasm_*` exports; code that called
them directly should use this class (the method API is unchanged) or the C
functions. The binding checks `misstype_abi_version()` and refuses a module
built for another ABI. `dispose()` frees the engine and session.

User dictionary (the desktop IMEs' `user_dictionary.tsv`, vChewing user data):
`userDictionaryText()`, `userDictionaryCount()`, `setUserDictionary(text)`,
`checkUserDictionary(text)` and `importUserDictionary(source, text)`. The module
keeps no files: save `userDictionaryText()` whenever `userDictionaryCount()`
changes (a phrase filed with Shift+←/→ and Return) and call
`setUserDictionary` with it at start.

Learning (the desktop `user_lexicon.json` and `channel_model.json`):
`learnedCount()`, `learnedPhrases()`, `forgetLearned(reading, text)`,
`clearLearned()`, `learnedData()` / `loadLearned(json)`, and for typing slips
`channelCount()`, `channelPairs()`, `clearChannel()`, `channelData()` /
`loadChannel(json)`. Save the two `*Data()` strings whenever
`learningRevision()` changes and load them at start; the module keeps no files.

To validate from the repository root:

```sh
zig=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig" build wasm)
(cd packages/misstype-wasm && npm ci && npm test && npm pack --dry-run)
```

The smoke test checks the hypothesis that the JS wrapper preserves the Zig
session's settings, offline conversion, commit delivery, and English
pass-through. Assets must be hosted by your application; the tarball contains
only the wrapper, package metadata, usage documentation, and MIT license.


`ime.loadWordModel(bytes, weight)` is the older opt-in path: it copies the
model into the engine and is kept for measurements; prefer `wordModelUrl`.

Omit `englishUrl` to avoid constructing the English dictionary index in the
low-level API. The site loader also accepts `englishUrl: null` to disable that
asset explicitly. This trades English dictionary features for lower memory;
ordinary key capture remains available.
