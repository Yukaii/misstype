"""Deep breakdown of decodeRaw, decodeOptions, recover, and neural_lm on locked Part 11 (07131cb)."""
import json
import os
from pathlib import Path
import shutil
from statistics import mean
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
import probe_pipeline as pp  # noqa: E402

PROF_ZIG = r"""const std = @import("std");

pub const Stats = struct {
    total_ns: u64 = 0,
    alts_ns: u64 = 0,
    decode_opt_ns: u64 = 0,
    tri_ctx_ns: u64 = 0,
    lm_bi_ns: u64 = 0,
    lm_tri_ns: u64 = 0,
    extend_add_ns: u64 = 0,
    pins_ns: u64 = 0,
    rec_lane_ns: u64 = 0,
    rec_var_ns: u64 = 0,
    nn_step_ns: u64 = 0,
    nn_top_ns: u64 = 0,
    nn_tail_ns: u64 = 0,
    eng_ns: u64 = 0,

    n_decode_raw: u32 = 0,
    n_entries_loop: u32 = 0,
    n_prefix_loop: u32 = 0,
    n_lm_bi_calls: u32 = 0,
    n_lm_tri_calls: u32 = 0,
    n_extend_calls: u32 = 0,
    n_add_dup_drop: u32 = 0,
    n_rec_vars: u32 = 0,
    n_nn_tail_dup_node_cls: u32 = 0,
};

pub var active: bool = false;
pub var cur: Stats = .{};

pub inline fn nowNs() u64 {
    if (!active) return 0;
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.UPTIME_RAW, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn reset() void {
    cur = .{};
}
"""

FIELDS = [
    "total_ns", "alts_ns", "decode_opt_ns", "tri_ctx_ns", "lm_bi_ns", "lm_tri_ns",
    "extend_add_ns", "pins_ns", "rec_lane_ns", "rec_var_ns",
    "nn_step_ns", "nn_top_ns", "nn_tail_ns", "eng_ns",
    "n_decode_raw", "n_entries_loop", "n_prefix_loop", "n_lm_bi_calls", "n_lm_tri_calls",
    "n_extend_calls", "n_add_dup_drop", "n_rec_vars", "n_nn_tail_dup_node_cls",
]


def patch_file(path: Path, replacements: list[tuple[str, str]]):
    text = path.read_text(encoding="utf-8")
    for old, new in replacements:
        if old not in text:
            raise RuntimeError(f"Pattern not found in {path}:\n{old}")
        text = text.replace(old, new, 1)
    path.write_text(text, encoding="utf-8")


