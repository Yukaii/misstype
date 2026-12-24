//! MSED v1: compact per-row int8 bidirectional ELECTRA discriminator reranker
//! (e.g., 12-layer d=256 ff=1024 pretrained Chinese ELECTRA discriminator,
//! pruned to Traditional/Taiwan characters).
//!
//! Pure Zig, zero external dependencies, deterministic, portable SIMD
//! (with `aarch64` runtime-detected `i8mm` (`smmla`) and `sdot` fast paths).
//! Batches all competing candidate windows into one flat token matrix so each
//! layer's weight matrix is read once across all candidates.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const has_aarch64_dotprod = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

const has_static_i8mm = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .i8mm);

const can_runtime_i8mm = builtin.cpu.arch == .aarch64 and builtin.os.tag == .macos;

var cached_i8mm: std.atomic.Value(u8) = std.atomic.Value(u8).init(0); // 0=unknown, 1=no, 2=yes

fn runtimeHasI8mm() bool {
    if (comptime has_static_i8mm) return true;
    if (comptime !can_runtime_i8mm) return false;
    const v = cached_i8mm.load(.monotonic);
    if (v != 0) return v == 2;
    var val: c_int = 0;
    var size: usize = @sizeOf(c_int);
    const rc = std.c.sysctlbyname("hw.optional.arm.FEAT_I8MM", &val, &size, null, 0);
    const ok = (rc == 0 and val != 0);
    cached_i8mm.store(if (ok) 2 else 1, .monotonic);
    return ok;
}

pub const cls_id: u16 = 0;
pub const sep_id: u16 = 1;
pub const unk_id: u16 = 2;

const header_len: usize = 36;
pub const max_pos: usize = 64;
pub const max_batch_toks: usize = 48;
pub const max_cands: usize = 8;
/// Upper bound on worker threads for one `scoreBatchThreads` call (the
/// caller's thread counts as one). Each extra thread owns one lazily
/// allocated `Scratch` (~0.35 MiB).
pub const max_threads: usize = 4;
/// Virtual stack per worker; only touched pages count toward the footprint.
/// glibc rejects small stacks (its minimum includes static TLS), so keep slack.
const thread_stack_size: usize = 1024 * 1024;
/// Threads only where libc pthreads exist; elsewhere (wasm) scoring is serial.
const can_thread = !builtin.single_threaded and builtin.link_libc and
    (builtin.os.tag == .macos or builtin.os.tag == .linux);
