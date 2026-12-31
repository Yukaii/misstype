//! Part 26 experimental sentence reranker (off by default; lab notebook
//! Part 26). A separate MSED v1 model at ELECTRA-base sizes rescoring the
//! commit's pool at Return: the commit plus the clean decode candidates within
//! `gap` nats of the top (at most `cap`). It changes the commit only when the
//! candidate wins with a `stick`-nat preference for the commit AND the model
//! itself prefers it over the commit by at least `tau` (Part 25 gate).
//!
//! Nothing here runs, loads or allocates unless a caller creates a
//! `Reranker` (today only `misstype-dev` with `MISSTYPE_RERANK26`).

const std = @import("std");
const electra = @import("electra_rerank.zig");
const syl_enc = @import("syl_enc.zig");
const candidate_mod = @import("candidate.zig");
const storage = @import("storage.zig");
const Allocator = std.mem.Allocator;

pub const Base = electra.Base;

/// Part 102: per-Return syllable-encoder context passed to `Reranker.chooseWithProposalsForSyl`
/// when `S_calm + A1` is enabled (null when off -> identical to today's behavior).
pub const SylEncContext = struct {
    runner: *const syl_enc.Runner,
    w_search: f64,
    /// Per-run encoder results aligned with `shown.runs`; null if a run was skipped (e.g. > max_len).
    runs: []const ?syl_enc.RunResult,
    /// Codepoint start index and length in `commit` for each run.
    run_cp_starts: []const usize,
    run_cp_lens: []const usize,
    /// Calm accept-rule weights selected by `(style, commit_cp_len)`.
    w_j: f64,
    w_e: f64,
    stick: f64,
    tau: f64,
};

fn sylPosLogP(pos: syl_enc.Pos, cp: u32) f64 {
    for (pos.entries) |e| {
        if (e.cp == cp) return @floatCast(e.lp);
    }
    return @floatCast(pos.floor_lp);
}

fn evalCandSylEnc(sc: SylEncContext, cand_cps: []const u21, neutral: ?[]const bool) struct { search_sum: f64, a1_sum: f64 } {
    var search_sum: f64 = 0;
    var a1_sum: f64 = 0;
    for (sc.runs, sc.run_cp_starts, sc.run_cp_lens) |maybe_run, start, len| {
        const er = maybe_run orelse continue;
        if (start + len > cand_cps.len or len != er.pos.len) continue;
        for (0..len) |tp| {
            const cp_idx = start + tp;
            const lp = sylPosLogP(er.pos[tp], cand_cps[cp_idx]);
            search_sum += lp;
            if (er.base_ids[tp] != 0) {
                if (neutral) |nm| {
                    if (nm[cp_idx]) continue;
                }
                a1_sum += lp;
            }
        }
    }
    return .{ .search_sum = search_sum, .a1_sum = a1_sum };
}

/// Part 102: encoder-only Return rerank used when the 8-layer judge is turned off
/// (`dec.rerank26 == null`) while `syl_enc` + `syl_enc_calm` are enabled.
/// Applies the exact same A1 neutral-position mask and `s_plain + w_e * enc_a1` score.
pub fn chooseSylEncOnly(a: Allocator, list: []const candidate_mod.Candidate, commit: []const u8, sc: SylEncContext) !?usize {
    if (list.len < 2) return null;
    const commit_cps = try codepoints(a, commit);
    const nm = try a.alloc(bool, commit_cps.len);
    @memset(nm, false);
    const top_s = list[0].score;
    const top_rep = list[0].repairs;
    const cps_arr = try a.alloc([]const u21, list.len);
    for (list, 0..) |c, i| {
        cps_arr[i] = try codepoints(a, c.text);
        if (c.repairs <= 0 or c.repairs > top_rep or c.unresolved != 0 or c.score < top_s - 8.0 or cps_arr[i].len != commit_cps.len) continue;
        for (sc.runs, sc.run_cp_starts, sc.run_cp_lens) |maybe_run, start, len| {
            const er = maybe_run orelse continue;
            if (start + len > commit_cps.len or len != er.pos.len) continue;
            for (0..len) |tp| {
                const cp_idx = start + tp;
                const bid = er.base_ids[tp];
                if (bid == 0 or !sc.runner.isExactAllowed(bid, er.tone_ids[tp], cps_arr[i][cp_idx])) {
                    nm[cp_idx] = true;
                }
            }
        }
    }
    var best_idx: ?usize = null;
    var best_score: f64 = -std.math.inf(f64);
    for (list, 0..) |c, i| {
        if (c.repairs > top_rep or c.unresolved != 0 or c.score < top_s - 8.0 or cps_arr[i].len != commit_cps.len) continue;
        const ev = evalCandSylEnc(sc, cps_arr[i], nm);
        const s_eff = (c.score - sc.w_search * ev.search_sum) + sc.w_e * ev.a1_sum;
        if (best_idx == null or s_eff > best_score) {
            best_idx = i;
            best_score = s_eff;
        }
    }
    return best_idx;
}

pub const Gate = struct {
    w: f64 = 0.5,
    stick: f64 = 5.0,
    tau: f64 = 6.0,
    /// Only candidates within `gap` nats of the decode top may replace the commit.
    gap: f64 = 4.0,
    /// Candidates within `pool_gap` nats join the pool (and its crop).
    pool_gap: f64 = 4.0,
    /// Decode candidates in the pool (the commit comes on top when missing).
    cap: usize = 8,
    /// Decode entries looked at (the offline lists kept 19).
    scan: usize = 19,
    /// Characters kept around the differing span.
    pad: usize = 4,
    /// When the cropped pool holds more tokens than this (0 = off), score only
    /// the decode top `long_keep` and the commit.
    long_toks: usize = 0,
    long_keep: usize = 2,
    /// Part 29 call gate: skip the model when a logistic estimate (features
    /// known before scoring) that it would change the commit is below
    /// `skip.thr`. Null = always score.
    skip: ?SkipModel = null,
    /// Part 89: optional separate call gate for commits with at least one
    /// toneless syllable. Null = use `skip`. Fully toned commits always use `skip`.
    toneless_skip: ?SkipModel = null,
    /// Part 42: extra (span re-decode) candidates that may join the pool besides the `cap` decode candidates.
    extra_cap: usize = 0,
    /// 0: extras join the pool and the gate's features (Part 42). 1: the gate sees only the decode pool; when it
    /// skips, the extras alone are judged against the commit and the decode top (Part 43).
    extra_mode: u8 = 0,
    /// Part 44: score only candidates at most this many nats behind the commit (the commit always stays); the pool is
    /// cropped again around what is left. Infinity = off.
    near: f64 = std.math.inf(f64),
    /// With `near`: keep the window of the whole pool (more context, more tokens) instead of cropping again.
    near_window: bool = false,
    /// Part 53: score the pool in one packed pass (`scorePacked`; needs a model trained for it). Candidates whose
    /// length differs from the commit's are left out.
    packed_pass: bool = false,
};

/// Part 29: logistic model over 11 pool features (+3 log terms, bias); see
/// tools/probes/homophone-29/gate29.py, which writes the 38 parameters
/// (mu[11], sd[11], w[15], thr) this parses.
pub const SkipModel = struct {
    mu: [11]f64,
    sd: [11]f64,
    w: [15]f64,
    thr: f64,

    pub fn parse(text: []const u8) !SkipModel {
        var v: [38]f64 = undefined;
        var it = std.mem.tokenizeAny(u8, text, ",: \n\t");
        var n: usize = 0;
        while (it.next()) |tok| : (n += 1) {
            if (n == v.len) return error.BadSkipModel;
            v[n] = try std.fmt.parseFloat(f64, tok);
            if (!std.math.isFinite(v[n])) return error.BadSkipModel;
        }
        if (n != v.len) return error.BadSkipModel;
        for (v[11..22]) |x| if (x <= 0) return error.BadSkipModel;
        return .{ .mu = v[0..11].*, .sd = v[11..22].*, .w = v[22..37].*, .thr = v[37] };
    }

    pub fn prob(self: SkipModel, x: [11]f64) f64 {
        var z: f64 = self.w[14];
        for (0..11) |k| z += self.w[k] * (x[k] - self.mu[k]) / self.sd[k];
        z += self.w[11] * @log(1 + @abs(x[1])) + self.w[12] * @log(1 + @abs(x[2])) + self.w[13] * @log(1 + @abs(x[4]));
        return 1 / (1 + @exp(-z));
    }
};

/// Features of `gate29.py` for a pool (decode order, commit included at `ci`).
pub fn poolFeatures(cps: []const []const u21, s_app: []const f64, ci: usize, win: []const []const u21) [11]f64 {
    var sorted: [64]f64 = undefined;
    const n = @min(s_app.len, sorted.len);
    @memcpy(sorted[0..n], s_app[0..n]);
    std.mem.sort(f64, sorted[0..n], {}, std.sort.desc(f64));
    const top = sorted[0];
    var within1: f64 = 0;
    var within2: f64 = 0;
    for (s_app) |x| {
        if (x >= top - 1) within1 += 1;
        if (x >= top - 2) within2 += 1;
    }
    var min_len: usize = std.math.maxInt(usize);
    var max_len: usize = 0;
    for (cps) |t| {
        min_len = @min(min_len, t.len);
        max_len = @max(max_len, t.len);
    }
    var lo: usize = 0;
    while (lo < min_len and allEqualAt(cps, lo, false)) lo += 1;
    var suf: usize = 0;
    while (suf < min_len - lo and allEqualAt(cps, suf, true)) suf += 1;
    var toks: usize = 0;
    for (win) |w| toks += w.len + 2;
    var single: f64 = 1;
    for (cps) |t| {
        if (t.len != cps[ci].len) {
            single = 0;
            break;
        }
        var d: usize = 0;
        for (t, cps[ci]) |x, y| d += @intFromBool(x != y);
        if (d > 1) {
            single = 0;
            break;
        }
    }
    return .{
        @floatFromInt(n),      top - sorted[1],            if (n > 2) top - sorted[2] else 6.0,
        if (ci != 0) 1 else 0, top - s_app[ci],            within1,
        within2,               @floatFromInt(cps[ci].len), @floatFromInt(max_len - lo - suf),
        @floatFromInt(toks),   single,
    };
}

