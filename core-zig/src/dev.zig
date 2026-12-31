//! misstype-dev: offline decode and session-trace CLI for the measurement
//! tools under tools/ (they used to drive the macOS app's `--decode`).
//!
//!   misstype-dev --decode KEYS [--align] [--segment A:B] [--lock=KEY=TEXT ...]
//!                [--user-lexicon PATH] [--replay EXPECTED [--learn-out PATH]]
//!   misstype-dev --session-trace KEYS [--auto-commit N] [--show] [--mixed-english]
//!                [--repair-strength off|light|standard|strong] [--no-commit-revision]
//!                [--repair-strength off|light|standard|strong] [--auto-space]
//!                [--user-lexicon PATH] [--user-dictionary PATH] [--channel PATH]
//!   misstype-dev --session-batch FILE|- [--carry] [--learned-out PATH] [same trace flags]
//!   misstype-dev --local-batch FILE|-  `KEYS<TAB>TEXT<TAB>A:B...`: re-decode each
//!                                  syllable span with TEXT pinned outside it
//!   misstype-dev --build-mode     (Debug, ReleaseFast, ...: latency is only
//!                                  meaningful from an optimized build)
//!   misstype-dev --touch TAPS [--beam] [--no-spatial] [--no-fuzzy] [--top N]
//!                TAPS: space-separated `l:X,Y` / `r:X,Y` taps on the
//!                `full-split-1` surfaces (normalized 0..1; tone keys are taps
//!                too). Prints `text<TAB>score<TAB>keys<TAB>spatial_cost`.
//!   misstype-dev --touch-batch FILE|-  one TAPS per line, answers separated
//!                by an empty line; same flags as --touch
//!   misstype-dev --touch-layout   `layout<TAB>VERSION`, then `KEY<TAB>l|r<TAB>X<TAB>Y`
//!   misstype-dev --keymap         `KEY<TAB>SYMBOL` (Zhuyin and tone keys)
//!
//! Trace keys are physical key labels; `⇧` is a lone Shift tap and
//! `，。？！：` are Shift+punctuation (see `traceEvents`).
//!
//! Resources (lexicon.tsv, local_phrases.tsv, toneless.tsv, english.tsv) come
//! from `--resources DIR`, else $MISSTYPE_RESOURCES, else the built app bundle
//! `dist/MisstypeIME.app/Contents/Resources`. Output formats are the ones the
//! Swift `--decode` / `--session-trace` printed. Learned state is read from
//! the given files and never written back.

const std = @import("std");
const core = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const session_mod = core.session;
const Range = core.candidate.Range;

const default_bundle = "dist/MisstypeIME.app/Contents/Resources";

