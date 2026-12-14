"""Stage-level profiler comparing production e463141 vs unoptimized locked Part 11 (07131cb)."""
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
    live_ns: u64 = 0,
    eng_ns: u64 = 0,
    eng_spans_ns: u64 = 0,
    eng_plain_ns: u64 = 0,
    eng_sub_ns: u64 = 0,
    eng_rr_ns: u64 = 0,
    dec_split_ns: u64 = 0,
    s_p1_ns: u64 = 0,
    s_p2_ns: u64 = 0,
    s_rest_ns: u64 = 0,
    dec_rec_ns: u64 = 0,
    dec_tri_ns: u64 = 0,
    tri_order_ns: u64 = 0,
    nn_p1_ns: u64 = 0,
    nn_p2_ns: u64 = 0,
    dec_fin_ns: u64 = 0,

    ts_calls: u32 = 0,
    nn_calls: u32 = 0,
    nn_p1_cands: u32 = 0,
    nn_p2_calls: u32 = 0,
    nn_p2_cands: u32 = 0,
    nn_step_nodes: u32 = 0,
    nn_top_nodes: u32 = 0,
    nn_tail_calls: u32 = 0,
    nn_clears: u32 = 0,
    eng_hyps: u32 = 0,
    in_eng: bool = false,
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
    "total_ns", "live_ns", "eng_ns", "eng_spans_ns", "eng_plain_ns", "eng_sub_ns", "eng_rr_ns",
    "dec_split_ns", "s_p1_ns", "s_p2_ns", "s_rest_ns", "dec_rec_ns", "dec_tri_ns", "tri_order_ns",
    "nn_p1_ns", "nn_p2_ns", "dec_fin_ns",
    "ts_calls", "nn_calls", "nn_p1_cands", "nn_p2_calls", "nn_p2_cands",
    "nn_step_nodes", "nn_top_nodes", "nn_tail_calls", "nn_clears", "eng_hyps",
]


def patch_file(path: Path, replacements: list[tuple[str, str]]):
    text = path.read_text(encoding="utf-8")
    for old, new in replacements:
        if old not in text:
            raise RuntimeError(f"Pattern not found in {path}:\n{old}")
        text = text.replace(old, new, 1)
    path.write_text(text, encoding="utf-8")