pub const Stats = struct {
    returns: u64 = 0,
    scored: u64 = 0,
    changed: u64 = 0,
    capped: u64 = 0,
    skipped: u64 = 0,
    /// Part 55: packed passes every chunk of which stopped early.
    stopped: u64 = 0,
    /// Part 37: speculative runs, how many of them scored, and commits served from a speculation.
    spec_runs: u64 = 0,
    spec_scored: u64 = 0,
    spec_hits: u64 = 0,
    spec_ns: u64 = 0,
    /// Part 42: extra candidates that joined a pool.
    extra: u64 = 0,
    /// Part 43: gate skips turned into an extras-only call.
    rescued: u64 = 0,
    /// Part 70: proposals judged, passes that ran for them alone, and commits one of them replaced.
    proposed: u64 = 0,
    proposed_alone: u64 = 0,
    proposed_changed: u64 = 0,
    ns: std.ArrayList(u64) = .empty,
    /// Part 72 (with `record`): `eval.work` of each packed pass, proposals included.
    work: std.ArrayList(u64) = .empty,
    /// Part 59 (with `record`): per commit that reached the reranker, ns of [revision, list, model] and whether the
    /// state had settled pins (1), i.e. the list came from a fresh decode.
    stages: std.ArrayList([4]u64) = .empty,
};

pub const Entry = struct {
    text: []const u8,
    score: f64,
    repairs: u32,
    unresolved: u32,
};