const Cli = struct {
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    out: *Io.Writer,

    fn flag(self: Cli, name: []const u8) bool {
        for (self.args) |a| if (std.mem.eql(u8, a, name)) return true;
        return false;
    }

    fn value(self: Cli, name: []const u8) ?[]const u8 {
        for (self.args, 0..) |a, i| {
            if (std.mem.eql(u8, a, name) and i + 1 < self.args.len) return self.args[i + 1];
        }
        return null;
    }

    fn read(self: Cli, path: []const u8) ?[]u8 {
        return core.storage.read(self.io, self.gpa, path);
    }

    fn resourceText(self: Cli, dir: []const u8, name: []const u8) !?core.storage.TextFile {
        const path = try std.fs.path.join(self.gpa, &.{ dir, name });
        defer self.gpa.free(path);
        return core.storage.TextFile.open(self.io, self.gpa, path);
    }

    fn resourceDir(self: Cli) []const u8 {
        if (self.value("--resources")) |d| return d;
        if (std.c.getenv("MISSTYPE_RESOURCES")) |d| return std.mem.span(d);
        return default_bundle;
    }

    /// The shipping decoder, as LexiconLoader builds it.
    fn loadDecoder(self: Cli) !*core.Lexicon {
        const dir = self.resourceDir();
        const lexicon_tsv = (try self.resourceText(dir, "lexicon.tsv")) orelse {
            std.debug.print("misstype-dev: no lexicon.tsv in {s} (set --resources or MISSTYPE_RESOURCES)\n", .{dir});
            std.process.exit(1);
        };
        defer lexicon_tsv.release(self.gpa);
        const supplement = try self.resourceText(dir, "local_phrases.tsv");
        defer if (supplement) |s| s.release(self.gpa);
        const toneless = try self.resourceText(dir, "toneless.tsv");
        defer if (toneless) |t| t.release(self.gpa);
        // place_names.tsv rides with a word model, as in the C ABI loader.
        const places = if (std.c.getenv("MISSTYPE_WORD_LM") != null) try self.resourceText(dir, "place_names.tsv") else null;
        defer if (places) |p| p.release(self.gpa);
        const lexicon = try core.Lexicon.create(self.gpa, &.{
            lexicon_tsv.slice(),
            if (supplement) |s| s.slice() else "",
            if (places) |p| p.slice() else "",
        }, if (toneless) |t| t.slice() else "");
        // Optional homophone word-bigram table (binary): skipped when a word
        // model replaces it (unless homophone-in-search is explicitly active).
        const want_homophone = std.c.getenv("MISSTYPE_NO_HOMOPHONE") == null and
            (std.c.getenv("MISSTYPE_WORD_LM") == null or std.c.getenv("MISSTYPE_HOMOPHONE_IN_SEARCH") != null);
        if (want_homophone) {
            const homophone_path = try std.fs.path.join(self.gpa, &.{ dir, "homophone.bin" });
            defer self.gpa.free(homophone_path);
            if (core.storage.readBytes(self.io, self.gpa, homophone_path)) |bytes| {
                defer self.gpa.free(bytes);
                lexicon.setHomophoneTable(bytes) catch {
                    std.debug.print("misstype-dev: ignoring malformed homophone.bin\n", .{});
                };
                if (std.c.getenv("MISSTYPE_HOMOPHONE_WEIGHT")) |w|
                    lexicon.homophone_weight = std.fmt.parseFloat(f64, std.mem.span(w)) catch lexicon.homophone_weight;
                if (std.c.getenv("MISSTYPE_TONELESS_SEGMENT_WEIGHT")) |w|
                    lexicon.toneless_segment_weight = std.fmt.parseFloat(f64, std.mem.span(w)) catch lexicon.toneless_segment_weight;
                if (std.c.getenv("MISSTYPE_TONELESS_HOMOPHONE_WEIGHT")) |w|
                    lexicon.toneless_homophone_weight = std.fmt.parseFloat(f64, std.mem.span(w)) catch lexicon.toneless_homophone_weight;
            }
        }
        if (std.c.getenv("MISSTYPE_HOMOPHONE_IN_SEARCH")) |w|
            lexicon.homophone_in_search = try std.fmt.parseFloat(f64, std.mem.span(w));
        if (std.c.getenv("MISSTYPE_SETTLE_SINGLE_EXTRA")) |n|
            lexicon.settle_single_extra = try std.fmt.parseInt(usize, std.mem.span(n), 10);
        if (std.c.getenv("MISSTYPE_SETTLE_REPAIRED") != null) lexicon.settle_requires_clean = false;
        if (std.c.getenv("MISSTYPE_NO_SETTLE") != null) lexicon.settle_enabled = false;
        if (std.c.getenv("MISSTYPE_COMMIT_REVISE_MARGIN")) |m|
            lexicon.commit_revise_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
        if (std.c.getenv("MISSTYPE_NO_COMMITTED_CONTEXT") != null) lexicon.committed_context = false;
        if (std.c.getenv("MISSTYPE_COMMITTED_PLAIN") != null) lexicon.committed_boundary = false;
        if (std.c.getenv("MISSTYPE_LEARN_ACROSS_SPLITS") != null) lexicon.learning_keeps_syllables = false;
        if (std.c.getenv("MISSTYPE_NO_TONE_RUN_SPLITS") != null) lexicon.split_valid_tone_runs = false;
        if (std.c.getenv("MISSTYPE_REPAIR_REQUIRES_NO_CLEAN") != null) lexicon.repair_requires_no_clean = true;
        lexicon.word_penalty = if (std.c.getenv("MISSTYPE_WORD_PENALTY")) |w|
            std.fmt.parseFloat(f64, std.mem.span(w)) catch 0.5
        else
            0.5;
        if (std.c.getenv("MISSTYPE_CONTEXT_WORDS")) |m| core.user_lexicon.context_words = std.meta.stringToEnum(core.user_lexicon.ContextWords, std.mem.span(m)) orelse return error.BadContextWords;
        if (std.c.getenv("MISSTYPE_LEARNED_SCALE")) |w| lexicon.learned_scale = try std.fmt.parseFloat(f64, std.mem.span(w));
        if (std.c.getenv("MISSTYPE_WORD_LM")) |path| {
            // Parsed once and adopted (no copy), as the C ABI loads a bundle.
            // Mapped where the host allows it, as the C ABI loads it.
            if (core.storage.mapBytes(self.io, std.mem.span(path))) |mapped| {
                const table = core.word_model.Table.parse(mapped) catch |err| {
                    core.storage.unmap(mapped);
                    return err;
                };
                try lexicon.adoptMappedWordModel(table, mapped);
            } else {
                const bytes = core.storage.readBytes(self.io, self.gpa, std.mem.span(path)) orelse return error.MissingWordModel;
                const table = core.word_model.Table.parse(bytes) catch |err| {
                    self.gpa.free(bytes);
                    return err;
                };
                try lexicon.adoptWordModel(table, bytes);
            }
            const weight = if (std.c.getenv("MISSTYPE_WORD_LM_WEIGHT")) |w| try std.fmt.parseFloat(f64, std.mem.span(w)) else 0;
            if (!std.math.isFinite(weight) or weight < 0 or weight > 1) return error.BadWordModelWeight;
            lexicon.applyDefaultModelWeights(weight);
        }
        if (std.c.getenv("MISSTYPE_RERANK_LM")) |path| {
            if (core.storage.mapBytes(self.io, std.mem.span(path))) |mapped| {
                const table = core.trigram_lm.Table.parse(mapped) catch |err| {
                    core.storage.unmap(mapped);
                    return err;
                };
                lexicon.adoptMappedRerankModel(table, mapped);
            } else {
                const bytes = core.storage.readBytes(self.io, self.gpa, std.mem.span(path)) orelse return error.MissingRerankModel;
                const table = core.trigram_lm.Table.parse(bytes) catch |err| {
                    self.gpa.free(bytes);
                    return err;
                };
                lexicon.adoptRerankModel(table, bytes);
            }
        }
        if (std.c.getenv("MISSTYPE_RERANK_EOS_WEIGHT")) |w| {
            const weight = try std.fmt.parseFloat(f64, std.mem.span(w));
            if (!std.math.isFinite(weight)) return error.BadRerankEosWeight;
            lexicon.rerank_eos_weight = weight;
        }
        if (std.c.getenv("MISSTYPE_RERANK_TRIGRAM_WEIGHT")) |w| {
            const weight = try std.fmt.parseFloat(f64, std.mem.span(w));
            if (!std.math.isFinite(weight) or weight < 0) return error.BadWordModelWeight;
            lexicon.rerank_trigram_weight = weight;
        }
        if (std.c.getenv("MISSTYPE_NEURAL_LM")) |path| {
            if (core.storage.mapBytes(self.io, std.mem.span(path))) |mapped| {
                const table = core.neural_lm.Table.parse(mapped) catch |err| {
                    core.storage.unmap(mapped);
                    return err;
                };
                try lexicon.adoptMappedNeuralModel(table, mapped);
            } else {
                const bytes = core.storage.readBytes(self.io, self.gpa, std.mem.span(path)) orelse return error.MissingNeuralModel;
                const table = core.neural_lm.Table.parse(bytes) catch |err| {
                    self.gpa.free(bytes);
                    return err;
                };
                try lexicon.adoptNeuralModel(table, bytes);
            }
        }
        if (lexicon.neural_model != null) {
            if (std.c.getenv("MISSTYPE_NEURAL_WEIGHT")) |w| {
                lexicon.neural_weight = try std.fmt.parseFloat(f64, std.mem.span(w));
            } else if (std.c.getenv("MISSTYPE_NEURAL_LM") != null) {
                lexicon.neural_weight = 0.5;
            }
            if (std.c.getenv("MISSTYPE_NEURAL_EOS_WEIGHT")) |w| {
                lexicon.neural_eos_weight = try std.fmt.parseFloat(f64, std.mem.span(w));
            }
            if (std.c.getenv("MISSTYPE_NEURAL_MARGIN")) |m| {
                lexicon.neural_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
            }
            if (std.c.getenv("MISSTYPE_NEURAL_MAX_CANDS")) |n| {
                lexicon.neural_max_cands = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
        }
        if (std.c.getenv("MISSTYPE_ELECTRA_MODEL")) |path| {
            if (core.storage.mapBytes(self.io, std.mem.span(path))) |mapped| {
                const table = core.electra_rerank.Table.parse(mapped) catch |err| {
                    core.storage.unmap(mapped);
                    return err;
                };
                try lexicon.adoptMappedElectraModel(table, mapped);
            } else {
                const bytes = core.storage.readBytes(self.io, self.gpa, std.mem.span(path)) orelse return error.MissingElectraModel;
                const table = core.electra_rerank.Table.parse(bytes) catch |err| {
                    self.gpa.free(bytes);
                    return err;
                };
                try lexicon.adoptElectraModel(table, bytes);
            }
            lexicon.electra_weight = core.Lexicon.default_electra_weight;
        }
        if (lexicon.electra_model != null) {
            if (std.c.getenv("MISSTYPE_ELECTRA_WEIGHT")) |w| {
                lexicon.electra_weight = try std.fmt.parseFloat(f64, std.mem.span(w));
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_MARGIN")) |m| {
                lexicon.electra_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_MAX_CANDS")) |n| {
                lexicon.electra_max_cands = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_PAD")) |n| {
                lexicon.electra_pad = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_MAX_TOKS")) |n| {
                lexicon.electra_max_toks = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
            if (std.c.getenv("MISSTYPE_LOCAL_REDECODE")) |n| {
                lexicon.local_redecode_positions = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
            if (std.c.getenv("MISSTYPE_LOCAL_REDECODE_MARGIN")) |m| {
                lexicon.local_redecode_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_THREADS")) |n| {
                lexicon.electra_threads = try std.fmt.parseInt(usize, std.mem.span(n), 10);
            }
            if (std.c.getenv("MISSTYPE_ELECTRA_COMMIT_MARGIN")) |m| {
                lexicon.electra_commit_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
            }
        }
        if (std.c.getenv("MISSTYPE_RERANK26")) |path| {
            // Part 26 experimental reranker (lab notebook); off unless set.
            const env = struct {
                fn float(name: [*:0]const u8, d: f64) !f64 {
                    return if (std.c.getenv(name)) |v| try std.fmt.parseFloat(f64, std.mem.span(v)) else d;
                }
                fn int(name: [*:0]const u8, d: usize) !usize {
                    return if (std.c.getenv(name)) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else d;
                }
            };
            const how: core.rerank26.Reranker.Load = switch (try env.int("MISSTYPE_RERANK26_MAP", 0)) {
                0 => .read,
                4 => .map4,
                else => .map,
            };
            core.electra_rerank.Base.worker_interactive = try env.int("MISSTYPE_RERANK26_WQOS", 0) != 0;
            const rr = core.rerank26.Reranker.load(self.gpa, self.io, std.mem.span(path), try env.int("MISSTYPE_RERANK26_THREADS", 4), try env.int("MISSTYPE_RERANK26_POOL", 1) != 0, how, if (std.c.getenv("MISSTYPE_RERANK26_CACHE")) |c| std.mem.span(c) else null) catch |err| {
                std.debug.print("misstype-dev: cannot load reranker {s}: {s}\n", .{ std.mem.span(path), @errorName(err) });
                return err;
            };
            rr.gate = .{
                .w = try env.float("MISSTYPE_RERANK26_W", 0.5),
                .stick = try env.float("MISSTYPE_RERANK26_STICK", 5.0),
                .tau = try env.float("MISSTYPE_RERANK26_TAU", 6.0),
                .gap = try env.float("MISSTYPE_RERANK26_GAP", 4.0),
                .pool_gap = try env.float("MISSTYPE_RERANK26_POOL_GAP", 4.0),
                .cap = try env.int("MISSTYPE_RERANK26_CAP", 8),
                .long_toks = try env.int("MISSTYPE_RERANK26_LONG_TOKS", 0),
                .long_keep = try env.int("MISSTYPE_RERANK26_LONG_KEEP", 2),
                .extra_cap = try env.int("MISSTYPE_RERANK26_EXTRA_CAP", 4),
                .extra_mode = @intCast(try env.int("MISSTYPE_RERANK26_EXTRA_MODE", 0)),
                .pad = try env.int("MISSTYPE_RERANK26_PAD", 4),
                .near = try env.float("MISSTYPE_RERANK26_NEAR", std.math.inf(f64)),
                .near_window = try env.int("MISSTYPE_RERANK26_NEAR_WINDOW", 0) != 0,
                .packed_pass = try env.int("MISSTYPE_RERANK26_PACKED", 0) != 0,
                .skip = if (std.c.getenv("MISSTYPE_RERANK26_SKIP")) |v| try core.rerank26.SkipModel.parse(std.mem.span(v)) else null,
                .toneless_skip = if (std.c.getenv("MISSTYPE_RERANK26_TONELESS_SKIP")) |v| try core.rerank26.SkipModel.parse(std.mem.span(v)) else null,
            };
            rr.eval.share_spans = try env.int("MISSTYPE_RERANK26_SPANS", 0) != 0;
            if (std.c.getenv("MISSTYPE_RERANK26_EXIT")) |x| {
                const b = try std.Io.Dir.cwd().readFileAlloc(self.io, std.mem.span(x), self.gpa, .limited(1 << 20));
                defer self.gpa.free(b);
                rr.exit = try core.rerank26.Base.Exit.parse(self.gpa, b, rr.table);
                rr.exit.?.slack = try env.float("MISSTYPE_RERANK26_EXIT_SLACK", 0);
                if (std.c.getenv("MISSTYPE_RERANK26_EXIT_SUS")) |v| { // "MSEX" file (Part 71)
                    const sb = try std.Io.Dir.cwd().readFileAlloc(self.io, std.mem.span(v), self.gpa, .limited(1 << 20));
                    defer self.gpa.free(sb);
                    try rr.setSuspicion(sb);
                }
            }
            rr.record = std.c.getenv("MISSTYPE_RERANK26_STATS") != null;
            rr.row_split = try env.int("MISSTYPE_RERANK26_ROWSPLIT", 0) != 0;
            rr.row_split_max_toks = try env.int("MISSTYPE_RERANK26_ROWSPLIT_MAX", 0);
            lexicon.rerank26 = rr;
            lexicon.rerank26_redecode = try env.int("MISSTYPE_RERANK26_REDECODE", 0) != 0;
            lexicon.rerank26_local = try env.int("MISSTYPE_RERANK26_LOCAL", 0);
            lexicon.rerank26_local_per = try env.int("MISSTYPE_RERANK26_LOCAL_PER", 2);
            lexicon.commit_one_decode = try env.int("MISSTYPE_COMMIT_ONE_DECODE", 0) != 0;
            lexicon.rerank26_head = try env.int("MISSTYPE_RERANK26_HEAD", 0) != 0;
            lexicon.rerank26_toneless = try env.int("MISSTYPE_RERANK26_TONELESS", 0) != 0;
            lexicon.rerank26_toneless_partial_prune = try env.int("MISSTYPE_RERANK26_TONELESS_PARTIAL_PRUNE", 0) != 0;
            lexicon.rerank26_toneless_head = try env.int("MISSTYPE_RERANK26_TONELESS_HEAD", 0) != 0;
            lexicon.rerank26_toneless_partial_nn_max = try env.int("MISSTYPE_RERANK26_TONELESS_PARTIAL_NN_MAX", 0);
            lexicon.rerank26_toneless_partial_nn_min_len = try env.int("MISSTYPE_RERANK26_TONELESS_PARTIAL_NN_MIN_LEN", 0);
            lexicon.rerank26_propose = .{
                .positions = try env.int("MISSTYPE_RERANK26_PROPOSE", 0),
                .per = try env.int("MISSTYPE_RERANK26_PROPOSE_PER", 6),
                .min_logit = try env.float("MISSTYPE_RERANK26_PROPOSE_MIN", 5),
                .w = try env.float("MISSTYPE_RERANK26_PROPOSE_W", 0.35),
                .off = try env.float("MISSTYPE_RERANK26_PROPOSE_OFF", 7.4),
                .alone_min = try env.float("MISSTYPE_RERANK26_PROPOSE_ALONE", std.math.inf(f64)),
            };
            if (lexicon.rerank26_propose.positions != 0) try rr.eval.keepSentence();
        }
        lexicon.commit_reuse = if (std.c.getenv("MISSTYPE_COMMIT_REUSE")) |v| !std.mem.eql(u8, std.mem.span(v), "0") else false;
        if (std.c.getenv("MISSTYPE_COMMIT_NO_RECOVER")) |v| {
            lexicon.commit_revise_skip_recover = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_SLIP_RECOVERY")) |v| {
            lexicon.slip_recovery = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_SLIP_RECOVERY_CACHE")) |v| {
            lexicon.slip_recovery_cache = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_SYL_ENC")) |path_z| {
            const path = std.mem.span(path_z);
            if (path.len > 0) {
                // Damaged or missing file falls back cleanly to today's behavior.
                if (core.syl_enc.Runner.load(self.gpa, self.io, path, true)) |r| {
                    lexicon.syl_enc = r;
                    lexicon.electra_weight = 0;
                } else |_| {}
            }
        }
        if (std.c.getenv("MISSTYPE_SYL_ENC_CALM")) |v| {
            lexicon.syl_enc_calm = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_SYL_ENC_W")) |v| {
            lexicon.syl_enc_w = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_SLIP_MARGIN")) |v| {
            lexicon.slip_promote_margin = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_RECOVER_PROMOTE_MARGIN")) |m| {
            lexicon.recover_promote_margin = try std.fmt.parseFloat(f64, std.mem.span(m));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_CAP")) |n| {
            lexicon.decode_clean_toneless_cap = try std.fmt.parseInt(usize, std.mem.span(n), 10);
        }
        if (std.c.getenv("MISSTYPE_TONELESS_SEARCH")) |v| {
            if (std.mem.eql(u8, std.mem.span(v), "0")) {
                lexicon.toneless_prune_lm = 0;
                lexicon.toneless_prune_trigram = false;
                lexicon.toneless_prune_cap = 0;
                lexicon.toneless_neural_max_cands = 0;
                lexicon.toneless_neural_margin = 0;
                lexicon.toneless_neural_right_margin = 0;
                lexicon.toneless_neural_weight = 0;
                lexicon.toneless_neural_eos_weight = 0;
                lexicon.toneless_order_enabled = false;
            }
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER")) |v| {
            if (std.mem.eql(u8, std.mem.span(v), "0")) {
                lexicon.toneless_order_enabled = false;
            }
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_UNI")) |v| {
            lexicon.toneless_order_uni = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_RP")) |v| {
            lexicon.toneless_order_rp = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_TRI")) |v| {
            lexicon.toneless_order_tri = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_NN")) |v| {
            lexicon.toneless_order_nn_weight = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_NEOS")) |v| {
            lexicon.toneless_order_nn_eos = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_ORDER_REC")) |v| {
            lexicon.toneless_order_apply_recovered = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_TONELESS_PRUNE_LM")) |v| {
            lexicon.toneless_prune_lm = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_PRUNE_TRI")) |v| {
            lexicon.toneless_prune_trigram = !std.mem.eql(u8, std.mem.span(v), "0");
        }
        if (std.c.getenv("MISSTYPE_TONELESS_PRUNE_CAP")) |v| {
            lexicon.toneless_prune_cap = try std.fmt.parseInt(usize, std.mem.span(v), 10);
        }
        if (std.c.getenv("MISSTYPE_TONELESS_NN_MAX")) |v| {
            lexicon.toneless_neural_max_cands = try std.fmt.parseInt(usize, std.mem.span(v), 10);
        }
        if (std.c.getenv("MISSTYPE_TONELESS_NN_MARGIN")) |v| {
            lexicon.toneless_neural_margin = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_NN_RM")) |v| {
            lexicon.toneless_neural_right_margin = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_NN_WEIGHT")) |v| {
            lexicon.toneless_neural_weight = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        if (std.c.getenv("MISSTYPE_TONELESS_NN_EOS")) |v| {
            lexicon.toneless_neural_eos_weight = try std.fmt.parseFloat(f64, std.mem.span(v));
        }
        return lexicon;
    }

    fn print(self: Cli, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
    }
};

/// The Swift dev tool's `compose`: a key string typed on the physical keys.
/// Backtick toggles a Latin run, an uppercase ASCII letter is inline Latin,
/// punctuation glyphs become literals, a tone with nothing pending retones.
fn compose(a: Allocator, keys: []const u8) !core.composition.Composition {
    var c: core.composition.Composition = .{};
    var latin = false;
    var it = (try std.unicode.Utf8View.init(keys)).iterator();
    while (it.nextCodepointSlice()) |label| {
        if (std.mem.eql(u8, label, "`")) {
            latin = !latin;
            continue;
        }
        if (std.mem.eql(u8, label, " ")) {
            if (!c.isEmpty()) _ = try c.appendSpace(a);
            continue;
        }
        const ascii = label.len == 1;
        if (latin and ascii and std.ascii.isAlphabetic(label[0])) {
            _ = try c.appendLatin(a, label);
            continue;
        }
        if (!latin and ascii and std.ascii.isUpper(label[0])) {
            _ = try c.appendLatin(a, label);
            continue;
        }
        latin = false;
        if (core.punctuation.isLiteral(label)) {
            _ = try c.appendLiteral(a, label);
        } else if (ascii) {
            if (!try c.append(a, label[0])) _ = try c.retoneLast(a, label[0]);
        }
    }
    return c;
}

fn decode(cli: Cli, keys: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(cli.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const started = Io.Timestamp.now(cli.io, .awake);
    const lexicon = try cli.loadDecoder();
    defer lexicon.destroy();
    const loaded = Io.Timestamp.now(cli.io, .awake);

    var user_lexicon: ?core.user_lexicon.UserLexicon = null;
    defer if (user_lexicon) |*u| u.deinit();
    if (cli.value("--user-lexicon")) |path| if (cli.read(path)) |data| {
        defer cli.gpa.free(data);
        user_lexicon = core.user_lexicon.UserLexicon.decode(cli.gpa, data) catch null;
    };
    var locked: core.user_lexicon.UserLexicon = .init(cli.gpa);
    defer locked.deinit();
    var any_lock = false;
    for (cli.args) |arg| {
        const prefix = "--lock=";
        if (!std.mem.startsWith(u8, arg, prefix)) continue;
        const pair = arg[prefix.len..];
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (eq == 0 or eq + 1 >= pair.len) continue;
        try locked.setSingle(pair[0..eq], pair[eq + 1 ..], .{ .count = 1, .updated_at = 0 });
        any_lock = true;
    }

    const composition = try compose(a, keys);
    const parsed = try composition.parsed(a);
    const segments = try composition.segments(a);
    const results = try lexicon.decodeSegments(a, segments, parsed.pending, .{
        .user_lexicon = if (user_lexicon) |*u| u else null,
        .locked = if (any_lock) &locked else null,
    });
    const done = Io.Timestamp.now(cli.io, .awake);
    const ms = struct {
        fn of(from: Io.Timestamp, to: Io.Timestamp) f64 {
            return @as(f64, @floatFromInt(from.durationTo(to).nanoseconds)) / 1e6;
        }
    };
    try cli.print("entries={d} user={d} load_ms={d} decode_ms={d}\n", .{
        lexicon.entry_count, if (user_lexicon) |*u| u.count() else 0, ms.of(started, loaded), ms.of(loaded, done),
    });
    for (results) |candidate| {
        try cli.print("{s}\t", .{candidate.text});
        try writeDouble(cli, a, candidate.score);
        try cli.print("\trepairs={d} unresolved={d}", .{ candidate.repairs, candidate.unresolved });
        if (cli.flag("--align")) {
            try cli.print("\talign=", .{});
            for (candidate.alignment, 0..) |span, i| {
                try cli.print("{s}{d}-{d}:{d}-{d}", .{ if (i == 0) "" else ",", span.syllables.start, span.syllables.end, span.chars.start, span.chars.end });
            }
        }
        try cli.print("\n", .{});
    }
    if (cli.value("--segment")) |bounds| {
        var parts = std.mem.splitScalar(u8, bounds, ':');
        const lo = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return;
        const hi = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return;
        const syllables = parsed.complete; // Swift: syllables(finishing: true)
        var all: std.ArrayList(core.Syllable) = .empty;
        try all.appendSlice(a, syllables);
        if (parsed.pending.len > 0) try all.append(a, .{ .keys = parsed.pending, .tone = null });
        const query = Io.Timestamp.now(cli.io, .awake);
        const options = try lexicon.segmentOptions(a, all.items, Range.of(lo, hi), true, true);
        try cli.print("segment {d}:{d} query_ms={d}\n", .{ lo, hi, ms.of(query, Io.Timestamp.now(cli.io, .awake)) });
        for (options[0..@min(options.len, 8)]) |option| {
            try cli.print("  {s}\t", .{option.text});
            try writeDouble(cli, a, option.score);
            try cli.print("\n", .{});
        }
    }
    if (cli.value("--replay")) |expected| try replay(cli, a, lexicon, composition, expected, if (user_lexicon) |*u| u else null);
}

/// `--decode-batch FILE` (`-` = stdin): one KEYS string per line, lexicon
/// loaded once. Prints each `--decode [--align]` block separated by an empty
/// line (like `--touch-batch`).
fn decodeBatch(cli: Cli, path: []const u8) !void {
    const data = if (std.mem.eql(u8, path, "-"))
        try readStdin(cli)
    else
        cli.read(path) orelse return usageError("cannot read", path);
    defer cli.gpa.free(data);
    const lexicon = try cli.loadDecoder();
    defer lexicon.destroy();
    const want_align = cli.flag("--align");
    const ms = struct {
        fn of(from: Io.Timestamp, to: Io.Timestamp) f64 {
            return @as(f64, @floatFromInt(from.durationTo(to).nanoseconds)) / 1e6;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(cli.gpa);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const keys = std.mem.trimEnd(u8, raw_line, "\r");
        if (keys.len == 0) continue;
        _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
        const a = arena.allocator();
        const started = Io.Timestamp.now(cli.io, .awake);
        const composition = try compose(a, keys);
        const parsed = try composition.parsed(a);
        const segments = try composition.segments(a);
        const results = try lexicon.decodeSegments(a, segments, parsed.pending, .{});
        const done = Io.Timestamp.now(cli.io, .awake);
        try cli.print("entries={d} user=0 load_ms=0 decode_ms={d}\n", .{ lexicon.entry_count, ms.of(started, done) });
        for (results) |candidate| {
            try cli.print("{s}\t", .{candidate.text});
            try writeDouble(cli, a, candidate.score);
            try cli.print("\trepairs={d} unresolved={d}", .{ candidate.repairs, candidate.unresolved });
            if (want_align) {
                try cli.print("\talign=", .{});
                for (candidate.alignment, 0..) |span, i| {
                    try cli.print("{s}{d}-{d}:{d}-{d}", .{ if (i == 0) "" else ",", span.syllables.start, span.syllables.end, span.chars.start, span.chars.end });
                }
            }
            try cli.print("\n", .{});
        }
        try cli.print("\n", .{});
    }
}

/// `--local-batch FILE` (`-` = stdin): `KEYS<TAB>TEXT<TAB>A:B<TAB>A:B...`.
/// For each syllable span A:B, pins every character of TEXT outside the span
/// (settled-pin `@offset` keys, one character per syllable, single-run input
/// only) and re-decodes with the
/// normal reranks, so only the span varies. Prints per span
/// `A:B<TAB>TOP<TAB>TOP_SCORE<TAB>TEXT_SCORE` (TEXT_SCORE `nan` when TEXT fell
/// out of the list); the records of one line are joined with ` | `.
/// Measurement only (tools/probes/local-redecode-18/).
fn localBatch(cli: Cli, path: []const u8) !void {
    const data = if (std.mem.eql(u8, path, "-")) try readStdin(cli) else cli.read(path) orelse return usageError("cannot read", path);
    defer cli.gpa.free(data);
    const lexicon = try cli.loadDecoder();
    defer lexicon.destroy();
    var arena: std.heap.ArenaAllocator = .init(cli.gpa);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
        const a = arena.allocator();
        var fields = std.mem.splitScalar(u8, line, '\t');
        const keys = fields.next().?;
        const text = fields.next() orelse "";
        const composition = try compose(a, keys);
        const parsed = try composition.parsed(a);
        const segments = try composition.segments(a);
        const plain = try lexicon.decodeSegments(a, segments, parsed.pending, .{});
        const chars = try core.unicode.characters(a, text);
        var first = true;
        while (fields.next()) |span_text| {
            if (!first) try cli.print(" | ", .{});
            first = false;
            const colon = std.mem.indexOfScalar(u8, span_text, ':') orelse continue;
            const lo = try std.fmt.parseInt(usize, span_text[0..colon], 10);
            const hi = try std.fmt.parseInt(usize, span_text[colon + 1 ..], 10);
            try cli.print("{s}\t", .{span_text});
            if (plain.len == 0 or plain[0].unresolved != 0 or chars.len != plain[0].syllables.len or hi > chars.len or lo >= hi) {
                try cli.print("-\tnan\tnan", .{});
                continue;
            }
            const top = plain[0];
            var pins: core.user_lexicon.UserLexicon = .init(a);
            if (top.runs.len != 1) {
                try cli.print("-\tnan\tnan", .{});
                continue;
            }
            // Settled-pin keys ("@" UTF-16 offset): per-character hits, as the
            // session settles text, so words crossing the span edge keep their
            // credit for the pinned characters.
            for (chars, 0..) |ch, i| {
                if (i >= lo and i < hi) continue;
                const key = try std.fmt.allocPrint(a, "@{d}", .{i});
                try pins.setSingle(key, ch, .{ .count = 1, .updated_at = 0 });
            }
            const local = try lexicon.decodeSegments(a, segments, parsed.pending, .{ .locked = if (pins.isEmpty()) null else &pins });
            if (local.len == 0) {
                try cli.print("-\tnan\tnan", .{});
                continue;
            }
            try cli.print("{s}\t", .{local[0].text});
            try writeDouble(cli, a, local[0].score);
            try cli.print("\t", .{});
            const hit = for (local) |c| {
                if (std.mem.eql(u8, c.text, text)) break c;
            } else null;
            if (hit) |c| try writeDouble(cli, a, c.score) else try cli.print("nan", .{});
        }
        try cli.print("\n", .{});
    }
}

// MARK: - Cursor replay (tools/cursor_replay.py)

const Model = enum { aligned, start_at_cursor };

const Outcome = struct {
    picks: ?usize,
    ranks: []const usize,
    learned: []const []const u8,
};

/// Walks to the first wrong character, takes the longest option that matches
/// `expected` there, pins it, and re-decodes. Needs a 1:1 syllable/character
/// alignment (pure Zhuyin runs); anything else is unreachable.
fn replayRun(lexicon: *const core.Lexicon, a: Allocator, segments: []const core.composition.Segment, pending: []const u8, expected: []const u8, model: Model, user_lexicon: ?*const core.user_lexicon.UserLexicon) !Outcome {
    const max_picks = 6;
    const target = try core.unicode.characters(a, expected);
    var pins: core.user_lexicon.UserLexicon = .init(a);
    var ranks: std.ArrayList(usize) = .empty;
    for (0..max_picks + 1) |_| {
        const locked: ?*const core.user_lexicon.UserLexicon = if (pins.isEmpty()) null else &pins;
        const decoded = try lexicon.decodeSegments(a, segments, pending, .{ .user_lexicon = user_lexicon, .locked = locked });
        if (decoded.len == 0) break;
        const top = decoded[0];
        const text = try core.unicode.characters(a, top.text);
        if (text.len == target.len and for (text, target) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true) {
            const learned: []const []const u8 = blk: {
                if (ranks.items.len == 0) break :blk &.{};
                var out: std.ArrayList([]const u8) = .empty;
                for (try core.user_lexicon.learnedWords(a, top, &pins, null)) |w| {
                    try out.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ w.key, w.text }));
                }
                break :blk out.items;
            };
            return .{ .picks = ranks.items.len, .ranks = ranks.items, .learned = learned };
        }
        if (ranks.items.len >= max_picks or top.unresolved != 0 or text.len != top.syllables.len or target.len != top.syllables.len) break;
        const c = for (text, target, 0..) |x, y, i| {
            if (!std.mem.eql(u8, x, y)) break i;
        } else break;
        const options: []const core.candidate.CursorOption = switch (model) {
            .start_at_cursor => try session_mod.cursorOptions(lexicon, a, top.syllables, c, top.run(c), true, true),
            .aligned => blk: {
                var aligned: std.ArrayList(core.candidate.CursorOption) = .empty;
                for (top.alignment) |word| if (word.syllables.contains(c)) {
                    for (try lexicon.segmentOptions(a, top.syllables, word.syllables, true, true)) |o| {
                        try aligned.append(a, .{ .text = o.text, .span = word.syllables, .score = o.score });
                    }
                    break;
                };
                const single = Range.of(c, c + 1);
                if (aligned.items.len == 0 or !aligned.items[0].span.eql(single)) {
                    for (try lexicon.segmentOptions(a, top.syllables, single, true, true)) |o| {
                        try aligned.append(a, .{ .text = o.text, .span = single, .score = o.score });
                    }
                }
                break :blk aligned.items;
            },
        };
        var best: ?usize = null;
        for (options, 0..) |option, index| {
            if (!option.span.contains(c)) continue;
            const wanted = try std.mem.concat(a, u8, target[option.span.start..option.span.end]);
            if (!std.mem.eql(u8, wanted, option.text)) continue;
            if (best == null or option.span.len() > options[best.?].span.len()) best = index;
        }
        const pick = best orelse break;
        try pins.pin(options[pick], top);
        try ranks.append(a, pick);
    }
    return .{ .picks = null, .ranks = ranks.items, .learned = &.{} };
}

fn replay(cli: Cli, a: Allocator, lexicon: *const core.Lexicon, composition: core.composition.Composition, expected: []const u8, user_lexicon: ?*const core.user_lexicon.UserLexicon) !void {
    const parsed = try composition.parsed(a);
    const cut = try lexicon.livePendingCut(a, parsed.pending, true, true);
    const segments = try composition.segments(a);
    for ([_]Model{ .aligned, .start_at_cursor }) |model| {
        const outcome = try replayRun(lexicon, a, segments, parsed.pending[0..cut], expected, model, user_lexicon);
        try cli.print("replay {s} picks=", .{if (model == .aligned) "aligned" else "startAtCursor"});
        if (outcome.picks) |n| try cli.print("{d}", .{n}) else try cli.print("-", .{});
        try cli.print(" ranks=", .{});
        for (outcome.ranks, 0..) |r, i| try cli.print("{s}{d}", .{ if (i == 0) "" else ",", r });
        try cli.print(" learned=", .{});
        for (outcome.learned, 0..) |l, i| try cli.print("{s}{s}", .{ if (i == 0) "" else ",", l });
        try cli.print("\n", .{});
        // --learn-out PATH: commit the covering-model outcome's words into a
        // (synthetic) lexicon file, as the IME would on Return.
        if (model == .start_at_cursor and outcome.learned.len > 0) {
            const path = cli.value("--learn-out") orelse continue;
            var learned: core.user_lexicon.UserLexicon = if (cli.read(path)) |data| blk: {
                defer cli.gpa.free(data);
                break :blk core.user_lexicon.UserLexicon.decode(a, data) catch .init(a);
            } else .init(a);
            for (outcome.learned) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                try learned.record(pair[0..eq], pair[eq + 1 ..], 0);
            }
            _ = core.storage.writeAtomic(cli.io, a, path, try learned.encode(a));
        }
    }
}

fn writeDouble(cli: Cli, a: Allocator, value: f64) !void {
    var buf: std.ArrayList(u8) = .empty;
    try core.user_dictionary.appendSwiftDouble(&buf, a, value);
    try cli.out.writeAll(buf.items);
}

// MARK: - Session trace

const Named = struct { []const u8, session_mod.KeyKind, u32 };
const named_keys = [_]Named{
    .{ "⌫", .backspace, 0 },
    .{ "⏎", .enter, 0 },
    .{ "←", .left, 0 },
    .{ "→", .right, 0 },
    .{ "↑", .up, 0 },
    .{ "↓", .down, 0 },
    .{ "⇥", .tab, 0 },
    .{ "⎋", .escape, 0 },
    .{ "⌦", .forward_delete, 0 },
    // Option word editing: ⇠ ⇢ Option+Left/Right, ⌧ Option+Backspace.
    .{ "⇠", .left, session_mod.mod_option },
    .{ "⇢", .right, session_mod.mod_option },
    .{ "⌧", .backspace, session_mod.mod_option },
};

/// Shift-held glyphs a trace may name directly: the key typed with Shift.
var lower_buf: [1]u8 = undefined;

const shifted_glyphs = [_]struct { []const u8, []const u8 }{
    .{ "，", "," },
    .{ "。", "." },
    .{ "？", "/" },
    .{ "！", "1" },
    .{ "：", ";" },
};

/// The key events one trace label stands for. `⇧` is a lone Shift tap
/// (press, release); `，。？！：` are Shift+punctuation keys; everything
/// else is one event (an uppercase letter is Shift + its key).
/// Every event carries the trace's simulated clock (`now`), so Shift-tap
/// timing never mixes it with the host clock.
fn traceEvents(label: []const u8, now: f64, buf: *[2]session_mod.KeyEvent) []const session_mod.KeyEvent {
    if (std.mem.eql(u8, label, "⇧")) {
        buf[0] = .{ .kind = .shift_left, .mods = session_mod.mod_shift, .timestamp = now };
        buf[1] = .{ .kind = .shift_left, .release = true, .timestamp = now + 0.05 };
        return buf[0..2];
    }
    buf[0] = .{ .kind = .character, .label = label, .text = label };
    if (std.mem.eql(u8, label, " ")) {
        buf[0] = .{ .kind = .space, .text = " " };
    } else for (named_keys) |n| {
        if (std.mem.eql(u8, n[0], label)) buf[0] = .{ .kind = n[1], .mods = n[2] };
    }
    for (shifted_glyphs) |g| {
        if (std.mem.eql(u8, g[0], label)) buf[0] = .{ .kind = .character, .label = g[1], .text = g[1], .mods = session_mod.mod_shift };
    }
    // An uppercase letter is Shift + the letter key, as the adapters send it
    // (label from the key code, text from the characters).
    if (label.len == 1 and std.ascii.isUpper(label[0])) {
        const lower = std.ascii.lowerString(&lower_buf, label);
        buf[0] = .{ .kind = .character, .label = lower, .text = label, .mods = session_mod.mod_shift };
    }
    buf[0].timestamp = now;
    return buf[0..1];
}

const Typed = struct {
    committed: std.ArrayList(u8) = .empty,
    /// Wall time of each label's events, ms.
    ms: std.ArrayList(f64) = .empty,
    /// Preedit (with `|` at the caret) after each label.
    views: std.ArrayList([]const u8) = .empty,
    chunks: usize = 0,
    /// Committed + preedit before any correction.
    before_fix: []const u8 = "",
    picks: usize = 0,
    fix_keys: usize = 0,
    unreachable_fix: bool = false,
    committed_during_fix: bool = false,
    arena: Allocator = undefined,
};

/// Type `keys` into `session`, then (with `expected`) let `correct` fix
/// the composition with the panel, then Return. `trace_out` prints the
/// `--session-trace` lines as it goes.
fn typeKeys(cli: Cli, a: Allocator, session: *session_mod.Session, keys: []const u8, keep_views: bool, trace_out: bool, expected: ?[]const u8) !Typed {
    var typed: Typed = .{ .arena = a };
    var count: usize = 0;
    var clock: f64 = 1000;
    var it = (try std.unicode.Utf8View.init(keys)).iterator();
    while (it.nextCodepointSlice()) |label| {
        count += 1;
        clock += 0.2;
        var buf: [2]session_mod.KeyEvent = undefined;
        if (spec_mode == 1 and expected == null and std.mem.eql(u8, label, "⏎")) try specTimed(cli, session);
        if (cadence) |*c| if (expected == null) try c.gap(session, std.mem.eql(u8, label, "⏎"));
        const started = Io.Timestamp.now(cli.io, .awake);
        if (cadence) |*c| c.arrive(std.mem.eql(u8, label, "⏎"));
        var commit: ?[]const u8 = null;
        for (traceEvents(label, clock, &buf)) |event| {
            const result = try session.handle(event);
            if (result.commit) |text| commit = try a.dupe(u8, text);
        }
        const ms = @as(f64, @floatFromInt(started.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds)) / 1e6;
        try typed.ms.append(a, ms);
        if (trace_out) try cli.print("time\t{d}\t{d:.1}\n", .{ count, ms });
        spec_key = @intCast(count);
        if (spec_mode == 2 and expected == null and it.i < keys.len and !std.mem.eql(u8, label, "⏎")) try specTimed(cli, session);
        const view = try session.view();
        const shown = try withCursor(a, view.preedit, view.caret);
        if (keep_views) try typed.views.append(a, try a.dupe(u8, shown));
        if (trace_out and cli.flag("--show")) try cli.print("view\t{d}\t{s}\n", .{ count, shown });
        if (trace_out and cli.flag("--show-candidates")) {
            for (view.candidates, 0..) |text, index| try cli.print("candidate\t{d}\t{d}\t{s}\n", .{ count, index, text });
        }
        if (commit) |text| {
            typed.chunks += 1;
            try typed.committed.appendSlice(a, text);
            if (trace_out) try cli.print("chunk\t{d}\t{s}\tpreedit={s}\n", .{ count, text, view.preedit });
        }
    }
    typed.before_fix = try a.dupe(u8, try std.mem.concat(a, u8, &.{ typed.committed.items, (try session.view()).preedit }));
    // Part 37: before the final Return (keys without a trailing ⏎).
    if (spec_mode != 0 and expected == null and (try session.view()).preedit.len != 0) try specTimed(cli, session);
    if (expected) |want| try correct(a, session, want, &typed, &clock);
    // With a word cursor open, Return confirms the word and moves on; it
    // commits once the cursor is past the end. Returns beyond the first
    // are correction cost.
    var returns: usize = 0;
    while (returns < 64) : (returns += 1) {
        clock += 0.3;
        const result = try session.handle(.{ .kind = .enter, .text = "\r", .timestamp = clock });
        if (returns > 0) typed.fix_keys += 1;
        if (result.commit) |rest| try typed.committed.appendSlice(a, rest);
        if ((try session.view()).preedit.len == 0) break;
    }
    return typed;
}

/// What a typist who reads the screen does to reach `want` before Return:
/// at the first wrong character, pick the whole-sentence candidate if it is
/// on the first page (Down, selection key); otherwise Left to the word,
/// Down, and the selection key (or Down… Return past the first page) of the
/// longest listed word that is right there. Stops when the composition
/// matches, a pick makes no progress, or nothing listed fits (`unreachable`:
/// only retyping helps). Every key is a real event, counted in `fix_keys`.
fn correct(a: Allocator, session: *session_mod.Session, want_utf8: []const u8, typed: *Typed, clock: *f64) !void {
    const committed = typed.committed.items;
    if (!std.mem.startsWith(u8, want_utf8, committed)) {
        typed.unreachable_fix = true; // a wrong chunk was already committed
        return;
    }
    // Spaces are layout, not something a pick can fix: compare without
    // them (`diff` indexes the space-free text, `at` the preedit).
    const want = try withoutSpaces(a, try std.unicode.utf8ToUtf16LeAlloc(a, want_utf8[committed.len..]), null);
    var stalls: usize = 0;
    var last_diff: ?usize = null;
    while (typed.picks < 16 and !typed.committed_during_fix) {
        const view = try session.view();
        var positions: std.ArrayList(usize) = .empty;
        const shown = try withoutSpaces(a, try std.unicode.utf8ToUtf16LeAlloc(a, view.preedit), &positions);
        const diff = firstDiff(shown, want) orelse return;
        // A trailing punctuation menu hides the sentence rows. Dismiss it
        // with a real key before looking for an alternative syllable split.
        if (session.symbol_menu != null) {
            try press(session, typed, clock, .{ .kind = .escape });
            if (session.symbol_menu != null) {
                typed.unreachable_fix = true; // mode/client did not dismiss it
                return;
            }
            continue;
        }
        const at = if (diff < positions.items.len) positions.items[diff] else unicode_len: {
            break :unicode_len (try std.unicode.utf8ToUtf16LeAlloc(a, view.preedit)).len;
        };
        if (last_diff) |d| {
            if (diff <= d) stalls += 1;
            if (stalls >= 2) {
                typed.unreachable_fix = true;
                return;
            }
        }
        last_diff = diff;
        // Whole-sentence rows (no word cursor yet).
        if (view.focus == null or session.cursor == null) {
            if (try pageIndexOf(a, view.candidates, view.page_size, want, 0)) |index| {
                try press(session, typed, clock, .{ .kind = .down });
                try pickSlot(session, typed, clock, index);
                typed.picks += 1;
                continue;
            }
        }
        // Walk the word cursor toward the first error: Left from the end (or
        // from past the error), Right when a pick left it before the error.
        // Read the listed words at each stop until one fits the target over
        // the error, or the cursor has passed it. A focus can cover the
        // error while listing words of another span (after a pick, 嚴復|合輯
        // lists 符合/合輯, the fix 集 is one Right away), so a typist who
        // finds nothing walks back the other way once.
        var found: ?usize = null;
        const start_focus = (try session.view()).focus;
        const first_left = session.cursor == null or start_focus == null or start_focus.?.end > at;
        for ([_]bool{ first_left, !first_left }, 0..) |left, turn| {
            if (turn == 1 and session.cursor == null) break; // walked off the end: nothing to turn around
            var steps: usize = 0;
            while (steps < 64) : (steps += 1) {
                const v = try session.view();
                if (session.cursor != null) if (v.focus) |f| {
                    if (f.start <= at) found = try wordOptionFor(a, v.candidates, want, diff);
                    if (found != null) break;
                    if (left and f.end <= at) break;
                    if (!left and f.start > at) break;
                };
                const before = session.cursor;
                try press(session, typed, clock, .{ .kind = if (left) .left else .right });
                if (before != null and session.cursor == before) break;
                if (session.cursor == null) break; // walked off the end
            }
            if (found != null) break;
        }
        const index = found orelse {
            typed.unreachable_fix = true;
            return;
        };
        try press(session, typed, clock, .{ .kind = .down });
        try pickSlot(session, typed, clock, index);
        typed.picks += 1;
    }
    typed.unreachable_fix = true;
}

fn press(session: *session_mod.Session, typed: *Typed, clock: *f64, event: session_mod.KeyEvent) !void {
    clock.* += 0.3;
    var e = event;
    e.timestamp = clock.*;
    const result = try session.handle(e);
    typed.fix_keys += 1;
    if (std.c.getenv("MISSTYPE_FIX_DEBUG") != null) {
        const v = try session.view();
        std.debug.print("  key {t} {s} -> {s} sel={d}\n", .{ e.kind, e.label, v.preedit, v.selected });
    }
    if (result.commit) |text| {
        try typed.committed.appendSlice(typed.arena, text);
        typed.committed_during_fix = true;
    }
}

/// After Down the panel shows the page holding the selected row (in a word
/// cursor that is the shown word, not row 0). A row on that page is one
/// selection key; any other is Down/Up to it (the shorter way round), then
/// Return.
fn pickSlot(session: *session_mod.Session, typed: *Typed, clock: *f64, index: usize) !void {
    const v = try session.view();
    const page = @max(v.page_size, 1);
    const first = (v.selected / page) * page;
    if (index >= first and index - first < @min(page, v.selection_keys.len)) {
        const label = v.selection_keys[index - first];
        return press(session, typed, clock, .{ .kind = .character, .label = label, .text = label });
    }
    const count = v.candidates.len;
    const forward = (index + count - v.selected) % count;
    const steps = @min(forward, count - forward);
    for (0..steps) |_| try press(session, typed, clock, .{ .kind = if (forward <= count - forward) .down else .up });
    try press(session, typed, clock, .{ .kind = .enter, .text = "\r" });
}

/// `text` without ASCII spaces; `positions` gets each kept unit's index.
fn withoutSpaces(a: Allocator, text: []const u16, positions: ?*std.ArrayList(usize)) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    for (text, 0..) |unit, i| {
        if (unit == ' ') continue;
        try out.append(a, unit);
        if (positions) |p| try p.append(a, i);
    }
    return out.items;
}

