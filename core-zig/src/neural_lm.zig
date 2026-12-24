//! MSNM v1: compact per-row int8 character causal Transformer with 2-level
//! tied adaptive softmax (tools/train_char_lm.py).
//!
//! Pure Zig, zero external dependencies, deterministic, portable SIMD.
//! Uses a bounded persistent prefix-trie KV-cache (`Evaluator`) so consecutive
//! keystrokes during live typing only evaluate new suffix characters.

const std = @import("std");
const fmath = @import("fmath.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const has_aarch64_dotprod = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

pub const bos_id: u16 = 0;
pub const eos_id: u16 = 1;
pub const latin_id: u16 = 2;
pub const unk_id: u16 = 3;

const header_len: usize = 36;
pub const max_seq: usize = 64;
const max_d: usize = 320;
const max_ff: usize = 1024;
const max_head_total: usize = 640; // head_size (<=512) + n_clusters (<=128)
const max_cluster_size: usize = 128;

pub const LayerOffsets = struct {
    g_attn: usize,
    w_qkv_q: usize,
    w_qkv_s: usize,
    w_o_q: usize,
    w_o_s: usize,
    g_ffn: usize,
    w_f1_q: usize,
    w_f1_s: usize,
    w_f2_q: usize,
    w_f2_s: usize,
};

pub const Table = struct {
    bytes: []const u8,
    vocab: usize,
    head_size: usize,
    n_clusters: usize,
    cluster_size: usize,
    d: usize,
    n_layers: usize,
    n_heads: usize,
    head_dim: usize,
    d_ff: usize,

    off_chars: usize,
    off_emb_q: usize,
    off_emb_s: usize,
    off_cls_q: usize,
    off_cls_s: usize,
    off_b_tok: usize,
    off_b_cls: usize,
    off_g_final: usize,
    layers: [8]LayerOffsets = undefined,

    /// Compact open-addressed codepoint -> token ID table (allocated in Evaluator or Table).
    /// Wait: keep Table zero-allocation like trigram_lm.Table; lookup uses binary search
    /// only on setup, or Evaluator builds a fast 16K open-addressed table once!
    fn u32at(b: []const u8, off: usize) u32 {
        return std.mem.readInt(u32, b[off..][0..4], .little);
    }

    pub fn parse(b: []const u8) !Table {
        const t = try parsePrefix(b);
        if (t.bytes.len != b.len) return error.BadNeuralModel;
        return t;
    }

    pub fn parsePrefix(b: []const u8) !Table {
        if (b.len < header_len or !std.mem.eql(u8, b[0..4], "MSNM")) return error.BadNeuralModel;
        const version = u32at(b, 4);
        if (version != 1) return error.BadNeuralModel;
        const vocab: usize = u32at(b, 8);
        const head_size: usize = u32at(b, 12);
        const n_clusters: usize = u32at(b, 16);
        const d: usize = u32at(b, 20);
        const n_layers: usize = u32at(b, 24);
        const n_heads: usize = u32at(b, 28);
        const d_ff: usize = u32at(b, 32);

        if (vocab < 8 or vocab > 65535 or head_size < 4 or head_size > vocab) return error.BadNeuralModel;
        if (n_clusters == 0 or (vocab - head_size) % n_clusters != 0) return error.BadNeuralModel;
        const cluster_size = (vocab - head_size) / n_clusters;
        if (head_size + n_clusters > max_head_total or cluster_size > max_cluster_size) return error.BadNeuralModel;
        if (d == 0 or d > max_d or d % 16 != 0) return error.BadNeuralModel;
        if (n_layers == 0 or n_layers > 8) return error.BadNeuralModel;
        if (n_heads == 0 or d % n_heads != 0) return error.BadNeuralModel;
        const head_dim = d / n_heads;
        if (head_dim % 2 != 0) return error.BadNeuralModel;
        if (d_ff == 0 or d_ff > max_ff or d_ff % 16 != 0) return error.BadNeuralModel;

        var t: Table = .{
            .bytes = b,
            .vocab = vocab,
            .head_size = head_size,
            .n_clusters = n_clusters,
            .cluster_size = cluster_size,
            .d = d,
            .n_layers = n_layers,
            .n_heads = n_heads,
            .head_dim = head_dim,
            .d_ff = d_ff,
            .off_chars = 0,
            .off_emb_q = 0,
            .off_emb_s = 0,
            .off_cls_q = 0,
            .off_cls_s = 0,
            .off_b_tok = 0,
            .off_b_cls = 0,
            .off_g_final = 0,
        };

        var pos: u64 = header_len;
        const advance = struct {
            fn f(p: *u64, add: u64, lim: usize) !usize {
                const start = p.*;
                const end = start + add;
                if (end > lim) return error.BadNeuralModel;
                p.* = end;
                return @intCast(start);
            }
        }.f;
        t.off_chars = try advance(&pos, @as(u64, vocab - 4) * 4, b.len);
        t.off_emb_q = try advance(&pos, @as(u64, vocab) * d, b.len);
        t.off_emb_s = try advance(&pos, @as(u64, vocab) * 4, b.len);
        t.off_cls_q = try advance(&pos, @as(u64, n_clusters) * d, b.len);
        t.off_cls_s = try advance(&pos, @as(u64, n_clusters) * 4, b.len);
        t.off_b_tok = try advance(&pos, @as(u64, vocab) * 4, b.len);
        t.off_b_cls = try advance(&pos, @as(u64, n_clusters) * 4, b.len);
        t.off_g_final = try advance(&pos, @as(u64, d) * 4, b.len);

        for (0..n_layers) |l| {
            var lo: LayerOffsets = undefined;
            lo.g_attn = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.w_qkv_q = try advance(&pos, @as(u64, 3 * d) * d, b.len);
            lo.w_qkv_s = try advance(&pos, @as(u64, 3 * d) * 4, b.len);
            lo.w_o_q = try advance(&pos, @as(u64, d) * d, b.len);
            lo.w_o_s = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.g_ffn = try advance(&pos, @as(u64, d) * 4, b.len);
            lo.w_f1_q = try advance(&pos, @as(u64, d_ff) * d, b.len);
            lo.w_f1_s = try advance(&pos, @as(u64, d_ff) * 4, b.len);
            lo.w_f2_q = try advance(&pos, @as(u64, d) * d_ff, b.len);
            lo.w_f2_s = try advance(&pos, @as(u64, d) * 4, b.len);
            t.layers[l] = lo;
        }
        t.bytes = b[0..@intCast(pos)];
        return t;
    }

    pub fn rebase(self: Table, old: []const u8, new: []const u8) Table {
        std.debug.assert(old.len == new.len);
        var moved = self;
        const at = @intFromPtr(self.bytes.ptr) - @intFromPtr(old.ptr);
        moved.bytes = new[at..][0..self.bytes.len];
        return moved;
    }

    inline fn i8Slice(self: Table, off: usize, len: usize) []const i8 {
        const ptr: [*]const i8 = @ptrCast(self.bytes.ptr + off);
        return ptr[0..len];
    }

    inline fn f32At(self: Table, off: usize, idx: usize) f32 {
        return @bitCast(u32at(self.bytes, off + idx * 4));
    }

    fn readF32Slice(self: Table, off: usize, dst: []f32) void {
        if (comptime builtin.cpu.arch.endian() == .little) {
            @memcpy(std.mem.sliceAsBytes(dst), self.bytes[off .. off + dst.len * 4]);
        } else {
            for (dst, 0..) |*v, i| v.* = self.f32At(off, i);
        }
    }
};

/// Persistent prefix-trie KV-cache and O(1) char lookup table for one `Table`.
/// Reused across consecutive keystrokes so live typing only evaluates new suffix nodes.
pub const Evaluator = struct {
    const cache_cap: usize = 256;
    const cp_slots: usize = 16384; // power of 2, > 3x vocab (4608)
    const edge_slots: usize = 1024; // power of 2, > 3x cache_cap

    const CpEntry = struct { cp: u32 = 0, id: u16 = unk_id };
    const EdgeEntry = struct { key: u32 = empty_edge, node: u16 = 0 };
    const empty_edge: u32 = std.math.maxInt(u32);

    const Node = struct {
        parent: u16,
        token: u16,
        pos: u16,
        edge_logp: f32, // ln P(token | prefix before token); 0 for root
        top_ready: bool,
        log_z_top: f32,
    };

    gpa: Allocator,
    cp_map: []CpEntry,
    nodes: []Node,
    /// Per-node final hidden states [cache_cap * d]
    h_final_buf: []f32,
    /// Flat f16 KV cache: node_idx * n_layers * 2 * d + layer * 2 * d + (0=K, 1=V) * d
    kv_buf: []f16,
    /// Per-node cached top logits [cache_cap * head_total]
    top_logits_buf: []f32,
    edge_map: [edge_slots]EdgeEntry = @splat(.{}),
    node_count: usize = 0,
    /// RoPE cos/sin tables: [max_seq * (head_dim / 2)]
    rope_cos: []f32,
    rope_sin: []f32,
    n_layers: usize,
    d: usize,
    head_dim: usize,
    head_total: usize,

    pub fn create(gpa: Allocator, table: Table) !*Evaluator {
        const self = try gpa.create(Evaluator);
        errdefer gpa.destroy(self);
        const cp_map = try gpa.alloc(CpEntry, cp_slots);
        errdefer gpa.free(cp_map);
        @memset(cp_map, .{});
        for (0..table.vocab - 4) |i| {
            const cp = Table.u32at(table.bytes, table.off_chars + i * 4);
            var slot: usize = @intCast((cp *% 2654435761) & (cp_slots - 1));
            while (cp_map[slot].cp != 0) slot = (slot + 1) & (cp_slots - 1);
            cp_map[slot] = .{ .cp = cp, .id = @intCast(i + 4) };
        }
        const nodes = try gpa.alloc(Node, cache_cap);
        errdefer gpa.free(nodes);
        const h_final_buf = try gpa.alloc(f32, cache_cap * table.d);
        errdefer gpa.free(h_final_buf);
        const kv_buf = try gpa.alloc(f16, cache_cap * table.n_layers * 2 * table.d);
        errdefer gpa.free(kv_buf);
        const top_logits_buf = try gpa.alloc(f32, cache_cap * (table.head_size + table.n_clusters));
        errdefer gpa.free(top_logits_buf);
        const half = table.head_dim / 2;
        const rope_cos = try gpa.alloc(f32, max_seq * half);
        errdefer gpa.free(rope_cos);
        const rope_sin = try gpa.alloc(f32, max_seq * half);
        errdefer gpa.free(rope_sin);

        self.* = .{
            .gpa = gpa,
            .cp_map = cp_map,
            .nodes = nodes,
            .h_final_buf = h_final_buf,
            .kv_buf = kv_buf,
            .top_logits_buf = top_logits_buf,
            .rope_cos = rope_cos,
            .rope_sin = rope_sin,
            .n_layers = table.n_layers,
            .d = table.d,
            .head_dim = table.head_dim,
            .head_total = table.head_size + table.n_clusters,
        };
        for (0..max_seq) |p| {
            for (0..half) |i| {
                const freq = 1.0 / fmath.powPositive(10000.0, @as(f64, @floatFromInt(2 * i)) / @as(f64, @floatFromInt(table.head_dim)));
                const angle = @as(f64, @floatFromInt(p)) * freq;
                const sc = fmath.sinCos(angle);
                self.rope_cos[p * half + i] = @floatCast(sc.cos);
                self.rope_sin[p * half + i] = @floatCast(sc.sin);
            }
        }
        return self;
    }

    pub fn destroy(self: *Evaluator) void {
        self.gpa.free(self.rope_sin);
        self.gpa.free(self.rope_cos);
        self.gpa.free(self.top_logits_buf);
        self.gpa.free(self.kv_buf);
        self.gpa.free(self.h_final_buf);
        self.gpa.free(self.nodes);
        self.gpa.free(self.cp_map);
        self.gpa.destroy(self);
    }

    pub fn clearCache(self: *Evaluator) void {
        self.node_count = 0;
        @memset(&self.edge_map, .{});
    }

    pub fn tokenId(self: *const Evaluator, cp: u32) u16 {
        var slot: usize = @intCast((cp *% 2654435761) & (cp_slots - 1));
        while (true) {
            const e = self.cp_map[slot];
            if (e.cp == cp) return e.id;
            if (e.cp == 0) return unk_id;
            slot = (slot + 1) & (cp_slots - 1);
        }
    }

    /// Encode UTF-8 Chinese text into token IDs (appended to `out`, capped at `out.len`).
    pub fn encodeUtf8(self: *const Evaluator, text: []const u8, out: []u16) usize {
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

    fn findChild(self: *const Evaluator, parent: u16, token: u16) ?u16 {
        const key: u32 = (@as(u32, parent) << 16) | token;
        var slot: usize = @intCast((key *% 2654435761) & (edge_slots - 1));
        while (true) {
            const e = self.edge_map[slot];
            if (e.key == key) return e.node;
            if (e.key == empty_edge) return null;
            slot = (slot + 1) & (edge_slots - 1);
        }
    }

    fn putChild(self: *Evaluator, parent: u16, token: u16, node: u16) void {
        const key: u32 = (@as(u32, parent) << 16) | token;
        var slot: usize = @intCast((key *% 2654435761) & (edge_slots - 1));
        while (self.edge_map[slot].key != empty_edge and self.edge_map[slot].key != key) {
            slot = (slot + 1) & (edge_slots - 1);
        }
        self.edge_map[slot] = .{ .key = key, .node = node };
    }

    inline fn kvSlice(self: *Evaluator, node_idx: usize, layer: usize, is_v: usize) []f16 {
        const base = ((node_idx * self.n_layers + layer) * 2 + is_v) * self.d;
        return self.kv_buf[base..][0..self.d];
    }

    inline fn hFinalSlice(self: *Evaluator, node_idx: usize) []f32 {
        return self.h_final_buf[node_idx * self.d ..][0..self.d];
    }

    inline fn topLogitsSlice(self: *Evaluator, node_idx: usize) []f32 {
        return self.top_logits_buf[node_idx * self.head_total ..][0..self.head_total];
    }

    fn ensureTopLogits(self: *Evaluator, table: Table, node_idx: usize) void {
        if (self.nodes[node_idx].top_ready) return;
        const d = table.d;
        var x_q: [max_d]i8 = undefined;
        const x_scale = quantizeAct(self.hFinalSlice(node_idx), x_q[0..d]);
        const out = self.topLogitsSlice(node_idx);

        // Head tokens 0..head_size (tied with E[0..head_size])
        matvecI8(
            out[0..table.head_size],
            table.i8Slice(table.off_emb_q, table.head_size * d),
            table.bytes[table.off_emb_s..],
            x_q[0..d],
            x_scale,
            table.head_size,
            d,
        );
        for (0..table.head_size) |i| out[i] += table.f32At(table.off_b_tok, i);

        // Cluster routers 0..n_clusters
        matvecI8(
            out[table.head_size .. table.head_size + table.n_clusters],
            table.i8Slice(table.off_cls_q, table.n_clusters * d),
            table.bytes[table.off_cls_s..],
            x_q[0..d],
            x_scale,
            table.n_clusters,
            d,
        );
        for (0..table.n_clusters) |c| out[table.head_size + c] += table.f32At(table.off_b_cls, c);

        self.nodes[node_idx].log_z_top = logSumExp(out[0..self.head_total]);
        self.nodes[node_idx].top_ready = true;
    }

    /// Exact ln P(next_tok | node_idx) using 2-level tied adaptive softmax.
    pub fn scoreNext(self: *Evaluator, table: Table, node_idx: usize, next_tok: u16) f32 {
        self.ensureTopLogits(table, node_idx);
        const top = self.topLogitsSlice(node_idx);
        const lz_top = self.nodes[node_idx].log_z_top;
        if (next_tok < table.head_size) {
            return top[next_tok] - lz_top;
        }
        const tail_off = next_tok - table.head_size;
        const k = tail_off / table.cluster_size;
        const in_k = tail_off % table.cluster_size;
        const p_cls = top[table.head_size + k] - lz_top;

        const d = table.d;
        var x_q: [max_d]i8 = undefined;
        const x_scale = quantizeAct(self.hFinalSlice(node_idx), x_q[0..d]);
        const row_start = table.head_size + k * table.cluster_size;
        var tail_logits: [max_cluster_size]f32 = undefined;
        matvecI8(
            tail_logits[0..table.cluster_size],
            table.i8Slice(table.off_emb_q + row_start * d, table.cluster_size * d),
            table.bytes[table.off_emb_s + row_start * 4 ..],
            x_q[0..d],
            x_scale,
            table.cluster_size,
            d,
        );
        for (0..table.cluster_size) |j| tail_logits[j] += table.f32At(table.off_b_tok, row_start + j);
        const lz_tail = logSumExp(tail_logits[0..table.cluster_size]);
        return p_cls + (tail_logits[in_k] - lz_tail);
    }

    /// Step one token from `parent_opt` (null = root `<bos>` at pos 0), using or populating the KV-cache.
    /// When `need_logp` is false (prefix tokens), skips computing the parent's output softmax.
    fn stepNode(self: *Evaluator, table: Table, parent_opt: ?u16, token: u16, need_logp: bool) u16 {
        const parent_key: u16 = parent_opt orelse std.math.maxInt(u16);
        if (self.findChild(parent_key, token)) |hit| {
            if (need_logp and parent_opt != null and std.math.isNan(self.nodes[hit].edge_logp)) {
                self.nodes[hit].edge_logp = self.scoreNext(table, parent_opt.?, token);
            }
            return hit;
        }

        const pos: usize = if (parent_opt) |p| self.nodes[p].pos + 1 else 0;
        const edge_lp: f32 = if (parent_opt) |p|
            (if (need_logp) self.scoreNext(table, p, token) else std.math.nan(f32))
        else
            0;

        // Collect ancestor chain [0..pos] (self will sit at index pos)
        var chain: [max_seq]u16 = undefined;
        if (parent_opt) |p0| {
            var cur = p0;
            var k = pos;
            while (k > 0) {
                k -= 1;
                chain[k] = cur;
                cur = self.nodes[cur].parent;
            }
        }

        const idx: u16 = @intCast(self.node_count);
        self.node_count += 1;
        chain[pos] = idx;

        const d = table.d;
        const d_ff = table.d_ff;
        const n_heads = table.n_heads;
        const head_dim = table.head_dim;
        const half = head_dim / 2;

        // Input embedding dequantization: E[token]
        var x: [max_d]f32 = undefined;
        const e_scale = table.f32At(table.off_emb_s, token);
        const e_row = table.i8Slice(table.off_emb_q + @as(usize, token) * d, d);
        for (0..d) |i| x[i] = @as(f32, @floatFromInt(e_row[i])) * e_scale;

        var norm_buf: [max_d]f32 = undefined;
        var g_buf: [max_d]f32 = undefined;
        var x_q: [max_d]i8 = undefined;
        var qkv: [3 * max_d]f32 = undefined;
        var attn_out: [max_d]f32 = undefined;
        var proj_buf: [max_d]f32 = undefined;
        var ff_buf: [max_ff]f32 = undefined;
        var ff_q: [max_ff]i8 = undefined;
        var scores: [max_seq]f32 = undefined;

        const inv_sqrt_hd: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(head_dim)));
        const cos_row = self.rope_cos[pos * half ..][0..half];
        const sin_row = self.rope_sin[pos * half ..][0..half];

        for (0..table.n_layers) |l| {
            const lo = table.layers[l];
            table.readF32Slice(lo.g_attn, g_buf[0..d]);
            rmsNorm(norm_buf[0..d], x[0..d], g_buf[0..d]);
            const s_in = quantizeAct(norm_buf[0..d], x_q[0..d]);

            matvecI8(qkv[0 .. 3 * d], table.i8Slice(lo.w_qkv_q, 3 * d * d), table.bytes[lo.w_qkv_s..], x_q[0..d], s_in, 3 * d, d);
            const q = qkv[0..d];
            const k_cur = qkv[d .. 2 * d];
            const v_cur = qkv[2 * d .. 3 * d];

            // Apply RoPE to Q and K
            for (0..n_heads) |h| {
                const base = h * head_dim;
                for (0..half) |i| {
                    const c = cos_row[i];
                    const s = sin_row[i];
                    const q0 = q[base + 2 * i];
                    const q1 = q[base + 2 * i + 1];
                    q[base + 2 * i] = q0 * c - q1 * s;
                    q[base + 2 * i + 1] = q0 * s + q1 * c;
                    const k0 = k_cur[base + 2 * i];
                    const k1 = k_cur[base + 2 * i + 1];
                    k_cur[base + 2 * i] = k0 * c - k1 * s;
                    k_cur[base + 2 * i + 1] = k0 * s + k1 * c;
                }
            }

            // Store K, V in f16 cache for this node
            const k_dst = self.kvSlice(idx, l, 0);
            const v_dst = self.kvSlice(idx, l, 1);
            for (0..d) |i| {
                k_dst[i] = @floatCast(k_cur[i]);
                v_dst[i] = @floatCast(v_cur[i]);
            }

            // Multi-head causal attention over chain[0..pos+1] (vectorized 8-wide)
            const seq_n = pos + 1;
            const VF8 = @Vector(8, f32);
            const VH8 = @Vector(8, f16);
            for (0..n_heads) |h| {
                const base = h * head_dim;
                const qh = q[base..][0..head_dim];
                var max_s: f32 = -std.math.inf(f32);
                for (0..seq_n) |t| {
                    const kt = self.kvSlice(chain[t], l, 0)[base..][0..head_dim];
                    var dot_v: VF8 = @splat(0);
                    var i: usize = 0;
                    while (i + 8 <= head_dim) : (i += 8) {
                        const qv: VF8 = qh[i..][0..8].*;
                        const kv: VF8 = @floatCast(@as(VH8, kt[i..][0..8].*));
                        dot_v += qv * kv;
                    }
                    var dot = @reduce(.Add, dot_v);
                    while (i < head_dim) : (i += 1) dot += qh[i] * @as(f32, @floatCast(kt[i]));
                    const sc = dot * inv_sqrt_hd;
                    scores[t] = sc;
                    if (sc > max_s) max_s = sc;
                }
                var sum_exp: f32 = 0;
                for (0..seq_n) |t| {
                    const e = fmath.exp(scores[t] - max_s);
                    scores[t] = e;
                    sum_exp += e;
                }
                const inv_sum = 1.0 / sum_exp;
                const out_h = attn_out[base..][0..head_dim];
                @memset(out_h, 0);
                for (0..seq_n) |t| {
                    const w = scores[t] * inv_sum;
                    const wv: VF8 = @splat(w);
                    const vt = self.kvSlice(chain[t], l, 1)[base..][0..head_dim];
                    var i: usize = 0;
                    while (i + 8 <= head_dim) : (i += 8) {
                        var ov: VF8 = out_h[i..][0..8].*;
                        const vv: VF8 = @floatCast(@as(VH8, vt[i..][0..8].*));
                        ov += wv * vv;
                        out_h[i..][0..8].* = ov;
                    }
                    while (i < head_dim) : (i += 1) out_h[i] += w * @as(f32, @floatCast(vt[i]));
                }
            }

            // Output projection + residual
            const s_o = quantizeAct(attn_out[0..d], x_q[0..d]);
            matvecI8(proj_buf[0..d], table.i8Slice(lo.w_o_q, d * d), table.bytes[lo.w_o_s..], x_q[0..d], s_o, d, d);
            for (0..d) |i| x[i] += proj_buf[i];

            // FFN: RMSNorm -> W_f1 -> ReLU^2 -> W_f2 + residual
            table.readF32Slice(lo.g_ffn, g_buf[0..d]);
            rmsNorm(norm_buf[0..d], x[0..d], g_buf[0..d]);
            const s_f1 = quantizeAct(norm_buf[0..d], x_q[0..d]);
            matvecI8(ff_buf[0..d_ff], table.i8Slice(lo.w_f1_q, d_ff * d), table.bytes[lo.w_f1_s..], x_q[0..d], s_f1, d_ff, d);
            for (0..d_ff) |i| {
                const v = ff_buf[i];
                ff_buf[i] = if (v > 0) v * v else 0;
            }
            const s_f2 = quantizeAct(ff_buf[0..d_ff], ff_q[0..d_ff]);
            matvecI8(proj_buf[0..d], table.i8Slice(lo.w_f2_q, d * d_ff), table.bytes[lo.w_f2_s..], ff_q[0..d_ff], s_f2, d, d_ff);
            for (0..d) |i| x[i] += proj_buf[i];
        }

        // Final RMSNorm
        table.readF32Slice(table.off_g_final, g_buf[0..d]);
        self.nodes[idx] = .{
            .parent = parent_key,
            .token = token,
            .pos = @intCast(pos),
            .edge_logp = edge_lp,
            .top_ready = false,
            .log_z_top = 0,
        };
        rmsNorm(self.hFinalSlice(idx), x[0..d], g_buf[0..d]);
        self.putChild(parent_key, token, idx);
        return idx;
    }

    pub const ScoreResult = struct {
        body_logp: f64,
        right_logp: f64,
    };

    /// Score a candidate token sequence `tokens` (after `prefix_tokens`, which starts with `<bos>`),
    /// plus optional `right_tok` (`<latin>` or `<eos>`). Clears the cache cleanly if near full.
    pub fn scoreSequence(
        self: *Evaluator,
        table: Table,
        prefix_tokens: []const u16,
        cand_tokens: []const u16,
        right_tok: ?u16,
    ) ScoreResult {
        const needed = prefix_tokens.len + cand_tokens.len;
        if (needed == 0 or needed > max_seq) return .{ .body_logp = 0, .right_logp = 0 };
        if (self.node_count + needed + 2 >= cache_cap) self.clearCache();

        var cur: ?u16 = null;
        for (prefix_tokens) |tok| {
            cur = self.stepNode(table, cur, tok, false);
        }
        var body: f64 = 0;
        for (cand_tokens, 0..) |tok, ci| {
            const is_last = (ci + 1 == cand_tokens.len) and right_tok == null;
            if (is_last and cur != null) {
                // Leaf token needs no Transformer forward pass unless right_tok is requested!
                var lp = self.scoreNext(table, cur.?, tok);
                if (tok == unk_id) lp -= 4.0;
                body += lp;
            } else {
                const next = self.stepNode(table, cur, tok, true);
                var lp = self.nodes[next].edge_logp;
                if (tok == unk_id) lp -= 4.0;
                body += lp;
                cur = next;
            }
        }
        const right: f64 = if (right_tok) |rt|
            (if (cur) |c| self.scoreNext(table, c, rt) else 0)
        else
            0;
        return .{ .body_logp = body, .right_logp = right };
    }

    const PendingStep = struct {
        parent_opt: ?u16,
        token: u16,
    };

    fn ensureTopLogitsBatch(self: *Evaluator, table: Table, node_ids: []const u16) void {
        var todo: [24]u16 = undefined;
        var todo_n: usize = 0;
        for (node_ids) |nid| {
            if (self.nodes[nid].top_ready) continue;
            var dup = false;
            for (todo[0..todo_n]) |prev| {
                if (prev == nid) {
                    dup = true;
                    break;
                }
            }
            if (!dup and todo_n < todo.len) {
                todo[todo_n] = nid;
                todo_n += 1;
            }
        }
        if (todo_n == 0) return;
        const d = table.d;
        var off: usize = 0;
        while (off < todo_n) {
            const rem = todo_n - off;
            if (rem == 1) {
                self.ensureTopLogits(table, todo[off]);
                off += 1;
                continue;
            }
            const chunk = @min(rem, 8);
            var x_qs: [8][max_d]i8 = undefined;
            var x_scales: [8]f32 = undefined;
            for (0..chunk) |b| {
                x_scales[b] = quantizeAct(self.hFinalSlice(todo[off + b]), x_qs[b][0..d]);
            }
            switch (chunk) {
                2 => self.finishTopLogitsBatch(2, table, todo[off..][0..2], &x_qs, &x_scales),
                3 => self.finishTopLogitsBatch(3, table, todo[off..][0..3], &x_qs, &x_scales),
                4 => self.finishTopLogitsBatch(4, table, todo[off..][0..4], &x_qs, &x_scales),
                5 => self.finishTopLogitsBatch(5, table, todo[off..][0..5], &x_qs, &x_scales),
                6 => self.finishTopLogitsBatch(6, table, todo[off..][0..6], &x_qs, &x_scales),
                7 => self.finishTopLogitsBatch(7, table, todo[off..][0..7], &x_qs, &x_scales),
                8 => self.finishTopLogitsBatch(8, table, todo[off..][0..8], &x_qs, &x_scales),
                else => unreachable,
            }
            off += chunk;
        }
    }

    fn finishTopLogitsBatch(
        self: *Evaluator,
        comptime B: usize,
        table: Table,
        nids: []const u16,
        x_qs: *const [8][max_d]i8,
        x_scales: *const [8]f32,
    ) void {
        const d = table.d;
        var outs_head: [B][]f32 = undefined;
        var outs_cls: [B][]f32 = undefined;
        var xs: [B][]const i8 = undefined;
        var scales: [B]f32 = undefined;
        inline for (0..B) |b| {
            const out = self.topLogitsSlice(nids[b]);
            outs_head[b] = out[0..table.head_size];
            outs_cls[b] = out[table.head_size .. table.head_size + table.n_clusters];
            xs[b] = x_qs[b][0..d];
            scales[b] = x_scales[b];
        }
        matmatI8(B, outs_head, table.i8Slice(table.off_emb_q, table.head_size * d), table.bytes[table.off_emb_s..], xs, scales, table.head_size, d);
        matmatI8(B, outs_cls, table.i8Slice(table.off_cls_q, table.n_clusters * d), table.bytes[table.off_cls_s..], xs, scales, table.n_clusters, d);
        inline for (0..B) |b| {
            const out = self.topLogitsSlice(nids[b]);
            for (0..table.head_size) |i| out[i] += table.f32At(table.off_b_tok, i);
            for (0..table.n_clusters) |c| out[table.head_size + c] += table.f32At(table.off_b_cls, c);
            self.nodes[nids[b]].log_z_top = logSumExp(out[0..self.head_total]);
            self.nodes[nids[b]].top_ready = true;
        }
    }

    /// Batched Transformer forward pass for `B` (`2..4`) independent sibling trie
    /// nodes at the same depth, sharing one weight-matrix read per layer.
    /// Produces bit-identical K/V, hidden states, and edge log-probs to `stepNode`.
    fn stepNodesChunk(self: *Evaluator, comptime B: usize, table: Table, steps: []const PendingStep) void {
        const d = table.d;
        const d_ff = table.d_ff;
        const n_heads = table.n_heads;
        const head_dim = table.head_dim;
        const half = head_dim / 2;

        var idxs: [B]u16 = undefined;
        var parent_keys: [B]u16 = undefined;
        var positions: [B]usize = undefined;
        var edge_lps: [B]f32 = undefined;
        var chains: [B][max_seq]u16 = undefined;
        var xs_f: [B][max_d]f32 = undefined;

        inline for (0..B) |b| {
            const st = steps[b];
            const parent_key: u16 = st.parent_opt orelse std.math.maxInt(u16);
            parent_keys[b] = parent_key;
            const pos: usize = if (st.parent_opt) |p| self.nodes[p].pos + 1 else 0;
            positions[b] = pos;
            edge_lps[b] = if (st.parent_opt) |p| self.scoreNext(table, p, st.token) else 0;
            if (st.parent_opt) |p0| {
                var cur = p0;
                var k = pos;
                while (k > 0) {
                    k -= 1;
                    chains[b][k] = cur;
                    cur = self.nodes[cur].parent;
                }
            }
            const idx: u16 = @intCast(self.node_count);
            self.node_count += 1;
            idxs[b] = idx;
            chains[b][pos] = idx;

            const e_scale = table.f32At(table.off_emb_s, st.token);
            const e_row = table.i8Slice(table.off_emb_q + @as(usize, st.token) * d, d);
            for (0..d) |i| xs_f[b][i] = @as(f32, @floatFromInt(e_row[i])) * e_scale;
        }

        var g_buf: [max_d]f32 = undefined;
        var norm_buf: [max_d]f32 = undefined;
        var x_qs: [B][max_d]i8 = undefined;
        var x_scales: [B]f32 = undefined;
        var qkvs: [B][3 * max_d]f32 = undefined;
        var attn_outs: [B][max_d]f32 = undefined;
        var proj_bufs: [B][max_d]f32 = undefined;
        var ff_bufs: [B][max_ff]f32 = undefined;
        var ff_qs: [B][max_ff]i8 = undefined;
        var scores: [max_seq]f32 = undefined;

        const inv_sqrt_hd: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(head_dim)));
        const VF8 = @Vector(8, f32);
        const VH8 = @Vector(8, f16);

        for (0..table.n_layers) |l| {
            const lo = table.layers[l];
            table.readF32Slice(lo.g_attn, g_buf[0..d]);
            var x_slices: [B][]const i8 = undefined;
            var qkv_slices: [B][]f32 = undefined;
            inline for (0..B) |b| {
                rmsNorm(norm_buf[0..d], xs_f[b][0..d], g_buf[0..d]);
                x_scales[b] = quantizeAct(norm_buf[0..d], x_qs[b][0..d]);
                x_slices[b] = x_qs[b][0..d];
                qkv_slices[b] = qkvs[b][0 .. 3 * d];
            }
            matmatI8(B, qkv_slices, table.i8Slice(lo.w_qkv_q, 3 * d * d), table.bytes[lo.w_qkv_s..], x_slices, x_scales, 3 * d, d);

            inline for (0..B) |b| {
                const pos = positions[b];
                const idx = idxs[b];
                const cos_row = self.rope_cos[pos * half ..][0..half];
                const sin_row = self.rope_sin[pos * half ..][0..half];
                const q = qkvs[b][0..d];
                const k_cur = qkvs[b][d .. 2 * d];
                const v_cur = qkvs[b][2 * d .. 3 * d];

                for (0..n_heads) |h| {
                    const base = h * head_dim;
                    for (0..half) |i| {
                        const c = cos_row[i];
                        const s = sin_row[i];
                        const q0 = q[base + 2 * i];
                        const q1 = q[base + 2 * i + 1];
                        q[base + 2 * i] = q0 * c - q1 * s;
                        q[base + 2 * i + 1] = q0 * s + q1 * c;
                        const k0 = k_cur[base + 2 * i];
                        const k1 = k_cur[base + 2 * i + 1];
                        k_cur[base + 2 * i] = k0 * c - k1 * s;
                        k_cur[base + 2 * i + 1] = k0 * s + k1 * c;
                    }
                }
                const k_dst = self.kvSlice(idx, l, 0);
                const v_dst = self.kvSlice(idx, l, 1);
                for (0..d) |i| {
                    k_dst[i] = @floatCast(k_cur[i]);
                    v_dst[i] = @floatCast(v_cur[i]);
                }

                const seq_n = pos + 1;
                for (0..n_heads) |h| {
                    const base = h * head_dim;
                    const qh = q[base..][0..head_dim];
                    var max_s: f32 = -std.math.inf(f32);
                    for (0..seq_n) |t| {
                        const kt = self.kvSlice(chains[b][t], l, 0)[base..][0..head_dim];
                        var dot_v: VF8 = @splat(0);
                        var i: usize = 0;
                        while (i + 8 <= head_dim) : (i += 8) {
                            const qv: VF8 = qh[i..][0..8].*;
                            const kv: VF8 = @floatCast(@as(VH8, kt[i..][0..8].*));
                            dot_v += qv * kv;
                        }
                        var dot = @reduce(.Add, dot_v);
                        while (i < head_dim) : (i += 1) dot += qh[i] * @as(f32, @floatCast(kt[i]));
                        const sc = dot * inv_sqrt_hd;
                        scores[t] = sc;
                        if (sc > max_s) max_s = sc;
                    }
                    var sum_exp: f32 = 0;
                    for (0..seq_n) |t| {
                        const e = fmath.exp(scores[t] - max_s);
                        scores[t] = e;
                        sum_exp += e;
                    }
                    const inv_sum = 1.0 / sum_exp;
                    const out_h = attn_outs[b][base..][0..head_dim];
                    @memset(out_h, 0);
                    for (0..seq_n) |t| {
                        const w = scores[t] * inv_sum;
                        const wv: VF8 = @splat(w);
                        const vt = self.kvSlice(chains[b][t], l, 1)[base..][0..head_dim];
                        var i: usize = 0;
                        while (i + 8 <= head_dim) : (i += 8) {
                            var ov: VF8 = out_h[i..][0..8].*;
                            const vv: VF8 = @floatCast(@as(VH8, vt[i..][0..8].*));
                            ov += wv * vv;
                            out_h[i..][0..8].* = ov;
                        }
                        while (i < head_dim) : (i += 1) out_h[i] += w * @as(f32, @floatCast(vt[i]));
                    }
                }
            }

            var proj_slices: [B][]f32 = undefined;
            inline for (0..B) |b| {
                x_scales[b] = quantizeAct(attn_outs[b][0..d], x_qs[b][0..d]);
                x_slices[b] = x_qs[b][0..d];
                proj_slices[b] = proj_bufs[b][0..d];
            }
            matmatI8(B, proj_slices, table.i8Slice(lo.w_o_q, d * d), table.bytes[lo.w_o_s..], x_slices, x_scales, d, d);
            table.readF32Slice(lo.g_ffn, g_buf[0..d]);
            var ff_slices: [B][]f32 = undefined;
            inline for (0..B) |b| {
                for (0..d) |i| xs_f[b][i] += proj_bufs[b][i];
                rmsNorm(norm_buf[0..d], xs_f[b][0..d], g_buf[0..d]);
                x_scales[b] = quantizeAct(norm_buf[0..d], x_qs[b][0..d]);
                x_slices[b] = x_qs[b][0..d];
                ff_slices[b] = ff_bufs[b][0..d_ff];
            }
            matmatI8(B, ff_slices, table.i8Slice(lo.w_f1_q, d_ff * d), table.bytes[lo.w_f1_s..], x_slices, x_scales, d_ff, d);
            var ff_q_slices: [B][]const i8 = undefined;
            inline for (0..B) |b| {
                for (0..d_ff) |i| {
                    const v = ff_bufs[b][i];
                    ff_bufs[b][i] = if (v > 0) v * v else 0;
                }
                x_scales[b] = quantizeAct(ff_bufs[b][0..d_ff], ff_qs[b][0..d_ff]);
                ff_q_slices[b] = ff_qs[b][0..d_ff];
            }
            matmatI8(B, proj_slices, table.i8Slice(lo.w_f2_q, d * d_ff), table.bytes[lo.w_f2_s..], ff_q_slices, x_scales, d, d_ff);
            inline for (0..B) |b| {
                for (0..d) |i| xs_f[b][i] += proj_bufs[b][i];
            }
        }

        table.readF32Slice(table.off_g_final, g_buf[0..d]);
        inline for (0..B) |b| {
            const idx = idxs[b];
            self.nodes[idx] = .{
                .parent = parent_keys[b],
                .token = steps[b].token,
                .pos = @intCast(positions[b]),
                .edge_logp = edge_lps[b],
                .top_ready = false,
                .log_z_top = 0,
            };
            rmsNorm(self.hFinalSlice(idx), xs_f[b][0..d], g_buf[0..d]);
            self.putChild(parent_keys[b], steps[b].token, idx);
        }
    }

    fn stepNodesBatch(self: *Evaluator, table: Table, pending: []const PendingStep) void {
        var off: usize = 0;
        while (off < pending.len) {
            const rem = pending.len - off;
            if (rem == 1) {
                _ = self.stepNode(table, pending[off].parent_opt, pending[off].token, true);
                off += 1;
            } else {
                const chunk = @min(rem, 8);
                switch (chunk) {
                    2 => self.stepNodesChunk(2, table, pending[off..][0..2]),
                    3 => self.stepNodesChunk(3, table, pending[off..][0..3]),
                    4 => self.stepNodesChunk(4, table, pending[off..][0..4]),
                    5 => self.stepNodesChunk(5, table, pending[off..][0..5]),
                    6 => self.stepNodesChunk(6, table, pending[off..][0..6]),
                    7 => self.stepNodesChunk(7, table, pending[off..][0..7]),
                    8 => self.stepNodesChunk(8, table, pending[off..][0..8]),
                    else => unreachable,
                }
                off += chunk;
            }
        }
    }

    /// Score multiple candidates sharing `prefix_tokens` level-by-level with
    /// batched int8 matmul (up to 4 sibling nodes per weight read) and a single
    /// upfront cache check. Output is bit-identical to sequential `scoreSequence`.
    pub fn scoreBatch(
        self: *Evaluator,
        table: Table,
        prefix_tokens: []const u16,
        cands: []const []const u16,
        right_tok: ?u16,
        out: []ScoreResult,
    ) void {
        const max_batch: usize = 24;
        if (cands.len == 0) return;
        if (cands.len == 1 or cands.len > max_batch) {
            for (cands, out) |cand, *res| {
                res.* = self.scoreSequence(table, prefix_tokens, cand, right_tok);
            }
            return;
        }
        // Count uncached nodes needed across the batch (excluding leaves when right_tok == null)
        // so already-cached live-typing prefixes do not trigger unnecessary cache clears.
        var max_len: usize = 0;
        var worst_cold: usize = prefix_tokens.len;
        var new_nodes: usize = 0;
        var p_cur: ?u16 = null;
        var p_miss = false;
        for (prefix_tokens) |tok| {
            if (!p_miss) {
                const pk: u16 = p_cur orelse std.math.maxInt(u16);
                if (self.findChild(pk, tok)) |hit| {
                    p_cur = hit;
                } else {
                    p_miss = true;
                    new_nodes += 1;
                }
            } else {
                new_nodes += 1;
            }
        }
        for (cands) |cand| {
            const needed = prefix_tokens.len + cand.len;
            if (needed == 0 or needed > max_seq) continue;
            if (cand.len > max_len) max_len = cand.len;
            const steps = if (right_tok == null and cand.len > 0) cand.len - 1 else cand.len;
            worst_cold += steps;
            if (p_miss) {
                new_nodes += steps;
            } else {
                var cur = p_cur;
                for (cand[0..steps], 0..) |tok, si| {
                    const pk: u16 = cur orelse std.math.maxInt(u16);
                    if (self.findChild(pk, tok)) |hit| {
                        cur = hit;
                    } else {
                        new_nodes += steps - si;
                        break;
                    }
                }
            }
        }
        if (worst_cold + 2 >= cache_cap) {
            for (cands, out) |cand, *res| {
                res.* = self.scoreSequence(table, prefix_tokens, cand, right_tok);
            }
            return;
        }
        if (self.node_count + new_nodes + 2 >= cache_cap) self.clearCache();

        var root_cur: ?u16 = null;
        for (prefix_tokens) |tok| {
            root_cur = self.stepNode(table, root_cur, tok, false);
        }

        var curs: [max_batch]?u16 = undefined;
        var active: [max_batch]bool = undefined;
        var bodies: [max_batch]f64 = @splat(0);
        for (cands, 0..) |cand, j| {
            const needed = prefix_tokens.len + cand.len;
            if (needed == 0 or needed > max_seq) {
                active[j] = false;
                curs[j] = null;
                out[j] = .{ .body_logp = 0, .right_logp = 0 };
            } else {
                active[j] = true;
                curs[j] = root_cur;
            }
        }

        var parents_buf: [max_batch]u16 = undefined;
        var pending_buf: [max_batch]PendingStep = undefined;

        for (0..max_len) |ci| {
            // 1. Batch-compute missing top-level adaptive softmax logits for all parents at this level.
            var pn: usize = 0;
            for (cands, 0..) |cand, j| {
                if (!active[j] or ci >= cand.len) continue;
                const p = curs[j] orelse continue;
                const is_last = (ci + 1 == cand.len) and right_tok == null;
                if (is_last) {
                    if (!self.nodes[p].top_ready) {
                        parents_buf[pn] = p;
                        pn += 1;
                    }
                } else {
                    if (self.findChild(p, cand[ci])) |hit| {
                        if (std.math.isNan(self.nodes[hit].edge_logp) and !self.nodes[p].top_ready) {
                            parents_buf[pn] = p;
                            pn += 1;
                        }
                    } else if (!self.nodes[p].top_ready) {
                        parents_buf[pn] = p;
                        pn += 1;
                    }
                }
            }
            if (pn > 0) self.ensureTopLogitsBatch(table, parents_buf[0..pn]);

            // 2. Collect unique uncached non-leaf transitions at this level and step them in a batch.
            var sn: usize = 0;
            for (cands, 0..) |cand, j| {
                if (!active[j] or ci >= cand.len) continue;
                const is_last = (ci + 1 == cand.len) and right_tok == null;
                if (is_last and curs[j] != null) continue;
                const parent_key: u16 = curs[j] orelse std.math.maxInt(u16);
                const tok = cand[ci];
                if (self.findChild(parent_key, tok) != null) continue;
                var dup = false;
                for (pending_buf[0..sn]) |prev| {
                    const prev_key: u16 = prev.parent_opt orelse std.math.maxInt(u16);
                    if (prev_key == parent_key and prev.token == tok) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    pending_buf[sn] = .{ .parent_opt = curs[j], .token = tok };
                    sn += 1;
                }
            }
            if (sn > 0) self.stepNodesBatch(table, pending_buf[0..sn]);

            // 3. Accumulate log-probs and advance each active candidate.
            for (cands, 0..) |cand, j| {
                if (!active[j] or ci >= cand.len) continue;
                const tok = cand[ci];
                const is_last = (ci + 1 == cand.len) and right_tok == null;
                if (is_last and curs[j] != null) {
                    var lp = self.scoreNext(table, curs[j].?, tok);
                    if (tok == unk_id) lp -= 4.0;
                    bodies[j] += lp;
                } else {
                    const parent_key: u16 = curs[j] orelse std.math.maxInt(u16);
                    const next = self.findChild(parent_key, tok).?;
                    if (curs[j] != null and std.math.isNan(self.nodes[next].edge_logp)) {
                        self.nodes[next].edge_logp = self.scoreNext(table, curs[j].?, tok);
                    }
                    var lp = self.nodes[next].edge_logp;
                    if (tok == unk_id) lp -= 4.0;
                    bodies[j] += lp;
                    curs[j] = next;
                }
            }
        }

        if (right_tok) |rt| {
            var pn: usize = 0;
            for (cands, 0..) |_, j| {
                if (!active[j]) continue;
                if (curs[j]) |c| {
                    if (!self.nodes[c].top_ready) {
                        parents_buf[pn] = c;
                        pn += 1;
                    }
                }
            }
            if (pn > 0) self.ensureTopLogitsBatch(table, parents_buf[0..pn]);
            for (cands, 0..) |_, j| {
                if (!active[j]) continue;
                const right: f64 = if (curs[j]) |c| self.scoreNext(table, c, rt) else 0;
                out[j] = .{ .body_logp = bodies[j], .right_logp = right };
            }
        } else {
            for (cands, 0..) |_, j| {
                if (!active[j]) continue;
                out[j] = .{ .body_logp = bodies[j], .right_logp = 0 };
            }
        }
    }
};