pub const Reranker = struct {
    gpa: Allocator,
    /// The MSED v1 bytes the table reads: `owned` (heap) or `mapped` (a
    /// read-only private file mapping, clean pages the system can drop).
    bytes: []const u8,
    owned: ?[]u8 = null,
    mapped: ?storage.Mapped = null,
    table: Base.TableT,
    eval: *Base.EvaluatorT,
    threads: usize,
    workers: usize = 0,
    gate: Gate = .{},
    stats: Stats = .{},
    record: bool = false,
    /// Early exits of the packed pass (owned), or null.
    exit: ?*Base.Exit = null,
    /// Part 71: probes that keep a suspicious sentence going (owned; `setSuspicion`).
    sus: ?*Base.Exit = null,
    /// Part 36: one chunk per call with GEMM rows split over the workers.
    row_split: bool = false,
    /// Part 36: with `row_split`, use it only when the call's windows hold at most this many tokens (0 = always).
    row_split_max_toks: usize = 0,
    /// First character of the last packed pass's window.
    window_start: usize = 0,

    /// Take ownership of `bytes` on success (MSED v1, or v2 rebuilt to v1 on
    /// the heap and `bytes` freed); on error the caller still owns them. `pool`: start `threads - 1` persistent workers; without
    /// it each call spawns and joins threads.
    pub fn create(gpa: Allocator, bytes: []u8, threads: usize, pool: bool) !*Reranker {
        if (try electra.modelVersion(bytes) == 2) {
            const v1 = try electra.expandV2(gpa, bytes);
            const self = fromOwned(gpa, v1, threads, pool) catch |err| {
                gpa.free(v1);
                return err;
            };
            gpa.free(bytes);
            return self;
        }
        return fromOwned(gpa, bytes, threads, pool);
    }

    fn fromOwned(gpa: Allocator, v1: []u8, threads: usize, pool: bool) !*Reranker {
        const self = try finish(gpa, v1, threads, pool);
        self.owned = v1;
        return self;
    }

    fn finish(gpa: Allocator, v1: []const u8, threads: usize, pool: bool) !*Reranker {
        return finishTable(gpa, v1, try Base.TableT.parse(v1), threads, pool);
    }

    fn finishTable(gpa: Allocator, v1: []const u8, table: Base.TableT, threads: usize, pool: bool) !*Reranker {
        const eval = try Base.EvaluatorT.create(gpa, table);
        errdefer eval.destroy();
        const self = try gpa.create(Reranker);
        self.* = .{ .gpa = gpa, .bytes = v1, .table = table, .eval = eval, .threads = @max(threads, 1) };
        if (pool) self.workers = eval.startPool(self.threads);
        return self;
    }

    pub const Load = enum { read, map, map4 };

    /// Load the model at `path`. `.map`: a v1 file is used in place through a
    /// read-only mapping (no heap copy); a v2 file is mapped, rebuilt into one
    /// heap buffer and unmapped. `.read` (or a host without mappings) reads
    /// the file onto the heap first.
    ///
    /// `cache_dir` (with `.map`): a v2 file is rebuilt once into
    /// `cache_dir/msed-v1-<hash of the v2 bytes>.bin` and that v1 file is mapped
    /// from then on, so the rebuilt weights are clean, reclaimable file pages
    /// rather than heap; any failure falls back to the heap rebuild.
    pub fn load(gpa: Allocator, io: std.Io, path: []const u8, threads: usize, pool: bool, how: Load, cache_dir: ?[]const u8) !*Reranker {
        if (how == .map4) if (storage.mapBytes(io, path)) |m| {
            // Part 35: an MSED v2 file is used in place, FF blocks dequantised per row block at scoring time.
            const v = electra.modelVersion(m) catch |err| {
                storage.unmap(m);
                return err;
            };
            const table = (if (v == 2) Base.TableT.parseV2InPlace(m) else Base.TableT.parse(m)) catch |err| {
                storage.unmap(m);
                return err;
            };
            const self = finishTable(gpa, m, table, threads, pool) catch |err| {
                storage.unmap(m);
                return err;
            };
            self.mapped = m;
            return self;
        };
        if (how == .map or how == .map4) if (storage.mapBytes(io, path)) |m| {
            const v = electra.modelVersion(m) catch |err| {
                storage.unmap(m);
                return err;
            };
            if (v == 2) if (cache_dir) |dir| if (mapCached(gpa, io, m, dir)) |c| {
                storage.unmap(m);
                const self = finish(gpa, c, threads, pool) catch |err| {
                    storage.unmap(c);
                    return err;
                };
                self.mapped = c;
                return self;
            };
            if (v == 2) {
                const v1 = electra.expandV2(gpa, m) catch |err| {
                    storage.unmap(m);
                    return err;
                };
                storage.unmap(m);
                return fromOwned(gpa, v1, threads, pool) catch |err| {
                    gpa.free(v1);
                    return err;
                };
            }
            const self = finish(gpa, m, threads, pool) catch |err| {
                storage.unmap(m);
                return err;
            };
            self.mapped = m;
            return self;
        };
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        return create(gpa, bytes, threads, pool) catch |err| {
            gpa.free(bytes);
            return err;
        };
    }

    /// The mapped v1 rebuild of v2 bytes `m` from `dir`, written first when
    /// missing or of the wrong size; null on any failure.
    fn mapCached(gpa: Allocator, io: std.Io, m: []const u8, dir: []const u8) ?storage.Mapped {
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "msed-v1-{x:0>16}.bin", .{std.hash.Wyhash.hash(0x6d736564, m)}) catch return null;
        const cache = std.fs.path.join(gpa, &.{ dir, name }) catch return null;
        defer gpa.free(cache);
        if (storage.mapBytes(io, cache)) |c| {
            if (Base.TableT.parse(c)) |_| return c else |_| storage.unmap(c);
        }
        const v1 = electra.expandV2(gpa, m) catch return null;
        defer gpa.free(v1);
        if (!storage.writeAtomic(io, gpa, cache, v1)) return null;
        const c = storage.mapBytes(io, cache) orelse return null;
        if (c.len != v1.len or !std.mem.eql(u8, c, v1)) {
            storage.unmap(c);
            return null;
        }
        return c;
    }

    /// Part 71: `bytes` (an "MSEX" file with the layers of `exit`) decides when a sentence without candidates goes on.
    pub fn setSuspicion(self: *Reranker, bytes: []const u8) !void {
        const exit = self.exit orelse return error.BadExitModel;
        const e = try Base.Exit.parse(self.gpa, bytes, self.table);
        errdefer self.gpa.destroy(e);
        if (e.n != exit.n) return error.BadExitModel;
        for (e.at[0..e.n], exit.at[0..e.n]) |*x, *y| if (x.layer != y.layer) return error.BadExitModel;
        if (self.sus) |old| self.gpa.destroy(old);
        self.sus = e;
        exit.sus = e;
    }

    pub fn destroy(self: *Reranker) void {
        if (self.sus) |e| self.gpa.destroy(e);
        self.eval.destroy();
        if (self.exit) |e| self.gpa.destroy(e);
        self.stats.work.deinit(self.gpa);
        self.stats.ns.deinit(self.gpa);
        self.stats.stages.deinit(self.gpa);
        if (self.owned) |b| self.gpa.free(b);
        if (self.mapped) |m| storage.unmap(m);
        self.gpa.destroy(self);
    }

    /// Index into `list` of the text to commit instead of `commit`, or null to
    /// keep it. `list` is the decode list in decode order (reranks applied).
    pub fn choose(self: *Reranker, a: Allocator, list: []const Entry, commit: []const u8, io: std.Io) !?usize {
        return self.chooseWith(a, list, &.{}, commit, io);
    }

    /// `choose` with Part 42 extra candidates (e.g. span re-decodes, scores already on the list's scale): after the
    /// list's pool, up to `gate.extra_cap` of them that pass the same pool gap join the pool. Returns an index into
    /// `list`, or `list.len + k` for `extra[k]`.
    pub fn chooseWith(self: *Reranker, a: Allocator, list: []const Entry, extra: []const Entry, commit: []const u8, io: std.Io) !?usize {
        return self.chooseWithProposals(a, list, extra, null, commit, io);
    }

    /// Part 70: single-character alternatives for the commit, asked for once the packed pass has judged the commit's
    /// characters. `make` gets one logit per character of the commit (higher = looks replaced; -inf outside a long
    /// sentence's window) and returns same-length texts with scores relative to the commit's.
    pub const Proposer = struct {
        ctx: *anyopaque,
        make: *const fn (ctx: *anyopaque, a: Allocator, logits: []const f32) anyerror![]const Entry,
        /// Whether to run the pass for proposals even though the pool or the gate leaves nothing else to judge; asked only then.
        alone: ?*const fn (ctx: *anyopaque) anyerror!bool = null,
    };

    /// `chooseWith` and Part 70 proposals. These skip every pool filter (their score carries their whole handicap).
    /// `list.len + extra.len + k` stands for entry k the proposer returned. Needs `packed_pass` and `eval.keepSentence`.
    pub fn chooseWithProposals(self: *Reranker, a: Allocator, list: []const Entry, extra: []const Entry, proposer: ?Proposer, commit: []const u8, io: std.Io) !?usize {
        return self.chooseWithProposalsFor(a, list, extra, proposer, commit, false, io);
    }

    /// `chooseWithProposals` with `has_toneless` selecting `gate.toneless_skip` (when set) instead of `gate.skip`.
    pub fn chooseWithProposalsFor(self: *Reranker, a: Allocator, list: []const Entry, extra: []const Entry, proposer: ?Proposer, commit: []const u8, has_toneless: bool, io: std.Io) !?usize {
        return self.chooseWithProposalsForSyl(a, list, extra, proposer, commit, has_toneless, null, io);
    }

    /// Part 102: `chooseWithProposalsFor` with optional native syllable-encoder `S_calm + A1` context.
    /// When `syl_ctx == null`, executes the exact pre-Part-102 code path.
    pub fn chooseWithProposalsForSyl(self: *Reranker, a: Allocator, list: []const Entry, extra: []const Entry, proposer: ?Proposer, commit: []const u8, has_toneless: bool, syl_ctx: ?SylEncContext, io: std.Io) !?usize {
        self.stats.returns += 1;
        if (list.len == 0) return null;
        const g = self.gate;
        const top = list[0].score;
        const top_rep = list[0].repairs;
        var idx: std.ArrayList(usize) = .empty; // into list; maxInt = the commit appended
        var commit_slot: ?usize = null;
        for (list[0..@min(list.len, g.scan)], 0..) |e, i| {
            if (idx.items.len >= g.cap) break;
            if (e.repairs > top_rep or e.unresolved != 0 or e.score < top - g.pool_gap) continue;
            var dup = false;
            for (idx.items) |j| if (std.mem.eql(u8, list[j].text, e.text)) {
                dup = true;
                break;
            };
            if (dup) continue;
            if (std.mem.eql(u8, e.text, commit)) commit_slot = idx.items.len;
            try idx.append(a, i);
        }
        const n_list = idx.items.len;
        var added: usize = 0;
        for (extra, 0..) |e, i| {
            if (added >= g.extra_cap) break;
            if (e.repairs > top_rep or e.unresolved != 0 or e.score < top - g.pool_gap) continue;
            if (std.mem.eql(u8, e.text, commit)) continue;
            var dup = false;
            for (idx.items) |j| if (std.mem.eql(u8, (if (j < list.len) list[j] else extra[j - list.len]).text, e.text)) {
                dup = true;
                break;
            };
            if (dup) continue;
            try idx.append(a, list.len + i);
            added += 1;
        }
        self.stats.extra += added;
        // Slots: the list pool, the commit when it is not in it, then the extras. `src` maps a slot back to the
        // caller's index (maxInt = the commit).
        const m0 = n_list + @intFromBool(commit_slot == null);
        const n = m0 + added;
        const May = struct {
            fn alone(p: ?Proposer, packed_pass: bool) !bool {
                const x = p orelse return false;
                return packed_pass and x.alone != null and try x.alone.?(x.ctx);
            }
        };
        var alone = false; // nothing but proposals to judge
        if (n < 2) {
            if (!try May.alone(proposer, g.packed_pass)) return null;
            alone = true;
        }
        const texts = try a.alloc([]const u8, n);
        const s_app = try a.alloc(f64, n);
        const src = try a.alloc(usize, n);
        for (idx.items[0..n_list], 0..) |j, k| {
            texts[k] = list[j].text;
            s_app[k] = list[j].score;
            src[k] = j;
        }
        if (commit_slot == null) {
            texts[n_list] = commit;
            s_app[n_list] = top;
            src[n_list] = std.math.maxInt(usize);
        }
        for (idx.items[n_list..], m0..) |j, k| {
            texts[k] = extra[j - list.len].text;
            s_app[k] = extra[j - list.len].score;
            src[k] = j;
        }
        const ci = commit_slot orelse n_list;
        var cps = try a.alloc([]const u21, n);
        for (texts, 0..) |t, k| cps[k] = try codepoints(a, t);
        var win = try crop(a, cps, g.pad);
        var keep: []usize = try a.alloc(usize, n);
        for (keep, 0..) |*v, k| v.* = k;
        const active_skip = if (has_toneless) (g.toneless_skip orelse g.skip) else g.skip;
        if (active_skip) |sk| if (!alone) {
            // Part 43 (extra_mode 1): the gate sees the decode pool exactly as without extras.
            const skip_now = if (g.extra_mode == 0 or added == 0)
                sk.prob(poolFeatures(cps, s_app, ci, win)) < sk.thr
            else if (m0 < 2)
                true
            else
                sk.prob(poolFeatures(cps[0..m0], s_app[0..m0], ci, try crop(a, cps[0..m0], g.pad))) < sk.thr;
            if (skip_now and (g.extra_mode != 1 or added == 0) and try May.alone(proposer, g.packed_pass)) {
                alone = true;
            } else if (skip_now) {
                if (g.extra_mode != 1 or added == 0) {
                    self.stats.skipped += 1;
                    return null;
                }
                // Rescue: judge only the extras against the commit (and the decode top).
                self.stats.rescued += 1;
                var mm: usize = 0;
                for (0..n) |k| if (k == 0 or k == ci or k >= m0) {
                    keep[mm] = k;
                    mm += 1;
                };
                keep = keep[0..mm];
                const sub = try a.alloc([]const u21, mm);
                for (keep, 0..) |k, x| sub[x] = cps[k];
                win = try crop(a, sub, g.pad);
                cps = sub;
            }
        };
        if (g.near != std.math.inf(f64) and !alone) {
            const kept_win = try a.alloc([]const u21, keep.len);
            var mm: usize = 0;
            for (keep, 0..) |k, x| if (k == ci or s_app[k] >= s_app[ci] - g.near) {
                keep[mm] = k;
                cps[mm] = cps[x];
                kept_win[mm] = win[x];
                mm += 1;
            };
            if (mm < 2) {
                if (!try May.alone(proposer, g.packed_pass)) {
                    self.stats.skipped += 1;
                    return null;
                }
                alone = true;
            } else if (mm < keep.len) {
                keep = keep[0..mm];
                cps = cps[0..mm];
                win = if (g.near_window) kept_win[0..mm] else try crop(a, cps, g.pad);
            }
        }
        if (g.long_toks != 0 and keep.len == n) {
            var toks: usize = 0;
            for (win) |w| toks += @min(w.len, self.table.max_seq - 2) + 2;
            if (toks > g.long_toks and n > g.long_keep + 1) {
                self.stats.capped += 1;
                var m: usize = 0;
                for (0..n) |k| if (k < g.long_keep or k == ci) {
                    keep[m] = k;
                    m += 1;
                };
                keep = keep[0..m];
                const sub = try a.alloc([]const u21, m);
                for (keep, 0..) |k, x| sub[x] = cps[k];
                win = try crop(a, sub, g.pad);
                cps = sub;
            }
        }
        // Part 102: when S_calm + A1 is active, compute A1 neutral positions across kept repaired
        // candidates, recover plain first-stage scores (`s_app - w_search * enc_search`), and add
        // `w_e * enc_a1` into `s_eff` for early exits, proposals, and `decide`.
        var s_eff: []f64 = s_app;
        var neutral_mask: ?[]bool = null;
        var commit_a1_enc: f64 = 0;
        const eff_w: f64 = if (syl_ctx) |sc| sc.w_j else g.w;
        const eff_stick: f64 = if (syl_ctx) |sc| sc.stick else g.stick;
        const eff_tau: f64 = if (syl_ctx) |sc| sc.tau else g.tau;
        if (syl_ctx) |sc| {
            const ci_pos = std.mem.indexOfScalar(usize, keep, ci);
            const commit_cps = if (ci_pos) |p| cps[p] else try codepoints(a, commit);
            const nm = try a.alloc(bool, commit_cps.len);
            @memset(nm, false);
            for (keep, 0..) |k, x| {
                const s_idx = src[k];
                const rep: u32 = if (s_idx < list.len)
                    list[s_idx].repairs
                else if (s_idx != std.math.maxInt(usize) and s_idx - list.len < extra.len)
                    extra[s_idx - list.len].repairs
                else
                    0;
                if (rep == 0 or cps[x].len != commit_cps.len) continue;
                for (sc.runs, sc.run_cp_starts, sc.run_cp_lens) |maybe_run, start, len| {
                    const er = maybe_run orelse continue;
                    if (start + len > commit_cps.len or len != er.pos.len) continue;
                    for (0..len) |tp| {
                        const cp_idx = start + tp;
                        const bid = er.base_ids[tp];
                        if (bid == 0 or !sc.runner.isExactAllowed(bid, er.tone_ids[tp], cps[x][cp_idx])) {
                            nm[cp_idx] = true;
                        }
                    }
                }
            }
            neutral_mask = nm;
            s_eff = try a.dupe(f64, s_app);
            for (keep, 0..) |k, x| {
                if (cps[x].len != commit_cps.len) continue;
                const ev = evalCandSylEnc(sc, cps[x], nm);
                s_eff[k] = (s_app[k] - sc.w_search * ev.search_sum) + sc.w_e * ev.a1_sum;
                if (k == ci) commit_a1_enc = ev.a1_sum;
            }
            if (ci_pos == null) {
                const ev = evalCandSylEnc(sc, commit_cps, nm);
                s_eff[ci] = (s_app[ci] - sc.w_search * ev.search_sum) + sc.w_e * ev.a1_sum;
                commit_a1_enc = ev.a1_sum;
            }
        }
        if (g.packed_pass) {
            if (proposer) |pr| {
                const base = try codepoints(a, commit);
                if (alone) {
                    cps[0] = base;
                    keep = keep[0..1];
                    cps = cps[0..1];
                    keep[0] = ci;
                    self.stats.proposed_alone += 1;
                }
                const q = (try self.packedScores(a, cps, std.mem.indexOfScalar(usize, keep, ci).?, keep, s_eff, eff_stick, io)) orelse {
                    self.stats.skipped += 1;
                    return null;
                };
                const more = try self.judgeProposals(a, pr, base, cps, syl_ctx, neutral_mask, commit_a1_enc, eff_stick);
                const all = try std.mem.concat(a, usize, &.{ keep, more.slots });
                for (all[keep.len..]) |*k| k.* += n;
                const s_all = try a.alloc(f64, n + more.score.len);
                const s_app_all = try a.alloc(f64, n + more.score.len);
                const src_all = try a.alloc(usize, s_all.len);
                @memcpy(s_all[0..n], s_eff);
                @memcpy(s_app_all[0..n], s_app);
                @memcpy(src_all[0..n], src);
                for (more.score, s_all[n..], s_app_all[n..], src_all[n..], 0..) |v, *x, *xa, *y, k| {
                    x.* = s_eff[ci] + v;
                    xa.* = s_app[ci] + v;
                    y.* = list.len + extra.len + k;
                }
                const got = self.decideWith(all, s_all, s_app_all, src_all, ci, top, try std.mem.concat(a, f64, &.{ q, more.q }), n, eff_w, eff_stick, eff_tau);
                if (got) |i| self.stats.proposed_changed += @intFromBool(i != std.math.maxInt(usize) and i >= list.len + extra.len);
                return got;
            }
            const q = (try self.packedScores(a, cps, std.mem.indexOfScalar(usize, keep, ci).?, keep, s_eff, eff_stick, io)) orelse {
                self.stats.skipped += 1;
                return null;
            };
            return self.decideWith(keep, s_eff, s_app, src, ci, top, q, n, eff_w, eff_stick, eff_tau);
        }
        const m = keep.len;
        const ids = try a.alloc([]const u16, m);
        for (win, 0..) |w, x| {
            const buf = try a.alloc(u16, @min(w.len, electra.max_pos - 2));
            for (buf, 0..) |*t, y| t.* = self.eval.tokenId(w[y]);
            ids[x] = buf;
        }
        const q = try a.alloc(f64, m);
        const t0 = std.Io.Clock.Timestamp.now(io, .awake);
        var lo: usize = 0;
        while (lo < m) : (lo += electra.max_cands) {
            const hi = @min(m, lo + electra.max_cands);
            var call_toks: usize = 0;
            for (ids[lo..hi]) |w| call_toks += @min(w.len, self.table.max_seq - 2) + 2;
            const use_rows = self.row_split and (self.row_split_max_toks == 0 or call_toks <= self.row_split_max_toks);
            if (use_rows) self.eval.scoreBatchRowSplit(self.table, ids[lo..hi], q[lo..hi], self.threads) else self.eval.scoreBatchThreads(self.table, ids[lo..hi], q[lo..hi], self.threads);
        }
        const dt: u64 = @intCast(t0.untilNow(io).raw.nanoseconds);
        self.stats.scored += 1;
        if (self.record) try self.stats.ns.append(self.gpa, dt);
        return self.decideWith(keep, s_eff, s_app, src, ci, top, q, n, eff_w, eff_stick, eff_tau);
    }

    const Judged = struct { score: []const f64 = &.{}, slots: []const usize = &.{}, q: []const f64 = &.{} };

    /// Ask for proposals and score those the pool does not hold: every proposal's score, the ones judged, their q.
    fn judgeProposals(self: *Reranker, a: Allocator, pr: Proposer, base: []const u21, pool: []const []const u21, syl_ctx: ?SylEncContext, neutral_mask: ?[]const bool, commit_a1_enc: f64, eff_stick: f64) !Judged {
        const E = Base.EvaluatorT;
        const kept = self.eval.kept orelse return .{};
        if (!kept.ready) return .{}; // the pass stopped early
        const w = kept.sent - 2;
        const ws = self.window_start;
        const logits = try a.alloc(f32, base.len);
        @memset(logits, -std.math.inf(f32));
        @memcpy(logits[ws..][0..w], kept.logits[1..][0..w]);
        const got = try pr.make(pr.ctx, a, logits);
        const score = try a.alloc(f64, got.len);
        var slots: std.ArrayList(usize) = .empty;
        var cands: std.ArrayList(E.PackedCand) = .empty;
        var bonus: std.ArrayList(f64) = .empty;
        next: for (got, score, 0..) |e, *v, k| {
            v.* = e.score;
            const t = try codepoints(a, e.text);
            if (t.len != base.len) continue;
            for (pool) |x| if (std.mem.eql(u21, x, t)) continue :next;
            var at: ?usize = null;
            for (t, base, 0..) |x, y, i| if (x != y) {
                if (at != null) continue :next;
                at = i;
            };
            const i = at orelse continue;
            if (i < ws or i >= ws + w or openSwap(base, t)) continue;
            if (syl_ctx) |sc| {
                const ev = evalCandSylEnc(sc, t, neutral_mask);
                v.* = e.score + sc.w_e * (ev.a1_sum - commit_a1_enc);
            }
            try cands.append(a, .{ .at = try a.dupe(u16, &.{@intCast(i - ws)}), .ids = try a.dupe(u16, &.{self.eval.tokenId(t[i])}) });
            try slots.append(a, k);
            try bonus.append(a, v.* - eff_stick);
        }
        const q = try a.alloc(f64, cands.items.len);
        const work0 = self.eval.work;
        if (q.len == 0 or !self.eval.scoreMore(self.table, cands.items, q, self.threads, self.exit, bonus.items)) return .{ .score = score };
        if (self.stats.work.items.len != 0) self.stats.work.items[self.stats.work.items.len - 1] += self.eval.work - work0;
        self.stats.proposed += q.len;
        return .{ .score = score, .slots = slots.items, .q = q };
    }

    /// Scores relative to `cps[base]` (0 for it, -inf for a text the packed pass cannot hold); null when nothing is left.
    fn packedScores(self: *Reranker, a: Allocator, cps: []const []const u21, base: usize, keep: []const usize, s_eff: []const f64, eff_stick: f64, io: std.Io) !?[]f64 {
        const E = Base.EvaluatorT;
        const b = cps[base];
        const q = try a.alloc(f64, cps.len);
        @memset(q, -std.math.inf(f64));
        q[base] = 0;
        // A sentence longer than the pass holds: a window that starts just before the first difference.
        const room = @min(E.max_packed_base, self.table.max_seq - 2);
        var ws: usize = 0;
        if (b.len > room) {
            var first: usize = b.len;
            for (cps) |t| if (t.len == b.len) {
                for (t, b, 0..) |x, y, i| if (x != y) {
                    first = @min(first, i);
                    break;
                };
            };
            ws = @min(first -| self.gate.pad, b.len - room);
        }
        self.window_start = ws;
        const w = b[ws..@min(b.len, ws + room)];
        var cands: std.ArrayList(E.PackedCand) = .empty;
        var slot: std.ArrayList(usize) = .empty;
        next: for (cps, 0..) |t, k| {
            if (k == base or t.len != b.len) continue;
            var at: std.ArrayList(u16) = .empty;
            var ids: std.ArrayList(u16) = .empty;
            for (t, b, 0..) |x, y, i| if (x != y) {
                if (i < ws or i >= ws + w.len or at.items.len == E.max_packed_diff) continue :next;
                try at.append(a, @intCast(i - ws));
                try ids.append(a, self.eval.tokenId(x));
            };
            if (at.items.len == 0 or openSwap(b, t)) continue;
            try cands.append(a, .{ .at = at.items, .ids = ids.items });
            try slot.append(a, k);
        }
        if (cands.items.len == 0 and cps.len > 1) return null;
        const ids = try a.alloc(u16, w.len);
        for (ids, w) |*t, cp| t.* = self.eval.tokenId(cp);
        const out = try a.alloc(f64, cands.items.len);
        const bonus = try a.alloc(f64, cands.items.len);
        for (slot.items, bonus) |k, *v| v.* = s_eff[keep[k]] - s_eff[keep[base]] - eff_stick;
        const t0 = std.Io.Clock.Timestamp.now(io, .awake);
        const work0 = self.eval.work;
        if (!self.eval.scorePacked(self.table, ids, cands.items, out, self.threads, self.exit, bonus)) return null;
        const dt: u64 = @intCast(t0.untilNow(io).raw.nanoseconds);
        self.stats.scored += 1;
        if (self.record) try self.stats.ns.append(self.gpa, dt);
        if (self.record) try self.stats.work.append(self.gpa, self.eval.work - work0);
        var alive = false;
        for (slot.items, out) |k, v| {
            q[k] = v;
            alive = alive or v != -std.math.inf(f64);
        }
        if (!alive) self.stats.stopped += 1;
        return q;
    }

    /// The accept rule on the kept subset (the commit always stays in it). Slots from `n_pool` on are proposals, which
    /// the distance to the decode top does not concern.
    fn decideWith(self: *Reranker, keep: []const usize, s_eff: []const f64, s_app: []const f64, src: []const usize, ci: usize, top: f64, q: []const f64, n_pool: usize, eff_w: f64, eff_stick: f64, eff_tau: f64) ?usize {
        const g = self.gate;
        var best: ?usize = null;
        var bv: f64 = 0;
        var cq: ?f64 = null;
        for (keep, 0..) |k, x| {
            if (k == ci) cq = q[x];
            if ((k < n_pool and s_app[k] < top - g.gap) or q[x] == -std.math.inf(f64)) continue;
            const v = s_eff[k] + eff_w * q[x] - (if (k == ci) 0 else eff_stick);
            if (best == null or v > bv) {
                best = x;
                bv = v;
            }
        }
        const bx = best orelse return null;
        const bk = keep[bx];
        if (bk == ci) return null;
        if (q[bx] - cq.? < eff_tau) return null;
        self.stats.changed += 1;
        return src[bk];
    }
};