fn firstDiff(shown: []const u16, want: []const u16) ?usize {
    const n = @min(shown.len, want.len);
    for (0..n) |i| if (shown[i] != want[i]) return i;
    return if (shown.len == want.len) null else n;
}

/// Row equal to the whole target (spaces aside), on the first page only.
fn pageIndexOf(a: Allocator, rows: []const []const u8, page: usize, want: []const u16, _: usize) !?usize {
    for (rows[0..@min(rows.len, page)], 0..) |row, i| {
        if (std.mem.eql(u16, try withoutSpaces(a, try std.unicode.utf8ToUtf16LeAlloc(a, row), null), want)) return i;
    }
    return null;
}

/// The longest listed word the target has at a place covering `diff`.
fn wordOptionFor(a: Allocator, rows: []const []const u8, want: []const u16, diff: usize) !?usize {
    var best: ?usize = null;
    var best_len: usize = 0;
    for (rows, 0..) |row, i| {
        const word = try std.unicode.utf8ToUtf16LeAlloc(a, row);
        if (word.len == 0 or word.len <= best_len) continue;
        const lo = if (diff + 1 >= word.len) diff + 1 - word.len else 0;
        var start = lo;
        while (start <= diff and start + word.len <= want.len) : (start += 1) {
            if (std.mem.eql(u16, want[start .. start + word.len], word)) {
                best = i;
                best_len = word.len;
                break;
            }
        }
    }
    return best;
}