fn rmsNorm(out: []f32, x: []const f32, weight: []const f32) void {
    const VF8 = @Vector(8, f32);
    var sq_v: VF8 = @splat(0);
    var i: usize = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const xv: VF8 = x[i..][0..8].*;
        sq_v += xv * xv;
    }
    var sum_sq = @reduce(.Add, sq_v);
    while (i < x.len) : (i += 1) sum_sq += x[i] * x[i];
    const inv: f32 = 1.0 / @sqrt(sum_sq / @as(f32, @floatFromInt(x.len)) + 1e-5);
    const inv_v: VF8 = @splat(inv);
    i = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const xv: VF8 = x[i..][0..8].*;
        const gv: VF8 = weight[i..][0..8].*;
        out[i..][0..8].* = xv * inv_v * gv;
    }
    while (i < x.len) : (i += 1) out[i] = x[i] * inv * weight[i];
}

fn quantizeAct(x: []const f32, out_q: []i8) f32 {
    const VF8 = @Vector(8, f32);
    const VI8 = @Vector(8, i8);
    var max_v: VF8 = @splat(0);
    var i: usize = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const av = @abs(@as(VF8, x[i..][0..8].*));
        max_v = @max(max_v, av);
    }
    var max_abs = @reduce(.Max, max_v);
    while (i < x.len) : (i += 1) {
        const a = @abs(x[i]);
        if (a > max_abs) max_abs = a;
    }
    if (max_abs <= 1e-8) {
        @memset(out_q, 0);
        return 1.0;
    }
    const scale = max_abs / 127.0;
    const inv = 127.0 / max_abs;
    const inv_v: VF8 = @splat(inv);
    const lo_v: VF8 = @splat(-127.0);
    const hi_v: VF8 = @splat(127.0);
    i = 0;
    while (i + 8 <= x.len) : (i += 8) {
        const r = @round(@as(VF8, x[i..][0..8].*) * inv_v);
        const clamped = @min(@max(r, lo_v), hi_v);
        out_q[i..][0..8].* = @as(VI8, @intFromFloat(clamped));
    }
    while (i < x.len) : (i += 1) {
        const r = @round(x[i] * inv);
        out_q[i] = @intFromFloat(std.math.clamp(r, -127.0, 127.0));
    }
    return scale;
}