/// Same length and different only by swaps the sentence alone cannot decide: 他/她/它/牠/祂, 你/妳, and the spelling
/// variants 了/瞭, 布/佈, 台/臺, 彩/采, 占/佔. The packed pass never offers such a change (Part 53: pronouns +14 / -11 on development
/// rows, variants neutral, and both undid correct previews).
fn openSwap(x: []const u21, y: []const u21) bool {
    for (x, y) |p, q| if (p != q) {
        const c = swapClass(p);
        if (c == 0 or c != swapClass(q)) return false;
    };
    return true;
}

fn swapClass(c: u21) u8 {
    return switch (c) {
        '他', '她', '它', '牠', '祂' => 1,
        '你', '妳' => 2,
        '了', '瞭' => 3,
        '布', '佈' => 4,
        '台', '臺' => 5,
        '彩', '采' => 6,
        '占', '佔' => 7,
        else => 0,
    };
}

fn codepoints(a: Allocator, text: []const u8) ![]const u21 {
    var out: std.ArrayList(u21) = .empty;
    var it = (std.unicode.Utf8View.init(text) catch return out.items).iterator();
    while (it.nextCodepoint()) |cp| try out.append(a, cp);
    return out.items;
}

/// The shared-prefix / shared-suffix crop of the Part 24 trainer
/// (`crop_diff_window`): `pad` characters of context around the span where the
/// texts differ.
pub fn crop(a: Allocator, texts: []const []const u21, pad: usize) ![]const []const u21 {
    if (texts.len < 2) return texts;
    var min_len: usize = std.math.maxInt(usize);
    var same_len = true;
    for (texts) |t| {
        min_len = @min(min_len, t.len);
        if (t.len != texts[0].len) same_len = false;
    }
    var lo: usize = 0;
    while (lo < min_len and allEqualAt(texts, lo, false)) lo += 1;
    if (lo == min_len and same_len) return texts;
    var suf: usize = 0;
    while (suf < min_len - lo and allEqualAt(texts, suf, true)) suf += 1;
    const ws = lo -| pad;
    const out = try a.alloc([]const u21, texts.len);
    for (texts, out) |t, *o| {
        const we = @min(t.len, t.len - suf + pad);
        o.* = t[ws..@min(t.len, @max(we, ws + 1))];
    }
    return out;
}

fn allEqualAt(texts: []const []const u21, i: usize, from_end: bool) bool {
    const c0 = if (from_end) texts[0][texts[0].len - 1 - i] else texts[0][i];
    for (texts[1..]) |t| if ((if (from_end) t[t.len - 1 - i] else t[i]) != c0) return false;
    return true;
}