/// One engine as the trace configures it (settings, english list, learned
/// state from the given files).
fn traceEngine(cli: Cli) !*session_mod.Engine {
    const decoder = try cli.loadDecoder();
    const engine = try session_mod.Engine.create(cli.gpa, cli.io, decoder);
    const dir = cli.resourceDir();
    // Read on first use, as the C ABI does (Engine.englishLexicon).
    const english_path = try std.fs.path.join(cli.gpa, &.{ dir, "english.tsv" });
    defer cli.gpa.free(english_path);
    try engine.setPath(&engine.english_path, english_path);
    // The macOS preference defaults, which the Swift trace read.
    engine.settings = .{
        .auto_show_candidates = false,
        .return_confirms_selection = true,
        .mixed_english = cli.flag("--mixed-english"),
        // The user setting (default on); off = Return commits the preview.
        .commit_revision = !cli.flag("--no-commit-revision"),
        // The user setting (default off): a space where Chinese meets Latin.
        .auto_space = cli.flag("--auto-space"),
    };
    if (cli.value("--auto-commit")) |n| engine.settings.auto_commit_syllables = std.fmt.parseInt(usize, n, 10) catch 24;
    if (cli.value("--repair-strength")) |name|
        engine.settings.repair_strength = std.meta.stringToEnum(core.channel.RepairStrength, name) orelse return error.BadRepairStrength;
    try loadLearned(cli, engine);
    return engine;
}