def build_deep(dst: Path):
    if dst.exists():
        shutil.rmtree(dst)
    cz = dst / "core-zig"
    cz.mkdir(parents=True)
    shutil.copy2("core-zig/build.zig", cz / "build.zig")
    shutil.copy2("core-zig/build.zig.zon", cz / "build.zig.zon")
    shutil.copytree("core-zig/src", cz / "src")
    (dst / "third_party").symlink_to(Path("third_party").resolve())
    subprocess.run(
        ["patch", "-d", str(cz), "-p1"],
        input=Path("tools/probes/toneless-order/toneless-order.patch").read_bytes(),
        check=True,
    )
    (cz / "src/prof.zig").write_text(PROF_ZIG, encoding="utf-8")
    patch_file(cz / "src/root.zig", [
        ('pub const lexicon = @import("lexicon.zig");',
         'pub const prof = @import("prof.zig");\npub const lexicon = @import("lexicon.zig");'),
    ])
    patch_file(cz / "src/session.zig", [
        ('const english_mod = @import("english.zig");',
         'const english_mod = @import("english.zig");\nconst prof = @import("prof.zig");'),
        ('        if (settings.mixed_english and self.composition.caret == null) if (self.engine.englishLexicon()) |english| {',
         '        if (settings.mixed_english and self.composition.caret == null) if (self.engine.englishLexicon()) |english| {\n            const _te0 = prof.nowNs();\n            defer prof.cur.eng_ns += prof.nowNs() - _te0;'),
    ])
    patch_file(cz / "src/neural_lm.zig", [
        ('const Allocator = std.mem.Allocator;',
         'const Allocator = std.mem.Allocator;\nconst prof = @import("prof.zig");'),
        ('        const d = table.d;\n        var x_q: [max_d]i8 = undefined;\n        const x_scale = quantizeAct(self.hFinalSlice(node_idx), x_q[0..d]);\n        const out = self.topLogitsSlice(node_idx);',
         '        const _tt0 = prof.nowNs();\n        defer prof.cur.nn_top_ns += prof.nowNs() - _tt0;\n        const d = table.d;\n        var x_q: [max_d]i8 = undefined;\n        const x_scale = quantizeAct(self.hFinalSlice(node_idx), x_q[0..d]);\n        const out = self.topLogitsSlice(node_idx);'),
        ('        const d = table.d;\n        var outs_head: [B][]f32 = undefined;',
         '        const _tt0 = prof.nowNs();\n        defer prof.cur.nn_top_ns += prof.nowNs() - _tt0;\n        const d = table.d;\n        var outs_head: [B][]f32 = undefined;'),
        ('        const tail_off = next_tok - table.head_size;',
         '        const _tl0 = prof.nowNs();\n        defer prof.cur.nn_tail_ns += prof.nowNs() - _tl0;\n        const tail_off = next_tok - table.head_size;'),
        ('        const idx: u16 = @intCast(self.node_count);\n        self.node_count += 1;\n        chain[pos] = idx;',
         '        const _ts0 = prof.nowNs();\n        defer prof.cur.nn_step_ns += prof.nowNs() - _ts0;\n        const idx: u16 = @intCast(self.node_count);\n        self.node_count += 1;\n        chain[pos] = idx;'),
        ('        const d = table.d;\n        const d_ff = table.d_ff;\n        const n_heads = table.n_heads;\n        const head_dim = table.head_dim;\n        const half = head_dim / 2;\n\n        var idxs: [B]u16 = undefined;',
         '        const _ts0 = prof.nowNs();\n        defer prof.cur.nn_step_ns += prof.nowNs() - _ts0;\n        const d = table.d;\n        const d_ff = table.d_ff;\n        const n_heads = table.n_heads;\n        const head_dim = table.head_dim;\n        const half = head_dim / 2;\n\n        var idxs: [B]u16 = undefined;'),
    ])
    patch_file(cz / "src/lexicon.zig", [
        ('const neural_lm = @import("neural_lm.zig");',
         'const neural_lm = @import("neural_lm.zig");\nconst prof = @import("prof.zig");'),
        ('        try lane.merge(split);',
         '        { const _t0 = prof.nowNs(); try lane.merge(split); prof.cur.rec_lane_ns += prof.nowNs() - _t0; }'),
        ('            try variants.merge(variant);\n            joined += 1;',
         '            { const _t0 = prof.nowNs(); try variants.merge(variant); prof.cur.rec_var_ns += prof.nowNs() - _t0; }\n            prof.cur.n_rec_vars += 1;\n            joined += 1;'),
        ('    fn decodeRaw(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, opts: DecodeOptions) ![]Candidate {\n        if (syllables.len == 0) return &.{};',
         '    fn decodeRaw(self: *const Lexicon, arena: Allocator, syllables: []const Syllable, opts: DecodeOptions) ![]Candidate {\n        if (syllables.len == 0) return &.{};\n        prof.cur.n_decode_raw += 1;\n        const _ta0 = prof.nowNs();'),
        ('        search.fill_slot = false;\n        return search.decodeOptions(arena, syllables, options, opts.user_lexicon, opts.locked, opts.before);',
         '        search.fill_slot = false;\n        prof.cur.alts_ns += prof.nowNs() - _ta0;\n        const _td0 = prof.nowNs();\n        defer prof.cur.decode_opt_ns += prof.nowNs() - _td0;\n        return search.decodeOptions(arena, syllables, options, opts.user_lexicon, opts.locked, opts.before);'),
        ('                if (exist_key > cand_key or (exist_key == cand_key and existing.score >= candidate.score)) return;',
         '                if (exist_key > cand_key or (exist_key == cand_key and existing.score >= candidate.score)) { prof.cur.n_add_dup_drop += 1; return; }'),
        ('                        tri_ctx[i] = tri.resolveCtx(h2, model_history[i]);',
         '                        const _tc0 = prof.nowNs(); tri_ctx[i] = tri.resolveCtx(h2, model_history[i]); prof.cur.tri_ctx_ns += prof.nowNs() - _tc0;'),
        ('                        if (pins_active) try pins.?.forSpan(arena, &pin_key, span_key.items, input_key.items, true, prefixes[0..prefix_count]);',
         '                        if (pins_active) { const _tp0 = prof.nowNs(); try pins.?.forSpan(arena, &pin_key, span_key.items, input_key.items, true, prefixes[0..prefix_count]); prof.cur.pins_ns += prof.nowNs() - _tp0; }'),
        ('                            const entry = entries.get(self, rank);',
         '                            prof.cur.n_entries_loop += 1;\n                            const entry = entries.get(self, rank);'),
        ('                            for (prefixes[0..prefix_count], 0..) |prefix, index| {',
         '                            for (prefixes[0..prefix_count], 0..) |prefix, index| {\n                                prof.cur.n_prefix_loop += 1;'),
        ('                                            const lp = if (boundary != null and start == 0)\n                                                @log(m.conditional(h_id, target_id.?) + boundary.? * m.conditional(start_history, target_id.?))\n                                            else if (self.word_model_cache) |cache|\n                                                cache.logConditional(m, h_id, target_id.?)\n                                            else\n                                                @log(m.conditional(h_id, target_id.?));',
         '                                            prof.cur.n_lm_bi_calls += 1;\n                                            const _tb0 = prof.nowNs();\n                                            const lp = if (boundary != null and start == 0)\n                                                @log(m.conditional(h_id, target_id.?) + boundary.? * m.conditional(start_history, target_id.?))\n                                            else if (self.word_model_cache) |cache|\n                                                cache.logConditional(m, h_id, target_id.?)\n                                            else\n                                                @log(m.conditional(h_id, target_id.?));\n                                            prof.cur.lm_bi_ns += prof.nowNs() - _tb0;'),
        ('                                            const lm_lp = if (prune_tri) |tri|\n                                                tri.logTriWithCtx(tri_ctx[index], target_id.?, log_p)\n                                            else\n                                                log_p;',
         '                                            const lm_lp = if (prune_tri) |tri| blk_t: {\n                                                prof.cur.n_lm_tri_calls += 1;\n                                                const _tt0 = prof.nowNs();\n                                                const v = tri.logTriWithCtx(tri_ctx[index], target_id.?, log_p);\n                                                prof.cur.lm_tri_ns += prof.nowNs() - _tt0;\n                                                break :blk_t v;\n                                            } else log_p;'),
        ('                                var grown_candidate = try extend(arena, prefix, entry.text, score, prefix.repairs + state.repairs + option.correction, prefix.unresolved, start, end + 1, child_node, target_id orelse Span.no_lm);\n                                grown_candidate.learned = prefix.learned + learned;\n                                grown_candidate.prune_score = prune_score;\n                                if (model) |m| {\n                                    grown_candidate.lm_history = if (entry.text.len == 0) m.history("") else target_id.?;\n                                }\n                                if (single) {\n                                    try addUnbounded(arena, &single_items, &single_index, grown_candidate);\n                                } else {\n                                    if (entry_stable == null) entry_stable = unicode.canonicalStable(entry.text);\n                                    paths[end + 1].add(grown_candidate, paths[start].stable[index] and entry_stable.?);\n                                }',
         '                                prof.cur.n_extend_calls += 1;\n                                const _te0 = prof.nowNs();\n                                var grown_candidate = try extend(arena, prefix, entry.text, score, prefix.repairs + state.repairs + option.correction, prefix.unresolved, start, end + 1, child_node, target_id orelse Span.no_lm);\n                                grown_candidate.learned = prefix.learned + learned;\n                                grown_candidate.prune_score = prune_score;\n                                if (model) |m| {\n                                    grown_candidate.lm_history = if (entry.text.len == 0) m.history("") else target_id.?;\n                                }\n                                if (single) {\n                                    try addUnbounded(arena, &single_items, &single_index, grown_candidate);\n                                } else {\n                                    if (entry_stable == null) entry_stable = unicode.canonicalStable(entry.text);\n                                    paths[end + 1].add(grown_candidate, paths[start].stable[index] and entry_stable.?);\n                                }\n                                prof.cur.extend_add_ns += prof.nowNs() - _te0;'),
    ])
    patch_file(cz / "src/dev.zig", [
        ('    while (it.nextCodepointSlice()) |label| {\n        count += 1;\n        clock += 0.2;\n        var buf: [2]session_mod.KeyEvent = undefined;\n        const started = Io.Timestamp.now(cli.io, .awake);\n        var commit: ?[]const u8 = null;\n        for (traceEvents(label, clock, &buf)) |event| {\n            const result = try session.handle(event);\n            if (result.commit) |text| commit = try a.dupe(u8, text);\n        }\n        const ms = @as(f64, @floatFromInt(started.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds)) / 1e6;',
         '''    const do_prof = std.c.getenv("MISSTYPE_PROF") != null;
    while (it.nextCodepointSlice()) |label| {
        count += 1;
        clock += 0.2;
        var buf: [2]session_mod.KeyEvent = undefined;
        core.prof.active = do_prof;
        if (do_prof) core.prof.reset();
        const started = Io.Timestamp.now(cli.io, .awake);
        var commit: ?[]const u8 = null;
        for (traceEvents(label, clock, &buf)) |event| {
            const result = try session.handle(event);
            if (result.commit) |text| commit = try a.dupe(u8, text);
        }
        const elapsed_ns: u64 = @intCast(started.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds);
        const ms = @as(f64, @floatFromInt(elapsed_ns)) / 1e6;
        if (do_prof) {
            core.prof.active = false;
            core.prof.cur.total_ns = elapsed_ns;
            const s = core.prof.cur;
            std.debug.print("P {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\\n", .{
                s.total_ns, s.alts_ns, s.decode_opt_ns, s.tri_ctx_ns, s.lm_bi_ns, s.lm_tri_ns,
                s.extend_add_ns, s.pins_ns, s.rec_lane_ns, s.rec_var_ns,
                s.nn_step_ns, s.nn_top_ns, s.nn_tail_ns, s.eng_ns,
                s.n_decode_raw, s.n_entries_loop, s.n_prefix_loop, s.n_lm_bi_calls, s.n_lm_tri_calls,
                s.n_extend_calls, s.n_add_dup_drop, s.n_rec_vars, s.n_nn_tail_dup_node_cls,
            });
        }'''),
    ])
    zig = Path(".cache/zig/0.17.0/zig").resolve()
    subprocess.run([str(zig), "build", "dev", "-Doptimize=ReleaseFast"], cwd=cz, check=True)
    return cz / "zig-out/bin/misstype-dev"