test "rerank26 crop matches the trainer's diff window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t1 = try codepoints(a, "我們明天去台北車站見面吧");
    const t2 = try codepoints(a, "我們明天去台北車戰見面吧");
    const w = try crop(a, &.{ t1, t2 }, 2);
    // differing at index 8 (站/戰): window [6, 11) = 北車站見面 (as the Python trainer)
    try std.testing.expectEqual(@as(usize, 5), w[0].len);
    try std.testing.expectEqual(@as(u21, '北'), w[0][0]);
    try std.testing.expectEqual(@as(u21, '戰'), w[1][2]);
    const same = try crop(a, &.{ t1, t1 }, 2);
    try std.testing.expectEqual(t1.len, same[0].len);
    const short = try codepoints(a, "我們明天");
    const w2 = try crop(a, &.{ t1, short }, 4);
    try std.testing.expectEqual(t1.len, w2[0].len);
    try std.testing.expectEqual(short.len, w2[1].len);
}

/// A tiny random MSED v1 model (vocab 一..丄, d 16, one layer) for tests.
fn testModel(gpa: Allocator, seed: u64) ![]u8 {
    return testModelDims(gpa, seed, 16, 32);
}

/// A tiny random MSED v1 model of the given sizes (tests; also used by tests/session_test.zig).
pub fn testModelDims(gpa: Allocator, seed: u64, d: u32, d_ff: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    const ed: u32 = 16;
    const mseq: u32 = 16;
    const chars = [_]u32{ 0x4E00, 0x4E01, 0x4E02, 0x4E03, 0x4E04 };
    const vocab: u32 = chars.len + 3;
    try buf.appendSlice(gpa, "MSED");
    for ([_]u32{ 1, vocab, ed, d, 1, 2, d_ff, mseq } ++ chars) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try buf.appendSlice(gpa, &b4);
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const S = struct {
        fn q(list: *std.ArrayList(u8), a: Allocator, r: std.Random, n: usize) !void {
            for (0..n) |_| try list.append(a, @bitCast(r.intRangeAtMost(i8, -90, 90)));
        }
        fn f(list: *std.ArrayList(u8), a: Allocator, n: usize, val: f32) !void {
            for (0..n) |_| {
                var b4: [4]u8 = undefined;
                std.mem.writeInt(u32, &b4, @bitCast(val), .little);
                try list.appendSlice(a, &b4);
            }
        }
    };
    try S.q(&buf, gpa, rng, vocab * ed);
    try S.f(&buf, gpa, vocab, 0.01);
    try S.f(&buf, gpa, mseq * ed, 0.05);
    try S.f(&buf, gpa, ed, 1.0);
    try S.f(&buf, gpa, ed, 0.0);
    try S.q(&buf, gpa, rng, d * ed);
    try S.f(&buf, gpa, d, 0.01);
    try S.f(&buf, gpa, d, 0.0);
    try S.q(&buf, gpa, rng, 3 * d * d);
    try S.f(&buf, gpa, 3 * d, 0.01);
    try S.f(&buf, gpa, 3 * d, 0.0);
    try S.q(&buf, gpa, rng, d * d);
    try S.f(&buf, gpa, d, 0.01);
    try S.f(&buf, gpa, d, 0.0);
    try S.f(&buf, gpa, d, 1.0);
    try S.f(&buf, gpa, d, 0.0);
    try S.q(&buf, gpa, rng, d_ff * d);
    try S.f(&buf, gpa, d_ff, 0.01);
    try S.f(&buf, gpa, d_ff, 0.0);
    try S.q(&buf, gpa, rng, d * d_ff);
    try S.f(&buf, gpa, d, 0.01);
    try S.f(&buf, gpa, d, 0.0);
    try S.f(&buf, gpa, d, 1.0);
    try S.f(&buf, gpa, d, 0.0);
    try S.q(&buf, gpa, rng, d * d);
    try S.f(&buf, gpa, d, 0.01);
    try S.f(&buf, gpa, d, 0.0);
    try S.f(&buf, gpa, d, 0.1);
    try S.f(&buf, gpa, 1, 0.25);
    return buf.toOwnedSlice(gpa);
}

test "rerank26 pool filter, gate and determinism" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丄丂七", .score = -12, .repairs = 0, .unresolved = 0 },
        .{ .text = "丄丁丂七", .score = -12.5, .repairs = 1, .unresolved = 0 }, // more repairs than the top
        .{ .text = "一丁丂丄", .score = -13, .repairs = 0, .unresolved = 1 }, // unresolved
        .{ .text = "七丁丂七", .score = -20, .repairs = 0, .unresolved = 0 }, // outside the gap
    };
    var picks: [2]?usize = undefined;
    for ([_]bool{ false, true }, 0..) |pool, pi| {
        const rr = try Reranker.create(gpa, try testModel(gpa, 7), 3, pool);
        defer rr.destroy();
        // Never change with an infinite margin.
        rr.gate = .{ .tau = std.math.inf(f64) };
        try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, &list, "一丁丂七", io));
        // Forced change: the commit carries a huge penalty-free preference reversed.
        rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64) };
        const got = (try rr.choose(a, &list, "一丁丂七", io)).?;
        try std.testing.expect(got == 1 or got == 2); // only clean entries within the gap
        try std.testing.expectEqual(got, (try rr.choose(a, &list, "一丁丂七", io)).?);
        picks[pi] = got;
        // A commit alone in its pool is never rescored.
        try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, list[3..4], "丄丁丂七", io));
    }
    try std.testing.expectEqual(picks[0], picks[1]);
}

test "rerank26 extra candidates (Part 42)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    const extra = [_]Entry{
        .{ .text = "一丁七七", .score = -10.5, .repairs = 0, .unresolved = 0 }, // duplicate of a list entry
        .{ .text = "丄丁丂七", .score = -10.2, .repairs = 0, .unresolved = 0 },
        .{ .text = "七丁丂七", .score = -30, .repairs = 0, .unresolved = 0 }, // outside the pool gap
    };
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    // Same decision as `choose` when extras are off (extra_cap 0) or empty.
    rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64) };
    const plain = try rr.choose(a, &list, "一丁丂七", io);
    try std.testing.expectEqual(plain, try rr.chooseWith(a, &list, &extra, "一丁丂七", io));
    try std.testing.expectEqual(@as(u64, 0), rr.stats.extra);
    // With room for extras only the clean, in-gap, new one joins; any pick is a valid index.
    rr.gate.extra_cap = 4;
    const got = (try rr.chooseWith(a, &list, &extra, "一丁丂七", io)).?;
    try std.testing.expectEqual(@as(u64, 1), rr.stats.extra);
    try std.testing.expect(got == 1 or got == list.len + 1);
}

test "rerank26 extras-only call when the gate skips (Part 43)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    const extra = [_]Entry{.{ .text = "丄丁丂七", .score = -10.2, .repairs = 0, .unresolved = 0 }};
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    // A gate that always skips (bias -50, threshold 0.5) and a decision rule that always changes.
    var w: [15]f64 = @splat(0);
    w[14] = -50;
    rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64), .extra_cap = 4, .skip = .{ .mu = @splat(0), .sd = @splat(1), .w = w, .thr = 0.5 } };
    try std.testing.expectEqual(@as(?usize, null), try rr.chooseWith(a, &list, &extra, "一丁丂七", io));
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    rr.gate.extra_mode = 1;
    // Without extras the skip stands; with one, only it is judged, and the index maps back past the list.
    try std.testing.expectEqual(@as(?usize, null), try rr.chooseWith(a, &list, &.{}, "一丁丂七", io));
    try std.testing.expectEqual(@as(?usize, list.len), try rr.chooseWith(a, &list, &extra, "一丁丂七", io));
    try std.testing.expectEqual(@as(u64, 1), rr.stats.rescued);
    // The commit outside the list takes the slot between the pool and the extras.
    const got = (try rr.chooseWith(a, list[0..1], &extra, "七丁丂七", io)).?;
    try std.testing.expect(got <= 1); // list[0], or extra[0] at index 1
}

test "rerank26 near filter (Part 44)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
        .{ .text = "丄丁丂七", .score = -12, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丄丂七", .score = -13, .repairs = 0, .unresolved = 0 },
    };
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    rr.gate = .{ .w = 0, .stick = -1e9, .tau = -std.math.inf(f64) };
    // w 0: the best-scored entry other than the commit always wins, so the filter alone decides what is reachable.
    try std.testing.expectEqual(@as(?usize, 1), try rr.choose(a, &list, "一丁丂七", io));
    rr.gate.near = 0.5;
    try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, &list, "一丁丂七", io)); // nothing near: no call
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    // Measured from the commit, not the top: candidates above the commit stay, those further below go.
    rr.gate.near = 1.0;
    try std.testing.expectEqual(@as(?usize, 0), try rr.choose(a, &list, "丄丁丂七", io));
    // The same pick as a pool that never held the far candidates.
    rr.gate = .{ .w = 0.5, .stick = -1e9, .tau = -std.math.inf(f64), .near = 1.5 };
    const near = try rr.choose(a, &list, "一丁丂七", io);
    rr.gate.near = std.math.inf(f64);
    try std.testing.expectEqual(try rr.choose(a, list[0..2], "一丁丂七", io), near);
    // With the pool's own window and a pad past both ends, cropping again changes nothing.
    rr.gate.near = 1.5;
    rr.gate.near_window = true;
    try std.testing.expectEqual(near, try rr.choose(a, &list, "一丁丂七", io));
}

test "rerank26 gate features hold a pool of cap 16, the commit and 8 extras" {
    var texts: [25][]const u21 = @splat(&[_]u21{ 'a', 'b' });
    texts[24] = &[_]u21{ 'a', 'c' };
    var score: [25]f64 = undefined;
    for (&score, 0..) |*v, k| v.* = -@as(f64, @floatFromInt(k));
    const f = poolFeatures(&texts, &score, 0, &texts);
    try std.testing.expectEqual(@as(f64, 25), f[0]);
    try std.testing.expectEqual(@as(f64, 1), f[1]);
    try std.testing.expectEqual(@as(f64, 2), f[2]);
}