fn loadLearned(cli: Cli, engine: *session_mod.Engine) !void {
    engine.user_lexicon.deinit();
    engine.user_lexicon = .init(cli.gpa);
    engine.channel_learner.deinit();
    engine.channel_learner = .init(cli.gpa);
    if (cli.value("--user-lexicon")) |path| if (cli.read(path)) |data| {
        defer cli.gpa.free(data);
        engine.user_lexicon.deinit();
        engine.user_lexicon = core.user_lexicon.UserLexicon.decode(cli.gpa, data) catch .init(cli.gpa);
    };
    if (cli.value("--user-dictionary")) |path| if (cli.read(path)) |data| {
        defer cli.gpa.free(data);
        try engine.setUserDictionary(try core.user_dictionary.UserDictionary.parse(cli.gpa, data, null), false);
    };
    if (cli.value("--channel")) |path| if (cli.read(path)) |data| {
        defer cli.gpa.free(data);
        engine.channel_learner.deinit();
        engine.channel_learner = core.channel.ChannelLearner.decode(cli.gpa, data) catch .init(cli.gpa);
        // A channel file is only read when the typist learns slips; naming
        // one means replaying with it.
        engine.settings.channel_learning = true;
    };
}

fn trace(cli: Cli, keys: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(cli.gpa);
    defer arena.deinit();
    const engine = try traceEngine(cli);
    defer engine.release();
    const session = try session_mod.Session.create(engine);
    defer session.destroy();
    const typed = try typeKeys(cli, arena.allocator(), session, keys, false, true, null);
    try cli.print("final\t{s}\n", .{typed.committed.items});
}

