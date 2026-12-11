#!/usr/bin/env bash
# Run the focused checks for the layers a change touches, using the same path
# rules as CI (script/ci/layers.sh). Run it before calling a change done.
#
#   script/check.sh             changes vs. the merge base with origin/main,
#                               including uncommitted and untracked files
#   script/check.sh --all       every local layer
#   script/check.sh --base REF  compare against REF instead
#   script/check.sh --deep      also the golden gates and typing evaluation
#                               when the core changed (CI runs them too)
#   script/check.sh --linux     also the fcitx5/IBus suites in Docker
#   script/check.sh --serial    run steps sequentially with live output
#   script/check.sh --list      print the plan without running anything
#
# Every selected check runs even after a failure; the summary lists each one
# and the exit status is non-zero if any failed. Layers whose tools are not
# available here (Swift off macOS, Docker) are reported as skipped, never as
# passed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
root=$PWD
# shellcheck source=script/ci/layers.sh
source script/ci/layers.sh

base="" all=false deep=false linux=false list=false serial=false
[[ "${MISSTYPE_CHECK_SERIAL:-0}" == "1" ]] && serial=true
while (($#)); do
  case $1 in
    --all) all=true ;;
    --base) base=$2; shift ;;
    --deep) deep=true ;;
    --linux) linux=true ;;
    --serial) serial=true ;;
    --list) list=true ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "check: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

if $all; then
  changed=ALL
else
  base=${base:-$(git merge-base HEAD origin/main 2>/dev/null || echo HEAD)}
  changed=$(changed_files "$base")
  if [[ -z $changed ]]; then
    echo "check: nothing changed since ${base:0:12}; use --all to check everything"
    exit 0
  fi
fi

# Resolve the pinned Zig toolchain path once up front so child subshells do not
# re-run bootstrap.sh for every step.
zig_bin=""
# shellcheck disable=SC2329  # called from eval'd steps below
zig() {
  if [[ -z $zig_bin ]]; then
    zig_bin=$("$root/script/zig/bootstrap.sh")
  fi
  "$zig_bin" "$@"
}
# npm_ready: install when node_modules is missing or older than the lockfile
# (a stale tree fails with ERR_MODULE_NOT_FOUND that looks like a test bug).
# shellcheck disable=SC2329
npm_ready() {
  [[ node_modules/.package-lock.json -nt package-lock.json ]] || npm ci --no-audit --no-fund "$@"
}

# Steps are grouped into waves so independent checks run in parallel without
# racing on core-zig/.zig-cache or generated outputs.
wave1=() wave2=() wave3=() wave4_build=() wave4_goldens=() wave4_eval=() wave5=()
results=() failed=0

add_step() {
  local wave=$1 name=$2 cmd=$3
  eval "${wave}+=(\"\${name}\"\$'\\t'\"\${cmd}\")"
}
skip() { results+=("skip  $1 ($2)"); }

need_zig=false need_capi=false need_wasm=false
touches zig "$changed" && need_zig=true
touches capi "$changed" && need_capi=true
touches wasm "$changed" && need_wasm=true

# Batch core-zig Debug/Wasm build targets into one `zig build` invocation so
# Zig's own scheduler compiles them in parallel inside one `.zig-cache`.
zig_steps=()
$need_zig && zig_steps+=(test)
$need_wasm && zig_steps+=(wasm)
$need_capi && zig_steps+=(ctl)