/// The MSED model and its kernels for given size limits (scratch and stack
/// buffers are sized by them). `Table` / `Evaluator` below are the shipped
/// small instance; `Base` (ELECTRA-base sizes) backs the Part 26 experimental
/// reranker and is only compiled when referenced.
pub fn Sized(comptime max_emb_dim: usize, comptime max_d: usize, comptime max_ff: usize, comptime ff4: bool) type {
    return struct {
        pub const lim_d = max_d;
        pub const lim_emb = max_emb_dim;
        pub const lim_ff = max_ff;
        const ff4_rows: usize = 64;
        /// Whether per-token tasks can run on the pool: the shipped instance never packs, and WebAssembly has no threads.
        const task_threads = ff4 and builtin.os.tag != .wasi;
        /// Part 36: set only on the thread running `scoreBatchRowSplit`; workers and other paths see null.
        threadlocal var row_par: ?*EvaluatorT.Pool = null;
        /// Part 38: set by a caller to abandon the scoring in progress (checked once per layer and chunk);
        /// results computed while it is set must be discarded. Process-wide for this instance.
        pub var cancel_requested: std.atomic.Value(bool) = .init(false);
        /// Part 59: workers started while this is set run at user-interactive QoS on macOS, like the input method's main
        /// thread that waits for them.
        pub var worker_interactive: bool = false;
        const qos_ext = struct {
            extern "c" fn pthread_set_qos_class_self_np(class: c_uint, relative: c_int) c_int;
        };
        const max_layers: usize = 12;

        pub const LayerOffsetsT = struct {
            w_qkv_q: usize,
            w_qkv_s: usize,
            b_qkv: usize,
            w_o_q: usize,
            w_o_s: usize,
            b_o: usize,
            ln1_w: usize,
            ln1_b: usize,
            w_f1_q: usize,
            w_f1_s: usize,
            b_f1: usize,
            w_f2_q: usize,
            w_f2_s: usize,
            b_f2: usize,
            ln2_w: usize,
            ln2_b: usize,
        };

        pub const TableT = struct {
            bytes: []const u8,
            vocab: usize,
            emb_dim: usize,
            d: usize,
            n_layers: usize,
            n_heads: usize,
            head_dim: usize,
            d_ff: usize,
            max_seq: usize,

            off_chars: usize,
            off_wemb_q: usize,
            off_wemb_s: usize,
            off_pemb: usize,
            off_eln_w: usize,
            off_eln_b: usize,
            off_eproj_q: usize,
            off_eproj_s: usize,
            off_eproj_b: usize,
            layers: [max_layers]LayerOffsetsT = undefined,
            off_head_q: usize,
            off_head_s: usize,
            off_head_b: usize,
            off_out_w: usize,
            off_out_b: usize,
            /// Part 35: FF weights are MSED v2 int4 blocks (codes + f16 ratios), dequantised per row block.
            ff4_blocks: bool = false,
            /// Part 77: version 3 = version 1 whose embeddings already have the model's width, stored without the identity
            /// projection (experimental instance only).
            no_eproj: bool = false,

            fn u32at(b: []const u8, off: usize) u32 {
                return std.mem.readInt(u32, b[off..][0..4], .little);
            }

            pub fn parse(b: []const u8) !TableT {
                return parseVersion(b, false);
            }

            /// Part 35: also accept MSED v2 in place (FF blocks stay int4); only for instances built with `ff4`.
            pub fn parseV2InPlace(b: []const u8) !TableT {
                if (comptime !ff4) return error.BadElectraModel;
                return parseVersion(b, true);
            }

            fn parseVersion(b: []const u8, allow_v2: bool) !TableT {
                if (b.len < header_len or !std.mem.eql(u8, b[0..4], "MSED")) return error.BadElectraModel;
                const version = u32at(b, 4);
                const no_eproj = ff4 and version == 3;
                if (version != 1 and !no_eproj and !(allow_v2 and version == 2)) return error.BadElectraModel;
                const v2 = version == 2;
                const vocab: usize = u32at(b, 8);
                const emb_dim: usize = u32at(b, 12);
                const d: usize = u32at(b, 16);
                const n_layers: usize = u32at(b, 20);
                const n_heads: usize = u32at(b, 24);
                const d_ff: usize = u32at(b, 28);
                const max_seq: usize = u32at(b, 32);

                if (vocab < 4 or vocab > 32768) return error.BadElectraModel;
                if (emb_dim == 0 or emb_dim > max_emb_dim or emb_dim % 16 != 0) return error.BadElectraModel;
                if (d == 0 or d > max_d or d % 16 != 0) return error.BadElectraModel;
                if (no_eproj and emb_dim != d) return error.BadElectraModel;
                if (n_layers == 0 or n_layers > max_layers) return error.BadElectraModel;
                if (n_heads == 0 or d % n_heads != 0) return error.BadElectraModel;
                if (d_ff == 0 or d_ff > max_ff or d_ff % 16 != 0) return error.BadElectraModel;
                if (max_seq < 4 or max_seq > max_pos) return error.BadElectraModel;

                var t: TableT = .{
                    .bytes = b,
                    .vocab = vocab,
                    .emb_dim = emb_dim,
                    .d = d,
                    .n_layers = n_layers,
                    .n_heads = n_heads,
                    .head_dim = d / n_heads,
                    .d_ff = d_ff,
                    .max_seq = max_seq,
                    .off_chars = 0,
                    .off_wemb_q = 0,
                    .off_wemb_s = 0,
                    .off_pemb = 0,
                    .off_eln_w = 0,
                    .off_eln_b = 0,
                    .off_eproj_q = 0,
                    .off_eproj_s = 0,
                    .off_eproj_b = 0,
                    .off_head_q = 0,
                    .off_head_s = 0,
                    .off_head_b = 0,
                    .off_out_w = 0,
                    .off_out_b = 0,
                };

                var pos: u64 = header_len;
                const advance = struct {
                    fn f(p: *u64, add: u64, lim: usize) !usize {
                        const start = p.*;
                        const end = start + add;
                        if (end > lim) return error.BadElectraModel;
                        p.* = end;
                        return @intCast(start);
                    }
                }.f;

                t.off_chars = try advance(&pos, @as(u64, vocab - 3) * 4, b.len);
                t.off_wemb_q = try advance(&pos, @as(u64, vocab) * emb_dim, b.len);
                t.off_wemb_s = try advance(&pos, @as(u64, vocab) * 4, b.len);
                t.off_pemb = try advance(&pos, @as(u64, max_seq) * emb_dim * 4, b.len);
                t.off_eln_w = try advance(&pos, @as(u64, emb_dim) * 4, b.len);
                t.off_eln_b = try advance(&pos, @as(u64, emb_dim) * 4, b.len);
                t.no_eproj = no_eproj;
                if (!no_eproj) {
                    t.off_eproj_q = try advance(&pos, @as(u64, d) * emb_dim, b.len);
                    t.off_eproj_s = try advance(&pos, @as(u64, d) * 4, b.len);
                    t.off_eproj_b = try advance(&pos, @as(u64, d) * 4, b.len);
                }

                for (0..n_layers) |l| {
                    var lo: LayerOffsetsT = undefined;
                    lo.w_qkv_q = try advance(&pos, @as(u64, 3 * d) * d, b.len);
                    lo.w_qkv_s = try advance(&pos, @as(u64, 3 * d) * 4, b.len);
                    lo.b_qkv = try advance(&pos, @as(u64, 3 * d) * 4, b.len);
                    lo.w_o_q = try advance(&pos, @as(u64, d) * d, b.len);
                    lo.w_o_s = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.b_o = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.ln1_w = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.ln1_b = try advance(&pos, @as(u64, d) * 4, b.len);
                    const ffq: u64 = if (v2) @as(u64, d_ff) * d / 2 + @as(u64, d_ff) * d / 32 * 2 else @as(u64, d_ff) * d;
                    if (v2 and (d % 32 != 0 or d_ff % 32 != 0)) return error.BadElectraModel;
                    lo.w_f1_q = try advance(&pos, ffq, b.len);
                    lo.w_f1_s = try advance(&pos, @as(u64, d_ff) * 4, b.len);
                    lo.b_f1 = try advance(&pos, @as(u64, d_ff) * 4, b.len);
                    lo.w_f2_q = try advance(&pos, ffq, b.len);
                    lo.w_f2_s = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.b_f2 = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.ln2_w = try advance(&pos, @as(u64, d) * 4, b.len);
                    lo.ln2_b = try advance(&pos, @as(u64, d) * 4, b.len);
                    t.layers[l] = lo;
                }

                t.off_head_q = try advance(&pos, @as(u64, d) * d, b.len);
                t.off_head_s = try advance(&pos, @as(u64, d) * 4, b.len);
                t.off_head_b = try advance(&pos, @as(u64, d) * 4, b.len);
                t.off_out_w = try advance(&pos, @as(u64, d) * 4, b.len);
                t.off_out_b = try advance(&pos, 4, b.len);

                if (pos != b.len) return error.BadElectraModel;
                if (v2) {
                    t.ff4_blocks = true;
                    // every group ratio must be finite (codes are not scanned: a stray 0 nibble is still in range)
                    for (0..n_layers) |l| {
                        for ([_]usize{ t.layers[l].w_f1_q, t.layers[l].w_f2_q }) |off| {
                            const r0 = off + d_ff * d / 2;
                            var i: usize = 0;
                            while (i < d_ff * d / 32) : (i += 1) {
                                const bits = std.mem.readInt(u16, b[r0 + i * 2 ..][0..2], .little);
                                if (bits & 0x7C00 == 0x7C00) return error.BadElectraModel;
                            }
                        }
                    }
                }
                return t;
            }

            pub fn rebase(self: TableT, old: []const u8, new: []const u8) TableT {
                std.debug.assert(old.len == new.len);
                var moved = self;
                const at = @intFromPtr(self.bytes.ptr) - @intFromPtr(old.ptr);
                moved.bytes = new[at..][0..self.bytes.len];
                return moved;
            }

            inline fn i8Slice(self: TableT, off: usize, len: usize) []const i8 {
                const ptr: [*]const i8 = @ptrCast(self.bytes.ptr + off);
                return ptr[0..len];
            }

            inline fn f32At(self: TableT, off: usize, idx: usize) f32 {
                return @bitCast(u32at(self.bytes, off + idx * 4));
            }

            fn readF32Slice(self: TableT, off: usize, dst: []f32) void {
                if (comptime builtin.cpu.arch.endian() == .little) {
                    @memcpy(std.mem.sliceAsBytes(dst), self.bytes[off .. off + dst.len * 4]);
                } else {
                    for (dst, 0..) |*v, i| v.* = self.f32At(off, i);
                }
            }
        };

        pub const EvaluatorT = struct {
            const cp_slots: usize = 16384; // > 2.5x vocab (6144)
            const CpEntry = struct { cp: u32 = 0, id: u16 = unk_id };
            const Scratch = struct {
                x_buf: [max_batch_toks][max_d]f32,
                x_q: [max_batch_toks][max_d]i8,
                attn_out: [max_batch_toks][max_d]f32,
                qkv_or_ff: extern union {
                    qkv: [max_batch_toks][3 * max_d]f32,
                    ff: [max_batch_toks][max_ff]f32,
                },
                ff_q: [max_batch_toks][max_ff]i8,
                xp: [max_batch_toks / 2][2 * max_ff]i8,
                /// Part 35: one dequantised 64-row FF block (empty unless `ff4`).
                w_tile: [if (ff4) ff4_rows * max_ff else 0]i8 align(16),
            };

            gpa: Allocator,
            cp_map: []CpEntry,
            scratch: ?*Scratch = null,
            /// Part 70: what the last `scorePacked` left of its sentence for `scoreMore` (null = not kept).
            kept: ?*Kept = null,
            /// Part 72: tokens times layers of all packed passes so far, a cost that outside load cannot change.
            work: u64 = 0,
            /// Scratch for the extra threads of `scoreBatchThreads` (index t-1).
            extra: [max_threads - 1]?*Scratch = @splat(null),
            /// Persistent workers (Part 26), null unless `startPool` ran.
            pool: ?*Pool = null,
            memo: Memo = .{},
            /// Part 60: `scorePacked` scores each distinct run of replaced characters once and gives a candidate the sum
            /// of its runs. Same scores for candidates with one run; the others lose the interaction between runs.
            share_spans: bool = false,

            /// Part 59: the last batch given to `remember`, compared token by token.
            const Memo = struct {
                n: usize = 0,
                lens: [max_cands]usize = undefined,
                ids: [max_batch_toks]u16 = undefined,
                scores: [max_cands]f64 = undefined,
            };

            /// Copies the remembered scores to `out` when `cands` are exactly the remembered batch.
            pub fn recall(self: *const EvaluatorT, cands: []const []const u16, out: []f64) bool {
                const m = &self.memo;
                if (m.n == 0 or m.n != cands.len) return false;
                var at: usize = 0;
                for (cands, m.lens[0..m.n]) |c, len| {
                    if (c.len != len or !std.mem.eql(u16, c, m.ids[at..][0..len])) return false;
                    at += len;
                }
                @memcpy(out, m.scores[0..m.n]);
                return true;
            }

            pub fn remember(self: *EvaluatorT, cands: []const []const u16, scores: []const f64) void {
                self.memo.n = 0;
                if (cands.len > max_cands) return;
                var at: usize = 0;
                for (cands, 0..) |c, i| {
                    if (at + c.len > max_batch_toks) return;
                    @memcpy(self.memo.ids[at..][0..c.len], c);
                    self.memo.lens[i] = c.len;
                    self.memo.scores[i] = scores[i];
                    at += c.len;
                }
                self.memo.n = cands.len;
            }

            pub fn create(gpa: Allocator, table: TableT) !*EvaluatorT {
                const self = try gpa.create(EvaluatorT);
                errdefer gpa.destroy(self);
                const cp_map = try gpa.alloc(CpEntry, cp_slots);
                errdefer gpa.free(cp_map);
                @memset(cp_map, .{});
                for (0..table.vocab - 3) |i| {
                    const cp = TableT.u32at(table.bytes, table.off_chars + i * 4);
                    var slot: usize = @intCast((cp *% 2654435761) & (cp_slots - 1));
                    while (cp_map[slot].cp != 0) slot = (slot + 1) & (cp_slots - 1);
                    cp_map[slot] = .{ .cp = cp, .id = @intCast(i + 3) };
                }
                self.* = .{ .gpa = gpa, .cp_map = cp_map, .scratch = null };
                return self;
            }

            pub fn destroy(self: *EvaluatorT) void {
                if (comptime ff4) if (self.kept) |k| self.gpa.destroy(k);
                self.stopPool();
                if (self.scratch) |s| self.gpa.destroy(s);
                for (self.extra) |e| if (e) |s| self.gpa.destroy(s);
                self.gpa.free(self.cp_map);
                self.gpa.destroy(self);
            }

            pub fn tokenId(self: *const EvaluatorT, cp: u32) u16 {
                var slot: usize = @intCast((cp *% 2654435761) & (cp_slots - 1));
                while (true) {
                    const e = self.cp_map[slot];
                    if (e.cp == cp) return e.id;
                    if (e.cp == 0) return unk_id;
                    slot = (slot + 1) & (cp_slots - 1);
                }
            }

            /// Encode UTF-8 string into codepoint token IDs (without [CLS]/[SEP]).
            pub fn encodeUtf8(self: *const EvaluatorT, text: []const u8, out: []u16) usize {
                var n: usize = 0;
                var i: usize = 0;
                while (i < text.len and n < out.len) {
                    const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch {
                        i += 1;
                        continue;
                    };
                    if (i + seq > text.len) break;
                    const cp = std.unicode.utf8Decode(text[i..][0..seq]) catch {
                        i += seq;
                        continue;
                    };
                    out[n] = self.tokenId(cp);
                    n += 1;
                    i += seq;
                }
                return n;
            }

            /// Score a batch of candidate token sequences (each WITHOUT [CLS]/[SEP]).
            /// Returns `out_scores[c] = sum_{i in content} (-logit_i)` (higher = more natural).
            /// All candidates whose concatenated [CLS]+toks+[SEP] fit within `max_batch_toks`
            /// are batched in a single pass through all layers; larger batches chunk cleanly.
            pub fn scoreBatch(
                self: *EvaluatorT,
                table: TableT,
                cands: []const []const u16,
                out_scores: []f64,
            ) void {
                std.debug.assert(cands.len == out_scores.len);
                const scr = self.scratch orelse blk: {
                    const p = self.gpa.create(Scratch) catch {
                        @memset(out_scores, 0);
                        return;
                    };
                    self.scratch = p;
                    break :blk p;
                };
                scoreSerial(table, scr, cands, out_scores);
            }

            /// Longest sequence `tokenLogits` scores in one pass.
            pub const max_logit_tokens: usize = max_batch_toks - 2;

            /// Per-token discriminator logits of one sequence (WITHOUT [CLS]/[SEP]),
            /// `seq.len <= max_logit_tokens`; higher means "looks replaced". False
            /// when no scratch can be allocated.
            pub fn tokenLogits(self: *EvaluatorT, table: TableT, seq: []const u16, out: []f32) bool {
                std.debug.assert(seq.len <= max_logit_tokens and out.len >= seq.len and seq.len + 2 <= table.max_seq);
                const scr = self.scratch orelse blk: {
                    const p = self.gpa.create(Scratch) catch return false;
                    self.scratch = p;
                    break :blk p;
                };
                var score: [1]f64 = undefined;
                scoreChunkLogits(table, scr, &.{seq}, &score, runtimeHasI8mm(), out[0..seq.len], null);
                return true;
            }

            /// `scoreBatch` split over up to `threads` threads (the caller's included):
            /// contiguous candidate groups balanced by token count. A candidate's score
            /// depends only on its own tokens (attention, activation quantization and
            /// every GEMM row are per candidate / per token), so the scores are
            /// bit-identical to `scoreBatch`. Falls back to serial scoring on
            /// targets without libc pthreads (wasm), when a scratch cannot be allocated,
            /// or when a thread cannot be started (that group then runs on the caller's
            /// thread).
            pub fn scoreBatchThreads(
                self: *EvaluatorT,
                table: TableT,
                cands: []const []const u16,
                out_scores: []f64,
                threads: usize,
            ) void {
                const n_groups = @min(@min(threads, max_threads), cands.len);
                if (comptime !can_thread) return self.scoreBatch(table, cands, out_scores);
                if (n_groups < 2) return self.scoreBatch(table, cands, out_scores);
                const scr0 = self.scratch orelse blk: {
                    const p = self.gpa.create(Scratch) catch return self.scoreBatch(table, cands, out_scores);
                    self.scratch = p;
                    break :blk p;
                };
                var scrs: [max_threads]*Scratch = undefined;
                scrs[0] = scr0;
                var groups: usize = 1;
                while (groups < n_groups) : (groups += 1) {
                    const e = self.extra[groups - 1] orelse blk: {
                        const p = self.gpa.create(Scratch) catch break;
                        self.extra[groups - 1] = p;
                        break :blk p;
                    };
                    scrs[groups] = e;
                }
                if (groups < 2) return scoreSerial(table, scr0, cands, out_scores);

                // Contiguous groups with roughly equal token counts.
                var total: usize = 0;
                for (cands) |c| total += @min(c.len, table.max_seq - 2) + 2;
                var bounds: [max_threads + 1]usize = undefined;
                bounds[0] = 0;
                var acc: usize = 0;
                var g: usize = 1;
                for (cands, 0..) |c, i| {
                    acc += @min(c.len, table.max_seq - 2) + 2;
                    if (g < groups and acc * groups >= total * g and cands.len - (i + 1) >= groups - g) {
                        bounds[g] = i + 1;
                        g += 1;
                    }
                }
                while (g < groups) : (g += 1) bounds[g] = cands.len - (groups - g);
                bounds[groups] = cands.len;

                if (self.pool) |p| if (p.started + 1 >= groups) return p.run(table, scr0, cands, out_scores, bounds[0 .. groups + 1]);
                // pthreads directly: std.Thread.spawn treats EINVAL as unreachable, and
                // a failed spawn here must only cost speed (the group runs inline).
                var jobs: [max_threads]Job = undefined;
                var handles: [max_threads]?std.c.pthread_t = @splat(null);
                var attr: std.c.pthread_attr_t = undefined;
                const have_attr = std.c.pthread_attr_init(&attr) == .SUCCESS;
                defer if (have_attr) {
                    _ = std.c.pthread_attr_destroy(&attr);
                };
                if (have_attr) _ = std.c.pthread_attr_setstacksize(&attr, thread_stack_size);
                for (1..groups) |t| {
                    const lo = bounds[t];
                    const hi = bounds[t + 1];
                    if (lo >= hi) continue;
                    jobs[t] = .{ .table = table, .scr = scrs[t], .cands = cands[lo..hi], .out = out_scores[lo..hi] };
                    var h: std.c.pthread_t = undefined;
                    if (std.c.pthread_create(&h, if (have_attr) &attr else null, Job.entry, &jobs[t]) == .SUCCESS) handles[t] = h;
                }
                if (bounds[1] > 0) scoreSerial(table, scr0, cands[0..bounds[1]], out_scores[0..bounds[1]]);
                for (1..groups) |t| {
                    if (handles[t]) |h| {
                        _ = std.c.pthread_join(h, null);
                    } else if (bounds[t] < bounds[t + 1]) {
                        scoreSerial(table, scr0, cands[bounds[t]..bounds[t + 1]], out_scores[bounds[t]..bounds[t + 1]]);
                    }
                }
            }

            /// Persistent workers for `scoreBatchThreads` (Part 26; only after
            /// `startPool`). Workers park on a condition variable, so an idle
            /// pool costs no CPU; a call hands groups 1.. to workers, runs group
            /// 0 itself and waits. Same groups and kernels as the spawning path,
            /// so scores stay bit-identical to `scoreBatch`.
            const Pool = struct {
                mutex: std.c.pthread_mutex_t = .{},
                work: std.c.pthread_cond_t = .{},
                done: std.c.pthread_cond_t = .{},
                handles: [max_threads - 1]std.c.pthread_t = undefined,
                args: [max_threads - 1]Arg = undefined,
                jobs: [max_threads - 1]Job = undefined,
                has_job: [max_threads - 1]bool = @splat(false),
                started: usize = 0,
                gen: u64 = 0,
                pending: usize = 0,
                stop: bool = false,
                interactive: bool = false,

                const Arg = struct {
                    pool: *Pool,
                    index: usize,
                    scratch: *Scratch,
                    fn scr(a: Arg) *Scratch {
                        return a.scratch;
                    }
                };

                fn main(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
                    const wa: *Arg = @ptrCast(@alignCast(arg.?));
                    const p = wa.pool;
                    const i = wa.index;
                    if (comptime builtin.os.tag == .macos) if (p.interactive) {
                        _ = qos_ext.pthread_set_qos_class_self_np(0x21, 0); // QOS_CLASS_USER_INTERACTIVE
                    };
                    var seen: u64 = 0;
                    _ = std.c.pthread_mutex_lock(&p.mutex);
                    while (true) {
                        while (!p.stop and p.gen == seen) _ = std.c.pthread_cond_wait(&p.work, &p.mutex);
                        if (p.stop) break;
                        seen = p.gen;
                        if (!p.has_job[i]) continue;
                        const job = p.jobs[i];
                        _ = std.c.pthread_mutex_unlock(&p.mutex);
                        if (job.rows) |rt| rt.func(rt.ctx, rt.lo, rt.hi, wa.scratch.w_tile[0..]) else scoreSerial(job.table, job.scr, job.cands, job.out);
                        _ = std.c.pthread_mutex_lock(&p.mutex);
                        p.has_job[i] = false;
                        p.pending -= 1;
                        if (p.pending == 0) _ = std.c.pthread_cond_signal(&p.done);
                    }
                    _ = std.c.pthread_mutex_unlock(&p.mutex);
                    return null;
                }

                /// Part 36: rows [0, m) in `step`-row blocks over the caller and the workers (contiguous
                /// block ranges); `tile0` is the caller's tile. Same per-element arithmetic as serial.
                fn parRows(p: *Pool, func: *const fn (*const anyopaque, usize, usize, []i8) void, ctx: *const anyopaque, m: usize, step: usize, tile0: []i8) void {
                    // Dynamic: every participant takes `step`-row blocks from a shared counter, so slower
                    // (efficiency) cores take fewer blocks. Each block is computed exactly as in the serial loop.
                    const nb = (m + step - 1) / step;
                    var dyn: Dyn = .{ .func = func, .ctx = ctx, .m = m, .step = step, .nb = nb };
                    const helpers = @min(p.started, nb -| 1);
                    _ = std.c.pthread_mutex_lock(&p.mutex);
                    for (0..helpers) |t| {
                        p.jobs[t] = .{ .table = undefined, .scr = undefined, .cands = &.{}, .out = &.{}, .rows = .{ .func = Dyn.run, .ctx = &dyn, .lo = 0, .hi = 0 } };
                        p.has_job[t] = true;
                        p.pending += 1;
                    }
                    p.gen += 1;
                    _ = std.c.pthread_cond_broadcast(&p.work);
                    _ = std.c.pthread_mutex_unlock(&p.mutex);
                    Dyn.run(&dyn, 0, 0, tile0);
                    _ = std.c.pthread_mutex_lock(&p.mutex);
                    while (p.pending > 0) _ = std.c.pthread_cond_wait(&p.done, &p.mutex);
                    _ = std.c.pthread_mutex_unlock(&p.mutex);
                }

                const Dyn = struct {
                    func: *const fn (*const anyopaque, usize, usize, []i8) void,
                    ctx: *const anyopaque,
                    m: usize,
                    step: usize,
                    nb: usize,
                    next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
                    fn run(cp: *const anyopaque, _: usize, _: usize, tile: []i8) void {
                        const d: *@This() = @ptrCast(@alignCast(@constCast(cp)));
                        while (true) {
                            const b = d.next.fetchAdd(1, .monotonic);
                            if (b >= d.nb) break;
                            d.func(d.ctx, b * d.step, @min(d.m, (b + 1) * d.step), tile);
                        }
                    }
                };

                fn run(p: *Pool, table: TableT, scr0: *Scratch, cands: []const []const u16, out: []f64, bounds: []const usize) void {
                    const groups = bounds.len - 1;
                    _ = std.c.pthread_mutex_lock(&p.mutex);
                    for (1..groups) |t| {
                        const lo = bounds[t];
                        const hi = bounds[t + 1];
                        if (lo >= hi) continue;
                        p.jobs[t - 1] = .{ .table = table, .scr = p.args[t - 1].scr(), .cands = cands[lo..hi], .out = out[lo..hi] };
                        p.has_job[t - 1] = true;
                        p.pending += 1;
                    }
                    p.gen += 1;
                    _ = std.c.pthread_cond_broadcast(&p.work);
                    _ = std.c.pthread_mutex_unlock(&p.mutex);
                    if (bounds[1] > 0) scoreSerial(table, scr0, cands[0..bounds[1]], out[0..bounds[1]]);
                    _ = std.c.pthread_mutex_lock(&p.mutex);
                    while (p.pending > 0) _ = std.c.pthread_cond_wait(&p.done, &p.mutex);
                    _ = std.c.pthread_mutex_unlock(&p.mutex);
                }
            };

            /// Start up to `threads - 1` parked workers with their scratch.
            /// Returns how many run (0: none, scoring stays as before; a
            /// failed allocation or thread start only costs speed).
            pub fn startPool(self: *EvaluatorT, threads: usize) usize {
                return self.startPoolWithQoS(threads, worker_interactive);
            }

            pub fn startPoolWithQoS(self: *EvaluatorT, threads: usize, interactive: bool) usize {
                if (comptime !can_thread) return 0;
                if (self.pool) |p| return p.started;
                const want = @min(threads, max_threads) -| 1;
                if (want == 0) return 0;
                const p = self.gpa.create(Pool) catch return 0;
                p.* = .{ .interactive = interactive };
                var attr: std.c.pthread_attr_t = undefined;
                const have_attr = std.c.pthread_attr_init(&attr) == .SUCCESS;
                defer if (have_attr) {
                    _ = std.c.pthread_attr_destroy(&attr);
                };
                if (have_attr) _ = std.c.pthread_attr_setstacksize(&attr, thread_stack_size);
                for (0..want) |t| {
                    const scr = self.extra[t] orelse blk: {
                        const q = self.gpa.create(Scratch) catch break;
                        self.extra[t] = q;
                        break :blk q;
                    };
                    p.args[t] = .{ .pool = p, .index = t, .scratch = scr };
                    if (std.c.pthread_create(&p.handles[t], if (have_attr) &attr else null, Pool.main, &p.args[t]) != .SUCCESS) break;
                    p.started += 1;
                }
                if (p.started == 0) {
                    self.gpa.destroy(p);
                    return 0;
                }
                self.pool = p;
                return p.started;
            }

            /// Stop and join the workers (no-op without a pool).
            pub fn stopPool(self: *EvaluatorT) void {
                if (comptime !can_thread) return;
                const p = self.pool orelse return;
                _ = std.c.pthread_mutex_lock(&p.mutex);
                p.stop = true;
                _ = std.c.pthread_cond_broadcast(&p.work);
                _ = std.c.pthread_mutex_unlock(&p.mutex);
                for (p.handles[0..p.started]) |h| _ = std.c.pthread_join(h, null);
                _ = std.c.pthread_cond_destroy(&p.work);
                _ = std.c.pthread_cond_destroy(&p.done);
                _ = std.c.pthread_mutex_destroy(&p.mutex);
                self.gpa.destroy(p);
                self.pool = null;
            }

            const RowTask = struct {
                func: *const fn (ctx: *const anyopaque, lo: usize, hi: usize, tile: []i8) void,
                ctx: *const anyopaque,
                lo: usize,
                hi: usize,
            };

            const Job = struct {
                table: TableT,
                scr: *Scratch,
                cands: []const []const u16,
                out: []f64,
                /// Part 36: a slice of one GEMM's rows instead of whole candidates.
                rows: ?RowTask = null,
                fn entry(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
                    const j: *Job = @ptrCast(@alignCast(arg.?));
                    scoreSerial(j.table, j.scr, j.cands, j.out);
                    return null;
                }
            };

            /// Part 36: the whole batch on the caller's thread in 48-token chunks, every GEMM's rows split over the
            /// persistent workers (each weight block read, and for MSED v2 dequantised, once per chunk). Scores are
            /// bit-identical to `scoreBatch`. Without a pool: `scoreBatchThreads`.
            pub fn scoreBatchRowSplit(self: *EvaluatorT, table: TableT, cands: []const []const u16, out_scores: []f64, threads: usize) void {
                const p = self.pool orelse return self.scoreBatchThreads(table, cands, out_scores, threads);
                const scr0 = self.scratch orelse blk: {
                    const q = self.gpa.create(Scratch) catch return self.scoreBatchThreads(table, cands, out_scores, threads);
                    self.scratch = q;
                    break :blk q;
                };
                row_par = p;
                defer row_par = null;
                scoreSerial(table, scr0, cands, out_scores);
            }

            /// Part 70: keys and values of every layer and the logits of a base sentence, valid while `ready`.
            pub const Kept = struct {
                kv: [max_layers][max_packed_base + 2][2 * max_d]f32 = undefined,
                logits: [max_packed_base + 2]f32 = undefined,
                /// Part 72: the exit probes' reading of every token, per exit point (with `exit`).
                probe: [Exit.max_points][max_packed_base + 2]f32 = undefined,
                /// Tokens including [CLS] and [SEP].
                sent: usize = 0,
                ready: bool = false,
            };

            /// Keep the sentence of every later `scorePacked` (about 2.7 MiB, allocated here).
            pub fn keepSentence(self: *EvaluatorT) !void {
                if (self.kept != null) return;
                self.kept = try self.gpa.create(Kept);
                self.kept.?.ready = false;
            }

            /// Part 70: single-character candidates against the sentence `scorePacked` just kept, at the cost of their own
            /// tokens only. Scores equal those of `scorePacked` bit for bit (sentence tokens never see candidates).
            /// False when no sentence is kept. With `exit` (the one of that pass) hopeless candidates leave early and get -inf.
            pub fn scoreMore(self: *EvaluatorT, table: TableT, cands: []const PackedCand, out: []f64, threads: usize, exit: ?*const Exit, bonus: []const f64) bool {
                comptime std.debug.assert(ff4);
                const k = self.kept orelse return false;
                const scr = self.scratch orelse return false;
                if (!k.ready) return false;
                if (threads > 1) row_par = self.pool;
                defer row_par = null;
                var c: usize = 0;
                while (c < cands.len) {
                    const m = @min(cands.len - c, max_batch_toks - k.sent);
                    var p: Plan = .{ .from = k, .exit = exit, .bonus = if (exit == null) &.{} else bonus[c..][0..m] };
                    for (cands[c..][0..m], 0..) |x, i| {
                        std.debug.assert(x.at.len == 1 and x.at[0] + 2 < k.sent);
                        const row = k.sent + i;
                        var nk: usize = 0;
                        for (0..k.sent) |t| if (t != x.at[0] + 1) {
                            p.keys[row][nk] = @intCast(t);
                            nk += 1;
                        };
                        p.keys[row][nk] = @intCast(row);
                        p.n_keys[row] = @intCast(nk + 1);
                        p.slot[i] = @intCast(i);
                        p.add(x.ids[0], @as(usize, x.at[0]) + 1);
                    }
                    scoreChunkLogits(table, scr, &.{}, &.{}, runtimeHasI8mm(), null, &p);
                    self.work += p.work;
                    if (cancel_requested.load(.monotonic)) return false;
                    @memset(out[c..][0..m], -std.math.inf(f64));
                    for (p.slot[0..p.n], 0..) |i, t| out[c + i] = @as(f64, k.logits[cands[c + i].at[0] + 1]) - p.logits[t];
                    c += m;
                }
                return true;
            }

            /// Part 53: one candidate of `scorePacked`: the tokens that replace the base sentence's at `at` (0-based).
            pub const PackedCand = struct { at: []const u16, ids: []const u16 };
            /// Tokens a base sentence may hold in `scorePacked` (leaves room for candidates in every chunk).
            pub const max_packed_base: usize = 36;
            pub const max_packed_diff: usize = max_batch_toks - max_packed_base - 2;

            /// Part 53 (experimental instance only): every candidate against `base` in one pass that holds the sentence
            /// once. `out[c]` = sum over the replaced positions of logit(base token) - logit(candidate token), higher =
            /// the candidate is more natural. Needs a model trained for this input. When the candidates do not fit in
            /// one chunk the sentence is repeated; scores do not depend on the split. False (out untouched) when no
            /// scratch can be allocated; zeros after a cancellation. With `exit`, `bonus[c]` is what the caller's rule adds to
            /// `w * score`; dropped candidates get -inf.
            pub fn scorePacked(self: *EvaluatorT, table: TableT, base: []const u16, cands: []const PackedCand, out: []f64, threads: usize, exit: ?*const Exit, bonus: []const f64) bool {
                comptime std.debug.assert(ff4);
                std.debug.assert(cands.len == out.len and base.len <= max_packed_base and base.len + 2 <= table.max_seq);
                const scr = self.scratch orelse blk: {
                    const q = self.gpa.create(Scratch) catch return false;
                    self.scratch = q;
                    break :blk q;
                };
                if (threads > 1) row_par = self.pool;
                defer row_par = null;
                const sent = base.len + 2;
                if (self.kept) |k| {
                    k.ready = false;
                    k.sent = sent;
                }
                var c: usize = 0;
                // With a sentence to keep, no candidate still means one pass.
                var more = cands.len > 0 or self.kept != null;
                while (more) {
                    defer more = c < cands.len;
                    var p: Plan = .{ .save = if (c == 0) self.kept else null };
                    p.add(cls_id, 0);
                    for (base, 1..) |id, k| p.add(id, k);
                    p.add(sep_id, sent - 1);
                    for (0..sent) |t| {
                        for (0..sent) |k| p.keys[t][k] = @intCast(k);
                        p.n_keys[t] = @intCast(sent);
                    }
                    const first = c;
                    while (c < cands.len and c - first < max_batch_toks) : (c += 1) {
                        std.debug.assert(cands[c].at.len == cands[c].ids.len and cands[c].at.len <= max_packed_diff);
                        if (!p.addCand(c - first, cands[c], sent, self.share_spans)) break;
                    }
                    if (exit) |e| {
                        p.exit = e;
                        p.n_cands = c - first;
                        p.bonus = bonus[first..c];
                    }
                    scoreChunkLogits(table, scr, &.{}, &.{}, runtimeHasI8mm(), null, &p);
                    self.work += p.work;
                    if (cancel_requested.load(.monotonic)) {
                        @memset(out, 0);
                        if (self.kept) |k| k.ready = false;
                        return true;
                    }
                    for (out[first..c], 0..) |*o, k| {
                        if (p.dropped[k]) {
                            o.* = -std.math.inf(f64);
                            continue;
                        }
                        var sum: f64 = 0;
                        for (p.of[k][0..p.n_of[k]]) |u| {
                            const x = p.units[u];
                            for (x.at, x.tok..) |at, t| sum += @as(f64, p.logits[p.slot[at + 1]]) - p.logits[p.slot[t]];
                        }
                        o.* = sum;
                    }
                }
                return true;
            }

            fn scoreSerial(table: TableT, scr: *Scratch, cands: []const []const u16, out_scores: []f64) void {
                var c_start: usize = 0;
                while (c_start < cands.len) {
                    var c_end: usize = c_start;
                    var total_toks: usize = 0;
                    while (c_end < cands.len) {
                        const len_c = @min(cands[c_end].len, table.max_seq - 2) + 2;
                        if (c_end > c_start and total_toks + len_c > max_batch_toks) break;
                        total_toks += len_c;
                        c_end += 1;
                        if (total_toks >= max_batch_toks) break;
                    }
                    scoreChunk(table, scr, cands[c_start..c_end], out_scores[c_start..c_end], runtimeHasI8mm());
                    c_start = c_end;
                }
            }
        };

        fn scoreChunk(table: TableT, scr: *EvaluatorT.Scratch, cands: []const []const u16, out_scores: []f64, use_i8mm: bool) void {
            scoreChunkLogits(table, scr, cands, out_scores, use_i8mm, null, null);
        }

        /// GELU and int8 activations of FFN tokens [lo, hi).
        const Activation = struct {
            x: *[max_batch_toks][max_ff]f32,
            q: *[max_batch_toks][max_ff]i8,
            sc: *[max_batch_toks]f32,
            d_ff: usize,
            fn run(cp: *const anyopaque, lo: usize, hi: usize, _: []i8) void {
                const c: *const @This() = @ptrCast(@alignCast(cp));
                for (lo..hi) |t| {
                    geluInPlace(c.x[t][0..c.d_ff]);
                    c.sc[t] = quantizeAct(c.x[t][0..c.d_ff], c.q[t][0..c.d_ff]);
                }
            }
        };

        /// Part 53 attention of a packed chunk for tokens [lo, hi), then their int8 activations (Part 59: a worker task;
        /// each token reads the shared QKV and writes only its own row).
        const PlanAttention = struct {
            p: *const Plan,
            qkv: *const [max_batch_toks][3 * max_d]f32,
            out: *[max_batch_toks][max_d]f32,
            x_q: *[max_batch_toks][max_d]i8,
            x_sc: *[max_batch_toks]f32,
            d: usize,
            n_heads: usize,
            scale: f32,
            /// The tokens to compute, in output order.
            rows: []const u8,

            fn run(cp: *const anyopaque, lo: usize, hi: usize, _: []i8) void {
                const c: *const @This() = @ptrCast(@alignCast(cp));
                const d = c.d;
                const head_dim = d / c.n_heads;
                var w_buf: [max_batch_toks]f32 = undefined;
                for (lo..hi) |to| {
                    const qi = c.rows[to];
                    const keys = c.p.keys[qi][0..c.p.n_keys[qi]];
                    for (0..c.n_heads) |h| {
                        const h_off = h * head_dim;
                        const q_vec = c.qkv[qi][h_off..][0..head_dim];
                        var max_sc: f32 = -std.math.inf(f32);
                        for (keys, 0..) |k, ki| {
                            const sc = dotF32(q_vec, c.qkv[k][d + h_off ..][0..head_dim]) * c.scale;
                            w_buf[ki] = sc;
                            if (sc > max_sc) max_sc = sc;
                        }
                        var sum_exp: f32 = 0;
                        for (w_buf[0..keys.len]) |*w| {
                            w.* = fastExpNegF32(max_sc - w.*);
                            sum_exp += w.*;
                        }
                        const inv_sum: f32 = 1.0 / sum_exp;
                        const out_h = c.out[to][h_off..][0..head_dim];
                        @memset(out_h, 0);
                        for (keys, 0..) |k, ki| axpyF32(out_h, c.qkv[k][2 * d + h_off ..][0..head_dim], w_buf[ki] * inv_sum);
                    }
                    c.x_sc[to] = quantizeAct(c.out[to][0..d], c.x_q[to][0..d]);
                }
            }
        };

        /// Part 55: early exits of the packed pass. After `layer` layers a linear probe predicts each candidate's score
        /// from (base state - candidate state) summed over its positions; when `bonus + w * prediction` stays below
        /// `thr` the candidate leaves the pass; when none is left the rest of the layers is skipped.
        pub const Exit = struct {
            pub const max_points: usize = 8;
            pub const Point = struct { layer: usize, thr: f64, beta: [max_d]f32 };
            w: f64,
            n: usize,
            at: [max_points]Point,
            slack: f64 = 0,
            /// Part 71, with a kept sentence: probes (same layers, `w` unused) of how suspicious a character will look at
            /// the end. When no candidate is left the sentence goes on alone if some character reads `thr` or more.
            sus: ?*const Exit = null,

            /// "MSEX", u32 d, u32 model layers, u32 points, f32 w; per point u32 layer, f32 thr, d x f32 (little endian).
            pub fn parse(gpa: Allocator, b: []const u8, table: TableT) !*Exit {
                if (b.len < 20 or !std.mem.eql(u8, b[0..4], "MSEX")) return error.BadExitModel;
                const d = std.mem.readInt(u32, b[4..8], .little);
                const n = std.mem.readInt(u32, b[12..16], .little);
                if (d != table.d or std.mem.readInt(u32, b[8..12], .little) != table.n_layers) return error.BadExitModel;
                if (n == 0 or n > max_points or b.len != 20 + n * (8 + @as(usize, d) * 4)) return error.BadExitModel;
                const e = try gpa.create(Exit);
                errdefer gpa.destroy(e);
                e.w = readF32LE(b[16..], 0);
                e.n = n;
                e.slack = 0;
                e.sus = null;
                if (!std.math.isFinite(e.w)) return error.BadExitModel;
                var last: usize = 0;
                for (e.at[0..n], 0..) |*pt, i| {
                    const q = b[20 + i * (8 + @as(usize, d) * 4) ..];
                    pt.layer = std.mem.readInt(u32, q[0..4], .little);
                    pt.thr = readF32LE(q[4..], 0);
                    if (pt.layer <= last or pt.layer >= table.n_layers or !std.math.isFinite(pt.thr)) return error.BadExitModel;
                    last = pt.layer;
                    for (pt.beta[0..d], 0..) |*v, j| {
                        v.* = readF32LE(q[8..], j);
                        if (!std.math.isFinite(v.*)) return error.BadExitModel;
                    }
                }
                return e;
            }
        };

        /// Part 53: one packed chunk. Tokens 0..sent are the base sentence ([CLS] .. [SEP]); every later token is one
        /// replaced character of a candidate at its sentence position. `keys[t][0..n_keys[t]]` lists what token t attends
        /// to: sentence tokens see the sentence only, so their states do not depend on the candidates.
        const Plan = struct {
            ids: [max_batch_toks]u16 = undefined,
            pos: [max_batch_toks]u16 = undefined,
            n: usize = 0,
            keys: [max_batch_toks][max_batch_toks]u8 = undefined,
            n_keys: [max_batch_toks]u8 = undefined,
            logits: [max_batch_toks]f32 = undefined,
            /// Where each token's logit is (`keepScored`).
            slot: [max_batch_toks]u8 = undefined,
            /// Part 55: where the pass may stop, and what each candidate brings to the rule before its score.
            exit: ?*const Exit = null,
            n_cands: usize = 0,
            bonus: []const f64 = &.{},
            dropped: [max_batch_toks]bool = @splat(false),
            /// Part 60: replaced tokens that see each other, in token order after the sentence, and the units of each
            /// candidate (one per candidate unless runs are shared).
            units: [max_batch_toks]Unit = undefined,
            n_units: usize = 0,
            of: [max_batch_toks][max_diff]u8 = undefined,
            n_of: [max_batch_toks]u8 = undefined,
            /// Tokens computed, summed over the layers (Part 72).
            work: u64 = 0,
            /// Part 70: keep the sentence's keys, values and logits; or take them, the plan's own tokens then being
            /// candidates only (token t reads `keys[from.sent + t]` and belongs to candidate `slot[t]`).
            save: ?*EvaluatorT.Kept = null,
            from: ?*const EvaluatorT.Kept = null,

            const max_diff = EvaluatorT.max_packed_diff;
            const Unit = struct { at: []const u16, ids: []const u16, tok: usize, live: bool = true };

            /// The tokens whose logits a score reads, in order, into `rows`; returns how many.
            fn keepScored(self: *Plan, rows: *[max_batch_toks]u8) usize {
                var need: [max_batch_toks]bool = @splat(false);
                if (self.save) |k| @memset(need[1 .. k.sent - 1], true);
                for (self.units[0..self.n_units]) |u| if (u.live) {
                    for (u.at, u.tok..) |at, t| {
                        need[at + 1] = true;
                        need[t] = true;
                    }
                };
                var n: usize = 0;
                for (need[0..self.n], 0..) |yes, t| if (yes) {
                    rows[n] = @intCast(t);
                    self.slot[t] = @intCast(n);
                    n += 1;
                };
                return n;
            }

            /// Adds the tokens candidate `k` still needs; false (nothing added) when the chunk is full.
            fn addCand(self: *Plan, k: usize, c: EvaluatorT.PackedCand, sent: usize, share: bool) bool {
                const n0 = self.n;
                const units0 = self.n_units;
                self.n_of[k] = 0;
                var lo: usize = 0;
                while (lo < c.at.len) {
                    var hi = if (share) lo + 1 else c.at.len;
                    while (hi < c.at.len and c.at[hi] == c.at[hi - 1] + 1) hi += 1;
                    const at = c.at[lo..hi];
                    const ids = c.ids[lo..hi];
                    const u = blk: {
                        if (share) for (self.units[0..self.n_units], 0..) |x, i| {
                            if (std.mem.eql(u16, x.at, at) and std.mem.eql(u16, x.ids, ids)) break :blk i;
                        };
                        if (self.n + at.len > max_batch_toks) {
                            self.n = n0;
                            self.n_units = units0;
                            return false;
                        }
                        self.units[self.n_units] = .{ .at = at, .ids = ids, .tok = self.n };
                        self.n_units += 1;
                        self.addUnit(at, ids, sent);
                        break :blk self.n_units - 1;
                    };
                    self.of[k][self.n_of[k]] = @intCast(u);
                    self.n_of[k] += 1;
                    lo = hi;
                }
                return true;
            }

            /// The tokens of one unit see the sentence without the characters they replace, and each other.
            fn addUnit(self: *Plan, at: []const u16, ids: []const u16, sent: usize) void {
                var keys: [max_batch_toks]u8 = undefined;
                var nk: usize = 0;
                for (0..sent) |k| {
                    if (k > 0 and std.mem.indexOfScalar(u16, at, @intCast(k - 1)) != null) continue;
                    keys[nk] = @intCast(k);
                    nk += 1;
                }
                for (0..at.len) |k| keys[nk + k] = @intCast(self.n + k);
                nk += at.len;
                for (at, ids) |x, id| {
                    self.keys[self.n] = keys;
                    self.n_keys[self.n] = @intCast(nk);
                    self.add(id, @as(usize, x) + 1);
                }
            }

            /// After `done` layers: drop the candidates the probe calls hopeless (their tokens leave the pass; nothing
            /// else attends to them, so the others' scores keep every bit). False when none is left.
            fn prune(self: *Plan, done: usize, x: *[max_batch_toks][max_d]f32, d: usize) bool {
                const e = self.exit orelse return true;
                for (e.at[0..e.n], 0..) |*pt, pi| if (pt.layer == done) {
                    if (self.from) |k| return self.pruneMore(k, &k.probe[pi], pt, e.w, x, d);
                    if (self.save) |k| for (k.probe[pi][0..k.sent], x[0..k.sent]) |*v, *row| {
                        v.* = dotF32(row[0..d], pt.beta[0..d]);
                    };
                    var unit: [max_batch_toks]f64 = undefined;
                    for (self.units[0..self.n_units], unit[0..self.n_units]) |u, *q| {
                        q.* = 0;
                        if (u.live) for (u.at, u.tok..) |at, k| {
                            q.* += @as(f64, dotF32(x[at + 1][0..d], pt.beta[0..d])) - dotF32(x[k][0..d], pt.beta[0..d]);
                        };
                    }
                    var val: [max_batch_toks]f64 = undefined;
                    var top = -std.math.inf(f64);
                    for (self.bonus[0..self.n_cands], 0..) |b, ci| {
                        if (self.dropped[ci]) continue;
                        var q: f64 = 0;
                        for (self.of[ci][0..self.n_of[ci]]) |u| q += unit[u];
                        val[ci] = b + e.w * q;
                        top = @max(top, val[ci]);
                    }
                    if (top < pt.thr) {
                        self.dropped = @splat(true);
                        const k = self.save orelse return false;
                        const sus = &(e.sus orelse return false).at[pi];
                        const going = for (x[1 .. k.sent - 1]) |*row| {
                            if (dotF32(row[0..d], sus.beta[0..d]) >= sus.thr) break true;
                        } else false;
                        if (!going) return false;
                        for (self.units[0..self.n_units]) |*u| u.live = false;
                        self.n = k.sent;
                        return true;
                    }
                    var used: [max_batch_toks]bool = @splat(false);
                    for (0..self.n_cands) |ci| {
                        if (self.dropped[ci]) continue;
                        if (val[ci] < pt.thr - e.slack) {
                            self.dropped[ci] = true;
                        } else for (self.of[ci][0..self.n_of[ci]]) |u| {
                            used[u] = true;
                        }
                    }
                    var to: usize = if (self.n_units > 0) self.units[0].tok else self.n; // write position
                    for (self.units[0..self.n_units], 0..) |*u, i| {
                        if (!u.live) continue;
                        u.live = used[i];
                        if (!u.live) continue;
                        const t = u.tok;
                        const len = u.at.len;
                        if (to != t) for (0..len) |k| {
                            @memcpy(x[to + k][0..d], x[t + k][0..d]);
                            self.keys[to + k] = self.keys[t + k];
                            self.n_keys[to + k] = self.n_keys[t + k];
                            for (0..len) |o| self.keys[to + k][self.n_keys[to + k] - len + o] = @intCast(to + o);
                        };
                        u.tok = to;
                        to += len;
                    }
                    self.n = to;
                    return true;
                };
                return true;
            }

            /// `prune` for the single characters of `scoreMore`: each on its own, nobody attends to another.
            fn pruneMore(self: *Plan, k: *const EvaluatorT.Kept, probe: []const f32, pt: *const Exit.Point, w: f64, x: *[max_batch_toks][max_d]f32, d: usize) bool {
                var to: usize = 0;
                for (0..self.n) |t| {
                    const q = @as(f64, probe[self.pos[t]]) - dotF32(x[t][0..d], pt.beta[0..d]);
                    if (self.bonus[self.slot[t]] + w * q < pt.thr) continue;
                    if (to != t) {
                        @memcpy(x[to][0..d], x[t][0..d]);
                        self.pos[to] = self.pos[t];
                        self.slot[to] = self.slot[t];
                        const n_keys = self.n_keys[k.sent + t];
                        self.n_keys[k.sent + to] = n_keys;
                        self.keys[k.sent + to] = self.keys[k.sent + t];
                        self.keys[k.sent + to][n_keys - 1] = @intCast(k.sent + to);
                    }
                    to += 1;
                }
                self.n = to;
                return to != 0;
            }

            fn add(self: *Plan, id: u16, pos: usize) void {
                self.ids[self.n] = id;
                self.pos[self.n] = @intCast(pos);
                self.n += 1;
            }
        };

        /// `scoreChunk`, also writing the first candidate's per-content-token
        /// discriminator logits (higher = looks replaced) into `logits_out`.
        fn scoreChunkLogits(table: TableT, scr: *EvaluatorT.Scratch, cands: []const []const u16, out_scores: []f64, use_i8mm: bool, logits_out: ?[]f32, plan: ?*Plan) void {
            const d = table.d;
            const ed = table.emb_dim;
            const d_ff = table.d_ff;
            const n_heads = table.n_heads;
            const head_dim = table.head_dim;

            var seg_starts: [max_cands]usize = undefined;
            var seg_lens: [max_cands]usize = undefined;
            var tok_ids: [max_batch_toks]u16 = undefined;
            var tok_pos: [max_batch_toks]u16 = undefined;
            var n_toks: usize = 0;

            for (cands, 0..) |cand, ci| {
                const take = @min(cand.len, @min(table.max_seq - 2, max_batch_toks - n_toks - 2));
                seg_starts[ci] = n_toks;
                seg_lens[ci] = take + 2;
                tok_ids[n_toks] = cls_id;
                tok_pos[n_toks] = 0;
                n_toks += 1;
                for (0..take) |j| {
                    tok_ids[n_toks] = cand[j];
                    tok_pos[n_toks] = @intCast(j + 1);
                    n_toks += 1;
                }
                tok_ids[n_toks] = sep_id;
                tok_pos[n_toks] = @intCast(take + 1);
                n_toks += 1;
            }

            if (comptime ff4) if (plan) |p| {
                n_toks = p.n;
                @memcpy(tok_ids[0..n_toks], p.ids[0..n_toks]);
                @memcpy(tok_pos[0..n_toks], p.pos[0..n_toks]);
            };

            // 1. Embeddings: word_emb[tok] + pos_emb[pos] -> LayerNorm -> emb_proj (128 -> 256)
            const x_buf = &scr.x_buf;
            const x_q = &scr.x_q;
            const attn_out = &scr.attn_out;
            const ff_q = &scr.ff_q;
            var x_sc: [max_batch_toks]f32 = undefined;
            var ff_sc: [max_batch_toks]f32 = undefined;
            var ln_w: [max_d]f32 = undefined;
            var ln_b: [max_d]f32 = undefined;
            var bias_buf: [max_ff]f32 = undefined;
            var attn_scores: [max_batch_toks]f32 = undefined;
            table.readF32Slice(table.off_eln_w, ln_w[0..ed]);
            table.readF32Slice(table.off_eln_b, ln_b[0..ed]);

            for (0..n_toks) |t| {
                var e_tmp: [max_emb_dim]f32 = undefined;
                const tid: usize = tok_ids[t];
                const pos_i: usize = tok_pos[t];
                const w_row = table.i8Slice(table.off_wemb_q + tid * ed, ed);
                const w_s = table.f32At(table.off_wemb_s, tid);
                const p_off = table.off_pemb + pos_i * ed * 4;
                for (0..ed) |i| {
                    e_tmp[i] = @as(f32, @floatFromInt(w_row[i])) * w_s + table.f32At(p_off, i);
                }
                layerNormInPlace(e_tmp[0..ed], ln_w[0..ed], ln_b[0..ed]);
                if (comptime ff4) if (table.no_eproj) {
                    @memcpy(x_buf[t][0..ed], e_tmp[0..ed]);
                    continue;
                };
                x_sc[t] = quantizeAct(e_tmp[0..ed], x_q[t][0..ed]);
            }
            if (!table.no_eproj) table.readF32Slice(table.off_eproj_b, bias_buf[0..d]);
            if (!table.no_eproj) linearBatch(
                x_buf,
                table.i8Slice(table.off_eproj_q, d * ed),
                table.bytes[table.off_eproj_s..],
                bias_buf[0..d],
                x_q,
                x_sc[0..n_toks],
                &scr.xp,
                n_toks,
                d,
                ed,
                use_i8mm,
            );

            const inv_sqrt_hd: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(head_dim)));

            // 2. Transformer layers (Post-LN bidirectional BERT/ELECTRA)
            for (0..table.n_layers) |l| {
                // Part 38: a cancelled speculation stops at the next layer (only the experimental instance).
                if (comptime ff4) if (cancel_requested.load(.monotonic)) {
                    @memset(out_scores, 0);
                    return;
                };
                const lo = table.layers[l];
                for (0..n_toks) |t| {
                    x_sc[t] = quantizeAct(x_buf[t][0..d], x_q[t][0..d]);
                }

                // QKV projection [n_toks, 3*d]
                var b_qkv: [3 * max_d]f32 = undefined;
                table.readF32Slice(lo.b_qkv, b_qkv[0 .. 3 * d]);
                const qkv_buf = &scr.qkv_or_ff.qkv;
                linearBatch3d(
                    qkv_buf,
                    table.i8Slice(lo.w_qkv_q, 3 * d * d),
                    table.bytes[lo.w_qkv_s..],
                    b_qkv[0 .. 3 * d],
                    x_q,
                    x_sc[0..n_toks],
                    &scr.xp,
                    n_toks,
                    3 * d,
                    d,
                    use_i8mm,
                );

                if (comptime ff4) if (plan) |p| {
                    p.work += n_toks;
                    // Part 65: after the last layer only replaced positions and their replacements are read.
                    var rows: [max_batch_toks]u8 = undefined;
                    for (rows[0..n_toks], 0..) |*r, t| r.* = @intCast(t);
                    if (p.save) |k| for (k.kv[l][0..k.sent], 0..) |*to, t| @memcpy(to[0 .. 2 * d], qkv_buf[t][d..][0 .. 2 * d]);
                    if (p.from) |k| {
                        var t = n_toks;
                        while (t > 0) {
                            t -= 1;
                            @memcpy(qkv_buf[k.sent + t][0 .. 3 * d], qkv_buf[t][0 .. 3 * d]);
                            rows[t] = @intCast(k.sent + t);
                        }
                        for (k.kv[l][0..k.sent], 0..) |*from, i| @memcpy(qkv_buf[i][d..][0 .. 2 * d], from[0 .. 2 * d]);
                    } else if (l + 1 == table.n_layers) {
                        n_toks = p.keepScored(&rows);
                        for (rows[0..n_toks], 0..) |from, to| if (from != to) @memcpy(x_buf[to][0..d], x_buf[from][0..d]);
                    }
                    const ctx: PlanAttention = .{ .rows = rows[0..n_toks], .p = p, .qkv = qkv_buf, .out = attn_out, .x_q = x_q, .x_sc = &x_sc, .d = d, .n_heads = n_heads, .scale = inv_sqrt_hd };
                    if (task_threads and row_par != null) {
                        if (comptime task_threads) row_par.?.parRows(&PlanAttention.run, &ctx, n_toks, 2, &.{});
                    } else PlanAttention.run(&ctx, 0, n_toks, &.{});
                };

                // Full bidirectional multi-head self-attention strictly within each candidate segment
                for (0..cands.len) |ci| {
                    const s0 = seg_starts[ci];
                    const sl = seg_lens[ci];
                    for (0..n_heads) |h| {
                        const h_off = h * head_dim;
                        for (0..sl) |qi| {
                            const q_vec = qkv_buf[s0 + qi][h_off..][0..head_dim];
                            var max_sc: f32 = -std.math.inf(f32);
                            for (0..sl) |ki| {
                                const k_vec = qkv_buf[s0 + ki][d + h_off ..][0..head_dim];
                                const sc = dotF32(q_vec, k_vec) * inv_sqrt_hd;
                                attn_scores[ki] = sc;
                                if (sc > max_sc) max_sc = sc;
                            }
                            var sum_exp: f32 = 0;
                            for (0..sl) |ki| {
                                const w = fastExpNegF32(max_sc - attn_scores[ki]);
                                attn_scores[ki] = w;
                                sum_exp += w;
                            }
                            const inv_sum: f32 = 1.0 / sum_exp;
                            const out_h = attn_out[s0 + qi][h_off..][0..head_dim];
                            @memset(out_h, 0);
                            for (0..sl) |ki| {
                                const p = attn_scores[ki] * inv_sum;
                                const v_vec = qkv_buf[s0 + ki][2 * d + h_off ..][0..head_dim];
                                axpyF32(out_h, v_vec, p);
                            }
                        }
                    }
                }

                // Output projection + residual + Post-LN1 (attn_out quantized to x_q, then overwritten as proj_buf)
                if (plan == null) for (0..n_toks) |t| {
                    x_sc[t] = quantizeAct(attn_out[t][0..d], x_q[t][0..d]);
                };
                table.readF32Slice(lo.b_o, bias_buf[0..d]);
                linearBatch(
                    attn_out,
                    table.i8Slice(lo.w_o_q, d * d),
                    table.bytes[lo.w_o_s..],
                    bias_buf[0..d],
                    x_q,
                    x_sc[0..n_toks],
                    &scr.xp,
                    n_toks,
                    d,
                    d,
                    use_i8mm,
                );
                table.readF32Slice(lo.ln1_w, ln_w[0..d]);
                table.readF32Slice(lo.ln1_b, ln_b[0..d]);
                for (0..n_toks) |t| {
                    for (0..d) |i| x_buf[t][i] += attn_out[t][i];
                    layerNormInPlace(x_buf[t][0..d], ln_w[0..d], ln_b[0..d]);
                    x_sc[t] = quantizeAct(x_buf[t][0..d], x_q[t][0..d]);
                }

                // FFN1 (d -> d_ff) + GELU
                table.readF32Slice(lo.b_f1, bias_buf[0..d_ff]);
                const ff_buf = &scr.qkv_or_ff.ff;
                if (comptime ff4) if (table.ff4_blocks) {
                    gemmFF4(max_ff, max_d, ff_buf, table.bytes[lo.w_f1_q..], table.bytes[lo.w_f1_s..], bias_buf[0..d_ff], x_q, x_sc[0..n_toks], &scr.xp, &scr.w_tile, n_toks, d_ff, d, use_i8mm);
                };
                if (!table.ff4_blocks) linearBatchFF(
                    ff_buf,
                    table.i8Slice(lo.w_f1_q, d_ff * d),
                    table.bytes[lo.w_f1_s..],
                    bias_buf[0..d_ff],
                    x_q,
                    x_sc[0..n_toks],
                    &scr.xp,
                    n_toks,
                    d_ff,
                    d,
                    use_i8mm,
                );
                const act: Activation = .{ .x = ff_buf, .q = ff_q, .sc = &ff_sc, .d_ff = d_ff };
                const split = task_threads and plan != null and row_par != null;
                if (comptime task_threads) if (split) row_par.?.parRows(&Activation.run, &act, n_toks, 2, &.{});
                if (!split) Activation.run(&act, 0, n_toks, &.{});

                // FFN2 (d_ff -> d) + residual + Post-LN2
                table.readF32Slice(lo.b_f2, bias_buf[0..d]);
                if (comptime ff4) if (table.ff4_blocks) {
                    gemmFF4(max_d, max_ff, attn_out, table.bytes[lo.w_f2_q..], table.bytes[lo.w_f2_s..], bias_buf[0..d], ff_q, ff_sc[0..n_toks], &scr.xp, &scr.w_tile, n_toks, d, d_ff, use_i8mm);
                };
                if (!table.ff4_blocks) linearBatchFromFF(
                    attn_out,
                    table.i8Slice(lo.w_f2_q, d * d_ff),
                    table.bytes[lo.w_f2_s..],
                    bias_buf[0..d],
                    ff_q,
                    ff_sc[0..n_toks],
                    &scr.xp,
                    n_toks,
                    d,
                    d_ff,
                    use_i8mm,
                );
                table.readF32Slice(lo.ln2_w, ln_w[0..d]);
                table.readF32Slice(lo.ln2_b, ln_b[0..d]);
                for (0..n_toks) |t| {
                    for (0..d) |i| x_buf[t][i] += attn_out[t][i];
                    layerNormInPlace(x_buf[t][0..d], ln_w[0..d], ln_b[0..d]);
                }
                if (comptime ff4) if (plan) |p| {
                    if (l + 1 < table.n_layers) {
                        if (!p.prune(l + 1, x_buf, d)) return;
                        n_toks = p.n;
                    }
                };
            }

            // 3. Discriminator predictions head: GELU(Linear(d -> d)) -> Linear(d -> 1)
            for (0..n_toks) |t| {
                x_sc[t] = quantizeAct(x_buf[t][0..d], x_q[t][0..d]);
            }
            table.readF32Slice(table.off_head_b, bias_buf[0..d]);
            linearBatch(
                attn_out,
                table.i8Slice(table.off_head_q, d * d),
                table.bytes[table.off_head_s..],
                bias_buf[0..d],
                x_q,
                x_sc[0..n_toks],
                &scr.xp,
                n_toks,
                d,
                d,
                use_i8mm,
            );
            var out_w: [max_d]f32 = undefined;
            table.readF32Slice(table.off_out_w, out_w[0..d]);
            const out_b = table.f32At(table.off_out_b, 0);

            if (comptime ff4) if (plan) |p| {
                for (0..n_toks) |t| {
                    geluInPlace(attn_out[t][0..d]);
                    p.logits[t] = dotF32(attn_out[t][0..d], out_w[0..d]) + out_b;
                }
                if (p.save) |k| {
                    for (k.logits[1 .. k.sent - 1], 1..) |*v, t| v.* = p.logits[p.slot[t]];
                    k.ready = true;
                }
            };

            for (0..cands.len) |ci| {
                const s0 = seg_starts[ci];
                const sl = seg_lens[ci];
                var sum_neg: f64 = 0;
                // Exclude [CLS] (offset 0) and [SEP] (offset sl - 1)
                for (1..sl - 1) |j| {
                    const h = &attn_out[s0 + j];
                    geluInPlace(h[0..d]);
                    const logit = dotF32(h[0..d], out_w[0..d]) + out_b;
                    if (ci == 0) if (logits_out) |lo| {
                        if (j - 1 < lo.len) lo[j - 1] = logit;
                    };
                    sum_neg += -@as(f64, logit);
                }
                out_scores[ci] = sum_neg;
            }
        }

        /// Deterministic fast `exp(-u)` for `u >= 0` (err < 5e-7, zero libm calls).
        inline fn fastExpNegF32(u_in: f32) f32 {
            if (u_in >= 88.0) return 0.0;
            const z = u_in * 1.4426950408889634; // log2(e)
            const k_f = @floor(z);
            const f = z - k_f; // [0, 1)
            const k: i32 = @intFromFloat(k_f);
            // Minimax polynomial for 2^(-f) on [0, 1]
            const p: f32 = 1.0 + f * (-0.69314718 + f * (0.24022651 + f * (-0.05550411 + f * (0.00961813 + f * (-0.00133336 + f * 0.00015404)))));
            const exp_bits: u32 = @bitCast(@as(i32, 127 - k) << 23);
            return p * @as(f32, @bitCast(exp_bits));
        }

        /// Vectorized 8-wide deterministic exact GELU (Abramowitz-Stegun 7.1.26, err < 1e-6).
        fn geluInPlace(buf: []f32) void {
            const V8 = @Vector(8, f32);
            const VI8 = @Vector(8, i32);
            const VU8 = @Vector(8, u32);
            const inv_sqrt2: V8 = @splat(0.7071067811865475);
            const log2e: V8 = @splat(1.4426950408889634);
            const zero: V8 = @splat(0.0);
            const one: V8 = @splat(1.0);
            const half: V8 = @splat(0.5);
            const cap_u: V8 = @splat(25.0);
            const p_a: V8 = @splat(0.3275911);
            const c1: V8 = @splat(0.254829592);
            const c2: V8 = @splat(-0.284496736);
            const c3: V8 = @splat(1.421413741);
            const c4: V8 = @splat(-1.453152027);
            const c5: V8 = @splat(1.061405429);
            const e1: V8 = @splat(-0.69314718);
            const e2: V8 = @splat(0.24022651);
            const e3: V8 = @splat(-0.05550411);
            const e4: V8 = @splat(0.00961813);
            const e5: V8 = @splat(-0.00133336);
            const e6: V8 = @splat(0.00015404);
            const bias127: VI8 = @splat(127);

            var i: usize = 0;
            while (i + 8 <= buf.len) : (i += 8) {
                const x: V8 = buf[i..][0..8].*;
                const ax = @abs(x) * inv_sqrt2;
                const t = one / (one + p_a * ax);
                const poly = t * (c1 + t * (c2 + t * (c3 + t * (c4 + t * c5))));
                const u = @min(ax * ax, cap_u);
                const z = u * log2e;
                const kf = @floor(z);
                const f = z - kf;
                const ki: VI8 = @intFromFloat(kf);
                const ep = one + f * (e1 + f * (e2 + f * (e3 + f * (e4 + f * (e5 + f * e6)))));
                const pow2: V8 = @bitCast(@as(VU8, @bitCast((bias127 - ki) << @splat(23))));
                const erf_abs = one - poly * (ep * pow2);
                const erf_x = @select(f32, x >= zero, erf_abs, -erf_abs);
                buf[i..][0..8].* = half * x * (one + erf_x);
            }
            while (i < buf.len) : (i += 1) {
                const x = buf[i];
                const ax = @abs(x) * 0.7071067811865475;
                const t = 1.0 / (1.0 + 0.3275911 * ax);
                const poly = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))));
                const erf_abs = 1.0 - poly * fastExpNegF32(ax * ax);
                const erf_x = if (x >= 0) erf_abs else -erf_abs;
                buf[i] = 0.5 * x * (1.0 + erf_x);
            }
        }

        fn layerNormInPlace(x: []f32, w: []const f32, b: []const f32) void {
            const V8 = @Vector(8, f32);
            const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(x.len));
            var sum_v: V8 = @splat(0);
            var i: usize = 0;
            while (i + 8 <= x.len) : (i += 8) sum_v += @as(V8, x[i..][0..8].*);
            var mean: f32 = @reduce(.Add, sum_v);
            while (i < x.len) : (i += 1) mean += x[i];
            mean *= inv_n;

            const mean_v: V8 = @splat(mean);
            var var_v: V8 = @splat(0);
            i = 0;
            while (i + 8 <= x.len) : (i += 8) {
                const d = @as(V8, x[i..][0..8].*) - mean_v;
                var_v += d * d;
            }
            var var_sum: f32 = @reduce(.Add, var_v);
            while (i < x.len) : (i += 1) {
                const d = x[i] - mean;
                var_sum += d * d;
            }
            const inv_std: f32 = 1.0 / @sqrt(var_sum * inv_n + 1e-12);
            const istd_v: V8 = @splat(inv_std);
            i = 0;
            while (i + 8 <= x.len) : (i += 8) {
                const xv: V8 = x[i..][0..8].*;
                const wv: V8 = w[i..][0..8].*;
                const bv: V8 = b[i..][0..8].*;
                x[i..][0..8].* = (xv - mean_v) * istd_v * wv + bv;
            }
            while (i < x.len) : (i += 1) x[i] = (x[i] - mean) * inv_std * w[i] + b[i];
        }

        fn quantizeAct(x: []const f32, out_q: []i8) f32 {
            const V8 = @Vector(8, f32);
            var max_v: V8 = @splat(0);
            var i: usize = 0;
            while (i + 8 <= x.len) : (i += 8) max_v = @max(max_v, @abs(@as(V8, x[i..][0..8].*)));
            var max_abs: f32 = @reduce(.Max, max_v);
            while (i < x.len) : (i += 1) {
                const a = @abs(x[i]);
                if (a > max_abs) max_abs = a;
            }
            if (max_abs < 1e-8) {
                @memset(out_q, 0);
                return 1.0;
            }
            const scale = max_abs / 127.0;
            const inv = 127.0 / max_abs;
            const inv_v: V8 = @splat(inv);
            const lo_v: V8 = @splat(-127.0);
            const hi_v: V8 = @splat(127.0);
            i = 0;
            while (i + 8 <= x.len) : (i += 8) {
                const r = @max(lo_v, @min(hi_v, @round(@as(V8, x[i..][0..8].*) * inv_v)));
                const qi: @Vector(8, i32) = @intFromFloat(r);
                const q8: @Vector(8, i8) = @truncate(qi);
                out_q[i..][0..8].* = q8;
            }
            while (i < x.len) : (i += 1) {
                const r = @round(x[i] * inv);
                out_q[i] = @intFromFloat(@max(-127.0, @min(127.0, r)));
            }
            return scale;
        }

        inline fn dotF32(a: []const f32, b: []const f32) f32 {
            const VF8 = @Vector(8, f32);
            var acc: VF8 = @splat(0);
            var i: usize = 0;
            while (i + 8 <= a.len) : (i += 8) {
                const va: VF8 = a[i..][0..8].*;
                const vb: VF8 = b[i..][0..8].*;
                acc += va * vb;
            }
            var sum = @reduce(.Add, acc);
            while (i < a.len) : (i += 1) sum += a[i] * b[i];
            return sum;
        }

        inline fn axpyF32(dst: []f32, src: []const f32, alpha: f32) void {
            const VF8 = @Vector(8, f32);
            const va: VF8 = @splat(alpha);
            var i: usize = 0;
            while (i + 8 <= dst.len) : (i += 8) {
                const vd: VF8 = dst[i..][0..8].*;
                const vs: VF8 = src[i..][0..8].*;
                dst[i..][0..8].* = vd + vs * va;
            }
            while (i < dst.len) : (i += 1) dst[i] += src[i] * alpha;
        }

        inline fn readF32LE(bytes: []const u8, idx: usize) f32 {
            return @bitCast(std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little));
        }

        /// 2-row dot product for packed `[M/2, K/8, 2, 8]` weights (for non-i8mm fallback).
        /// Reads 2 rows contiguously in a single pass and computes `(w0 . x, w1 . x)`.
        inline fn dotI8PackedPair(wp: [*]const i8, x: [*]const i8, k: usize) [2]i32 {
            const V16 = @Vector(16, i8);
            const mask0 = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
            const mask1 = [16]i32{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };
            if (comptime has_aarch64_dotprod) {
                var acc0: @Vector(4, i32) = @splat(0);
                var acc1: @Vector(4, i32) = @splat(0);
                var i: usize = 0;
                while (i + 16 <= k) : (i += 16) {
                    const p0: V16 = wp[i * 2 ..][0..16].*;
                    const p1: V16 = wp[i * 2 + 16 ..][0..16].*;
                    const vw0: V16 = @shuffle(i8, p0, p1, mask0);
                    const vw1: V16 = @shuffle(i8, p0, p1, mask1);
                    const vx: V16 = x[i..][0..16].*;
                    asm ("sdot %[acc].4s, %[va].16b, %[vb].16b"
                        : [acc] "+w" (acc0),
                        : [va] "w" (vw0),
                          [vb] "w" (vx),
                    );
                    asm ("sdot %[acc].4s, %[va].16b, %[vb].16b"
                        : [acc] "+w" (acc1),
                        : [va] "w" (vw1),
                          [vb] "w" (vx),
                    );
                }
                return .{ @reduce(.Add, acc0), @reduce(.Add, acc1) };
            } else {
                const VI16 = @Vector(16, i16);
                const VI32 = @Vector(8, i32);
                var acc0: VI32 = @splat(0);
                var acc1: VI32 = @splat(0);
                var i: usize = 0;
                while (i + 16 <= k) : (i += 16) {
                    const p0: V16 = wp[i * 2 ..][0..16].*;
                    const p1: V16 = wp[i * 2 + 16 ..][0..16].*;
                    const vw0: V16 = @shuffle(i8, p0, p1, mask0);
                    const vw1: V16 = @shuffle(i8, p0, p1, mask1);
                    const vx: V16 = x[i..][0..16].*;
                    const vx16: VI16 = vx;
                    const prod0: VI16 = @as(VI16, vw0) * vx16;
                    const prod1: VI16 = @as(VI16, vw1) * vx16;
                    const lo_m = [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 };
                    const hi_m = [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 };
                    acc0 += @as(VI32, @shuffle(i16, prod0, undefined, lo_m)) + @as(VI32, @shuffle(i16, prod0, undefined, hi_m));
                    acc1 += @as(VI32, @shuffle(i16, prod1, undefined, lo_m)) + @as(VI32, @shuffle(i16, prod1, undefined, hi_m));
                }
                return .{ @reduce(.Add, acc0), @reduce(.Add, acc1) };
            }
        }

        inline fn smmlaOp(acc: *@Vector(4, i32), va: @Vector(16, i8), vb: @Vector(16, i8)) void {
            var v = acc.*;
            asm (".arch_extension i8mm\nsmmla %[acc].4s, %[va].16b, %[vb].16b"
                : [acc] "+w" (v),
                : [va] "w" (va),
                  [vb] "w" (vb),
            );
            acc.* = v;
        }

        /// Runtime-dispatched batched int8 GEMM over packed `[M/2, K/8, 2, 8]` weights:
        /// `out[t][r] = (W[r] . X[t]) * ws[r] * xs[t] + bias[r]`
        fn gemmI8Batch(
            comptime OutStride: usize,
            comptime InStride: usize,
            out: *[max_batch_toks][OutStride]f32,
            w_q: []const i8,
            w_s_bytes: []const u8,
            bias: []const f32,
            x_q: *const [max_batch_toks][InStride]i8,
            x_s: []const f32,
            xp: *[max_batch_toks / 2][2 * max_ff]i8,
            n_toks: usize,
            m: usize,
            k: usize,
            use_i8mm: bool,
        ) void {
            if (comptime (has_static_i8mm or can_runtime_i8mm)) {
                if (use_i8mm and n_toks >= 2 and (m & 7) == 0 and (k & 15) == 0) {
                    gemmI8mm(OutStride, InStride, out, w_q, w_s_bytes, bias, x_q, x_s, xp, n_toks, m, k);
                    return;
                }
            }
            // Portable / sdot single-weight-pass over 2 packed rows x all n_toks tokens!
            var r: usize = 0;
            while (r + 2 <= m) : (r += 2) {
                const wp = w_q.ptr + r * k;
                const ws0 = readF32LE(w_s_bytes, r);
                const ws1 = readF32LE(w_s_bytes, r + 1);
                const b0 = bias[r];
                const b1 = bias[r + 1];
                for (0..n_toks) |t| {
                    const acc = dotI8PackedPair(wp, &x_q[t], k);
                    const xs = x_s[t];
                    out[t][r] = @as(f32, @floatFromInt(acc[0])) * (ws0 * xs) + b0;
                    out[t][r + 1] = @as(f32, @floatFromInt(acc[1])) * (ws1 * xs) + b1;
                }
            }
        }

        /// High-throughput `aarch64 i8mm` (`smmla`) GEMM over pre-packed `[M/2, K/8, 2, 8]` weights:
        /// - ZERO weight shuffles in the inner loop (direct 128-bit sequential loads)!
        /// - L1-blocks rows (32 rows = 8–32 KB) so each weight row is read from DRAM ONCE!
        /// - Computes 4 output rows x 4 token pairs (8 tokens) = 8 `smmla` accumulators in registers!
        fn gemmI8mm(
            comptime OutStride: usize,
            comptime InStride: usize,
            out: *[max_batch_toks][OutStride]f32,
            w_q: []const i8,
            w_s_bytes: []const u8,
            bias: []const f32,
            x_q: *const [max_batch_toks][InStride]i8,
            x_s: []const f32,
            xp: *[max_batch_toks / 2][2 * max_ff]i8,
            n_toks: usize,
            m: usize,
            k: usize,
        ) void {
            const V16 = @Vector(16, i8);
            const n_pairs = (n_toks + 1) / 2;
            const mask_lo = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
            const mask_hi = [16]i32{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };

            // Pack X pairs once per call into `[n_pairs, K/8, 16]`
            for (0..n_pairs) |p| {
                const t0 = p * 2;
                const t1 = @min(t0 + 1, n_toks - 1);
                const dst = &xp[p];
                var i: usize = 0;
                while (i < k) : (i += 16) {
                    const x0: V16 = x_q[t0][i..][0..16].*;
                    const x1: V16 = x_q[t1][i..][0..16].*;
                    dst[i * 2 ..][0..16].* = @shuffle(i8, x0, x1, mask_lo);
                    dst[i * 2 + 16 ..][0..16].* = @shuffle(i8, x0, x1, mask_hi);
                }
            }

            // 8 rows (4 packed weight pairs) x 4 token pairs (8 tokens) = 16 smmla per 8 loads (2:1 ratio!),
            // using 21 of 32 NEON registers with zero spills. L1-blocked by 64 rows (16-64 KB).
            const row_block: usize = 64;
            const Rows = struct {
                out: *[max_batch_toks][OutStride]f32,
                w_q: []const i8,
                w_s: []const u8,
                bias: []const f32,
                xp: *const [max_batch_toks / 2][2 * max_ff]i8,
                x_s: []const f32,
                n_toks: usize,
                k: usize,
                fn run(cp: *const anyopaque, lo: usize, hi: usize, _: []i8) void {
                    const c: *const @This() = @ptrCast(@alignCast(cp));
                    i8mmRows(OutStride, c.out, c.w_q, c.w_s, c.bias, c.xp, c.x_s, c.n_toks, c.k, lo, hi, 0);
                }
            };
            if (row_par) |pp| if (m >= 2 * row_block) {
                const ctx: Rows = .{ .out = out, .w_q = w_q, .w_s = w_s_bytes, .bias = bias, .xp = xp, .x_s = x_s, .n_toks = n_toks, .k = k };
                pp.parRows(&Rows.run, &ctx, m, row_block, &.{});
                return;
            };
            var r_blk: usize = 0;
            while (r_blk < m) : (r_blk += row_block) {
                const r_end = @min(r_blk + row_block, m);
                var p_base: usize = 0;
                while (p_base < n_pairs) {
                    const p_rem = n_pairs - p_base;
                    if (p_rem >= 4) {
                        gemmI8mm8x(4, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, 0);
                        p_base += 4;
                    } else {
                        switch (p_rem) {
                            1 => gemmI8mm8x(1, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, 0),
                            2 => gemmI8mm8x(2, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, 0),
                            3 => gemmI8mm8x(3, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, 0),
                            else => unreachable,
                        }
                        p_base += p_rem;
                    }
                }
            }
        }

        /// Rows [lo, hi) (multiples of 8; `w_q` row `w_row0` first) over every token pair, 64-row L1 blocks.
        fn i8mmRows(comptime OutStride: usize, out: *[max_batch_toks][OutStride]f32, w_q: []const i8, w_s_bytes: []const u8, bias: []const f32, xp: *const [max_batch_toks / 2][2 * max_ff]i8, x_s: []const f32, n_toks: usize, k: usize, lo: usize, hi: usize, w_row0: usize) void {
            const n_pairs = (n_toks + 1) / 2;
            var r_blk: usize = lo;
            while (r_blk < hi) : (r_blk += 64) {
                const r_end = @min(r_blk + 64, hi);
                var p_base: usize = 0;
                while (p_base < n_pairs) {
                    const p_rem = n_pairs - p_base;
                    switch (@min(p_rem, 4)) {
                        4 => gemmI8mm8x(4, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, w_row0),
                        3 => gemmI8mm8x(3, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, w_row0),
                        2 => gemmI8mm8x(2, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, w_row0),
                        1 => gemmI8mm8x(1, OutStride, out, w_q, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, w_row0),
                        else => unreachable,
                    }
                    p_base += @min(p_rem, 4);
                }
            }
        }

        /// 8-row (4 packed pairs) x P-pair i8mm microkernel (P in 1..4 -> 2..8 tokens).
        /// Achieves 2:1 smmla-to-load ratio (16 smmla per 8 vector loads) at P=4.
        fn gemmI8mm8x(
            comptime P: usize,
            comptime OutStride: usize,
            out: *[max_batch_toks][OutStride]f32,
            w_q: []const i8,
            w_s_bytes: []const u8,
            bias: []const f32,
            xp: *const [max_batch_toks / 2][2 * max_ff]i8,
            x_s: []const f32,
            n_toks: usize,
            r_blk: usize,
            r_end: usize,
            k: usize,
            p_base: usize,
            w_row0: usize,
        ) void {
            const V4 = @Vector(4, i32);
            const V16 = @Vector(16, i8);
            const k2 = k * 2;
            var r: usize = r_blk;
            while (r + 8 <= r_end) : (r += 8) {
                const wa = w_q.ptr + (r - w_row0) * k;
                const wb = wa + k2;
                const wc = wb + k2;
                const wd = wc + k2;
                var a: [P]V4 = @splat(@splat(0));
                var b: [P]V4 = @splat(@splat(0));
                var c: [P]V4 = @splat(@splat(0));
                var d_acc: [P]V4 = @splat(@splat(0));
                var off: usize = 0;
                while (off < k2) : (off += 16) {
                    const vw0: V16 = wa[off..][0..16].*;
                    const vw1: V16 = wb[off..][0..16].*;
                    const vw2: V16 = wc[off..][0..16].*;
                    const vw3: V16 = wd[off..][0..16].*;
                    inline for (0..P) |dp| {
                        const vx: V16 = xp[p_base + dp][off..][0..16].*;
                        smmlaOp(&a[dp], vw0, vx);
                        smmlaOp(&b[dp], vw1, vx);
                        smmlaOp(&c[dp], vw2, vx);
                        smmlaOp(&d_acc[dp], vw3, vx);
                    }
                }
                var ws: [8]f32 = undefined;
                var bi: [8]f32 = undefined;
                inline for (0..8) |j| {
                    ws[j] = readF32LE(w_s_bytes, r + j);
                    bi[j] = bias[r + j];
                }
                inline for (0..P) |dp| {
                    const t0 = (p_base + dp) * 2;
                    const t1 = t0 + 1;
                    const xs0 = x_s[t0];
                    out[t0][r + 0] = @as(f32, @floatFromInt(a[dp][0])) * (ws[0] * xs0) + bi[0];
                    out[t0][r + 1] = @as(f32, @floatFromInt(a[dp][2])) * (ws[1] * xs0) + bi[1];
                    out[t0][r + 2] = @as(f32, @floatFromInt(b[dp][0])) * (ws[2] * xs0) + bi[2];
                    out[t0][r + 3] = @as(f32, @floatFromInt(b[dp][2])) * (ws[3] * xs0) + bi[3];
                    out[t0][r + 4] = @as(f32, @floatFromInt(c[dp][0])) * (ws[4] * xs0) + bi[4];
                    out[t0][r + 5] = @as(f32, @floatFromInt(c[dp][2])) * (ws[5] * xs0) + bi[5];
                    out[t0][r + 6] = @as(f32, @floatFromInt(d_acc[dp][0])) * (ws[6] * xs0) + bi[6];
                    out[t0][r + 7] = @as(f32, @floatFromInt(d_acc[dp][2])) * (ws[7] * xs0) + bi[7];
                    if (t1 < n_toks) {
                        const xs1 = x_s[t1];
                        out[t1][r + 0] = @as(f32, @floatFromInt(a[dp][1])) * (ws[0] * xs1) + bi[0];
                        out[t1][r + 1] = @as(f32, @floatFromInt(a[dp][3])) * (ws[1] * xs1) + bi[1];
                        out[t1][r + 2] = @as(f32, @floatFromInt(b[dp][1])) * (ws[2] * xs1) + bi[2];
                        out[t1][r + 3] = @as(f32, @floatFromInt(b[dp][3])) * (ws[3] * xs1) + bi[3];
                        out[t1][r + 4] = @as(f32, @floatFromInt(c[dp][1])) * (ws[4] * xs1) + bi[4];
                        out[t1][r + 5] = @as(f32, @floatFromInt(c[dp][3])) * (ws[5] * xs1) + bi[5];
                        out[t1][r + 6] = @as(f32, @floatFromInt(d_acc[dp][1])) * (ws[6] * xs1) + bi[6];
                        out[t1][r + 7] = @as(f32, @floatFromInt(d_acc[dp][3])) * (ws[7] * xs1) + bi[7];
                    }
                }
            }
        }

        /// 16 int8 weights for nibble codes `idx` (0..15) through `lut` (aarch64 `tbl`; scalar elsewhere).
        inline fn lut16(lut: @Vector(16, i8), idx: @Vector(16, u8)) @Vector(16, i8) {
            if (comptime builtin.cpu.arch == .aarch64) {
                return asm ("tbl %[out].16b, {%[t].16b}, %[i].16b"
                    : [out] "=w" (-> @Vector(16, i8)),
                    : [t] "w" (lut),
                      [i] "w" (idx),
                );
            }
            const l: [16]i8 = lut;
            const ix: [16]u8 = idx;
            var o: [16]i8 = undefined;
            for (0..16) |j| o[j] = l[ix[j] & 15];
            return o;
        }

        /// Dequantise rows [r0, r1) of an MSED v2 FF block (`blk` = codes then ratios, M x K) into `tile` in v1
        /// tile order relative to r0: int8 = clamp(round(k * f32(ratio)), -127, 127), as `expandV2`.
        fn dequantRows(tile: []i8, blk: []const u8, m: usize, k: usize, r0: usize, r1: usize) void {
            const codes = blk[0 .. m * k / 2];
            const ratios = blk[m * k / 2 ..];
            const steps: @Vector(16, f32) = .{ -8, -7, -6, -5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5, 6, 7 };
            const lo_mask: @Vector(16, u8) = @splat(0x0F);
            const four: @Vector(16, u3) = @splat(4);
            const ilv_a = [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 };
            const ilv_b = [16]i32{ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 };
            const ng = k / 32;
            var r = r0;
            while (r < r1) : (r += 1) {
                const rl = r - r0;
                for (0..ng) |g| {
                    const bits = std.mem.readInt(u16, ratios[(r * ng + g) * 2 ..][0..2], .little);
                    const ratio: f32 = @floatCast(@as(f16, @bitCast(bits)));
                    const v = std.math.clamp(@round(steps * @as(@Vector(16, f32), @splat(ratio))), @as(@Vector(16, f32), @splat(-127)), @as(@Vector(16, f32), @splat(127)));
                    const lut: @Vector(16, i8) = @intFromFloat(v);
                    const c: @Vector(16, u8) = codes[(r * k + g * 32) / 2 ..][0..16].*;
                    const ev = lut16(lut, c & lo_mask); // even columns
                    const od = lut16(lut, c >> four); // odd columns
                    const w0: @Vector(16, i8) = @shuffle(i8, ev, od, ilv_a); // cols g*32 + 0..15
                    const w1: @Vector(16, i8) = @shuffle(i8, ev, od, ilv_b); // cols g*32 + 16..31
                    const arr: [32]i8 = @bitCast([2]@Vector(16, i8){ w0, w1 });
                    inline for (0..4) |q| {
                        const cb = g * 4 + q;
                        const at = (((rl / 2) * (k / 8) + cb) * 2 + rl % 2) * 8;
                        tile[at..][0..8].* = arr[q * 8 ..][0..8].*;
                    }
                }
            }
        }

        /// Part 35 GEMM over an int4 FF block: per 64-row block, dequantise into the bounded tile (once per call,
        /// shared by every token of the chunk), then the int8 kernels. Bit-identical to the v2-expanded model.
        fn gemmFF4(
            comptime OutStride: usize,
            comptime InStride: usize,
            out: *[max_batch_toks][OutStride]f32,
            blk: []const u8,
            w_s_bytes: []const u8,
            bias: []const f32,
            x_q: *const [max_batch_toks][InStride]i8,
            x_s: []const f32,
            xp: *[max_batch_toks / 2][2 * max_ff]i8,
            tile_buf: anytype,
            n_toks: usize,
            m: usize,
            k: usize,
            use_i8mm: bool,
        ) void {
            const tile: []i8 = tile_buf[0..];
            const fast = (comptime (has_static_i8mm or can_runtime_i8mm)) and use_i8mm and n_toks >= 2 and (m & 7) == 0 and (k & 15) == 0;
            const n_pairs = (n_toks + 1) / 2;
            if (fast) {
                const V16 = @Vector(16, i8);
                const mask_lo = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -1, -2, -3, -4, -5, -6, -7, -8 };
                const mask_hi = [16]i32{ 8, 9, 10, 11, 12, 13, 14, 15, -9, -10, -11, -12, -13, -14, -15, -16 };
                for (0..n_pairs) |p| {
                    const t0 = p * 2;
                    const t1 = @min(t0 + 1, n_toks - 1);
                    var i: usize = 0;
                    while (i < k) : (i += 16) {
                        const x0: V16 = x_q[t0][i..][0..16].*;
                        const x1: V16 = x_q[t1][i..][0..16].*;
                        xp[p][i * 2 ..][0..16].* = @shuffle(i8, x0, x1, mask_lo);
                        xp[p][i * 2 + 16 ..][0..16].* = @shuffle(i8, x0, x1, mask_hi);
                    }
                }
            }
            if (fast) if (row_par) |pp| {
                const Rows = struct {
                    out: *[max_batch_toks][OutStride]f32,
                    blk: []const u8,
                    w_s: []const u8,
                    bias: []const f32,
                    xp: *const [max_batch_toks / 2][2 * max_ff]i8,
                    x_s: []const f32,
                    n_toks: usize,
                    m: usize,
                    k: usize,
                    fn run(cp: *const anyopaque, lo: usize, hi: usize, t: []i8) void {
                        const c: *const @This() = @ptrCast(@alignCast(cp));
                        var rb = lo;
                        while (rb < hi) : (rb += ff4_rows) {
                            const re = @min(rb + ff4_rows, hi);
                            dequantRows(t, c.blk, c.m, c.k, rb, re);
                            i8mmRows(OutStride, c.out, t[0 .. (re - rb) * c.k], c.w_s, c.bias, c.xp, c.x_s, c.n_toks, c.k, rb, re, rb);
                        }
                    }
                };
                const ctx: Rows = .{ .out = out, .blk = blk, .w_s = w_s_bytes, .bias = bias, .xp = xp, .x_s = x_s, .n_toks = n_toks, .m = m, .k = k };
                pp.parRows(&Rows.run, &ctx, m, ff4_rows, tile);
                return;
            };
            var r_blk: usize = 0;
            while (r_blk < m) : (r_blk += ff4_rows) {
                const r_end = @min(r_blk + ff4_rows, m);
                dequantRows(tile, blk, m, k, r_blk, r_end);
                const wq: []const i8 = tile[0 .. (r_end - r_blk) * k];
                if (fast) {
                    var p_base: usize = 0;
                    while (p_base < n_pairs) {
                        const p_rem = n_pairs - p_base;
                        switch (@min(p_rem, 4)) {
                            4 => gemmI8mm8x(4, OutStride, out, wq, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, r_blk),
                            3 => gemmI8mm8x(3, OutStride, out, wq, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, r_blk),
                            2 => gemmI8mm8x(2, OutStride, out, wq, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, r_blk),
                            1 => gemmI8mm8x(1, OutStride, out, wq, w_s_bytes, bias, xp, x_s, n_toks, r_blk, r_end, k, p_base, r_blk),
                            else => unreachable,
                        }
                        p_base += @min(p_rem, 4);
                    }
                } else {
                    var r: usize = r_blk;
                    while (r + 2 <= r_end) : (r += 2) {
                        const wp = wq.ptr + (r - r_blk) * k;
                        const ws0 = readF32LE(w_s_bytes, r);
                        const ws1 = readF32LE(w_s_bytes, r + 1);
                        for (0..n_toks) |t| {
                            const acc = dotI8PackedPair(wp, &x_q[t], k);
                            out[t][r] = @as(f32, @floatFromInt(acc[0])) * (ws0 * x_s[t]) + bias[r];
                            out[t][r + 1] = @as(f32, @floatFromInt(acc[1])) * (ws1 * x_s[t]) + bias[r + 1];
                        }
                    }
                }
            }
        }

        fn linearBatch(out: *[max_batch_toks][max_d]f32, w_q: []const i8, w_s: []const u8, bias: []const f32, x_q: *const [max_batch_toks][max_d]i8, x_s: []const f32, xp: *[max_batch_toks / 2][2 * max_ff]i8, n: usize, m: usize, k: usize, use_i8mm: bool) void {
            gemmI8Batch(max_d, max_d, out, w_q, w_s, bias, x_q, x_s, xp, n, m, k, use_i8mm);
        }

        fn linearBatch3d(out: *[max_batch_toks][3 * max_d]f32, w_q: []const i8, w_s: []const u8, bias: []const f32, x_q: *const [max_batch_toks][max_d]i8, x_s: []const f32, xp: *[max_batch_toks / 2][2 * max_ff]i8, n: usize, m: usize, k: usize, use_i8mm: bool) void {
            gemmI8Batch(3 * max_d, max_d, out, w_q, w_s, bias, x_q, x_s, xp, n, m, k, use_i8mm);
        }

        fn linearBatchFF(out: *[max_batch_toks][max_ff]f32, w_q: []const i8, w_s: []const u8, bias: []const f32, x_q: *const [max_batch_toks][max_d]i8, x_s: []const f32, xp: *[max_batch_toks / 2][2 * max_ff]i8, n: usize, m: usize, k: usize, use_i8mm: bool) void {
            gemmI8Batch(max_ff, max_d, out, w_q, w_s, bias, x_q, x_s, xp, n, m, k, use_i8mm);
        }

        fn linearBatchFromFF(out: *[max_batch_toks][max_d]f32, w_q: []const i8, w_s: []const u8, bias: []const f32, x_q: *const [max_batch_toks][max_ff]i8, x_s: []const f32, xp: *[max_batch_toks / 2][2 * max_ff]i8, n: usize, m: usize, k: usize, use_i8mm: bool) void {
            gemmI8Batch(max_d, max_ff, out, w_q, w_s, bias, x_q, x_s, xp, n, m, k, use_i8mm);
        }
    };
}