fn readStdin(cli: Cli) ![]u8 {
    var buf: [4096]u8 = undefined;
    var reader = Io.File.stdin().reader(cli.io, &buf);
    return reader.interface.allocRemaining(cli.gpa, .unlimited);
}

/// `--session-batch FILE` (`-` = stdin): one trace per line (`keys`, or
/// `keys<TAB>expected` to correct with the panel first), the lexicon
/// loaded once. Each line gets a fresh session and, unless `--carry`, the
/// learned state the flags name (so lines do not teach each other). Prints
/// one JSON object per line: final text, per-label ms, chunk count and,
/// with `--show`, the preedit after each label.
fn batch(cli: Cli, path: []const u8) !void {
    const input = if (std.mem.eql(u8, path, "-"))
        try readStdin(cli)
    else
        cli.read(path) orelse {
            std.debug.print("misstype-dev: cannot read {s}\n", .{path});
            std.process.exit(1);
        };
    defer cli.gpa.free(input);
    const engine = try traceEngine(cli);
    defer engine.release();
    spec_mode = if (std.c.getenv("MISSTYPE_RERANK26_SPEC")) |v| std.fmt.parseInt(u8, std.mem.span(v), 10) catch 0 else 0;
    cadence = if (std.c.getenv("MISSTYPE_CADENCE")) |v| try Cadence.parse(cli.io, std.mem.span(v)) else null;
    defer if (cadence) |*c| c.report();
    const carry = cli.flag("--carry");
    defer if (cli.value("--learned-out")) |out| {
        // What the engine learned by the end (with --carry: over all lines).
        if (engine.user_lexicon.encode(cli.gpa)) |data| {
            defer cli.gpa.free(data);
            _ = core.storage.writeAtomic(cli.io, cli.gpa, out, data);
        } else |_| {}
    };
    var rr_lines: std.ArrayList([2]u64) = .empty;
    defer rr_lines.deinit(cli.gpa);
    var line_no: u64 = 0;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        var arena: std.heap.ArenaAllocator = .init(cli.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (!carry) try loadLearned(cli, engine);
        engine.english = false;
        engine.shift_tap = .{};
        const session = try session_mod.Session.create(engine);
        defer session.destroy();
        // `keys` or `keys<TAB>expected`: with an expected text the typist
        // also corrects with the panel before Return.
        var fields = std.mem.splitScalar(u8, line, '\t');
        const keys = fields.next().?;
        const expected = fields.next();
        spec_line = line_no;
        const rr_before = if (engine.decoder.rerank26) |rr| rr.stats.scored else 0;
        const typed = try typeKeys(cli, a, session, keys, cli.flag("--show"), false, expected);
        if (engine.decoder.rerank26) |rr| if (rr.record and rr.stats.scored > rr_before) {
            try rr_lines.append(cli.gpa, .{ line_no, rr.stats.ns.items[rr.stats.ns.items.len - 1] });
        };
        line_no += 1;
        try cli.print("{f}\n", .{std.json.fmt(.{
            .final = typed.committed.items,
            .before_fix = typed.before_fix,
            .picks = typed.picks,
            .fix_keys = typed.fix_keys,
            .@"unreachable" = typed.unreachable_fix,
            .ms = typed.ms.items,
            .chunks = typed.chunks,
            .views = typed.views.items,
        }, .{})});
    }
    if (engine.decoder.rerank26) |rr| if (std.c.getenv("MISSTYPE_RERANK26_STATS") != null) {
        const st = &rr.stats;
        std.mem.sort(u64, st.ns.items, {}, std.sort.asc(u64));
        const t = st.ns.items;
        const at = struct {
            fn f(x: []const u64, q: usize) f64 {
                return if (x.len == 0) 0 else @as(f64, @floatFromInt(x[@min(x.len - 1, x.len * q / 100)])) / 1e6;
            }
        }.f;
        const now = memNow();
        std.debug.print("rerank26 spec_runs={d} spec_scored={d} spec_hits={d} spec_ms={d:.1}\n", .{ st.spec_runs, st.spec_scored, st.spec_hits, @as(f64, @floatFromInt(st.spec_ns)) / 1e6 });
        std.debug.print("rerank26 extra={d} rescued={d}\n", .{ st.extra, st.rescued });
        std.mem.sort(u64, st.work.items, {}, std.sort.asc(u64));
        const w = st.work.items;
        std.debug.print("rerank26 proposed={d} alone={d} proposal_commits={d} work={d} work_p50={d} work_p95={d}\n", .{
            st.proposed,                         st.proposed_alone,                          st.proposed_changed, rr.eval.work,
            if (w.len == 0) 0 else w[w.len / 2], if (w.len == 0) 0 else w[w.len * 95 / 100],
        });
        std.debug.print("rerank26 returns={d} scored={d} changed={d} capped={d} skipped={d} stopped={d} workers={d} p50_ms={d:.3} p95_ms={d:.3} p99_ms={d:.3} footprint_now={d} resident_now={d} mapped={}\n", .{
            st.returns, st.scored, st.changed, st.capped, st.skipped, st.stopped, rr.workers, at(t, 50), at(t, 95), at(t, 99), now[0], now[1], rr.mapped != null,
        });
        if (std.c.getenv("MISSTYPE_RERANK26_SPEC_TIMES")) |sp| _ = core.storage.writeAtomic(cli.io, cli.gpa, std.mem.span(sp), spec_log.items);
        if (std.c.getenv("MISSTYPE_RERANK26_STAGES")) |path_z| {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(cli.gpa);
            for (st.stages.items) |e| try buf.print(cli.gpa, "{d}\t{d}\t{d}\t{d}\n", .{ e[0], e[1], e[2], e[3] });
            _ = core.storage.writeAtomic(cli.io, cli.gpa, std.mem.span(path_z), buf.items);
        }
        if (std.c.getenv("MISSTYPE_RERANK26_TIMES")) |times_path| {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(cli.gpa);
            for (rr_lines.items) |e| try buf.print(cli.gpa, "{d}\t{d}\n", .{ e[0], e[1] });
            _ = core.storage.writeAtomic(cli.io, cli.gpa, std.mem.span(times_path), buf.items);
        }
    };
}