def run_one(binary: Path, data: str, mixed: bool):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(Path("Resources/word_model.bin").resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    env["MISSTYPE_PROF"] = "1"
    cmd = [str(binary), "--session-batch", "-"] + (["--mixed-english"] if mixed else [])
    p = subprocess.run(cmd, input=data, text=True, capture_output=True, env=env, check=True)
    rows = []
    for line in p.stderr.splitlines():
        if line.startswith("P "):
            rows.append(dict(zip(FIELDS, map(int, line.split()[1:]), strict=True)))
    return rows


def main():
    binary = build_deep(Path(".cache/prof-deep"))
    data = pp.bench_data()
    for mixed in (False, True):
        rows = run_one(binary, data, mixed)
        n = len(rows)
        by_tot = sorted(rows, key=lambda r: r["total_ns"])
        b95 = by_tot[int(0.93 * n):int(0.97 * n)]
        t5 = by_tot[int(0.95 * n):]
        print(f"\n=== DEEP LOCKED bench_zh {'mixed_on' if mixed else 'mixed_off'} (N={n}, p95={by_tot[int(0.95*n)]['total_ns']/1e3:.1f} us) ===")
        for f in FIELDS[:14]:
            print(f"  {f:16} all={mean(r[f] for r in rows)/1e3:8.2f} us  p93-97={mean(r[f] for r in b95)/1e3:8.2f} us  top5%={mean(r[f] for r in t5)/1e3:8.2f} us")
        for f in FIELDS[14:]:
            print(f"  {f:16} all_avg={mean(r[f] for r in rows):8.1f}  p93-97={mean(r[f] for r in b95):8.1f}  top5%={mean(r[f] for r in t5):8.1f}")
    shutil.rmtree(".cache/prof-deep", ignore_errors=True)


if __name__ == "__main__":
    main()