fn logSumExp(xs: []const f32) f32 {
    const VF4 = @Vector(4, f32);
    var mv: VF4 = @splat(-std.math.inf(f32));
    var i: usize = 0;
    while (i + 4 <= xs.len) : (i += 4) {
        mv = @max(mv, @as(VF4, xs[i..][0..4].*));
    }
    var m = @reduce(.Max, mv);
    while (i < xs.len) : (i += 1) {
        if (xs[i] > m) m = xs[i];
    }
    const m_splat: VF4 = @splat(m);
    var sv: VF4 = @splat(0);
    i = 0;
    while (i + 4 <= xs.len) : (i += 4) {
        const d: [4]f32 = @as(VF4, xs[i..][0..4].*) - m_splat;
        sv += VF4{ fmath.exp(d[0]), fmath.exp(d[1]), fmath.exp(d[2]), fmath.exp(d[3]) };
    }
    var sum = @reduce(.Add, sv);
    while (i < xs.len) : (i += 1) sum += fmath.exp(xs[i] - m);
    return m + fmath.log(sum);
}

inline fn f32AtBytes(b: []const u8, idx: usize) f32 {
    return @bitCast(std.mem.readInt(u32, b[idx * 4 ..][0..4], .little));
}

inline fn sdot16(acc: @Vector(4, i32), a: @Vector(16, i8), b: @Vector(16, i8)) @Vector(4, i32) {
    var out = acc;
    asm ("sdot %[out].4s, %[a].16b, %[b].16b"
        : [out] "+w" (out),
        : [a] "w" (a),
          [b] "w" (b),
    );
    return out;
}