/// `text` with a `|` at a UTF-16 caret offset (clamped).
fn withCursor(a: Allocator, text: []const u8, caret: u32) ![]const u8 {
    var units: u32 = 0;
    var at: usize = text.len;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var start: usize = 0;
    while (it.nextCodepointSlice()) |cp| {
        if (units >= caret) {
            at = start;
            break;
        }
        units += if (cp.len == 4) 2 else 1;
        start += cp.len;
    }
    return std.mem.concat(a, u8, &.{ text[0..at], "|", text[at..] });
}

/// Touch decoding over raw tap coordinates (`touch.decode`, the lattice
/// version; `--beam` for the whole-phrase beam baseline). The measurement
/// tools (tools/noise.py, tools/bench.py) jitter key centres and replay
/// through this instead of a second implementation.
fn touchDecode(cli: Cli, spec: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(cli.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const taps = try parseTaps(a, spec);
    const lexicon = try cli.loadDecoder();
    defer lexicon.destroy();
    try printTouch(cli, a, lexicon, taps);
}

/// One TAPS line per input line; each answer is the `--touch` output followed
/// by an empty line. Loads the lexicon once (the sweeps run thousands).
fn touchBatch(cli: Cli, path: []const u8) !void {
    const data = if (std.mem.eql(u8, path, "-"))
        try readStdin(cli)
    else
        cli.read(path) orelse return usageError("cannot read", path);
    defer cli.gpa.free(data);
    const lexicon = try cli.loadDecoder();
    defer lexicon.destroy();
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        var arena: std.heap.ArenaAllocator = .init(cli.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try printTouch(cli, a, lexicon, try parseTaps(a, line));
        try cli.print("\n", .{});
    }
}

fn parseTaps(a: Allocator, spec: []const u8) ![]core.touch.Hypothesis {
    var taps: std.ArrayList(core.touch.Hypothesis) = .empty;
    var it = std.mem.tokenizeAny(u8, spec, " \t\r\n");
    while (it.next()) |tap| {
        if (tap.len < 3 or tap[1] != ':') return usageError("touch tap must be l:X,Y or r:X,Y", tap);
        const surface: core.touch.Surface = switch (tap[0]) {
            'l' => .left,
            'r' => .right,
            else => return usageError("touch surface must be l or r", tap),
        };
        const comma = std.mem.indexOfScalar(u8, tap, ',') orelse return usageError("touch tap needs X,Y", tap);
        const x = std.fmt.parseFloat(f64, tap[2..comma]) catch return usageError("bad x", tap);
        const y = std.fmt.parseFloat(f64, tap[comma + 1 ..]) catch return usageError("bad y", tap);
        try taps.append(a, core.touch.hypothesis(surface, x, y) orelse return usageError("tap outside the surface", tap));
    }
    return taps.items;
}

fn printTouch(cli: Cli, a: Allocator, lexicon: *const core.Lexicon, taps: []const core.touch.Hypothesis) !void {
    const opts: core.touch.Options = .{ .spatial = !cli.flag("--no-spatial"), .fuzzy = !cli.flag("--no-fuzzy") };
    const results = if (cli.flag("--beam"))
        try core.touch.decodeBeam(lexicon, a, taps, opts)
    else
        try core.touch.decode(lexicon, a, taps, opts);
    const top = if (cli.value("--top")) |n| std.fmt.parseInt(usize, n, 10) catch 5 else 5;
    for (results[0..@min(results.len, top)]) |c| {
        try cli.print("{s}\t", .{c.sentence.text});
        try writeDouble(cli, a, c.score());
        try cli.print("\t{s}\t", .{c.keys});
        try writeDouble(cli, a, c.spatial_cost);
        try cli.print("\n", .{});
    }
}

fn usageError(why: []const u8, arg: []const u8) error{InvalidArgument} {
    if (!@import("builtin").is_test) std.debug.print("misstype-dev: {s}: {s}\n", .{ why, arg });
    return error.InvalidArgument;
}

fn touchLayout(cli: Cli) !void {
    try cli.print("layout\t{s}\n", .{core.touch.version});
    for (core.touch.positions) |p| try cli.print("{c}\t{s}\t{d}\t{d}\n", .{ p.key, if (p.surface == .left) "l" else "r", p.x, p.y });
}

fn keymap(cli: Cli) !void {
    for (core.keyboard.symbol_keys) |key| try cli.print("{c}\t{s}\n", .{ key, core.keyboard.symbol(key).? });
    for ("3467") |key| try cli.print("{c}\t{s}\n", .{ key, core.keyboard.tone(key).? });
}

pub fn main(init: std.process.Init) !void {
    var out_buf: [8192]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cli: Cli = .{ .gpa = std.heap.c_allocator, .io = init.io, .args = args[1..], .out = &out_file.interface };
    if (cli.flag("--build-mode")) {
        try cli.print("{t}\n", .{@import("builtin").mode});
    } else if (cli.value("--decode")) |keys| {
        try decode(cli, keys);
    } else if (cli.value("--cancel-bench")) |path| {
        try cancelBench(cli, path);
    } else if (cli.value("--decode-batch")) |path| {
        try decodeBatch(cli, path);
    } else if (cli.value("--local-batch")) |path| {
        try localBatch(cli, path);
    } else if (cli.value("--session-trace")) |keys| {
        try trace(cli, keys);
    } else if (cli.value("--session-batch")) |path| {
        try batch(cli, path);
    } else if (cli.value("--touch")) |taps| {
        try touchDecode(cli, taps);
    } else if (cli.value("--touch-batch")) |path| {
        try touchBatch(cli, path);
    } else if (cli.flag("--touch-layout")) {
        try touchLayout(cli);
    } else if (cli.flag("--keymap")) {
        try keymap(cli);
    } else {
        std.debug.print("usage: misstype-dev --decode KEYS | --session-trace KEYS | --session-batch FILE | --touch TAPS | --touch-batch FILE | --touch-layout | --keymap  (see the header of core-zig/src/dev.zig)\n", .{});
        std.process.exit(2);
    }
    try out_file.interface.flush();
}

test "typing corrector dismisses punctuation to recover another syllable split" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: Io.Threaded = .init_single_threaded;
    const cli: Cli = .{ .gpa = a, .io = threaded.io(), .args = &.{}, .out = undefined };
    const decoder = try core.Lexicon.create(a, &.{
        "ㄨㄛ\t我\t-1\nㄨㄛˋ\t握\t-4\nㄔˋ\t赤\t-9\nㄔˊ\t遲\t-9\nㄉㄠˋ\t到\t-8\nㄌㄜ˙\t了\t-8\nㄉㄠˋ-ㄌㄜ˙\t到了\t-1\nㄔˊ-ㄉㄠˋ\t遲到\t-2\nㄔㄨㄛˋ\t綽\t-12\n",
    }, "");
    const engine = try session_mod.Engine.create(a, threaded.io(), decoder);
    defer engine.release();
    engine.settings = .{ .auto_show_candidates = false, .return_confirms_selection = true, .user_learning = false };
    const session = try session_mod.Session.create(engine);
    defer session.destroy();
    const result = try typeKeys(cli, arena.allocator(), session, "jit42l4xk7。", false, false, "我遲到了。");
    try std.testing.expectEqualStrings("握到了。", result.before_fix);
    try std.testing.expectEqualStrings("我遲到了。", result.committed.items);
    try std.testing.expect(!result.unreachable_fix);
    try std.testing.expectEqual(@as(usize, 1), result.picks);
    // Escape, Down, selection key: the extra menu dismissal is not free.
    try std.testing.expectEqual(@as(usize, 3), result.fix_keys);
}

test "correct punctuation needs no menu dismissal when text already matches" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: Io.Threaded = .init_single_threaded;
    const cli: Cli = .{ .gpa = a, .io = threaded.io(), .args = &.{}, .out = undefined };
    const decoder = try core.Lexicon.create(a, &.{"ㄋㄧˇ\t你\t-1\n"}, "");
    const engine = try session_mod.Engine.create(a, threaded.io(), decoder);
    defer engine.release();
    engine.settings = .{ .auto_show_candidates = false, .return_confirms_selection = true, .user_learning = false };
    const session = try session_mod.Session.create(engine);
    defer session.destroy();
    const result = try typeKeys(cli, arena.allocator(), session, "su3。", false, false, "你。");
    try std.testing.expectEqualStrings("你。", result.committed.items);
    try std.testing.expectEqual(@as(usize, 0), result.picks);
    try std.testing.expectEqual(@as(usize, 0), result.fix_keys);
}

test "touch taps parse surfaces and reject bad input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const taps = try parseTaps(arena.allocator(), " l:0.5,0.8\tr:0.88,0.23 ");
    try std.testing.expectEqual(@as(usize, 2), taps.len);
    try std.testing.expectEqual(@as(u8, 's'), taps[0].key());
    try std.testing.expectEqual(@as(u8, 'u'), taps[1].key());
    try std.testing.expectError(error.InvalidArgument, parseTaps(arena.allocator(), "x:0.5,0.5"));
    try std.testing.expectError(error.InvalidArgument, parseTaps(arena.allocator(), "l:0.5"));
    try std.testing.expectError(error.InvalidArgument, parseTaps(arena.allocator(), "l:1.5,0.5"));
}

/// Current physical footprint and resident size in bytes (macOS
/// `proc_pid_rusage`; zeros elsewhere). Measurement only (Part 28).
fn memNow() [2]u64 {
    if (comptime @import("builtin").os.tag != .macos) return .{ 0, 0 };
    const Info = extern struct {
        uuid: [16]u8,
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        phys_footprint: u64,
        proc_start_abstime: u64,
        proc_exit_abstime: u64,
    };
    const ext = struct {
        extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *Info) c_int;
        extern "c" fn getpid() c_int;
    };
    var info: Info = undefined;
    if (ext.proc_pid_rusage(ext.getpid(), 0, &info) != 0) return .{ 0, 0 };
    return .{ info.phys_footprint, info.resident_size };
}