/// MSED v2 (Part 28): v1 with the two FF weight blocks of every layer stored as
/// int4 codes (row-major, column 2c in the low nibble, value k + 8) followed by
/// one little-endian f16 ratio per 32 columns of a row; every other section,
/// the FF row scales included, is as in v1. Returns the header version (1 or 2)
/// or an error for anything else.
pub fn modelVersion(b: []const u8) !u32 {
    if (b.len < header_len or !std.mem.eql(u8, b[0..4], "MSED")) return error.BadElectraModel;
    const v = std.mem.readInt(u32, b[4..8], .little);
    if (v < 1 or v > 3) return error.BadElectraModel;
    return v;
}

/// Bytes an MSED v1 file with the dimensions of header `b` takes, and the v2
/// size of the same model; error on dimensions no loader accepts.
fn sizesFromHeader(b: []const u8) !struct { v1: u64, v2: u64, vocab: u64, ed: u64, d: u64, n_layers: u64, d_ff: u64, mseq: u64 } {
    const r = struct {
        fn f(x: []const u8, off: usize) u64 {
            return std.mem.readInt(u32, x[off..][0..4], .little);
        }
    }.f;
    const vocab = r(b, 8);
    const ed = r(b, 12);
    const d = r(b, 16);
    const n_layers = r(b, 20);
    const n_heads = r(b, 24);
    const d_ff = r(b, 28);
    const mseq = r(b, 32);
    if (vocab < 4 or vocab > 32768 or ed == 0 or ed > 4096 or ed % 16 != 0 or d == 0 or d > 4096 or d % 32 != 0 or
        n_layers == 0 or n_layers > 12 or n_heads == 0 or d % n_heads != 0 or d_ff == 0 or d_ff > 16384 or d_ff % 32 != 0 or
        mseq < 4 or mseq > max_pos) return error.BadElectraModel;
    const embed = (vocab - 3) * 4 + vocab * ed + vocab * 4 + mseq * ed * 4 + 2 * ed * 4 + d * ed + 2 * d * 4;
    const layer_fixed = 3 * d * d + 6 * d * 4 + d * d + 2 * d * 4 + 2 * d * 4 + d_ff * 4 * 2 + 2 * d * 4 + 2 * d * 4;
    const ff = 2 * d * d_ff;
    const tail = d * d + 2 * d * 4 + d * 4 + 4;
    const v1 = header_len + embed + n_layers * (layer_fixed + ff) + tail;
    const v2 = header_len + embed + n_layers * (layer_fixed + ff / 2 + ff / 32 * 2) + tail;
    return .{ .v1 = v1, .v2 = v2, .vocab = vocab, .ed = ed, .d = d, .n_layers = n_layers, .d_ff = d_ff, .mseq = mseq };
}