/// MSED v2 bytes of a v1 model whose FF weights are all in [-7, 7]: codes k + 8
/// and every ratio 1.0, so the rebuilt v1 must equal the original exactly.
fn toV2(gpa: Allocator, v1: []const u8) ![]u8 {
    const t = try Base.TableT.parse(v1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    for (0..t.n_layers) |l| {
        const lo = t.layers[l];
        for ([_][3]usize{ .{ lo.w_f1_q, t.d_ff, t.d }, .{ lo.w_f2_q, t.d, t.d_ff } }) |blk| {
            const off, const m, const k = blk;
            try out.appendSlice(gpa, v1[pos..off]);
            var codes = try gpa.alloc(u8, m * k / 2);
            defer gpa.free(codes);
            @memset(codes, 0);
            for (0..m) |r| for (0..k) |c| {
                const q: i8 = @bitCast(v1[off + (((r / 2) * (k / 8) + c / 8) * 2 + r % 2) * 8 + c % 8]);
                const nib: u8 = @intCast(@as(i16, q) + 8);
                codes[(r * k + c) / 2] |= if (c % 2 == 0) nib else nib << 4;
            };
            try out.appendSlice(gpa, codes);
            for (0..m * k / 32) |_| try out.appendSlice(gpa, &[_]u8{ 0x00, 0x3C }); // f16 1.0
            pos = off + m * k;
        }
    }
    try out.appendSlice(gpa, v1[pos..]);
    std.mem.writeInt(u32, out.items[4..8], 2, .little);
    return out.toOwnedSlice(gpa);
}

test "rerank26 MSED v2 rebuilds v1, rejects bad files, loads and frees" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 11, 32, 64);
    defer gpa.free(v1);
    {
        const t = try Base.TableT.parse(v1);
        var prng = std.Random.DefaultPrng.init(3);
        for (0..t.n_layers) |l| {
            const lo = t.layers[l];
            for (v1[lo.w_f1_q..][0 .. t.d_ff * t.d]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
            for (v1[lo.w_f2_q..][0 .. t.d * t.d_ff]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
        }
    }
    const v2 = try toV2(gpa, v1);
    defer gpa.free(v2);
    try std.testing.expect(v2.len < v1.len);
    try std.testing.expectEqual(@as(u32, 2), try electra.modelVersion(v2));
    const back = try electra.expandV2(gpa, v2);
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, v1, back);
    // Broken inputs fail cleanly (the allocator reports leaks).
    try std.testing.expectError(error.BadElectraModel, electra.expandV2(gpa, v2[0 .. v2.len - 1]));
    try std.testing.expectError(error.BadElectraModel, electra.expandV2(gpa, v2[0..20]));
    try std.testing.expectError(error.BadElectraModel, electra.expandV2(gpa, v1));
    const bad = try gpa.dupe(u8, v2);
    defer gpa.free(bad);
    std.mem.writeInt(u32, bad[4..8], 4, .little);
    try std.testing.expectError(error.BadElectraModel, electra.modelVersion(bad));
    std.mem.writeInt(u32, bad[4..8], 2, .little);
    const t = try Base.TableT.parse(v1);
    const codes_at = t.layers[0].w_f1_q; // v2 layer 0 FF1 codes start where v1 FF1 starts
    bad[codes_at] = 0x88; // code 0 = -8 never written
    bad[codes_at] &= 0xF0;
    try std.testing.expectError(error.BadElectraModel, electra.expandV2(gpa, bad));
    @memcpy(bad, v2);
    const ratios_at = codes_at + t.d_ff * t.d / 2;
    bad[ratios_at] = 0x00;
    bad[ratios_at + 1] = 0x7E; // f16 NaN
    try std.testing.expectError(error.BadElectraModel, electra.expandV2(gpa, bad));
    // Same scores through the v1 and v2 files; create takes ownership.
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const r1 = try Reranker.create(gpa, try gpa.dupe(u8, v1), 2, true);
    defer r1.destroy();
    const r2 = try Reranker.create(gpa, try gpa.dupe(u8, v2), 2, true);
    defer r2.destroy();
    try std.testing.expectEqualSlices(u8, r1.bytes, r2.bytes);
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    r1.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64) };
    r2.gate = r1.gate;
    try std.testing.expectEqual(try r1.choose(a, &list, "一丁丂七", io), try r2.choose(a, &list, "一丁丂七", io));
    // A bad file passed to create stays the caller's.
    const junk = try gpa.dupe(u8, "MSED\x02\x00\x00\x00 not a model at all, too short");
    defer gpa.free(junk);
    try std.testing.expectError(error.BadElectraModel, Reranker.create(gpa, junk, 1, false));
}

test "rerank26 skip model parses, rejects bad input and gates calls" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..38) |i| try buf.print(gpa, "{s}{d}", .{ if (i == 0) "" else if (i % 2 == 0) ":" else ",", if (i >= 11 and i < 22) @as(f64, 1) else 0 });
    var m = try SkipModel.parse(buf.items);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), m.prob(@splat(3)), 1e-12);
    try std.testing.expectError(error.BadSkipModel, SkipModel.parse("1,2,3"));
    try std.testing.expectError(error.BadSkipModel, SkipModel.parse(buf.items[0 .. buf.items.len - 2]));
    var bad = try gpa.dupe(u8, buf.items);
    defer gpa.free(bad);
    bad[22] = 'x'; // within the sd block
    try std.testing.expect(std.meta.isError(SkipModel.parse(bad)));
    // A gate that always skips leaves every commit alone and counts it; one that never skips scores.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    m.thr = 0.6;
    rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64), .skip = m };
    try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, &list, "一丁丂七", io));
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    try std.testing.expectEqual(@as(u64, 0), rr.stats.scored);
    m.thr = 0.4;
    rr.gate.skip = m;
    try std.testing.expect((try rr.choose(a, &list, "一丁丂七", io)) != null);
    try std.testing.expectEqual(@as(u64, 1), rr.stats.scored);
    // Feature sanity on that pool: 2 candidates, gap 1, single-character difference.
    const c0 = [_]u21{ '一', '丁', '丂', '七' };
    const c1 = [_]u21{ '一', '丁', '七', '七' };
    const cps = [_][]const u21{ &c0, &c1 };
    const f = poolFeatures(&cps, &.{ -10, -11 }, 0, try crop(a, &cps, 4));
    try std.testing.expectEqual(@as(f64, 2), f[0]);
    try std.testing.expectEqual(@as(f64, 1), f[1]);
    try std.testing.expectEqual(@as(f64, 1), f[10]);
}

test "rerank26 in-place MSED v2 scores equal the expanded model, and v1-only parse rejects it" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 13, 32, 64);
    defer gpa.free(v1);
    {
        const t = try Base.TableT.parse(v1);
        var prng = std.Random.DefaultPrng.init(5);
        for (0..t.n_layers) |l| {
            const lo = t.layers[l];
            for (v1[lo.w_f1_q..][0 .. t.d_ff * t.d]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
            for (v1[lo.w_f2_q..][0 .. t.d * t.d_ff]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
        }
    }
    const v2 = try toV2(gpa, v1);
    defer gpa.free(v2);
    try std.testing.expectError(error.BadElectraModel, Base.TableT.parse(v2));
    try std.testing.expectError(error.BadElectraModel, electra.Table.parseV2InPlace(v2)); // shipped instance: never
    const t1 = try Base.TableT.parse(v1);
    const t2 = try Base.TableT.parseV2InPlace(v2);
    try std.testing.expect(t2.ff4_blocks and !t1.ff4_blocks);
    const e1 = try Base.EvaluatorT.create(gpa, t1);
    defer e1.destroy();
    const e2 = try Base.EvaluatorT.create(gpa, t2);
    defer e2.destroy();
    const c1 = [_]u16{ 3, 4, 5, 6, 7 };
    const c2 = [_]u16{ 3, 6, 7 };
    const c3 = [_]u16{4};
    for ([_][]const []const u16{ &.{ &c1, &c2, &c3 }, &.{&c3} }) |cands| {
        var s1: [3]f64 = undefined;
        var s2: [3]f64 = undefined;
        e1.scoreBatch(t1, cands, s1[0..cands.len]);
        e2.scoreBatch(t2, cands, s2[0..cands.len]);
        for (s1[0..cands.len], s2[0..cands.len]) |x, y| try std.testing.expectEqual(x, y);
    }
    // A non-finite ratio is refused at parse time.
    const bad = try gpa.dupe(u8, v2);
    defer gpa.free(bad);
    const r0 = t2.layers[0].w_f1_q + t2.d_ff * t2.d / 2;
    bad[r0] = 0x00;
    bad[r0 + 1] = 0x7C; // f16 +inf
    try std.testing.expectError(error.BadElectraModel, Base.TableT.parseV2InPlace(bad));
}

test "rerank26 MSED v3 leaves out the embedding projection, experimental parser only (Part 77)" {
    const gpa = std.testing.allocator;
    const v1 = try testModel(gpa, 5);
    defer gpa.free(v1);
    const t1 = try Base.TableT.parse(v1);
    const cut = @as(usize, t1.d) * t1.emb_dim + 8 * @as(usize, t1.d); // matrix, scales, offsets
    const v3 = try std.mem.concat(gpa, u8, &.{ v1[0..t1.off_eproj_q], v1[t1.off_eproj_q + cut ..] });
    defer gpa.free(v3);
    std.mem.writeInt(u32, v3[4..8], 3, .little);
    try std.testing.expectError(error.BadElectraModel, electra.Table.parse(v3)); // shipped instance: never
    try std.testing.expectError(error.BadElectraModel, Base.TableT.parse(v3[0 .. v3.len - 4]));
    const t3 = try Base.TableT.parse(v3);
    try std.testing.expect(t3.no_eproj and !t1.no_eproj);
    try std.testing.expectEqual(t1.n_layers, t3.n_layers);
    const e1 = try Base.EvaluatorT.create(gpa, t1);
    defer e1.destroy();
    const e3 = try Base.EvaluatorT.create(gpa, t3);
    defer e3.destroy();
    const c1 = [_]u16{ 3, 4, 5, 6, 7 };
    const c2 = [_]u16{ 3, 6, 7 };
    const cands: []const []const u16 = &.{ &c1, &c2 };
    var s1: [2]f64 = undefined;
    var s3: [2]f64 = undefined;
    e1.scoreBatch(t1, cands, &s1);
    e3.scoreBatch(t3, cands, &s3);
    for (s1, s3) |x, y| try std.testing.expect(std.math.isFinite(y) and x != y);
}

test "rerank26 row-split scoring is bit-identical to serial scoring (int8 and in-place int4)" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 17, 128, 256);
    defer gpa.free(v1);
    {
        const t = try Base.TableT.parse(v1);
        var prng = std.Random.DefaultPrng.init(9);
        for (0..t.n_layers) |l| {
            const lo = t.layers[l];
            for (v1[lo.w_f1_q..][0 .. t.d_ff * t.d]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
            for (v1[lo.w_f2_q..][0 .. t.d * t.d_ff]) |*b| b.* = @bitCast(prng.random().intRangeAtMost(i8, -7, 7));
        }
    }
    const v2 = try toV2(gpa, v1);
    defer gpa.free(v2);
    const tables = [_]Base.TableT{ try Base.TableT.parse(v1), try Base.TableT.parseV2InPlace(v2) };
    const a1 = [_]u16{ 3, 4, 5, 6, 7, 3, 4 };
    const a2 = [_]u16{ 3, 6, 7 };
    const a3 = [_]u16{4};
    const a4 = [_]u16{ 7, 7, 6, 5, 4, 3, 3, 4, 5, 6, 7, 3 };
    const cands: []const []const u16 = &.{ &a1, &a2, &a3, &a4, &a1, &a4 };
    var ref: [6]f64 = undefined;
    for (tables, 0..) |t, ti| {
        const e = try Base.EvaluatorT.create(gpa, t);
        defer e.destroy();
        var s_serial: [6]f64 = undefined;
        e.scoreBatch(t, cands, &s_serial);
        if (ti == 0) ref = s_serial else for (ref, s_serial) |x, y| try std.testing.expectEqual(x, y);
        _ = e.startPool(4);
        for (0..5) |_| {
            var s_rows: [6]f64 = undefined;
            e.scoreBatchRowSplit(t, cands, &s_rows, 4);
            for (s_serial, s_rows) |x, y| try std.testing.expectEqual(x, y);
        }
    }
}