def prepare_tree(dst: Path, apply_order_patch: bool):
    if dst.exists():
        shutil.rmtree(dst)
    cz = dst / "core-zig"
    cz.mkdir(parents=True)
    shutil.copy2("core-zig/build.zig", cz / "build.zig")
    shutil.copy2("core-zig/build.zig.zon", cz / "build.zig.zon")
    shutil.copytree("core-zig/src", cz / "src")
    (dst / "third_party").symlink_to(Path("third_party").resolve())
    if apply_order_patch:
        subprocess.run(
            ["patch", "-d", str(cz), "-p1"],
            input=Path("tools/probes/toneless-order/toneless-order.patch").read_bytes(),
            check=True,
        )
    (cz / "src/prof.zig").write_text(PROF_ZIG, encoding="utf-8")

    # Export prof from root.zig
    patch_file(cz / "src/root.zig", [
        ('pub const lexicon = @import("lexicon.zig");',
         'pub const prof = @import("prof.zig");\npub const lexicon = @import("lexicon.zig");'),
    ])

    # Instrument session.zig
    patch_file(cz / "src/session.zig", [
        ('const english_mod = @import("english.zig");',
         'const english_mod = @import("english.zig");\nconst prof = @import("prof.zig");'),
        ('        const live = try self.livePreview(a, user_lex);',
         '        const _t_live0 = prof.nowNs();\n        const live = try self.livePreview(a, user_lex);\n        prof.cur.live_ns += prof.nowNs() - _t_live0;'),
        ('        if (settings.mixed_english and self.composition.caret == null) if (self.engine.englishLexicon()) |english| {\n            if (try english_mod.applyEnglish(dec, a, live.candidates, self.composition.keys(), english, settings.fuzzyRepair(), settings.tone_tolerance, user_lex)) |mixed| {',
         '        if (settings.mixed_english and self.composition.caret == null) if (self.engine.englishLexicon()) |english| {\n            const _t_eng0 = prof.nowNs();\n            prof.cur.in_eng = true;\n            defer { prof.cur.in_eng = false; prof.cur.eng_ns += prof.nowNs() - _t_eng0; }\n            if (try english_mod.applyEnglish(dec, a, live.candidates, self.composition.keys(), english, settings.fuzzyRepair(), settings.tone_tolerance, user_lex)) |mixed| {'),
    ])

    # Instrument english.zig
    patch_file(cz / "src/english.zig", [
        ('const lexicon_mod = @import("lexicon.zig");',
         'const lexicon_mod = @import("lexicon.zig");\nconst prof = @import("prof.zig");'),
        ('    if (keys.len == 0) return .{ .candidates = &.{}, .plain_score = null };\n    var spans: std.ArrayList(SpanWord) = .empty;',
         '    if (keys.len == 0) return .{ .candidates = &.{}, .plain_score = null };\n    const _t_sp0 = prof.nowNs();\n    var spans: std.ArrayList(SpanWord) = .empty;'),
        ('    const chosen_spans = spans.items[0..@min(spans.items.len, max_spans)];',
         '    const chosen_spans = spans.items[0..@min(spans.items.len, max_spans)];\n    prof.cur.eng_spans_ns += prof.nowNs() - _t_sp0;'),
        ('    const plain = try h.get(&.{});',
         '    const _t_pl0 = prof.nowNs();\n    const plain = try h.get(&.{});\n    prof.cur.eng_plain_ns += prof.nowNs() - _t_pl0;'),
        ('    var survivors: std.ArrayList(usize) = .empty;',
         '    const _t_sub0 = prof.nowNs();\n    var survivors: std.ArrayList(usize) = .empty;'),
        ('    const entries = try arena.dupe(Entry, best.values());',
         '    prof.cur.eng_sub_ns += prof.nowNs() - _t_sub0;\n    const entries = try arena.dupe(Entry, best.values());'),
        ('    if (need_rerank) {',
         '    if (need_rerank) {\n        const _t_rr0 = prof.nowNs();\n        defer prof.cur.eng_rr_ns += prof.nowNs() - _t_rr0;'),
        ('    fn compute(h: *Hypotheses, subset: []const usize, rerank: bool) ![]MixedCandidate {',
         '    fn compute(h: *Hypotheses, subset: []const usize, rerank: bool) ![]MixedCandidate {\n        prof.cur.eng_hyps += 1;'),
    ])

    # Instrument neural_lm.zig
    nn_reps = [
        ('const Allocator = std.mem.Allocator;',
         'const Allocator = std.mem.Allocator;\nconst prof = @import("prof.zig");'),
        ('    pub fn clearCache(self: *Evaluator) void {',
         '    pub fn clearCache(self: *Evaluator) void {\n        prof.cur.nn_clears += 1;'),
        ('        if (self.nodes[node_idx].top_ready) return;',
         '        if (self.nodes[node_idx].top_ready) return;\n        prof.cur.nn_top_nodes += 1;'),
        ('        const tail_off = next_tok - table.head_size;',
         '        prof.cur.nn_tail_calls += 1;\n        const tail_off = next_tok - table.head_size;'),
        ('        const idx: u16 = @intCast(self.node_count);\n        self.node_count += 1;\n        chain[pos] = idx;',
         '        prof.cur.nn_step_nodes += 1;\n        const idx: u16 = @intCast(self.node_count);\n        self.node_count += 1;\n        chain[pos] = idx;'),
    ]
    if apply_order_patch:
        nn_reps.extend([
            ('        matmatI8(B, outs_head, table.i8Slice(table.off_emb_q, table.head_size * d), table.bytes[table.off_emb_s..], xs, scales, table.head_size, d);',
             '        prof.cur.nn_top_nodes += B;\n        matmatI8(B, outs_head, table.i8Slice(table.off_emb_q, table.head_size * d), table.bytes[table.off_emb_s..], xs, scales, table.head_size, d);'),
            ('        inline for (0..B) |b| {\n            const st = steps[b];',
             '        prof.cur.nn_step_nodes += B;\n        inline for (0..B) |b| {\n            const st = steps[b];'),
        ])
    patch_file(cz / "src/neural_lm.zig", nn_reps)

    # Instrument lexicon.zig
    lex_reps = [
        ('const neural_lm = @import("neural_lm.zig");',
         'const neural_lm = @import("neural_lm.zig");\nconst prof = @import("prof.zig");'),
        ('    pub fn decodeComposition(self: *const Lexicon, arena: Allocator, complete: []const Syllable, pending: []const u8, opts: DecodeOptions) ![]Candidate {\n        const tone_tolerance = opts.tone_tolerance;',
         '    pub fn decodeComposition(self: *const Lexicon, arena: Allocator, complete: []const Syllable, pending: []const u8, opts: DecodeOptions) ![]Candidate {\n        const _t_dc0 = prof.nowNs();\n        const tone_tolerance = opts.tone_tolerance;'),
        ('        defer _ = self.decode_scratch.reset(.{ .retain_with_limit = 1024 * 1024 });',
         '        if (!prof.cur.in_eng) prof.cur.dec_split_ns += prof.nowNs() - _t_dc0;\n        defer _ = self.decode_scratch.reset(.{ .retain_with_limit = 1024 * 1024 });'),
    ]
    if apply_order_patch:
        lex_reps.extend([
            ('        if (ts_active) run_lex.applyTonelessSearch();',
             '        if (ts_active) {\n            if (!prof.cur.in_eng) prof.cur.ts_calls += 1;\n            run_lex.applyTonelessSearch();\n        }'),
            ('                try merger.merge(try concat(arena, prefix, segmentation));',
             '                const _b_before = merger.budget;\n                const _t_m0 = prof.nowNs();\n                try merger.merge(try concat(arena, prefix, segmentation));\n                if (!prof.cur.in_eng) {\n                    const _dt = prof.nowNs() - _t_m0;\n                    if (_b_before == 12) prof.cur.s_p1_ns += _dt else if (_b_before == 11) prof.cur.s_p2_ns += _dt else prof.cur.s_rest_ns += _dt;\n                }'),
            ('                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {\n                    if (merger.budget <= 0) break;\n                    try merger.merge(try concat(arena, prefix, segmentation));\n                }',
             '                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {\n                    if (merger.budget <= 0) break;\n                    const _t_m0 = prof.nowNs();\n                    try merger.merge(try concat(arena, prefix, segmentation));\n                    if (!prof.cur.in_eng) prof.cur.s_rest_ns += prof.nowNs() - _t_m0;\n                }'),
            ('        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean))\n            try run_lex.recover(arena, &merger, tone_tolerance);\n        const out = merger.finish();\n        run_lex.rerankTrigrams(out, opts.before, opts.after);\n        if (opts.rerank_neural) run_lex.rerankNeural(out, opts.before, opts.after);\n        run_lex.finalizeRecovered(out, run_lex.slipRecoveryEligible(merger.plain_split, opts));',
             '        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean)) {\n            const _t_r0 = prof.nowNs();\n            try run_lex.recover(arena, &merger, tone_tolerance);\n            if (!prof.cur.in_eng) prof.cur.dec_rec_ns += prof.nowNs() - _t_r0;\n        }\n        const out = merger.finish();\n        { const _t0 = prof.nowNs(); run_lex.rerankTrigrams(out, opts.before, opts.after); if (!prof.cur.in_eng) prof.cur.dec_tri_ns += prof.nowNs() - _t0; }\n        if (opts.rerank_neural) run_lex.rerankNeural(out, opts.before, opts.after);\n        { const _t0 = prof.nowNs(); run_lex.finalizeRecovered(out, run_lex.slipRecoveryEligible(merger.plain_split, opts)); if (!prof.cur.in_eng) prof.cur.dec_fin_ns += prof.nowNs() - _t0; }'),
            ('                    if (order_adj and !empty_word) {\n                        if (self.spanEntryScore(span.node, span.syllables.len() == 1, word_text)) |e_sc| {',
             '                    if (order_adj and !empty_word) {\n                        const _t_o0 = prof.nowNs();\n                        defer if (!prof.cur.in_eng) { prof.cur.tri_order_ns += prof.nowNs() - _t_o0; };\n                        if (self.spanEntryScore(span.node, span.syllables.len() == 1, word_text)) |e_sc| {'),
            ('        eval.scoreBatch(table, prefix_buf[0..prefix_len], cand_slices[0..batch_n], null, batch_res[0..batch_n]);',
             '        prof.cur.nn_calls += 1;\n        prof.cur.nn_p1_cands += @intCast(batch_n);\n        const _t_np1 = prof.nowNs();\n        eval.scoreBatch(table, prefix_buf[0..prefix_len], cand_slices[0..batch_n], null, batch_res[0..batch_n]);\n        if (!prof.cur.in_eng) prof.cur.nn_p1_ns += prof.nowNs() - _t_np1;'),
            ('                    eval.scoreBatch(table, prefix_buf[0..prefix_len], close_slices[0..close_n], rt, close_res[0..close_n]);',
             '                    prof.cur.nn_p2_calls += 1;\n                    prof.cur.nn_p2_cands += @intCast(close_n);\n                    const _t_np2 = prof.nowNs();\n                    eval.scoreBatch(table, prefix_buf[0..prefix_len], close_slices[0..close_n], rt, close_res[0..close_n]);\n                    if (!prof.cur.in_eng) prof.cur.nn_p2_ns += prof.nowNs() - _t_np2;'),
        ])
    else:
        lex_reps.extend([
            ('                try merger.merge(try concat(arena, prefix, segmentation));',
             '                const _b_before = merger.budget;\n                const _t_m0 = prof.nowNs();\n                try merger.merge(try concat(arena, prefix, segmentation));\n                if (!prof.cur.in_eng) {\n                    const _dt = prof.nowNs() - _t_m0;\n                    if (_b_before == 12) prof.cur.s_p1_ns += _dt else if (_b_before == 11) prof.cur.s_p2_ns += _dt else prof.cur.s_rest_ns += _dt;\n                }'),
            ('                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {\n                    if (merger.budget <= 0) break;\n                    try merger.merge(try concat(arena, prefix, segmentation));\n                }',
             '                for (expanded.items[0..@min(expanded.items.len, 3)]) |prefix| {\n                    if (merger.budget <= 0) break;\n                    const _t_m0 = prof.nowNs();\n                    try merger.merge(try concat(arena, prefix, segmentation));\n                    if (!prof.cur.in_eng) prof.cur.s_rest_ns += prof.nowNs() - _t_m0;\n                }'),
            ('        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean))\n            try self.recover(arena, &merger, tone_tolerance);\n        const out = merger.finish();\n        self.rerankTrigrams(out, opts.before, opts.after);\n        if (opts.rerank_neural) self.rerankNeural(out, opts.before, opts.after);\n        self.finalizeRecovered(out, self.slipRecoveryEligible(merger.plain_split, opts));',
             '        if (opts.fuzzy and opts.recover and !(self.repair_requires_no_clean and has_clean)) {\n            const _t_r0 = prof.nowNs();\n            try self.recover(arena, &merger, tone_tolerance);\n            if (!prof.cur.in_eng) prof.cur.dec_rec_ns += prof.nowNs() - _t_r0;\n        }\n        const out = merger.finish();\n        { const _t0 = prof.nowNs(); self.rerankTrigrams(out, opts.before, opts.after); if (!prof.cur.in_eng) prof.cur.dec_tri_ns += prof.nowNs() - _t0; }\n        if (opts.rerank_neural) self.rerankNeural(out, opts.before, opts.after);\n        { const _t0 = prof.nowNs(); self.finalizeRecovered(out, self.slipRecoveryEligible(merger.plain_split, opts)); if (!prof.cur.in_eng) prof.cur.dec_fin_ns += prof.nowNs() - _t0; }'),
            ('        var cand_buf: [neural_lm.max_seq]u16 = undefined;\n        clean_seen = 0;',
             '        var cand_buf: [neural_lm.max_seq]u16 = undefined;\n        clean_seen = 0;\n        var _counted_nn = false;'),
            ('            const res = eval.scoreSequence(table, prefix_buf[0..prefix_len], cand_buf[0..c_len], null);',
             '            if (!_counted_nn) { prof.cur.nn_calls += 1; _counted_nn = true; }\n            prof.cur.nn_p1_cands += 1;\n            const _t_np1 = prof.nowNs();\n            const res = eval.scoreSequence(table, prefix_buf[0..prefix_len], cand_buf[0..c_len], null);\n            if (!prof.cur.in_eng) prof.cur.nn_p1_ns += prof.nowNs() - _t_np1;'),
            ('                if (close_n >= 2) {\n                    var best2: f64 = -std.math.inf(f64);',
             '                if (close_n >= 2) {\n                    prof.cur.nn_p2_calls += 1;\n                    var best2: f64 = -std.math.inf(f64);'),
            ('                        const res = eval.scoreSequence(table, prefix_buf[0..prefix_len], cand_buf[0..c_len], rt);',
             '                        prof.cur.nn_p2_cands += 1;\n                        const _t_np2 = prof.nowNs();\n                        const res = eval.scoreSequence(table, prefix_buf[0..prefix_len], cand_buf[0..c_len], rt);\n                        if (!prof.cur.in_eng) prof.cur.nn_p2_ns += prof.nowNs() - _t_np2;'),
        ])
    patch_file(cz / "src/lexicon.zig", lex_reps)

    # Instrument dev.zig to emit one stderr line per keystroke when MISSTYPE_PROF=1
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
            std.debug.print("P {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\\n", .{
                s.total_ns, s.live_ns, s.eng_ns, s.eng_spans_ns, s.eng_plain_ns, s.eng_sub_ns, s.eng_rr_ns,
                s.dec_split_ns, s.s_p1_ns, s.s_p2_ns, s.s_rest_ns, s.dec_rec_ns, s.dec_tri_ns, s.tri_order_ns,
                s.nn_p1_ns, s.nn_p2_ns, s.dec_fin_ns,
                s.ts_calls, s.nn_calls, s.nn_p1_cands, s.nn_p2_calls, s.nn_p2_cands,
                s.nn_step_nodes, s.nn_top_nodes, s.nn_tail_calls, s.nn_clears, s.eng_hyps,
            });
        }'''),
    ])

    zig = Path(".cache/zig/0.17.0/zig").resolve()
    subprocess.run([str(zig), "build", "dev", "-Doptimize=ReleaseFast"], cwd=cz, check=True)
    return cz / "zig-out/bin/misstype-dev"


def run_profile(binary: Path, data: str, mixed: bool):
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
            vals = list(map(int, line.split()[1:]))
            rows.append(dict(zip(FIELDS, vals, strict=True)))
    return rows


def summarize_rows(label: str, rows: list[dict]):
    n = len(rows)
    by_total = sorted(rows, key=lambda r: r["total_ns"])
    p50 = by_total[int(0.50 * n)]["total_ns"] / 1e3
    p90 = by_total[int(0.90 * n)]["total_ns"] / 1e3
    p95 = by_total[int(0.95 * n)]["total_ns"] / 1e3
    p99 = by_total[int(0.99 * n)]["total_ns"] / 1e3
    # Slice around p95 (90th..99th percentile, plus >= p95 tail)
    band95 = by_total[int(0.93 * n):int(0.97 * n)]
    tail95 = by_total[int(0.95 * n):]
    print(f"\n=== {label} (N={n}) ===")
    print(f"  total us: mean={mean(r['total_ns'] for r in rows)/1e3:.1f}  p50={p50:.1f}  p90={p90:.1f}  p95={p95:.1f}  p99={p99:.1f}")
    time_fields = FIELDS[:17]
    cnt_fields = FIELDS[17:]
    print(f"  {'stage':14} {'all_mean_us':>12} {'p93-97_us':>12} {'top5%_us':>12}")
    for f in time_fields:
        m_all = mean(r[f] for r in rows) / 1e3
        m_b95 = mean(r[f] for r in band95) / 1e3
        m_t95 = mean(r[f] for r in tail95) / 1e3
        print(f"  {f:14} {m_all:12.2f} {m_b95:12.2f} {m_t95:12.2f}")
    print(f"  {'counter':14} {'all_total':>12} {'p93-97_avg':>12} {'top5%_avg':>12}")
    for f in cnt_fields:
        s_all = sum(r[f] for r in rows)
        m_b95 = mean(r[f] for r in band95)
        m_t95 = mean(r[f] for r in tail95)
        print(f"  {f:14} {s_all:12d} {m_b95:12.2f} {m_t95:12.2f}")
    return {"p50": p50, "p90": p90, "p95": p95, "p99": p99, "mean": mean(r["total_ns"] for r in rows) / 1e3,
            "band95": {f: mean(r[f] for r in band95) / (1e3 if f in time_fields else 1) for f in FIELDS},
            "tail95": {f: mean(r[f] for r in tail95) / (1e3 if f in time_fields else 1) for f in FIELDS},
            "all": {f: (mean(r[f] for r in rows) / 1e3 if f in time_fields else sum(r[f] for r in rows)) for f in FIELDS}}


def main():
    reuse = "--reuse" in sys.argv
    base_bin = Path(".cache/prof-base/core-zig/zig-out/bin/misstype-dev")
    lock_bin = Path(".cache/prof-locked/core-zig/zig-out/bin/misstype-dev")
    if not (reuse and base_bin.exists() and lock_bin.exists()):
        print("Building instrumented prof-base and prof-locked...", flush=True)
        base_bin = prepare_tree(Path(".cache/prof-base"), False)
        lock_bin = prepare_tree(Path(".cache/prof-locked"), True)

    bench = pp.bench_data()
    out = {}
    for mixed in (False, True):
        mname = "mixed_on" if mixed else "mixed_off"
        b_rows = run_profile(base_bin, bench, mixed)
        l_rows = run_profile(lock_bin, bench, mixed)
        out[f"bench_{mname}_base"] = summarize_rows(f"bench_zh {mname} BASE", b_rows)
        out[f"bench_{mname}_locked"] = summarize_rows(f"bench_zh {mname} LOCKED", l_rows)
        # Delta around p93-97 and top5%
        print(f"\n--- DELTA (LOCKED - BASE) bench_zh {mname} ---")
        for f in FIELDS[:17]:
            da = out[f"bench_{mname}_locked"]["all"][f] - out[f"bench_{mname}_base"]["all"][f]
            db = out[f"bench_{mname}_locked"]["band95"][f] - out[f"bench_{mname}_base"]["band95"][f]
            dt = out[f"bench_{mname}_locked"]["tail95"][f] - out[f"bench_{mname}_base"]["tail95"][f]
            if abs(da) >= 0.5 or abs(db) >= 1.0 or abs(dt) >= 1.0:
                print(f"  {f:14} all={da:+8.2f} us  p93-97={db:+8.2f} us  top5%={dt:+8.2f} us")

    # Also profile dev v1-val sessions (bare/clean + bare/neighbor, mixed_on)
    sys.path.insert(0, str(Path("tools/probes/toneless-order").resolve()))
    import eval_dev  # noqa: E402
    cases, _ = eval_dev.load_cases("v1-val")
    sdata = "".join(f"{keys}\t{ref}\n" for mode, keys, ref in cases if mode in ("bare/clean", "bare/neighbor"))
    b_v1 = run_profile(base_bin, sdata, True)
    l_v1 = run_profile(lock_bin, sdata, True)
    out["v1_sess_base"] = summarize_rows("v1-val bare sessions mixed_on BASE", b_v1)
    out["v1_sess_locked"] = summarize_rows("v1-val bare sessions mixed_on LOCKED", l_v1)
    print("\n--- DELTA (LOCKED - BASE) v1-val bare sessions mixed_on ---")
    for f in FIELDS[:17]:
        da = out["v1_sess_locked"]["all"][f] - out["v1_sess_base"]["all"][f]
        db = out["v1_sess_locked"]["band95"][f] - out["v1_sess_base"]["band95"][f]
        dt = out["v1_sess_locked"]["tail95"][f] - out["v1_sess_base"]["tail95"][f]
        if abs(da) >= 0.5 or abs(db) >= 1.0 or abs(dt) >= 1.0:
            print(f"  {f:14} all={da:+8.2f} us  p93-97={db:+8.2f} us  top5%={dt:+8.2f} us")

    Path(".cache/profile_stages.json").write_text(json.dumps(out, indent=2))
    # Clean up build artifacts right away to save disk
    shutil.rmtree(".cache/prof-base", ignore_errors=True)
    shutil.rmtree(".cache/prof-locked", ignore_errors=True)


if __name__ == "__main__":
    main()