/// Rebuild the MSED v1 bytes of a v2 model into a new allocation (caller owns
/// it): int8 = clamp(round(k * f32(ratio)), -127, 127), written in v1's
/// [M/2, K/8, 2, 8] tile order. Errors on a wrong size, a non-finite ratio, or
/// a code of -8 (never written by the packer).
pub fn expandV2(gpa: Allocator, b: []const u8) ![]u8 {
    if (try modelVersion(b) != 2) return error.BadElectraModel;
    const z = try sizesFromHeader(b);
    if (b.len != z.v2) return error.BadElectraModel;
    const out = try gpa.alloc(u8, @intCast(z.v1));
    errdefer gpa.free(out);
    @memcpy(out[0..header_len], b[0..header_len]);
    std.mem.writeInt(u32, out[4..8], 1, .little);
    var ip: usize = header_len;
    var op: usize = header_len;
    const copy = struct {
        fn f(o: []u8, i: []const u8, opp: *usize, ipp: *usize, n: u64) void {
            const k: usize = @intCast(n);
            @memcpy(o[opp.*..][0..k], i[ipp.*..][0..k]);
            opp.* += k;
            ipp.* += k;
        }
    }.f;
    const d = z.d;
    const embed = (z.vocab - 3) * 4 + z.vocab * z.ed + z.vocab * 4 + z.mseq * z.ed * 4 + 2 * z.ed * 4 + d * z.ed + 2 * d * 4;
    copy(out, b, &op, &ip, embed);
    for (0..@intCast(z.n_layers)) |_| {
        copy(out, b, &op, &ip, 3 * d * d + 6 * d * 4 + d * d + 2 * d * 4 + 2 * d * 4);
        try expandFF(out[op..][0..@intCast(z.d_ff * d)], b[ip..], @intCast(z.d_ff), @intCast(d));
        op += @intCast(z.d_ff * d);
        ip += @intCast(z.d_ff * d / 2 + z.d_ff * d / 32 * 2);
        copy(out, b, &op, &ip, z.d_ff * 4 * 2);
        try expandFF(out[op..][0..@intCast(d * z.d_ff)], b[ip..], @intCast(d), @intCast(z.d_ff));
        op += @intCast(d * z.d_ff);
        ip += @intCast(z.d_ff * d / 2 + z.d_ff * d / 32 * 2);
        copy(out, b, &op, &ip, 2 * d * 4 + 2 * d * 4);
    }
    copy(out, b, &op, &ip, d * d + 2 * d * 4 + d * 4 + 4);
    std.debug.assert(op == out.len and ip == b.len);
    return out;
}