test "MSED batch memo recalls only the identical last batch (Part 59)" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 17, 128, 256);
    defer gpa.free(v1);
    const table = try Base.TableT.parse(v1);
    const e = try Base.EvaluatorT.create(gpa, table);
    defer e.destroy();
    const a1 = [_]u16{ 3, 4, 5 };
    const a2 = [_]u16{ 3, 6, 5 };
    const joined = [_]u16{ 3, 4, 5, 3, 6, 5 };
    const cands: []const []const u16 = &.{ &a1, &a2 };
    var fresh: [2]f64 = undefined;
    var got: [2]f64 = undefined;
    try std.testing.expect(!e.recall(cands, &got));
    e.scoreBatch(table, cands, &fresh);
    e.remember(cands, &fresh);
    try std.testing.expect(e.recall(cands, &got));
    try std.testing.expectEqualSlices(f64, &fresh, &got);
    // Other order, count or token boundaries never match.
    try std.testing.expect(!e.recall(&.{ &a2, &a1 }, &got));
    try std.testing.expect(!e.recall(&.{&a1}, got[0..1]));
    try std.testing.expect(!e.recall(&.{ joined[0..2], joined[2..] }, &got));
    // A batch beyond the fixed size is not kept, and drops the earlier one.
    const big: [64]u16 = @splat(3);
    e.remember(&.{ &big, &big, &big, &big, &big, &big, &big, &big }, &@as([8]f64, @splat(0)));
    try std.testing.expect(!e.recall(cands, &got));
}

test "rerank26 cancellation flag abandons scoring and leaves later scoring exact" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 19, 32, 64);
    defer gpa.free(v1);
    const t = try Base.TableT.parse(v1);
    const e = try Base.EvaluatorT.create(gpa, t);
    defer e.destroy();
    const a1 = [_]u16{ 3, 4, 5, 6 };
    const a2 = [_]u16{ 3, 6, 7 };
    var ref: [2]f64 = undefined;
    e.scoreBatch(t, &.{ &a1, &a2 }, &ref);
    Base.cancel_requested.store(true, .monotonic);
    var got: [2]f64 = undefined;
    e.scoreBatch(t, &.{ &a1, &a2 }, &got);
    Base.cancel_requested.store(false, .monotonic);
    try std.testing.expectEqual(@as(f64, 0), got[0]);
    e.scoreBatch(t, &.{ &a1, &a2 }, &got);
    for (ref, got) |x, y| try std.testing.expectEqual(x, y);
}

test "rerank26 packed pass: split-independent, sentence-only base, windowed long sentences (Part 53)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const v1 = try testModelDims(gpa, 23, 32, 64);
    defer gpa.free(v1);
    const t = try Base.TableT.parse(v1);
    const e = try Base.EvaluatorT.create(gpa, t);
    defer e.destroy();
    const C = Base.EvaluatorT.PackedCand;
    const base = [_]u16{ 3, 4, 5, 6, 7, 3, 4, 5, 6, 7, 3, 4 };
    // 14 tokens of sentence and 13 candidates of 4: more than one 48-token chunk.
    var cands: [13]C = undefined;
    for (&cands, 0..) |*c, k| {
        const at = try a.alloc(u16, 4);
        const ids = try a.alloc(u16, 4);
        for (at, ids, 0..) |*p, *id, j| {
            p.* = @intCast((k + 3 * j) % 12);
            id.* = @intCast(3 + (base[p.*] - 3 + 1 + (k + j) % 4) % 5);
        }
        c.* = .{ .at = at, .ids = ids };
    }
    var all: [13]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &all, 1, null, &.{}));
    for (cands, all) |c, want| {
        var one: [1]f64 = undefined;
        try std.testing.expect(e.scorePacked(t, &base, &.{c}, &one, 1, null, &.{}));
        try std.testing.expectEqual(want, one[0]);
        try std.testing.expect(std.math.isFinite(want));
    }
    // The workers change nothing.
    _ = e.startPool(3);
    var rows: [13]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &rows, 3, null, &.{}));
    try std.testing.expectEqualSlices(f64, &all, &rows);
    // A cancelled pass returns zeros and leaves the next one exact.
    Base.cancel_requested.store(true, .monotonic);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &rows, 1, null, &.{}));
    Base.cancel_requested.store(false, .monotonic);
    try std.testing.expectEqual(@as(f64, 0), rows[5]);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &rows, 1, null, &.{}));
    try std.testing.expectEqualSlices(f64, &all, &rows);
}

test "rerank26 shared spans: one-run candidates keep every bit, others sum their runs (Part 60)" {
    const gpa = std.testing.allocator;
    const v1 = try testModelDims(gpa, 31, 32, 64);
    defer gpa.free(v1);
    const t = try Base.TableT.parse(v1);
    const e = try Base.EvaluatorT.create(gpa, t);
    defer e.destroy();
    const C = Base.EvaluatorT.PackedCand;
    const base = [_]u16{ 3, 4, 5, 6, 7, 3, 4, 5 };
    const cands = [_]C{
        .{ .at = &.{ 1, 2 }, .ids = &.{ 7, 3 } },
        .{ .at = &.{5}, .ids = &.{6} },
        .{ .at = &.{ 1, 2, 5 }, .ids = &.{ 7, 3, 6 } },
        .{ .at = &.{ 1, 5 }, .ids = &.{ 7, 6 } },
        .{ .at = &.{1}, .ids = &.{7} },
    };
    var plain: [5]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &plain, 1, null, &.{}));
    e.share_spans = true;
    var got: [5]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &got, 1, null, &.{}));
    for ([_]usize{ 0, 1, 4 }) |k| try std.testing.expectEqual(plain[k], got[k]);
    try std.testing.expectApproxEqAbs(plain[0] + plain[1], got[2], 1e-9);
    try std.testing.expectApproxEqAbs(plain[4] + plain[1], got[3], 1e-9);
    // Many combinations of two runs: scores do not depend on how they fall into chunks.
    var many: [40]C = undefined;
    for (&many, 0..) |*c, k| c.* = cands[k % cands.len];
    var all: [40]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &many, &all, 1, null, &.{}));
    for (all, 0..) |v, k| try std.testing.expectEqual(got[k % cands.len], v);
    // With exits, a run stays while any candidate that uses it does.
    var t2 = t;
    t2.n_layers = 2;
    t2.layers[1] = t.layers[0];
    const e2 = try Base.EvaluatorT.create(gpa, t2);
    defer e2.destroy();
    e2.share_spans = true;
    var full: [5]f64 = undefined;
    try std.testing.expect(e2.scorePacked(t2, &base, &cands, &full, 1, null, &.{}));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const zero = try Base.Exit.parse(gpa, try testExit(arena.allocator(), 32, 2, 1, 0, 5, 0.5), t2);
    defer gpa.destroy(zero);
    try std.testing.expect(e2.scorePacked(t2, &base, &cands, &got, 1, zero, &.{ 4, 4, 6, 4, 6 }));
    for (got, full, 0..) |v, want, k| try std.testing.expectEqual(if (k == 2 or k == 4) want else -std.math.inf(f64), v);
}

test "rerank26 packed decisions: length mismatch, far differences and the accept rule (Part 53)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七", .score = -10.5, .repairs = 0, .unresolved = 0 }, // other length: never judged
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    rr.gate = .{ .w = 0, .stick = -1e9, .tau = -1e9, .packed_pass = true };
    try std.testing.expectEqual(@as(?usize, 2), try rr.choose(a, &list, "一丁丂七", io));
    try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, list[0..2], "一丁丂七", io)); // nothing left to judge
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    rr.gate.tau = std.math.inf(f64);
    try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, &list, "一丁丂七", io));
    // 21 characters against a 14-character window: the pass moves to the first difference; a candidate that also
    // differs outside it is never judged.
    const long = "一丁丂七一丁丂七一丁丂七一丁丂七一丁丂七丄";
    const far = [_]Entry{
        .{ .text = long, .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "丄丁丂七一丁丂七一丁丂七一丁丂七一丁丂七七", .score = -10.1, .repairs = 0, .unresolved = 0 },
        .{ .text = "丄丁丂七一丁丂七一丁丂七一丁丂七一丁丂七丄", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    rr.gate.tau = -1e9;
    try std.testing.expectEqual(@as(?usize, 2), try rr.choose(a, &far, long, io));
}

test "rerank26 kept sentence: later single characters score as in one pass (Part 70)" {
    const gpa = std.testing.allocator;
    const bytes = try testModel(gpa, 11);
    defer gpa.free(bytes);
    var t = try Base.TableT.parse(bytes);
    t.n_layers = 2;
    t.layers[1] = t.layers[0];
    const e = try Base.EvaluatorT.create(gpa, t);
    defer e.destroy();
    const C = Base.EvaluatorT.PackedCand;
    const base = [_]u16{ 3, 4, 5, 6, 7, 3, 4, 5 };
    const cands = [_]C{ .{ .at = &.{ 1, 2 }, .ids = &.{ 7, 3 } }, .{ .at = &.{5}, .ids = &.{6} }, .{ .at = &.{0}, .ids = &.{7} }, .{ .at = &.{7}, .ids = &.{3} } };
    var plain: [4]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &plain, 1, null, &.{}));
    var more: [3]f64 = undefined;
    try std.testing.expect(!e.scoreMore(t, cands[1..], &more, 1, null, &.{})); // nothing kept
    try e.keepSentence();
    for ([_]usize{ 0, 1 }) |n| { // with and without a candidate in the first pass
        var first: [1]f64 = undefined;
        try std.testing.expect(e.scorePacked(t, &base, cands[0..n], first[0..n], 1, null, &.{}));
        if (n == 1) try std.testing.expectEqual(plain[0], first[0]);
        try std.testing.expect(e.scoreMore(t, cands[1..], &more, 1, null, &.{}));
        try std.testing.expectEqualSlices(f64, plain[1..], &more);
    }
    // More than one chunk.
    var many: [60]C = undefined;
    for (&many, 0..) |*c, k| c.* = cands[1 + k % 3];
    var all: [60]f64 = undefined;
    try std.testing.expect(e.scoreMore(t, &many, &all, 1, null, &.{}));
    for (all, 0..) |v, k| try std.testing.expectEqual(plain[1 + k % 3], v);
    // A pass every candidate left early keeps nothing.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const zero = try Base.Exit.parse(gpa, try testExit(arena.allocator(), 16, 2, 1, 0, 5, 0.5), t);
    defer gpa.destroy(zero);
    var got: [1]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, cands[0..1], &got, 1, zero, &.{0}));
    try std.testing.expect(!e.scoreMore(t, cands[1..], &more, 1, null, &.{}));
    // Unless a character looks suspicious (Part 71): the sentence goes on alone, also when there was
    // no candidate to begin with.
    const sus = try Base.Exit.parse(gpa, try testExit(arena.allocator(), 16, 2, 1, 0, -1e9, 0.5), t);
    defer gpa.destroy(sus);
    zero.sus = sus;
    for ([_]usize{ 0, 1 }) |n| {
        try std.testing.expect(e.scorePacked(t, &base, cands[0..n], got[0..n], 1, zero, (&[_]f64{0})[0..n]));
        if (n == 1) try std.testing.expectEqual(-std.math.inf(f64), got[0]);
        try std.testing.expect(e.scoreMore(t, cands[1..], &more, 1, null, &.{}));
        try std.testing.expectEqualSlices(f64, plain[1..], &more);
    }
    // The later candidates may leave early too: a hopeless one gets -inf, the others keep every bit.
    try std.testing.expect(e.scorePacked(t, &base, cands[0..0], got[0..0], 1, zero, &.{}));
    try std.testing.expect(e.scoreMore(t, cands[1..], &more, 1, zero, &.{ 4, 6, 4 }));
    try std.testing.expectEqualSlices(f64, &.{ -std.math.inf(f64), plain[2], -std.math.inf(f64) }, &more);
    sus.at[0].thr = 1e9;
    try std.testing.expect(e.scorePacked(t, &base, cands[0..0], got[0..0], 1, zero, &.{}));
    try std.testing.expect(!e.scoreMore(t, cands[1..], &more, 1, null, &.{}));
}