/// 4-row unrolled 16-wide SIMD int8 matvec: reuses `x` across 4 rows of `w`.
/// Uses ARM64 `sdot` when `.dotprod` is enabled (bit-identical i32 dot product),
/// and portable 16-wide i16->i32 pairwise SIMD everywhere else (exact for [-127, 127]:
/// 2 * 127^2 = 32,258 <= 32,767).
fn matvecI8(out: []f32, w: []const i8, scales_bytes: []const u8, x: []const i8, x_scale: f32, rows: usize, cols: usize) void {
    const V16i8 = @Vector(16, i8);
    const V8i8 = @Vector(8, i8);
    const V8i16 = @Vector(8, i16);
    const V4i32 = @Vector(4, i32);
    const even_idx = [4]i32{ 0, 2, 4, 6 };
    const odd_idx = [4]i32{ 1, 3, 5, 7 };

    var r: usize = 0;
    while (r + 4 <= rows) : (r += 4) {
        var a0: V4i32 = @splat(0);
        var a1: V4i32 = @splat(0);
        var a2: V4i32 = @splat(0);
        var a3: V4i32 = @splat(0);
        const r0 = w[r * cols ..];
        const r1 = w[(r + 1) * cols ..];
        const r2 = w[(r + 2) * cols ..];
        const r3 = w[(r + 3) * cols ..];
        var c: usize = 0;
        if (comptime has_aarch64_dotprod) {
            while (c + 16 <= cols) : (c += 16) {
                const xv: V16i8 = x[c..][0..16].*;
                a0 = sdot16(a0, r0[c..][0..16].*, xv);
                a1 = sdot16(a1, r1[c..][0..16].*, xv);
                a2 = sdot16(a2, r2[c..][0..16].*, xv);
                a3 = sdot16(a3, r3[c..][0..16].*, xv);
            }
        } else {
            while (c + 16 <= cols) : (c += 16) {
                const xlo: V8i16 = @as(V8i8, x[c..][0..8].*);
                const xhi: V8i16 = @as(V8i8, x[c + 8 ..][0..8].*);

                const s0: V8i16 = @as(V8i16, @as(V8i8, r0[c..][0..8].*)) * xlo + @as(V8i16, @as(V8i8, r0[c + 8 ..][0..8].*)) * xhi;
                const s1: V8i16 = @as(V8i16, @as(V8i8, r1[c..][0..8].*)) * xlo + @as(V8i16, @as(V8i8, r1[c + 8 ..][0..8].*)) * xhi;
                const s2: V8i16 = @as(V8i16, @as(V8i8, r2[c..][0..8].*)) * xlo + @as(V8i16, @as(V8i8, r2[c + 8 ..][0..8].*)) * xhi;
                const s3: V8i16 = @as(V8i16, @as(V8i8, r3[c..][0..8].*)) * xlo + @as(V8i16, @as(V8i8, r3[c + 8 ..][0..8].*)) * xhi;

                a0 += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
                a1 += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
                a2 += @as(V4i32, @shuffle(i16, s2, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s2, undefined, odd_idx));
                a3 += @as(V4i32, @shuffle(i16, s3, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s3, undefined, odd_idx));
            }
        }
        while (c + 8 <= cols) : (c += 8) {
            const xv: V8i16 = @as(V8i8, x[c..][0..8].*);
            const s0: V8i16 = @as(V8i16, @as(V8i8, r0[c..][0..8].*)) * xv;
            const s1: V8i16 = @as(V8i16, @as(V8i8, r1[c..][0..8].*)) * xv;
            const s2: V8i16 = @as(V8i16, @as(V8i8, r2[c..][0..8].*)) * xv;
            const s3: V8i16 = @as(V8i16, @as(V8i8, r3[c..][0..8].*)) * xv;
            a0 += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
            a1 += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
            a2 += @as(V4i32, @shuffle(i16, s2, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s2, undefined, odd_idx));
            a3 += @as(V4i32, @shuffle(i16, s3, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s3, undefined, odd_idx));
        }
        out[r] = @as(f32, @floatFromInt(@reduce(.Add, a0))) * f32AtBytes(scales_bytes, r) * x_scale;
        out[r + 1] = @as(f32, @floatFromInt(@reduce(.Add, a1))) * f32AtBytes(scales_bytes, r + 1) * x_scale;
        out[r + 2] = @as(f32, @floatFromInt(@reduce(.Add, a2))) * f32AtBytes(scales_bytes, r + 2) * x_scale;
        out[r + 3] = @as(f32, @floatFromInt(@reduce(.Add, a3))) * f32AtBytes(scales_bytes, r + 3) * x_scale;
    }
    while (r < rows) : (r += 1) {
        var acc: V4i32 = @splat(0);
        const row = w[r * cols ..];
        var c: usize = 0;
        if (comptime has_aarch64_dotprod) {
            while (c + 16 <= cols) : (c += 16) {
                acc = sdot16(acc, row[c..][0..16].*, x[c..][0..16].*);
            }
        } else {
            while (c + 16 <= cols) : (c += 16) {
                const xlo: V8i16 = @as(V8i8, x[c..][0..8].*);
                const xhi: V8i16 = @as(V8i8, x[c + 8 ..][0..8].*);
                const s: V8i16 = @as(V8i16, @as(V8i8, row[c..][0..8].*)) * xlo + @as(V8i16, @as(V8i8, row[c + 8 ..][0..8].*)) * xhi;
                acc += @as(V4i32, @shuffle(i16, s, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s, undefined, odd_idx));
            }
        }
        while (c + 8 <= cols) : (c += 8) {
            const xv: V8i16 = @as(V8i8, x[c..][0..8].*);
            const s: V8i16 = @as(V8i16, @as(V8i8, row[c..][0..8].*)) * xv;
            acc += @as(V4i32, @shuffle(i16, s, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s, undefined, odd_idx));
        }
        out[r] = @as(f32, @floatFromInt(@reduce(.Add, acc))) * f32AtBytes(scales_bytes, r) * x_scale;
    }
}