fn expandFF(dst: []u8, src: []const u8, m: usize, k: usize) !void {
    const codes = src[0 .. m * k / 2];
    const ratios = src[m * k / 2 ..][0 .. m * k / 32 * 2];
    for (0..m) |r| {
        for (0..k / 32) |g| {
            const bits = std.mem.readInt(u16, ratios[(r * (k / 32) + g) * 2 ..][0..2], .little);
            const ratio: f32 = @floatCast(@as(f16, @bitCast(bits)));
            if (!std.math.isFinite(ratio)) return error.BadElectraModel;
            for (0..32) |j| {
                const c = g * 32 + j;
                const byte = codes[(r * k + c) / 2];
                const nib: i32 = @intCast(if (c % 2 == 0) byte & 0x0F else byte >> 4);
                if (nib == 0) return error.BadElectraModel;
                const q = std.math.clamp(@round(@as(f32, @floatFromInt(nib - 8)) * ratio), -127.0, 127.0);
                // v1 tile order [M/2, K/8, 2, 8]
                const idx = (((r / 2) * (k / 8) + c / 8) * 2 + r % 2) * 8 + c % 8;
                dst[idx] = @bitCast(@as(i8, @intFromFloat(q)));
            }
        }
    }
}

const Small = Sized(256, 256, 1024, false);
pub const LayerOffsets = Small.LayerOffsetsT;
pub const Table = Small.TableT;
pub const Evaluator = Small.EvaluatorT;
/// ELECTRA-base limits (d 768, ff 3072) for the Part 26 reranker.
pub const Base = Sized(768, 768, 3072, true);
const smallGelu = Small.geluInPlace;
const smallScoreChunk = Small.scoreChunk;