test "rerank26 proposals: judged past the pool filters, alone when allowed, never undecidable (Part 70)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const Fixed = struct {
        entries: []const Entry,
        seen: usize = 0,
        fn make(ctx: *anyopaque, _: Allocator, logits: []const f32) anyerror![]const Entry {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.seen = logits.len;
            for (logits) |v| std.debug.assert(std.math.isFinite(v));
            return self.entries;
        }
        fn yes(_: *anyopaque) anyerror!bool {
            return true;
        }
        fn e(text: []const u8, score: f64) Entry {
            return .{ .text = text, .score = score, .repairs = 0, .unresolved = 0 };
        }
    };
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    try rr.eval.keepSentence();
    // w = 0: score and stay bonus decide, so the outcome does not hang on the random weights.
    rr.gate = .{ .w = 0, .stick = -100, .tau = -1e9, .packed_pass = true, .gap = 4, .pool_gap = 4, .near = 4 };
    const list = [_]Entry{ Fixed.e("他一丁", -10), Fixed.e("他一七", -11) };
    // A pronoun swap and a text already in the pool are not judged; the last one is far behind.
    var f: Fixed = .{ .entries = &.{ Fixed.e("她一丁", 9), Fixed.e("他一七", 8), Fixed.e("他丂丁", -0.5), Fixed.e("他七丁", -30) } };
    var pr: Reranker.Proposer = .{ .ctx = &f, .make = &Fixed.make };
    try std.testing.expectEqual(@as(?usize, 4), try rr.chooseWithProposals(a, &list, &.{}, pr, "他一丁", io));
    try std.testing.expectEqual(@as(usize, 3), f.seen);
    try std.testing.expectEqual(@as(u64, 2), rr.stats.proposed);
    try std.testing.expectEqual(@as(u64, 1), rr.stats.proposed_changed);
    f.entries = f.entries[3..];
    try std.testing.expectEqual(@as(?usize, 1), try rr.chooseWithProposals(a, &list, &.{}, pr, "他一丁", io));
    // A pool of one: nothing is judged unless proposals may run alone; the same when `near` leaves only the commit.
    f.entries = &.{Fixed.e("他丂丁", -0.5)};
    try std.testing.expectEqual(@as(?usize, null), try rr.chooseWithProposals(a, list[0..1], &.{}, pr, "他一丁", io));
    pr.alone = &Fixed.yes;
    try std.testing.expectEqual(@as(?usize, 1), try rr.chooseWithProposals(a, list[0..1], &.{}, pr, "他一丁", io));
    rr.gate.near = 0.5;
    try std.testing.expectEqual(@as(?usize, 2), try rr.chooseWithProposals(a, &list, &.{}, pr, "他一丁", io));
    try std.testing.expectEqual(@as(u64, 2), rr.stats.proposed_alone);
}

test "rerank26 packed pass never offers a pronoun or variant swap (Part 53)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const S = struct {
        fn t(al: Allocator, x: []const u8, y: []const u8) !bool {
            return openSwap(try codepoints(al, x), try codepoints(al, y));
        }
    };
    try std.testing.expect(try S.t(a, "他在公司加班", "她在公司加班"));
    try std.testing.expect(try S.t(a, "他說你好", "牠說妳好"));
    try std.testing.expect(try S.t(a, "我了解你", "我瞭解妳"));
    try std.testing.expect(try S.t(a, "這次的比賽很精彩", "這次的比賽很精采"));
    try std.testing.expect(!try S.t(a, "他在公司", "你在公司")); // different classes
    try std.testing.expect(!try S.t(a, "他在公司", "她再公司")); // more than the pronoun
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const io = io_impl.io();
    const rr = try Reranker.create(gpa, try testModel(gpa, 7), 1, false);
    defer rr.destroy();
    rr.gate = .{ .w = 0, .stick = -1e9, .tau = -1e9, .packed_pass = true };
    const list = [_]Entry{
        .{ .text = "他一丁", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "她一丁", .score = -10.1, .repairs = 0, .unresolved = 0 },
        .{ .text = "他一七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    try std.testing.expectEqual(@as(?usize, 2), try rr.choose(a, &list, "他一丁", io));
    try std.testing.expectEqual(@as(?usize, null), try rr.choose(a, list[0..2], "他一丁", io));
}

/// "MSEX" bytes for tests: one point after `layer` layers.
fn testExit(a: Allocator, d: u32, layers: u32, layer: u32, w: f32, thr: f32, beta: f32) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "MSEX");
    for ([_]u32{ d, layers, 1, @bitCast(w), layer, @bitCast(thr) }) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try b.appendSlice(a, &b4);
    }
    for (0..d) |i| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @bitCast(if (i % 2 == 0) beta else -beta), .little);
        try b.appendSlice(a, &b4);
    }
    return b.items;
}

test "rerank26 early exits: file checks, stop and no-stop (Part 55)" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const v1 = try testModelDims(gpa, 29, 32, 64);
    defer gpa.free(v1);
    // Two layers: the test model's layer twice, so that an exit point exists.
    const one = try Base.TableT.parse(v1);
    var t = one;
    t.n_layers = 2;
    t.layers[1] = one.layers[0];
    const e = try Base.EvaluatorT.create(gpa, t);
    defer e.destroy();
    const base = [_]u16{ 3, 4, 5, 6 };
    const cands = [_]Base.EvaluatorT.PackedCand{ .{ .at = &.{1}, .ids = &.{6} }, .{ .at = &.{ 0, 3 }, .ids = &.{ 5, 7 } } };
    var full: [2]f64 = undefined;
    try std.testing.expect(e.scorePacked(t, &base, &cands, &full, 1, null, &.{}));
    var got: [2]f64 = undefined;
    // A margin nothing misses changes no bit; one nothing reaches stops the pass.
    const never = try Base.Exit.parse(gpa, try testExit(a, 32, 2, 1, 1, -1e30, 0.5), t);
    defer gpa.destroy(never);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &got, 1, never, &.{ 0, 0 }));
    try std.testing.expectEqualSlices(f64, &full, &got);
    const always = try Base.Exit.parse(gpa, try testExit(a, 32, 2, 1, 1, 1e30, 0.5), t);
    defer gpa.destroy(always);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &got, 1, always, &.{ 0, 0 }));
    try std.testing.expectEqual(-std.math.inf(f64), got[0]);
    try std.testing.expectEqual(-std.math.inf(f64), got[1]);
    // Dropping one candidate leaves the other's score bit-identical, whichever comes first.
    const zero = try Base.Exit.parse(gpa, try testExit(a, 32, 2, 1, 0, 5, 0.5), t);
    defer gpa.destroy(zero);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &got, 1, zero, &.{ 4, 6 }));
    try std.testing.expectEqual(-std.math.inf(f64), got[0]);
    try std.testing.expectEqual(full[1], got[1]);
    try std.testing.expect(e.scorePacked(t, &base, &cands, &got, 1, zero, &.{ 6, 4 }));
    try std.testing.expectEqual(full[0], got[0]);
    try std.testing.expectEqual(-std.math.inf(f64), got[1]);
    // Wrong sizes, layers and values are refused.
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, "MSEX", t));
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, try testExit(a, 16, 2, 1, 1, 0, 1), t));
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, try testExit(a, 32, 3, 1, 1, 0, 1), t));
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, try testExit(a, 32, 2, 2, 1, 0, 1), t));
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, try testExit(a, 32, 2, 1, 1, std.math.nan(f32), 1), t));
    try std.testing.expectError(error.BadExitModel, Base.Exit.parse(gpa, try testExit(a, 32, 2, 1, 1, 0, std.math.inf(f32)), t));
}

test "rerank26 toneless_skip applies only when has_toneless is true" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var io_impl: std.Io.Threaded = .init_single_threaded;
    const rr = try Reranker.create(gpa, try testModel(gpa, 89), 1, false);
    defer rr.destroy();
    const never_skip: SkipModel = .{ .mu = @splat(0), .sd = @splat(1), .w = @splat(0), .thr = 0.0 };
    const always_skip: SkipModel = .{ .mu = @splat(0), .sd = @splat(1), .w = @splat(0), .thr = 1.0 };
    rr.gate = .{ .w = 1e6, .stick = -1e9, .tau = -std.math.inf(f64), .skip = never_skip, .toneless_skip = always_skip };
    const list = [_]Entry{
        .{ .text = "一丁丂七", .score = -10, .repairs = 0, .unresolved = 0 },
        .{ .text = "一丁七七", .score = -11, .repairs = 0, .unresolved = 0 },
    };
    // Toneless commit uses toneless_skip (skips without scoring).
    try std.testing.expectEqual(@as(?usize, null), try rr.chooseWithProposalsFor(arena.allocator(), &list, &.{}, null, "一丁丂七", true, io_impl.io()));
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    try std.testing.expectEqual(@as(u64, 0), rr.stats.scored);
    // Fully toned commit uses skip (scores normally).
    _ = try rr.chooseWithProposalsFor(arena.allocator(), &list, &.{}, null, "一丁丂七", false, io_impl.io());
    try std.testing.expectEqual(@as(u64, 1), rr.stats.skipped);
    try std.testing.expectEqual(@as(u64, 1), rr.stats.scored);
}