/// Batched int8 matrix-matrix multiply (`B` activation vectors against one
/// shared weight matrix `w`): loads each weight row once across `B` inputs.
/// Bit-identical to calling `matvecI8` independently for each input.
fn matmatI8(
    comptime B: usize,
    outs: [B][]f32,
    w: []const i8,
    scales_bytes: []const u8,
    xs: [B][]const i8,
    x_scales: [B]f32,
    rows: usize,
    cols: usize,
) void {
    const V16i8 = @Vector(16, i8);
    const V8i8 = @Vector(8, i8);
    const V8i16 = @Vector(8, i16);
    const V4i32 = @Vector(4, i32);
    const even_idx = [4]i32{ 0, 2, 4, 6 };
    const odd_idx = [4]i32{ 1, 3, 5, 7 };

    var r: usize = 0;
    if (comptime B <= 4) {
        while (r + 4 <= rows) : (r += 4) {
            var a0: [B]V4i32 = @splat(@splat(0));
            var a1: [B]V4i32 = @splat(@splat(0));
            var a2: [B]V4i32 = @splat(@splat(0));
            var a3: [B]V4i32 = @splat(@splat(0));
            const r0 = w[r * cols ..];
            const r1 = w[(r + 1) * cols ..];
            const r2 = w[(r + 2) * cols ..];
            const r3 = w[(r + 3) * cols ..];
            var c: usize = 0;
            if (comptime has_aarch64_dotprod) {
                while (c + 16 <= cols) : (c += 16) {
                    const w0: V16i8 = r0[c..][0..16].*;
                    const w1: V16i8 = r1[c..][0..16].*;
                    const w2: V16i8 = r2[c..][0..16].*;
                    const w3: V16i8 = r3[c..][0..16].*;
                    inline for (0..B) |b| {
                        const xv: V16i8 = xs[b][c..][0..16].*;
                        a0[b] = sdot16(a0[b], w0, xv);
                        a1[b] = sdot16(a1[b], w1, xv);
                        a2[b] = sdot16(a2[b], w2, xv);
                        a3[b] = sdot16(a3[b], w3, xv);
                    }
                }
            } else {
                while (c + 16 <= cols) : (c += 16) {
                    const w0lo: V8i16 = @as(V8i8, r0[c..][0..8].*);
                    const w0hi: V8i16 = @as(V8i8, r0[c + 8 ..][0..8].*);
                    const w1lo: V8i16 = @as(V8i8, r1[c..][0..8].*);
                    const w1hi: V8i16 = @as(V8i8, r1[c + 8 ..][0..8].*);
                    const w2lo: V8i16 = @as(V8i8, r2[c..][0..8].*);
                    const w2hi: V8i16 = @as(V8i8, r2[c + 8 ..][0..8].*);
                    const w3lo: V8i16 = @as(V8i8, r3[c..][0..8].*);
                    const w3hi: V8i16 = @as(V8i8, r3[c + 8 ..][0..8].*);
                    inline for (0..B) |b| {
                        const xlo: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                        const xhi: V8i16 = @as(V8i8, xs[b][c + 8 ..][0..8].*);
                        const s0: V8i16 = w0lo * xlo + w0hi * xhi;
                        const s1: V8i16 = w1lo * xlo + w1hi * xhi;
                        const s2: V8i16 = w2lo * xlo + w2hi * xhi;
                        const s3: V8i16 = w3lo * xlo + w3hi * xhi;
                        a0[b] += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
                        a1[b] += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
                        a2[b] += @as(V4i32, @shuffle(i16, s2, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s2, undefined, odd_idx));
                        a3[b] += @as(V4i32, @shuffle(i16, s3, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s3, undefined, odd_idx));
                    }
                }
            }
            while (c + 8 <= cols) : (c += 8) {
                const w0v: V8i16 = @as(V8i8, r0[c..][0..8].*);
                const w1v: V8i16 = @as(V8i8, r1[c..][0..8].*);
                const w2v: V8i16 = @as(V8i8, r2[c..][0..8].*);
                const w3v: V8i16 = @as(V8i8, r3[c..][0..8].*);
                inline for (0..B) |b| {
                    const xv: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                    const s0: V8i16 = w0v * xv;
                    const s1: V8i16 = w1v * xv;
                    const s2: V8i16 = w2v * xv;
                    const s3: V8i16 = w3v * xv;
                    a0[b] += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
                    a1[b] += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
                    a2[b] += @as(V4i32, @shuffle(i16, s2, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s2, undefined, odd_idx));
                    a3[b] += @as(V4i32, @shuffle(i16, s3, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s3, undefined, odd_idx));
                }
            }
            const s0 = f32AtBytes(scales_bytes, r);
            const s1 = f32AtBytes(scales_bytes, r + 1);
            const s2 = f32AtBytes(scales_bytes, r + 2);
            const s3 = f32AtBytes(scales_bytes, r + 3);
            inline for (0..B) |b| {
                outs[b][r] = @as(f32, @floatFromInt(@reduce(.Add, a0[b]))) * s0 * x_scales[b];
                outs[b][r + 1] = @as(f32, @floatFromInt(@reduce(.Add, a1[b]))) * s1 * x_scales[b];
                outs[b][r + 2] = @as(f32, @floatFromInt(@reduce(.Add, a2[b]))) * s2 * x_scales[b];
                outs[b][r + 3] = @as(f32, @floatFromInt(@reduce(.Add, a3[b]))) * s3 * x_scales[b];
            }
        }
    }
    while (r + 2 <= rows) : (r += 2) {
        var a0: [B]V4i32 = @splat(@splat(0));
        var a1: [B]V4i32 = @splat(@splat(0));
        const r0 = w[r * cols ..];
        const r1 = w[(r + 1) * cols ..];
        var c: usize = 0;
        if (comptime has_aarch64_dotprod) {
            while (c + 16 <= cols) : (c += 16) {
                const w0: V16i8 = r0[c..][0..16].*;
                const w1: V16i8 = r1[c..][0..16].*;
                inline for (0..B) |b| {
                    const xv: V16i8 = xs[b][c..][0..16].*;
                    a0[b] = sdot16(a0[b], w0, xv);
                    a1[b] = sdot16(a1[b], w1, xv);
                }
            }
        } else {
            while (c + 16 <= cols) : (c += 16) {
                const w0lo: V8i16 = @as(V8i8, r0[c..][0..8].*);
                const w0hi: V8i16 = @as(V8i8, r0[c + 8 ..][0..8].*);
                const w1lo: V8i16 = @as(V8i8, r1[c..][0..8].*);
                const w1hi: V8i16 = @as(V8i8, r1[c + 8 ..][0..8].*);
                inline for (0..B) |b| {
                    const xlo: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                    const xhi: V8i16 = @as(V8i8, xs[b][c + 8 ..][0..8].*);
                    const s0: V8i16 = w0lo * xlo + w0hi * xhi;
                    const s1: V8i16 = w1lo * xlo + w1hi * xhi;
                    a0[b] += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
                    a1[b] += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
                }
            }
        }
        while (c + 8 <= cols) : (c += 8) {
            const w0v: V8i16 = @as(V8i8, r0[c..][0..8].*);
            const w1v: V8i16 = @as(V8i8, r1[c..][0..8].*);
            inline for (0..B) |b| {
                const xv: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                const s0: V8i16 = w0v * xv;
                const s1: V8i16 = w1v * xv;
                a0[b] += @as(V4i32, @shuffle(i16, s0, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s0, undefined, odd_idx));
                a1[b] += @as(V4i32, @shuffle(i16, s1, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s1, undefined, odd_idx));
            }
        }
        const s0 = f32AtBytes(scales_bytes, r);
        const s1 = f32AtBytes(scales_bytes, r + 1);
        inline for (0..B) |b| {
            outs[b][r] = @as(f32, @floatFromInt(@reduce(.Add, a0[b]))) * s0 * x_scales[b];
            outs[b][r + 1] = @as(f32, @floatFromInt(@reduce(.Add, a1[b]))) * s1 * x_scales[b];
        }
    }
    while (r < rows) : (r += 1) {
        var acc: [B]V4i32 = @splat(@splat(0));
        const row = w[r * cols ..];
        var c: usize = 0;
        if (comptime has_aarch64_dotprod) {
            while (c + 16 <= cols) : (c += 16) {
                const wv: V16i8 = row[c..][0..16].*;
                inline for (0..B) |b| {
                    acc[b] = sdot16(acc[b], wv, xs[b][c..][0..16].*);
                }
            }
        } else {
            while (c + 16 <= cols) : (c += 16) {
                const wlo: V8i16 = @as(V8i8, row[c..][0..8].*);
                const whi: V8i16 = @as(V8i8, row[c + 8 ..][0..8].*);
                inline for (0..B) |b| {
                    const xlo: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                    const xhi: V8i16 = @as(V8i8, xs[b][c + 8 ..][0..8].*);
                    const s: V8i16 = wlo * xlo + whi * xhi;
                    acc[b] += @as(V4i32, @shuffle(i16, s, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s, undefined, odd_idx));
                }
            }
        }
        while (c + 8 <= cols) : (c += 8) {
            const wv: V8i16 = @as(V8i8, row[c..][0..8].*);
            inline for (0..B) |b| {
                const xv: V8i16 = @as(V8i8, xs[b][c..][0..8].*);
                const s: V8i16 = wv * xv;
                acc[b] += @as(V4i32, @shuffle(i16, s, undefined, even_idx)) + @as(V4i32, @shuffle(i16, s, undefined, odd_idx));
            }
        }
        const sr = f32AtBytes(scales_bytes, r);
        inline for (0..B) |b| {
            outs[b][r] = @as(f32, @floatFromInt(@reduce(.Add, acc[b]))) * sr * x_scales[b];
        }
    }
}