if ((${#zig_steps[@]} > 1)); then
  joined="${zig_steps[*]}"
  label="zig build: ${joined// / + }"
  add_step wave1 "$label" "cd core-zig && zig build ${zig_steps[*]}"
elif $need_zig; then
  add_step wave1 "zig build test" "cd core-zig && zig build test"
elif $need_wasm; then
  add_step wave1 "zig build wasm" "cd core-zig && zig build wasm"
elif $need_capi; then
  add_step wave1 "zig build ctl" "cd core-zig && zig build ctl"
fi

if $need_zig; then
  add_step wave1 "zig fmt" "cd core-zig && zig fmt --check build.zig src"
fi
if touches l10n "$changed"; then
  add_step wave1 "localizations" "python3 tools/check_localizations.py"
fi
if touches docs "$changed"; then
  add_step wave1 "doc paths" "python3 tools/check_doc_paths.py"
fi
if touches workflows "$changed"; then
  if command -v actionlint >/dev/null; then
    add_step wave1 "actionlint" "actionlint"
  else
    skip "actionlint" "not installed"
  fi
fi
if touches site "$changed"; then
  add_step wave1 "site tests" "cd site && npm_ready && npm test"
fi

# Wave 2: consumers of Wave 1 Zig outputs + independent Swift/Python checks.
# `build_macos.sh` is the only Wave 2 user of core-zig/.zig-cache.
if $need_capi; then
  add_step wave2 "C ABI: misstypectl" "python3 tests/capi/ctl_test.py core-zig/zig-out/bin/misstypectl"
fi
if $need_wasm; then
  add_step wave2 "wasm API suite" "mkdir -p site/public && cp core-zig/zig-out/wasm/misstype.wasm site/public/ && node tests/wasm_test.mjs"
  add_step wave2 "npm misstype-wasm" "cd packages/misstype-wasm && npm_ready --ignore-scripts && npm test"
fi
if touches macos "$changed"; then
  if [[ $(uname) == Darwin ]]; then
    add_step wave2 "macOS: Swift build + tests" "MISSTYPE_MACOS_ARCH=native MISSTYPE_ZIG_OPTIMIZE=Debug script/zig/build_macos.sh && swift test"
  else
    skip "macOS: Swift build + tests" "needs macOS; CI runs it"
  fi
fi
if touches python "$changed"; then
  add_step wave2 "python tests" "PYTHONPATH=src python3 -m unittest discover -s tests"
fi

# Wave 3: Obsidian plugin embeds site/public/misstype.wasm copied in Wave 2.
if touches obsidian "$changed"; then
  add_step wave3 "obsidian plugin tests" "cd packages/obsidian-misstype && npm_ready && npm run build && npm test"
fi

# Wave 4: --deep ReleaseFast golden gates and typing evaluation.
if $need_zig && $deep; then
  add_step wave4_build "zig build: deep (ReleaseFast)" "cd core-zig && zig build bench-bin parity dev replay -Doptimize=ReleaseFast"
  add_step wave4_goldens "golden: exact decoder" "MISSTYPE_BENCH_SKIP_BUILD=1 core-zig/bench/compare.sh"
  add_step wave4_goldens "golden: candidates/touch/unicode" "MISSTYPE_PARITY_SKIP_BUILD=1 core-zig/bench/parity.sh"
  add_step wave4_goldens "golden: session replay" "MISSTYPE_REPLAY_SKIP_BUILD=1 core-zig/bench/replay.sh"
  add_step wave4_eval "typing eval vs baseline" "python3 tools/typing_eval.py --baseline tools/baseline/typing_eval.json"
fi

# Wave 5: Docker Linux suites (opt-in).
if touches linux "$changed"; then
  if $linux; then
    add_step wave5 "linux: fcitx5 + IBus (Docker)" "script/linux/dev.sh 'bash script/linux/test_all.sh'"
  else
    skip "linux: fcitx5 + IBus" "pass --linux to run in Docker; CI runs it"
  fi
fi

all_steps=()
for w in wave1 wave2 wave3 wave4_build wave4_goldens wave4_eval wave5; do
  eval "for item in \"\${${w}[@]+\"\${${w}[@]}\"}\"; do all_steps+=(\"\$item\"); done"
done

if $list; then
  [[ $changed == ALL ]] || printf 'changed:\n%s\n\n' "${changed//$'\n'/$'\n'  }"
  for p in "${all_steps[@]+"${all_steps[@]}"}"; do
    printf 'run   %s\n      %s\n' "${p%%$'\t'*}" "${p#*$'\t'}"
  done
  for r in "${results[@]+"${results[@]}"}"; do echo "$r"; done
  exit 0
fi

# Resolve Zig path before spawning parallel subshells so bootstrap.sh never races.
if ((${#zig_steps[@]} > 0)) || $need_zig || touches macos "$changed"; then
  zig_bin=$("$root/script/zig/bootstrap.sh") || exit 1
  export zig_bin
fi

tmp_dir=$(mktemp -d)
# shellcheck disable=SC2329  # invoked via trap EXIT
cleanup() { rm -rf "$tmp_dir"; }
trap cleanup EXIT

# Make --deep self-contained even without a prior macOS .app bundle build.
if $need_zig && $deep; then
  if [[ ! -f .cache/mcbopomofo/lexicon.tsv || ! -f .cache/frequencywords/english.tsv ]]; then
    python3 script/prepare_lexicon.py
  fi
  if [[ -z "${MISSTYPE_RESOURCES:-}" && ! -f dist/MisstypeIME.app/Contents/Resources/lexicon.tsv ]]; then
    deep_res="$tmp_dir/resources"
    mkdir -p "$deep_res"
    cp .cache/mcbopomofo/lexicon.tsv .cache/mcbopomofo/toneless.tsv \
      .cache/frequencywords/english.tsv Resources/local_phrases.tsv \
      Resources/homophone.bin Resources/word_model.bin Resources/place_names.tsv \
      "$deep_res/"
    export MISSTYPE_RESOURCES="$deep_res"
  fi
fi

export -f zig npm_ready

run_serial() {
  local p name cmd start
  for p in "$@"; do
    name=${p%%$'\t'*} cmd=${p#*$'\t'}
    echo "── $name"
    start=$SECONDS
    if (eval "$cmd"); then
      results+=("ok    $name ($((SECONDS - start))s)")
    else
      results+=("FAIL  $name ($((SECONDS - start))s): $cmd")
      failed=1
    fi
  done
}

run_wave() {
  (($# == 0)) && return 0
  if $serial || (($# == 1)); then
    run_serial "$@"
    return 0
  fi

  local i=0 p name cmd pids=() names=() cmds=() logs=()
  for p in "$@"; do
    name=${p%%$'\t'*} cmd=${p#*$'\t'}
    local log="$tmp_dir/step_${SECONDS}_${i}.log"
    names+=("$name")
    cmds+=("$cmd")
    logs+=("$log")
    (
      start=$SECONDS
      if (eval "$cmd") >"$log" 2>&1; then
        rc=0
      else
        rc=$?
      fi
      printf '%d\n' "$((SECONDS - start))" >"$log.sec"
      exit "$rc"
    ) &
    pids+=($!)
    i=$((i + 1))
  done

  for ((i = 0; i < ${#pids[@]}; i++)); do
    local rc=0
    wait "${pids[$i]}" || rc=$?
    local sec=0
    [[ -f "${logs[$i]}.sec" ]] && sec=$(cat "${logs[$i]}.sec")
    echo "── ${names[$i]}"
    cat "${logs[$i]}"
    if ((rc == 0)); then
      results+=("ok    ${names[$i]} (${sec}s)")
    else
      results+=("FAIL  ${names[$i]} (${sec}s): ${cmds[$i]}")
      failed=1
    fi
  done
}

run_wave "${wave1[@]+"${wave1[@]}"}"
run_wave "${wave2[@]+"${wave2[@]}"}"
run_wave "${wave3[@]+"${wave3[@]}"}"
run_wave "${wave4_build[@]+"${wave4_build[@]}"}"
run_wave "${wave4_goldens[@]+"${wave4_goldens[@]}"}"
run_wave "${wave4_eval[@]+"${wave4_eval[@]}"}"
run_wave "${wave5[@]+"${wave5[@]}"}"

echo
echo "── check summary"
((${#results[@]})) || echo "no layer matched the changed files"
for r in "${results[@]+"${results[@]}"}"; do echo "$r"; done
exit $failed