/// Part 47: `MISSTYPE_CADENCE=median_ms:sigma:pause_p:pause_min_s:pause_max_s:return_median_ms:idle_ms:real` types
/// each line on an assumed cadence (lognormal gaps, uniform mid-sentence pauses) and speculates on a background thread
/// once the typist has been idle for `idle_ms`. The next key cancels it and waits for it to stop; Return waits for its
/// result instead. That wait is part of the measured key / Return time. With `real` 0 only the part of a gap in
/// which a speculation runs passes in real time; with 1 every gap is slept in full. idle_ms < 0: never speculate.
var cadence: ?Cadence = null;

const Cadence = struct {
    io: Io,
    v: [8]f64,
    prng: std.Random.DefaultPrng = .init(47),
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    started: u64 = 0,
    finished: u64 = 0,
    cancelled: u64 = 0,
    returns: u64 = 0,
    return_ready: u64 = 0,
    return_joined: u64 = 0,
    key_waits: [4096]u32 = undefined, // microseconds, the last ones
    key_wait_n: usize = 0,

    const Base = core.electra_rerank.Base;

    fn parse(io: Io, text: []const u8) !Cadence {
        var v: [8]f64 = undefined;
        var it = std.mem.splitScalar(u8, text, ':');
        for (&v) |*x| x.* = try std.fmt.parseFloat(f64, it.next() orelse return error.BadCadence);
        interactive();
        return .{ .io = io, .v = v };
    }

    fn sleepMs(ms: f64) void {
        const ns: u64 = @intFromFloat(@max(0, ms) * 1e6);
        var ts: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        _ = std.c.nanosleep(&ts, null);
    }

    /// `MISSTYPE_CADENCE_QOS=1` (macOS): run the typing and speculation threads at user-interactive QoS, as an input
    /// method's main thread does; the default is the shell's.
    fn interactive() void {
        if (comptime @import("builtin").os.tag != .macos) return;
        if (std.c.getenv("MISSTYPE_CADENCE_QOS") == null) return;
        const ext = struct {
            extern "c" fn pthread_set_qos_class_self_np(class: c_uint, relative: c_int) c_int;
        };
        _ = ext.pthread_set_qos_class_self_np(0x21, 0);
    }

    fn work(self: *Cadence, session: *session_mod.Session) void {
        interactive();
        _ = session.speculate() catch {};
        self.done.store(true, .release);
    }

    /// The pause before a key: idle, then a speculation for as long as the pause lasts.
    fn gap(self: *Cadence, session: *session_mod.Session, is_return: bool) !void {
        const r = self.prng.random();
        var ms = @exp(@log(if (is_return) self.v[5] else self.v[0]) + self.v[1] * r.floatNorm(f64));
        if (!is_return and r.float(f64) < self.v[2]) ms += 1000 * (self.v[3] + (self.v[4] - self.v[3]) * r.float(f64));
        const idle = self.v[6];
        const real = self.v[7] != 0;
        if (idle < 0 or ms <= idle) {
            if (real) sleepMs(ms);
            return;
        }
        if (real) sleepMs(idle);
        self.done.store(false, .monotonic);
        self.started += 1;
        const t0 = Io.Timestamp.now(self.io, .awake);
        self.thread = try std.Thread.spawn(.{}, work, .{ self, session });
        while (true) {
            const left = ms - idle - @as(f64, @floatFromInt(t0.durationTo(Io.Timestamp.now(self.io, .awake)).nanoseconds)) / 1e6;
            if (left <= 0) return;
            if (self.done.load(.acquire)) {
                if (real) sleepMs(left);
                return;
            }
            sleepMs(@min(left, 0.25));
        }
    }

    /// A key arrives: take the session back from the background thread.
    fn arrive(self: *Cadence, is_return: bool) void {
        if (is_return) self.returns += 1;
        const th = self.thread orelse return;
        self.thread = null;
        if (self.done.load(.acquire)) {
            th.join();
            self.finished += 1;
            if (is_return) self.return_ready += 1;
            return;
        }
        if (is_return) {
            th.join();
            self.finished += 1;
            self.return_joined += 1;
            return;
        }
        const t0 = Io.Timestamp.now(self.io, .awake);
        Base.cancel_requested.store(true, .release);
        th.join();
        Base.cancel_requested.store(false, .release);
        self.cancelled += 1;
        self.key_waits[self.key_wait_n % self.key_waits.len] = @intCast(@divTrunc(t0.durationTo(Io.Timestamp.now(self.io, .awake)).nanoseconds, 1000));
        self.key_wait_n += 1;
    }

    fn report(self: *Cadence) void {
        const w = self.key_waits[0..@min(self.key_wait_n, self.key_waits.len)];
        std.mem.sort(u32, w, {}, std.sort.asc(u32));
        const at = struct {
            fn f(x: []const u32, q: usize) f64 {
                return if (x.len == 0) 0 else @as(f64, @floatFromInt(x[@min(x.len - 1, x.len * q / 100)])) / 1000;
            }
        }.f;
        std.debug.print("cadence started={d} finished={d} cancelled={d} returns={d} return_ready={d} return_joined={d} cancel_wait_p50={d:.3} cancel_wait_p95={d:.3} cancel_wait_max={d:.3}\n", .{
            self.started, self.finished, self.cancelled, self.returns, self.return_ready, self.return_joined, at(w, 50), at(w, 95), at(w, 100),
        });
    }
};

/// Part 37: `MISSTYPE_RERANK26_SPEC` (0 off, 1 before Return, 2 after every key); read once in `batch`.
var spec_mode: u8 = 0;

var spec_key: u32 = 0;
var spec_line: u64 = 0;
var spec_log: std.ArrayList(u8) = .empty;

fn specTimed(cli: Cli, session: *session_mod.Session) !void {
    const rr = session.engine.decoder.rerank26 orelse return;
    const before = rr.stats.scored;
    const t0 = Io.Timestamp.now(cli.io, .awake);
    _ = try session.speculate();
    const ns: u64 = @intCast(t0.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds);
    rr.stats.spec_ns += ns;
    // Part 38: line, key index (after which key), ns, whether the reranker scored.
    if (std.c.getenv("MISSTYPE_RERANK26_SPEC_TIMES") != null) try spec_log.print(cli.gpa, "{d}\t{d}\t{d}\t{d}\n", .{ spec_line, spec_key, ns, rr.stats.scored - before });
}

/// Part 38 `--cancel-bench WINDOWS.tsv` (MISSTYPE_RERANK26 = model, MISSTYPE_RERANK26_THREADS, _MAP): for every pool
/// (Part 25 window file: windows tab-separated, then a scores line), score it once in full on a background thread
/// (timing it), then again with `cancel_requested` set at a random point of that duration; prints p50 / p95 / max of
/// the time from setting the flag to the background thread returning.
fn cancelBench(cli: Cli, path: []const u8) !void {
    const model = std.c.getenv("MISSTYPE_RERANK26") orelse return usageError("set", "MISSTYPE_RERANK26");
    const threads: usize = if (std.c.getenv("MISSTYPE_RERANK26_THREADS")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 4;
    const how: core.rerank26.Reranker.Load = if (std.c.getenv("MISSTYPE_RERANK26_MAP")) |v| (if (std.mem.eql(u8, std.mem.span(v), "4")) .map4 else .map) else .read;
    const rr = try core.rerank26.Reranker.load(cli.gpa, cli.io, std.mem.span(model), threads, true, how, null);
    defer rr.destroy();
    const text = cli.read(path) orelse return usageError("cannot read", path);
    defer cli.gpa.free(text);
    const Base = core.electra_rerank.Base;
    const Job = struct {
        rr: *core.rerank26.Reranker,
        ids: []const []const u16,
        out: []f64,
        fn run(j: *@This()) void {
            var lo: usize = 0;
            while (lo < j.ids.len) : (lo += core.electra_rerank.max_cands) {
                const hi = @min(j.ids.len, lo + core.electra_rerank.max_cands);
                j.rr.eval.scoreBatchThreads(j.rr.table, j.ids[lo..hi], j.out[lo..hi], j.rr.threads);
            }
        }
    };
    var prng = std.Random.DefaultPrng.init(38);
    var lat: std.ArrayList(u64) = .empty;
    defer lat.deinit(cli.gpa);
    var full: std.ArrayList(u64) = .empty;
    defer full.deinit(cli.gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var bufs: [16][64]u16 = undefined;
    var ids: [16][]const u16 = undefined;
    var out: [16]f64 = undefined;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = lines.next();
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line, '\t');
        while (it.next()) |w| {
            if (n == 16) break;
            ids[n] = bufs[n][0..rr.eval.encodeUtf8(w, bufs[n][0..62])];
            n += 1;
        }
        var job: Job = .{ .rr = rr, .ids = ids[0..n], .out = out[0..n] };
        const t0 = Io.Timestamp.now(cli.io, .awake);
        const th = try std.Thread.spawn(.{}, Job.run, .{&job});
        th.join();
        const dur: u64 = @intCast(t0.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds);
        try full.append(cli.gpa, dur);
        const at = prng.random().uintLessThan(u64, @max(dur, 1));
        const th2 = try std.Thread.spawn(.{}, Job.run, .{&job});
        const t1 = Io.Timestamp.now(cli.io, .awake);
        while (@as(u64, @intCast(t1.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds)) < at) std.atomic.spinLoopHint();
        const tc = Io.Timestamp.now(cli.io, .awake);
        Base.cancel_requested.store(true, .monotonic);
        th2.join();
        try lat.append(cli.gpa, @intCast(tc.durationTo(Io.Timestamp.now(cli.io, .awake)).nanoseconds));
        Base.cancel_requested.store(false, .monotonic);
    }
    for ([_]*std.ArrayList(u64){ &full, &lat }) |l| std.mem.sort(u64, l.items, {}, std.sort.asc(u64));
    const q = struct {
        fn f(x: []const u64, p: usize) f64 {
            return @as(f64, @floatFromInt(x[@min(x.len - 1, x.len * p / 100)])) / 1e6;
        }
    }.f;
    try cli.print("pools {d} threads {d} workers {d}: full p50 {d:.3} p95 {d:.3} ms | cancel->return p50 {d:.3} p95 {d:.3} p99 {d:.3} max {d:.3} ms\n", .{
        full.items.len, threads, rr.workers, q(full.items, 50), q(full.items, 95), q(lat.items, 50), q(lat.items, 95), q(lat.items, 99), q(lat.items, 100),
    });
}