test "MSNM v1 parse, normalize adaptive softmax, and prefix-cache parity" {
    const gpa = std.testing.allocator;
    const vocab: usize = 16;
    const head_size: usize = 8;
    const n_clusters: usize = 2; // cluster_size = 4
    const d: usize = 16;
    const n_layers: usize = 1;
    const n_heads: usize = 2;
    const d_ff: usize = 32;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "MSNM");
    const hdr = [_]u32{ 1, vocab, head_size, n_clusters, d, n_layers, n_heads, d_ff };
    for (hdr) |v| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, v, .little);
        try buf.appendSlice(gpa, &b4);
    }
    // 12 codepoints
    for (0..vocab - 4) |i| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, @intCast(0x4E00 + i), .little);
        try buf.appendSlice(gpa, &b4);
    }
    const appendZero = struct {
        fn f(list: *std.ArrayList(u8), a: Allocator, n: usize) !void {
            try list.appendNTimes(a, 0, n);
        }
    }.f;
    const appendOnesF32 = struct {
        fn f(list: *std.ArrayList(u8), a: Allocator, n: usize) !void {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(@as(f32, 1.0)), .little);
            for (0..n) |_| try list.appendSlice(a, &b4);
        }
    }.f;
    // E_q, E_s
    for (0..vocab * d) |i| try buf.append(gpa, @bitCast(@as(i8, @intCast(@mod(@as(isize, @intCast(i * 17 + 3)), 63) - 31))));
    try appendOnesF32(&buf, gpa, vocab);
    // W_cls_q, W_cls_s
    for (0..n_clusters * d) |i| try buf.append(gpa, @bitCast(@as(i8, @intCast(@mod(@as(isize, @intCast(i * 13 + 7)), 41) - 20))));
    try appendOnesF32(&buf, gpa, n_clusters);
    // b_tok, b_cls, g_final
    try appendZero(&buf, gpa, vocab * 4 + n_clusters * 4);
    try appendOnesF32(&buf, gpa, d);
    // Layer 0
    try appendOnesF32(&buf, gpa, d); // g_attn
    try appendZero(&buf, gpa, 3 * d * d);
    try appendOnesF32(&buf, gpa, 3 * d);
    try appendZero(&buf, gpa, d * d);
    try appendOnesF32(&buf, gpa, d);
    try appendOnesF32(&buf, gpa, d); // g_ffn
    try appendZero(&buf, gpa, d_ff * d);
    try appendOnesF32(&buf, gpa, d_ff);
    try appendZero(&buf, gpa, d * d_ff);
    try appendOnesF32(&buf, gpa, d);

    const table = try Table.parse(buf.items);
    const eval = try Evaluator.create(gpa, table);
    defer eval.destroy();

    // Adaptive softmax probabilities must sum to 1.0 over the entire vocabulary.
    const root = eval.stepNode(table, null, bos_id, false);
    var p_sum: f64 = 0;
    for (0..vocab) |tok| p_sum += fmath.exp(@as(f64, eval.scoreNext(table, root, @intCast(tok))));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), p_sum, 1e-4);

    // matvecI8 must match exact scalar i32 accumulation across all extreme [-127, 127] values.
    {
        var w_mat: [7 * 40]i8 = undefined;
        var x_vec: [40]i8 = undefined;
        var scales: [7 * 4]u8 = undefined;
        for (&w_mat, 0..) |*v, i| v.* = @intCast(@as(isize, @intCast((i * 73 + 19) % 255)) - 127);
        for (&x_vec, 0..) |*v, i| v.* = @intCast(@as(isize, @intCast((i * 97 + 11) % 255)) - 127);
        for (0..7) |r| std.mem.writeInt(u32, scales[r * 4 ..][0..4], @bitCast(@as(f32, 0.25 + @as(f32, @floatFromInt(r)) * 0.1)), .little);
        var got: [7]f32 = undefined;
        matvecI8(&got, &w_mat, &scales, &x_vec, 0.5, 7, 40);
        for (0..7) |r| {
            var acc: i32 = 0;
            for (0..40) |c| acc += @as(i32, w_mat[r * 40 + c]) * @as(i32, x_vec[c]);
            const want = @as(f32, @floatFromInt(acc)) * f32AtBytes(&scales, r) * 0.5;
            try std.testing.expectEqual(want, got[r]);
        }
    }

    // Cached and uncached sequence scores must be identical.
    const pref = [_]u16{bos_id};
    const seq = [_]u16{ 4, 9, 12 };
    const warm = eval.scoreSequence(table, &pref, &seq, eos_id);
    eval.clearCache();
    const cold = eval.scoreSequence(table, &pref, &seq, eos_id);
    try std.testing.expectApproxEqAbs(cold.body_logp, warm.body_logp, 1e-6);
    try std.testing.expectApproxEqAbs(cold.right_logp, warm.right_logp, 1e-6);

    // Batched prefix-trie scoring must be bit-identical to sequential scoreSequence.
    const c0 = [_]u16{ 4, 5, 6, 7 };
    const c1 = [_]u16{ 4, 5, 8, 9 };
    const c2 = [_]u16{ 4, 10, 11 };
    const c3 = [_]u16{ 12, 13, 14, 15 };
    const c4 = [_]u16{ 6, 7, 8, 9, 10 };
    const batch_cands = [_][]const u16{ &c0, &c1, &c2, &c3, &c4 };
    for ([_]?u16{ null, eos_id }) |rt| {
        eval.clearCache();
        var seq_res: [batch_cands.len]Evaluator.ScoreResult = undefined;
        for (batch_cands, &seq_res) |cand, *r| r.* = eval.scoreSequence(table, &pref, cand, rt);
        eval.clearCache();
        var bat_res: [batch_cands.len]Evaluator.ScoreResult = undefined;
        eval.scoreBatch(table, &pref, &batch_cands, rt, &bat_res);
        for (seq_res, bat_res) |s, b| {
            try std.testing.expectEqual(s.body_logp, b.body_logp);
            try std.testing.expectEqual(s.right_logp, b.right_logp);
        }
    }
}