test "MSED parse and forward smoke + i8mm parity" {
    const gpa = std.testing.allocator;
    const vocab: u32 = 8;
    const ed: u32 = 16;
    const d: u32 = 16;
    const n_layers: u32 = 1;
    const n_heads: u32 = 2;
    const d_ff: u32 = 32;
    const mseq: u32 = 16;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "MSED");
    for ([_]u32{ 1, vocab, ed, d, n_layers, n_heads, d_ff, mseq }) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try buf.appendSlice(gpa, &b4);
    }
    // 5 chars
    for ([_]u32{ 0x4E00, 0x4E01, 0x4E02, 0x4E03, 0x4E04 }) |cp| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, cp, .little);
        try buf.appendSlice(gpa, &b4);
    }
    const appendZero = struct {
        fn f(list: *std.ArrayList(u8), a: Allocator, n: usize) !void {
            const old = list.items.len;
            try list.resize(a, old + n);
            @memset(list.items[old..], 0);
        }
    }.f;
    const appendF32 = struct {
        fn f(list: *std.ArrayList(u8), a: Allocator, n: usize, val: f32) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(val), .little);
            for (0..n) |_| try list.appendSlice(a, &b4);
        }
    }.f;

    // word_emb_q, word_emb_s, pos_emb, eln_w, eln_b, eproj_q, eproj_s, eproj_b
    try appendZero(&buf, gpa, vocab * ed);
    try appendF32(&buf, gpa, vocab, 0.01);
    try appendF32(&buf, gpa, mseq * ed, 0.05);
    try appendF32(&buf, gpa, ed, 1.0);
    try appendF32(&buf, gpa, ed, 0.0);
    try appendZero(&buf, gpa, d * ed);
    try appendF32(&buf, gpa, d, 0.01);
    try appendF32(&buf, gpa, d, 0.0);
    // layer 0
    try appendZero(&buf, gpa, 3 * d * d);
    try appendF32(&buf, gpa, 3 * d, 0.01);
    try appendF32(&buf, gpa, 3 * d, 0.0);
    try appendZero(&buf, gpa, d * d);
    try appendF32(&buf, gpa, d, 0.01);
    try appendF32(&buf, gpa, d, 0.0);
    try appendF32(&buf, gpa, d, 1.0);
    try appendF32(&buf, gpa, d, 0.0);
    try appendZero(&buf, gpa, d_ff * d);
    try appendF32(&buf, gpa, d_ff, 0.01);
    try appendF32(&buf, gpa, d_ff, 0.0);
    try appendZero(&buf, gpa, d * d_ff);
    try appendF32(&buf, gpa, d, 0.01);
    try appendF32(&buf, gpa, d, 0.0);
    try appendF32(&buf, gpa, d, 1.0);
    try appendF32(&buf, gpa, d, 0.0);
    // head
    try appendZero(&buf, gpa, d * d);
    try appendF32(&buf, gpa, d, 0.01);
    try appendF32(&buf, gpa, d, 0.0);
    try appendF32(&buf, gpa, d, 0.1);
    try appendF32(&buf, gpa, 1, 0.25);

    const tbl = try Table.parse(buf.items);
    const eval = try Evaluator.create(gpa, tbl);
    defer eval.destroy();
    const c1 = [_]u16{ 3, 4, 5 };
    const c2 = [_]u16{ 3, 6, 7 };
    var scores: [2]f64 = undefined;
    eval.scoreBatch(tbl, &.{ &c1, &c2 }, &scores);
    try std.testing.expect(std.math.isFinite(scores[0]));
    try std.testing.expectApproxEqAbs(@as(f64, -0.75), scores[0], 1e-4);

    // Non-zero weights: verify i8mm == portable/sdot and batch == single parity.
    var prng = std.Random.DefaultPrng.init(0x5EED1234);
    const rng = prng.random();
    const Span = struct { off: usize, len: usize };
    const q_spans = [_]Span{
        .{ .off = tbl.off_wemb_q, .len = tbl.vocab * tbl.emb_dim },
        .{ .off = tbl.off_eproj_q, .len = tbl.d * tbl.emb_dim },
        .{ .off = tbl.layers[0].w_qkv_q, .len = 3 * tbl.d * tbl.d },
        .{ .off = tbl.layers[0].w_o_q, .len = tbl.d * tbl.d },
        .{ .off = tbl.layers[0].w_f1_q, .len = tbl.d_ff * tbl.d },
        .{ .off = tbl.layers[0].w_f2_q, .len = tbl.d * tbl.d_ff },
        .{ .off = tbl.off_head_q, .len = tbl.d * tbl.d },
    };
    for (q_spans) |sp| {
        for (buf.items[sp.off .. sp.off + sp.len]) |*b| {
            const v: i8 = rng.intRangeAtMost(i8, -90, 90);
            b.* = @bitCast(v);
        }
    }
    const tbl2 = try Table.parse(buf.items);
    const scr = eval.scratch.?;
    var s_ref: [2]f64 = undefined;
    smallScoreChunk(tbl2, scr, &.{ &c1, &c2 }, &s_ref, false);
    try std.testing.expect(std.math.isFinite(s_ref[0]) and std.math.isFinite(s_ref[1]));
    try std.testing.expect(@abs(s_ref[0] - s_ref[1]) > 1e-4);

    var s_single0: [1]f64 = undefined;
    var s_single1: [1]f64 = undefined;
    smallScoreChunk(tbl2, scr, &.{&c1}, &s_single0, false);
    smallScoreChunk(tbl2, scr, &.{&c2}, &s_single1, false);
    try std.testing.expectApproxEqAbs(s_ref[0], s_single0[0], 1e-5);
    try std.testing.expectApproxEqAbs(s_ref[1], s_single1[0], 1e-5);

    if (comptime (has_static_i8mm or can_runtime_i8mm)) {
        if (runtimeHasI8mm()) {
            var s_mm: [2]f64 = undefined;
            smallScoreChunk(tbl2, scr, &.{ &c1, &c2 }, &s_mm, true);
            try std.testing.expectApproxEqAbs(s_ref[0], s_mm[0], 1e-4);
            try std.testing.expectApproxEqAbs(s_ref[1], s_mm[1], 1e-4);
            // Also verify gemmI8mmWide (22 tokens = 11 pairs) matches portable/sdot!
            const w1 = [_]u16{ 3, 4, 5, 6, 7, 3, 4, 5, 6 };
            const w2 = [_]u16{ 3, 6, 7, 4, 5, 6, 7, 3, 4 };
            var sw_ref: [2]f64 = undefined;
            var sw_mm: [2]f64 = undefined;
            smallScoreChunk(tbl2, scr, &.{ &w1, &w2 }, &sw_ref, false);
            smallScoreChunk(tbl2, scr, &.{ &w1, &w2 }, &sw_mm, true);
            try std.testing.expectApproxEqAbs(sw_ref[0], sw_mm[0], 1e-4);
            try std.testing.expectApproxEqAbs(sw_ref[1], sw_mm[1], 1e-4);
        }
    }

    // Rebase onto a copy scores identically.
    const copy = try gpa.dupe(u8, buf.items);
    defer gpa.free(copy);
    const moved = tbl2.rebase(buf.items, copy);
    var s_moved: [2]f64 = undefined;
    eval.scoreBatch(moved, &.{ &c1, &c2 }, &s_moved);
    try std.testing.expectApproxEqAbs(s_ref[0], s_moved[0], 1e-4);
    try std.testing.expectApproxEqAbs(s_ref[1], s_moved[1], 1e-4);

    // Threaded scoring is bit-identical to serial scoring for any thread count.
    const t3 = [_]u16{ 4, 4, 5, 3 };
    const t4 = [_]u16{ 7, 6, 5, 4, 3, 6 };
    const many: []const []const u16 = &.{ &c1, &c2, &t3, &t4 };
    var s_serial: [4]f64 = undefined;
    eval.scoreBatch(tbl2, many, &s_serial);
    for (1..max_threads + 2) |threads| {
        var s_thr: [4]f64 = undefined;
        eval.scoreBatchThreads(tbl2, many, &s_thr, threads);
        for (s_serial, s_thr) |a, b| try std.testing.expectEqual(a, b);
        var s_two: [2]f64 = undefined;
        eval.scoreBatchThreads(tbl2, many[1..3], &s_two, threads);
        try std.testing.expectEqual(s_serial[1], s_two[0]);
        try std.testing.expectEqual(s_serial[2], s_two[1]);
    }
    // Persistent workers (Part 26): same scores across repeated calls, then a
    // clean stop; scoring after the stop falls back to the spawning path.
    const started = eval.startPool(max_threads);
    if (can_thread) try std.testing.expect(started > 0) else try std.testing.expectEqual(@as(usize, 0), started);
    try std.testing.expectEqual(started, eval.startPool(max_threads));
    for (0..50) |round| {
        const threads = 1 + round % (max_threads + 1);
        var s_pool: [4]f64 = undefined;
        eval.scoreBatchThreads(tbl2, many, &s_pool, threads);
        for (s_serial, s_pool) |a, b| try std.testing.expectEqual(a, b);
    }
    eval.stopPool();
    eval.stopPool();
    var s_after: [4]f64 = undefined;
    eval.scoreBatchThreads(tbl2, many, &s_after, max_threads);
    for (s_serial, s_after) |a, b| try std.testing.expectEqual(a, b);
    _ = eval.startPool(2); // left running: destroy() must stop it
}

test "MSED geluInPlace matches exact GELU across [-6, 6]" {
    var xs = [_]f32{ -6.0, -4.0, -2.5, -1.5, -1.0, -0.5, -0.1, 0.0, 0.1, 0.5, 1.0, 1.5, 2.5, 4.0, 6.0, 0.75 };
    const want = [_]f32{
        -0.00000000592, -0.0001266849, -0.015524158, -0.10021077,
        -0.15865526,    -0.15426877,   -0.046017216, 0.0,
        0.053982784,    0.34573123,    0.8413447,    1.3997892,
        2.4844759,      3.9998734,     6.0,          0.5800289,
    };
    smallGelu(&xs);
    for (want, xs) |exact, got| {
        try std.testing.expectApproxEqAbs(exact, got, 1e-4);
    }
}
