//! Every editing rule of the IME, platform-free (port of InputSession.swift,
//! InputEngine.swift, LivePreview.swift, CursorSelection.swift and the
//! default KeyBindings). Adapters feed KeyEvents, apply KeyResults and draw
//! `view`; they hold no composition state of their own.
//!
//! Memory: decode results live in one of two arenas that alternate per
//! refresh, so the previous candidates stay readable while the next ones
//! are built. Results handed to the host live until the next call.
//!
//! Not ported: the diagnostic log and user key bindings (the C ABI only
//! exposes the defaults).

const std = @import("std");
const keyboard = @import("keyboard.zig");
const unicode = @import("unicode.zig");
const electra_rerank = @import("electra_rerank.zig");
const syl_enc = @import("syl_enc.zig");
const rerank26 = @import("rerank26.zig");
const punctuation = @import("punctuation.zig");
const candidate_mod = @import("candidate.zig");
const composition_mod = @import("composition.zig");
const lexicon_mod = @import("lexicon.zig");
const user_lexicon = @import("user_lexicon.zig");
const user_dictionary = @import("user_dictionary.zig");
const channel_mod = @import("channel.zig");
const english_mod = @import("english.zig");
const layout_mod = @import("layout.zig");
const storage = @import("storage.zig");
const keybindings = @import("keybindings.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Candidate = candidate_mod.Candidate;
const CursorOption = candidate_mod.CursorOption;
const Range = candidate_mod.Range;
const Span = candidate_mod.Span;
const Split = candidate_mod.Split;
const Division = candidate_mod.Division;
const Composition = composition_mod.Composition;
const Key = composition_mod.Key;
const Syllable = keyboard.Syllable;
const Lexicon = lexicon_mod.Lexicon;
const UserLexicon = user_lexicon.UserLexicon;
const UserDictionary = user_dictionary.UserDictionary;
const Layout = layout_mod.Layout;

// MARK: - Key events

pub const KeyKind = enum(u8) {
    character,
    space,
    enter,
    tab,
    backspace,
    forward_delete,
    escape,
    left,
    right,
    up,
    down,
    page_up,
    page_down,
    shift_left,
    shift_right,
    modifier,
    other,
};

pub const mod_shift: u32 = 1 << 0;
pub const mod_control: u32 = 1 << 1;
pub const mod_option: u32 = 1 << 2;
pub const mod_command: u32 = 1 << 3;
pub const mod_caps_lock: u32 = 1 << 4;

pub const KeyEvent = struct {
    kind: KeyKind,
    /// US-ANSI unshifted label (`.character` only).
    label: []const u8 = "",
    /// Text the key types in the user's layout, null if none.
    text: ?[]const u8 = null,
    /// Modifier state AFTER this event.
    mods: u32 = 0,
    /// Key-up or modifier-only transition.
    release: bool = false,
    /// Seconds on a monotonic clock; null = now.
    timestamp: ?f64 = null,

    fn isChar(self: KeyEvent, label: []const u8) bool {
        return self.kind == .character and std.mem.eql(u8, self.label, label);
    }

    fn shiftSide(self: KeyEvent) ?u1 {
        return switch (self.kind) {
            .shift_left => 0,
            .shift_right => 1,
            else => null,
        };
    }

    /// Zhuyin keyboard label (symbol, tone, space = first tone), else null.
    fn zhuyinLabel(self: KeyEvent) ?u8 {
        if (self.kind == .space) return ' ';
        if (self.kind != .character) return null;
        const k = keyboard.single(self.label) orelse return null;
        return if (keyboard.isSymbol(k) or keyboard.isTone(k)) k else null;
    }

    fn characterLabel(self: KeyEvent) ?[]const u8 {
        return if (self.kind == .character) self.label else null;
    }

    /// Label of a letter key; labels are ASCII.
    fn letterLabel(self: KeyEvent) ?u8 {
        const k = keyboard.single(self.characterLabel() orelse return null) orelse return null;
        return if (std.ascii.isAlphabetic(k)) k else null;
    }

    fn digitLabel(self: KeyEvent) ?u8 {
        const k = keyboard.single(self.characterLabel() orelse return null) orelse return null;
        return if (std.ascii.isDigit(k)) k else null;
    }
};

pub const KeyResult = struct {
    consumed: bool,
    commit: ?[]const u8 = null,
    beep: bool = false,
    mode_changed: bool = false,
    latin_toggled: bool = false,

    const handled: KeyResult = .{ .consumed = true };
    const beeped: KeyResult = .{ .consumed = true, .beep = true };
};

/// The event a binding resolves to (KeyBindings.resolve), or null when the
/// key is unbound and goes to the application.
fn resolveBinding(bindings: *const keybindings.Bindings, event: KeyEvent) ?KeyEvent {
    const key: keybindings.Key = switch (event.kind) {
        .character => if (event.label.len == 1) .{ .character = event.label[0] } else .other,
        .space => .space,
        .enter => .enter,
        .tab => .tab,
        .escape => .escape,
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
        .page_up => .page_up,
        .page_down => .page_down,
        else => .other,
    };
    switch (bindings.resolve(key, event.mods, event.release)) {
        .unchanged => return event,
        .unbound => return null,
        .strip_shift => {
            var plain = event;
            plain.mods &= ~mod_shift;
            return plain;
        },
        .rewritten => |r| return .{
            .kind = switch (r.chord.key) {
                .character => .character,
                .space => .space,
                .enter => .enter,
                .tab => .tab,
                .escape => .escape,
                .left => .left,
                .right => .right,
                .up => .up,
                .down => .down,
                .page_up => .page_up,
                .page_down => .page_down,
                .other => .other,
            },
            .label = if (r.chord.key == .character and r.chord.key.character == '`') "`" else "",
            .text = r.text,
            .mods = r.chord.mods | r.extra_mods,
            .timestamp = event.timestamp,
        },
    }
}

/// Lone-Shift-tap detection for the 中/英 toggle.
pub const ShiftTapTracker = struct {
    tap_time_limit: f64 = 0.2,
    retrigger_guard: f64 = 0.05,
    down: bool = false,
    down_time: ?f64 = null,
    down_side: ?u1 = null,
    last_trigger: ?f64 = null,

    pub fn feed(self: *ShiftTapTracker, shift: ?u1, shift_held: bool, real_key_down: bool, other_mods: bool, now: f64) bool {
        const is_shift = shift != null;
        if (real_key_down and !is_shift) {
            self.clear();
            return false;
        }
        if (other_mods) {
            self.clear();
            return false;
        }
        if (!self.down and shift_held and is_shift) {
            if (self.last_trigger) |last| if (now - last < self.retrigger_guard) return false;
            self.down = true;
            self.down_time = now;
            self.down_side = shift;
            return false;
        }
        if (self.down and !shift_held and is_shift) {
            defer self.clear();
            if (self.down_side != shift) return false;
            if (now - (self.down_time orelse now) > self.tap_time_limit) return false;
            if (self.last_trigger) |last| if (now - last < self.retrigger_guard) return false;
            self.last_trigger = now;
            return true;
        }
        return false;
    }

    fn clear(self: *ShiftTapTracker) void {
        self.down = false;
        self.down_time = null;
        self.down_side = null;
    }

    pub fn reset(self: *ShiftTapTracker) void {
        self.clear();
    }
};

// MARK: - Settings

pub const CursorCandidates = enum(u8) {
    covering,
    ending_at,
    beginning_at,

    pub fn lists(self: CursorCandidates, span: Range, cursor: usize) bool {
        return switch (self) {
            .covering => span.contains(cursor),
            .ending_at => span.end == cursor + 1,
            .beginning_at => span.start == cursor,
        };
    }
};

pub const default_keys = "asdfghjkl;";

pub fn sanitizeKeys(a: Allocator, input: []const u8, page_size: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (input) |byte| {
        const key = std.ascii.toLower(byte);
        if ((!keyboard.isSymbol(key) and !keyboard.isTone(key)) or key == ' ' or std.mem.indexOfScalar(u8, out.items, key) != null) continue;
        if (out.items.len == page_size) break;
        try out.append(a, key);
    }
    return if (out.items.len == 0) try a.dupe(u8, default_keys[0..@min(default_keys.len, page_size)]) else out.items;
}
pub const default_page_size = 8;

pub fn clampPageSize(size: i64) usize {
    return @intCast(@min(@max(size, 4), 10));
}

pub const Settings = struct {
    repair_strength: channel_mod.RepairStrength = .standard,
    tone_tolerance: bool = true,
    candidate_keys: []const u8 = default_keys,
    user_learning: bool = true,
    shift_toggle: bool = true,
    auto_commit_syllables: usize = 24,
    auto_show_candidates: bool = true,
    return_confirms_selection: bool = false,
    mixed_english: bool = true,
    page_size: usize = default_page_size,
    cursor_candidates: CursorCandidates = .covering,
    channel_learning: bool = false,
    /// Left/Right turn pages while the selection keys are armed and the
    /// list has more than one page (macOS grid panel: pages are columns).
    /// Otherwise they stay the syllable cursor.
    arrows_turn_pages: bool = false,
    /// With no pick, a commit may re-decide settled words of the run being
    /// typed (`Session.revisedCommit`). false = Return commits exactly what
    /// is shown, as before 2026-12-15.
    commit_revision: bool = true,
    /// Insert a space where Chinese meets an explicit Latin run (Shift tap,
    /// `, Shift-after conversion) within the composition, both directions,
    /// unless one is already there; never next to punctuation
    /// (`Composition.autoGapFits`). Shift-held letters and English the
    /// decoder reads from Zhuyin keys are not spaced.
    auto_space: bool = false,

    pub fn fuzzyRepair(self: Settings) bool {
        return self.repair_strength != .off;
    }
};

/// Selection key labels: the first `page_size` characters of `keys`.
pub fn selectionLabels(arena: Allocator, keys: []const u8, page_size: usize) ![][]const u8 {
    const chars = try unicode.characters(arena, keys);
    return chars[0..@min(chars.len, page_size)];
}

pub fn selectionSlot(arena: Allocator, label: []const u8, keys: []const u8, page_size: usize) !?usize {
    for (try selectionLabels(arena, keys, page_size), 0..) |l, i| {
        if (std.mem.eql(u8, l, label)) return i;
    }
    return null;
}

fn pageDirection(label: []const u8) ?bool {
    if (std.mem.eql(u8, label, "=")) return true;
    if (std.mem.eql(u8, label, "-")) return false;
    return null;
}

// MARK: - Engine

/// Process-wide state shared by every session. Not thread-safe.
pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    decoder: *Lexicon,
    settings: Settings = .{},
    user_lexicon: UserLexicon,
    user_lexicon_path: ?[]u8 = null,
    channel_learner: channel_mod.ChannelLearner,
    channel_path: ?[]u8 = null,
    /// Bumped whenever learned phrases or typing slips change, so a host with
    /// no files (wasm) knows when to save them.
    learning_revision: u32 = 0,
    /// Built on first use from `english_path` (`englishLexicon`), or set
    /// directly by a host that has no files (wasm, `misstype_engine_load_english`).
    english_lexicon: ?*english_mod.EnglishLexicon = null,
    /// english.tsv, read only when mixed English is first needed: its
    /// deletion index is ~33 MB and macOS leaves mixed English off.
    english_path: ?[]u8 = null,
    english_load_failed: bool = false,
    user_dictionary: UserDictionary,
    user_dictionary_path: ?[]u8 = null,
    user_dictionary_stamp: ?i96 = null,
    /// 中/英 mode: global, one keyboard for all clients.
    english: bool = false,
    shift_tap: ShiftTapTracker = .{},
    /// User key bindings (`KeyBindings`; default: the built-in keys).
    bindings: keybindings.Bindings = .{},
    /// Live sessions plus the host's handle.
    refs: usize = 1,
    /// Owned copy of the selection keys setting.
    keys_storage: ?[]u8 = null,

    pub fn create(gpa: Allocator, io: Io, decoder: *Lexicon) !*Engine {
        const self = try gpa.create(Engine);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .decoder = decoder,
            .user_lexicon = .init(gpa),
            .channel_learner = .init(gpa),
            .user_dictionary = .init(gpa),
        };
        return self;
    }

    pub fn release(self: *Engine) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        const gpa = self.gpa;
        self.decoder.destroy();
        if (self.english_lexicon) |e| e.destroy();
        self.user_lexicon.deinit();
        self.channel_learner.deinit();
        self.user_dictionary.deinit();
        for ([_]?[]u8{ self.user_lexicon_path, self.channel_path, self.user_dictionary_path, self.keys_storage, self.english_path }) |p| if (p) |s| gpa.free(s);
        gpa.destroy(self);
    }

    /// The English word list, built from `english_path` the first time it
    /// is asked for; null without a list (mixed English then changes nothing).
    pub fn englishLexicon(self: *Engine) ?*english_mod.EnglishLexicon {
        if (self.english_lexicon) |e| return e;
        if (self.english_load_failed) return null;
        const path = self.english_path orelse return null;
        self.english_load_failed = true; // one attempt: a missing file stays missing
        const tsv = storage.TextFile.open(self.io, self.gpa, path) orelse return null;
        defer tsv.release(self.gpa);
        self.english_lexicon = english_mod.EnglishLexicon.create(self.gpa, tsv.slice()) catch return null;
        self.english_load_failed = false;
        return self.english_lexicon;
    }

    /// Builds the English list now when mixed English is on, so the first
    /// key typed afterwards does not pay for it.
    pub fn prepareEnglish(self: *Engine) void {
        if (self.settings.mixed_english) _ = self.englishLexicon();
    }

    pub fn setPath(self: *Engine, slot: *?[]u8, path: ?[]const u8) !void {
        if (slot.*) |old| self.gpa.free(old);
        slot.* = if (path) |p| try self.gpa.dupe(u8, p) else null;
    }

    pub fn setCandidateKeys(self: *Engine, keys: []const u8) !void {
        const copy = try self.gpa.dupe(u8, keys);
        if (self.keys_storage) |old| self.gpa.free(old);
        self.keys_storage = copy;
        self.settings.candidate_keys = copy;
    }

    pub fn loadUserLexicon(self: *Engine) void {
        self.user_lexicon.deinit();
        self.user_lexicon = .init(self.gpa);
        const path = self.user_lexicon_path orelse return;
        const data = storage.read(self.io, self.gpa, path) orelse return;
        defer self.gpa.free(data);
        self.user_lexicon = UserLexicon.decode(self.gpa, data) catch UserLexicon.init(self.gpa);
    }

    pub fn loadChannel(self: *Engine) void {
        self.channel_learner.deinit();
        self.channel_learner = .init(self.gpa);
        const path = self.channel_path orelse return;
        const data = storage.read(self.io, self.gpa, path) orelse return;
        defer self.gpa.free(data);
        self.channel_learner = channel_mod.ChannelLearner.decode(self.gpa, data) catch channel_mod.ChannelLearner.init(self.gpa);
    }

    /// Installs `dictionary` (taking ownership) into the decoder; when
    /// `persist`, writes it to `user_dictionary_path`.
    pub fn setUserDictionary(self: *Engine, dictionary: UserDictionary, persist: bool) !void {
        self.user_dictionary.deinit();
        self.user_dictionary = dictionary;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const words = try dictionary.words(arena.allocator());
        try self.decoder.applyUserDictionary(words.added, words.excluded);
        if (persist) if (self.user_dictionary_path) |path| {
            const text = try dictionary.serialized(arena.allocator());
            _ = storage.writeAtomic(self.io, arena.allocator(), path, text);
        };
        self.user_dictionary_stamp = if (self.user_dictionary_path) |p| storage.mtime(self.io, p) else null;
    }

    pub fn loadUserDictionary(self: *Engine) !UserDictionary {
        const path = self.user_dictionary_path orelse return UserDictionary.init(self.gpa);
        const data = storage.read(self.io, self.gpa, path) orelse return UserDictionary.init(self.gpa);
        defer self.gpa.free(data);
        return UserDictionary.parse(self.gpa, data, null);
    }

    /// Picks up edits made outside this process: one stat per composition.
    pub fn reloadUserDictionaryIfChanged(self: *Engine) !void {
        const path = self.user_dictionary_path orelse return;
        if (storage.mtime(self.io, path) == self.user_dictionary_stamp) return;
        try self.setUserDictionary(try self.loadUserDictionary(), false);
    }

    fn activeUserLexicon(self: *const Engine, settings: Settings) ?*const UserLexicon {
        return if (settings.user_learning) &self.user_lexicon else null;
    }

    fn activeChannel(self: *const Engine, settings: Settings) ?*const channel_mod.ChannelModel {
        return if (settings.user_learning and settings.channel_learning) self.channel_learner.model() else null;
    }

    pub fn clearChannel(self: *Engine) void {
        self.learning_revision +%= 1;
        self.channel_learner.deinit();
        self.channel_learner = .init(self.gpa);
        self.saveChannel();
    }

    fn saveChannel(self: *Engine) void {
        const path = self.channel_path orelse return;
        const data = self.channel_learner.encode(self.gpa) catch return;
        defer self.gpa.free(data);
        _ = storage.writeAtomic(self.io, self.gpa, path, data);
    }

    fn observeChannel(self: *Engine, evidence: *const channel_mod.Evidence) !void {
        if (evidence.isEmpty()) return;
        self.learning_revision +%= 1;
        try self.channel_learner.observe(evidence);
        self.saveChannel();
    }

    fn learn(self: *Engine, words: []const user_lexicon.LearnedWord) !void {
        if (words.len == 0) return;
        self.learning_revision +%= 1;
        const now = storage.nowUnix(self.io);
        for (words) |w| try self.user_lexicon.record(w.key, w.text, now);
        try self.saveUserLexicon();
    }

    /// Writes the learned phrases to `user_lexicon_path` (no-op in memory).
    pub fn saveUserLexicon(self: *Engine) !void {
        const path = self.user_lexicon_path orelse return;
        const data = try self.user_lexicon.encode(self.gpa);
        defer self.gpa.free(data);
        _ = storage.writeAtomic(self.io, self.gpa, path, data);
    }

    /// Replaces the learned phrases with `data` (the `encode` JSON); nothing
    /// changes if it does not parse.
    pub fn installUserLexicon(self: *Engine, data: []const u8) !void {
        const decoded = try UserLexicon.decode(self.gpa, data);
        self.learning_revision +%= 1;
        self.user_lexicon.deinit();
        self.user_lexicon = decoded;
    }

    /// Replaces the learned typing slips with `data`; nothing changes if it
    /// does not parse.
    pub fn installChannel(self: *Engine, data: []const u8) !void {
        const decoded = try channel_mod.ChannelLearner.decode(self.gpa, data);
        self.learning_revision +%= 1;
        self.channel_learner.deinit();
        self.channel_learner = decoded;
    }

    /// Drops one learned (reading key, text) pair.
    pub fn forgetLearned(self: *Engine, key: []const u8, text: []const u8) !void {
        if (!self.user_lexicon.contains(key, text)) return;
        self.learning_revision +%= 1;
        self.user_lexicon.removeText(key, text);
        try self.saveUserLexicon();
    }

    /// Forgets every learned phrase, on disk too.
    pub fn clearUserLexicon(self: *Engine) !void {
        self.learning_revision +%= 1;
        self.user_lexicon.deinit();
        self.user_lexicon = .init(self.gpa);
        try self.saveUserLexicon();
    }
};

// MARK: - View

pub const MarkAction = enum(u8) { none, add, remove, too_short, too_long, unavailable };

pub const Mark = struct {
    range: Range,
    text: []const u8,
    reading: []const u8,
    action: MarkAction,
};

pub const View = struct {
    preedit: []const u8,
    /// UTF-16 offset.
    caret: u32,
    candidates: []const []const u8,
    selected: usize,
    selection_keys: []const []const u8,
    keys_active: bool,
    shows_candidates: bool,
    mark: ?Mark = null,
    page_size: usize,
    /// Word boundaries of `preedit`: contiguous UTF-16 ranges covering all
    /// of it. Empty = no segmentation known (draw one segment).
    segments: []const Range = &.{},
    /// The syllable cursor's word (one of `segments`).
    focus: ?Range = null,
};

// MARK: - Session

const SymbolMenu = struct {
    storage: [16][]const u8 = undefined,
    count: usize = 0,
    selected: usize = 0,
    selecting: bool = false,

    fn choices(self: *const SymbolMenu) []const []const u8 {
        return self.storage[0..self.count];
    }
};

const settle_distance = 3;

const MarkState = struct { anchor: i64, head: i64 };

pub const Session = struct {
    engine: *Engine,
    gpa: Allocator,
    arenas: [2]std.heap.ArenaAllocator,
    cur: u1 = 0,
    view_arena: std.heap.ArenaAllocator,
    result_arena: std.heap.ArenaAllocator,
    /// unpicked_top's copy; reset with the composition.
    pick_arena: std.heap.ArenaAllocator,
    /// Per-composition memo of decoded Zhuyin runs for `mixedPass`.
    mixed_run_cache: Lexicon.RunCache,
    /// Cross-keystroke forward DP beam caches for `livePreview` (clean + recovery lane).
    beam_cache: Lexicon.BeamCache,
    lane_beam_cache: Lexicon.BeamCache,
    variant_beam_caches: [Lexicon.recovery_joins]Lexicon.BeamCache,
    /// Last `livePreview` decode input key + candidates (skips redundant full
    /// re-decode when an unfinished syllable key leaves `segments` and
    /// `pending[0..cut]` unchanged).
    live_cache_key: std.ArrayList(u8) = .empty,
    live_cache_stamp: Lexicon.RunCache.Stamp = .{},
    live_cache_cands: []const Candidate = &.{},
    live_cache_valid: bool = false,

    settings: Settings = .{},
    composition: Composition = .{},
    candidates: []Candidate = &.{},
    selected: usize = 0,
    latin_mode: bool = false,
    /// The open run came from a lone Shift tap, which flashes the 中/英
    /// indicator: committing it keeps English mode. A backtick run is an
    /// inline English chunk and closes on commit. Read only while
    /// `latin_mode`; a run resumed by Backspace keeps its origin.
    latin_from_shift: bool = false,
    /// The last key closed a Latin run (Shift tap, `): the next Zhuyin key
    /// starts Chinese after it (auto space).
    latin_run_closed: bool = false,
    pinned_pick: ?[]u8 = null,
    /// Part 59: ns of the last commit's revision step (kept only while a reranker records).
    revise_ns: u64 = 0,
    /// Part 37: an experimental-reranker decision computed ahead of Return for the state after key event
    /// `spec_gen` (`speculate`); valid only for the next event if it commits. Owned by `gpa`.
    spec_shown: ?[]u8 = null,
    spec_choice: ?[]u8 = null,
    spec_keep: bool = false,
    spec_gen: u64 = 0,
    key_gen: u64 = 0,
    explicit_pick: bool = false,
    cursor: ?usize = null,
    segment_texts: ?[]const []const u8 = null,
    segment_options: []const CursorOption = &.{},
    segment_selected: usize = 0,
    segment_caret: ?u32 = null,
    session_pins: UserLexicon,
    learn_pins: UserLexicon,
    settled_pins: UserLexicon,
    /// Syllable divisions the typist picked, in order; their text is in
    /// `session_pins`. Strings owned by `gpa`.
    splits: std.ArrayList(Split) = .empty,
    /// What the last pick left on screen away from it, so that it stays.
    held: ?Held = null,
    /// Part 76: the pin-free list `revisedCommit` just decoded, for `rerank26Commit` within the same event.
    commit_list: ?[]const Candidate = null,
    raw_tail: []const u8 = &.{},
    /// Trailing keys no clean reading covers (the raw tail before typo
    /// repair converted them): what a Shift tap may re-read as English.
    unread_tail: usize = 0,
    complete_texts: []const []const u8 = &.{},
    selecting: bool = false,
    symbol_menu: ?SymbolMenu = null,
    mark: ?MarkState = null,
    retype_before: ?[]Key = null,
    retypes: std.ArrayList(channel_mod.Pair) = .empty,
    unpicked_top: ?Candidate = null,
    /// What this session last committed in place, as the next
    /// composition's left context (`Lexicon.DecodeOptions.before`): its last
    /// word (`before_word`), English or digits, or nothing. In memory only;
    /// back to nothing whenever the text before the caret may have changed
    /// without us: a key the app receives, Escape, punctuation or raw
    /// Zhuyin at the end, and `commit()` (focus loss, client reset).
    before: enum { start, latin, word } = .start,
    before_word: [max_before_bytes]u8 = undefined,
    before_len: u8 = 0,

    const max_before_bytes = 48;

    pub fn create(engine: *Engine) !*Session {
        const gpa = engine.gpa;
        const self = try gpa.create(Session);
        self.* = .{
            .engine = engine,
            .gpa = gpa,
            .arenas = .{ .init(gpa), .init(gpa) },
            .view_arena = .init(gpa),
            .result_arena = .init(gpa),
            .pick_arena = .init(gpa),
            .mixed_run_cache = .init(gpa),
            .beam_cache = .init(gpa),
            .lane_beam_cache = .init(gpa),
            .variant_beam_caches = .{ .init(gpa), .init(gpa), .init(gpa) },
            .session_pins = .init(gpa),
            .learn_pins = .init(gpa),
            .settled_pins = .init(gpa),
        };
        engine.refs += 1;
        return self;
    }

    pub fn destroy(self: *Session) void {
        const gpa = self.gpa;
        for (&self.arenas) |*a| a.deinit();
        self.view_arena.deinit();
        self.result_arena.deinit();
        self.pick_arena.deinit();
        self.mixed_run_cache.deinit();
        self.beam_cache.deinit();
        self.lane_beam_cache.deinit();
        for (&self.variant_beam_caches) |*vc| vc.deinit();
        self.live_cache_key.deinit(gpa);
        self.composition.deinit(gpa);
        self.session_pins.deinit();
        self.learn_pins.deinit();
        self.settled_pins.deinit();
        self.clearSplits();
        self.splits.deinit(gpa);
        self.dropHeld();
        if (self.pinned_pick) |p| gpa.free(p);
        self.dropSpec();
        if (self.retype_before) |r| gpa.free(r);
        self.retypes.deinit(gpa);
        const engine = self.engine;
        gpa.destroy(self);
        engine.release();
    }

    fn arena(self: *Session) Allocator {
        return self.arenas[self.cur].allocator();
    }

    fn decoder(self: *Session) *Lexicon {
        return self.engine.decoder;
    }

    // MARK: Host API

    const arena_retain_limit: usize = 64 * 1024;
    const arena_idle_limit: usize = 16 * 1024;

    pub fn rawPhonetic(self: *Session) ![]const u8 {
        _ = self.result_arena.reset(.{ .retain_with_limit = arena_retain_limit });
        return self.composition.rawPhonetic(self.result_arena.allocator());
    }

    pub fn latinActive(self: *const Session) bool {
        return self.latin_mode;
    }

    pub fn view(self: *Session) !View {
        _ = self.view_arena.reset(.{ .retain_with_limit = arena_retain_limit });
        const va = self.view_arena.allocator();
        const preedit = try self.previewText(va);
        const page_size = self.settings.page_size;
        if (self.symbol_menu) |*menu| {
            const total = unicode.utf16Len(preedit);
            const whole: []const Range = if (total > 0) try va.dupe(Range, &.{Range.of(0, total)}) else &.{};
            return .{
                .preedit = preedit,
                .caret = try self.caretOffset(preedit),
                .candidates = try va.dupe([]const u8, menu.choices()),
                .selected = menu.selected,
                .selection_keys = try selectionLabels(va, self.settings.candidate_keys, page_size),
                .keys_active = menu.selecting,
                .shows_candidates = menu.selecting or self.settings.auto_show_candidates,
                .page_size = page_size,
                .segments = if (whole.len > 0) whole else &.{},
                .focus = if (whole.len > 0) whole[0] else null,
            };
        }
        if (try self.markView(va)) |marked| {
            return .{
                .preedit = preedit,
                .caret = marked.caret,
                .candidates = &.{},
                .selected = 0,
                .selection_keys = &.{},
                .keys_active = false,
                .shows_candidates = true,
                .mark = marked.mark,
                .page_size = page_size,
            };
        }
        const segments = try self.wordSegments(va, preedit);
        const texts: []const []const u8 = if (self.segment_texts) |t| t else blk: {
            const out = try va.alloc([]const u8, self.candidates.len);
            for (self.candidates, out) |c, *o| o.* = c.text;
            break :blk out;
        };
        return .{
            .preedit = preedit,
            .caret = try self.caretOffset(preedit),
            .candidates = texts,
            .selected = if (self.segment_texts != null) self.segment_selected else self.selected,
            .selection_keys = try selectionLabels(va, self.settings.candidate_keys, page_size),
            .keys_active = self.selecting,
            .shows_candidates = if (self.segment_texts != null) texts.len > 0 else texts.len > 1 and (self.selecting or self.settings.auto_show_candidates),
            .page_size = page_size,
            .segments = segments.segments,
            .focus = segments.focus,
        };
    }

    const WordSegments = struct { segments: []const Range = &.{}, focus: ?Range = null };

    /// Word ranges of the shown preedit and the cursor's word: decoded
    /// words, the gaps between them (Latin, punctuation) and the raw tail.
    /// English readings of the mixed pass stay one segment (none listed).
    fn wordSegments(self: *const Session, va: Allocator, preedit: []const u8) !WordSegments {
        const total = unicode.utf16Len(preedit);
        if (total == 0 or !self.hasSelected() or self.showingComplete()) return .{};
        const shown = self.candidates[self.selected];
        const converted = shown.utf16_len;
        var cuts: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for ([_]u32{ 0, converted, total }) |c| try cuts.put(va, c, {});
        for (shown.alignment) |word| {
            if (word.chars.end > converted) continue;
            try cuts.put(va, word.chars.start, {});
            try cuts.put(va, word.chars.end, {});
        }
        var ordered: std.ArrayList(u32) = .empty;
        for (cuts.keys()) |c| if (c <= total) try ordered.append(va, c);
        std.mem.sort(u32, ordered.items, {}, std.sort.asc(u32));
        const out = try va.alloc(Range, ordered.items.len -| 1);
        for (out, 0..) |*r, i| r.* = .{ .start = ordered.items[i], .end = ordered.items[i + 1] };
        var focus: ?Range = null;
        if (self.cursor) |c| if (self.segment_texts != null) if (shown.wordAt(c)) |word| {
            if (word.chars.end <= converted) focus = word.chars;
        };
        return .{ .segments = out, .focus = focus };
    }

    fn hasSelected(self: *const Session) bool {
        return self.selected < self.candidates.len;
    }

    fn isComplete(self: *const Session, text: []const u8) bool {
        for (self.complete_texts) |t| if (unicode.equal(t, text)) return true;
        return false;
    }

    fn showingComplete(self: *const Session) bool {
        return self.hasSelected() and self.isComplete(self.candidates[self.selected].text);
    }

    pub fn handle(self: *Session, event_: KeyEvent) !KeyResult {
        self.key_gen +%= 1;
        _ = self.result_arena.reset(.{ .retain_with_limit = arena_retain_limit });
        self.settings = self.engine.settings;
        const mods = event_.mods;
        const other_mods = mods & (mod_command | mod_control | mod_option | mod_caps_lock) != 0;
        const now = event_.timestamp orelse storage.nowMonotonic(self.engine.io);
        const shift = event_.shiftSide();
        if (event_.release) {
            const tap = self.engine.shift_tap.feed(shift, mods & mod_shift != 0, false, other_mods, now);
            if (!(tap and self.settings.shift_toggle)) return .handled;
            // Mid-composition a lone Shift tap opens/closes a Latin run
            // instead of committing.
            if (!self.engine.english and (!self.composition.isEmpty() or self.latin_mode)) {
                // Shift is an explicit signal: the raw tail still shown as
                // Zhuyin is English keys. The heuristic only decides whether
                // converted syllables are re-read too.
                if (!self.latin_mode and self.composition.caret == null and
                    ((self.looksLikeMistypedEnglish() and self.composition.convertTailToLatin()) or
                        (!self.tailShownAsEnglish() and self.composition.convertLastToLatin(self.unread_tail))))
                {
                    if (self.settings.auto_space) {
                        const keys = self.composition.keys();
                        var start = keys.len;
                        while (start > 0 and keys[start - 1] == .latin) start -= 1;
                        _ = try self.composition.insertAutoGap(self.gpa, start);
                    }
                    self.resetPicks();
                    try self.refresh(false);
                    self.latin_mode = true;
                } else {
                    self.latin_mode = !self.latin_mode;
                }
                if (self.latin_mode) {
                    self.latin_from_shift = true;
                    self.selecting = false;
                }
                self.latin_run_closed = !self.latin_mode;
                return .{ .consumed = true, .latin_toggled = true };
            }
            return self.toggleEnglish();
        }
        if (shift != null) {
            _ = self.engine.shift_tap.feed(shift, mods & mod_shift != 0, false, other_mods, now);
            return .handled;
        }
        _ = self.engine.shift_tap.feed(null, mods & mod_shift != 0, true, other_mods, now);
        const event = resolveBinding(&self.engine.bindings, event_) orelse {
            const passed = try self.pass(true);
            self.forgetBefore();
            return passed;
        };
        if (self.composition.isEmpty()) try self.engine.reloadUserDictionaryIfChanged();
        if (event.kind == .modifier and (event.text == null or event.text.?.len == 0)) return .handled;
        var result = try self.typeKey(event);
        // The app received the key (a caret move, an edit, English typing,
        // a shortcut): what precedes the caret is no longer known.
        if (!result.consumed) self.forgetBefore();
        if (result.consumed and !result.beep and result.commit == null) {
            if (try self.commitSettledHead()) |chunk| result.commit = chunk;
        }
        return result;
    }

    /// Commit only the exact, whole-word prefix. Unresolved or repaired
    /// words later in the composition must not strand an already safe head.
    fn commitSettledHead(self: *Session) !?[]const u8 {
        const limit = self.settings.auto_commit_syllables;
        if (limit == 0 or self.composition.isEmpty() or self.cursor != null or self.composition.caret != null or
            self.selecting or self.symbol_menu != null or !self.session_pins.isEmpty() or self.explicit_pick or
            !self.hasSelected()) return null;
        const shown = self.candidates[self.selected];
        const total = shown.syllables.len;
        if (total <= limit) return null;
        const bound = @as(i64, @intCast(total)) - @as(i64, @intCast(limit / 2));
        var cut: ?Span = null;
        const a = self.arena();
        for (shown.alignment) |word| {
            if (@as(i64, word.syllables.end) > bound) break;
            const text = (try shown.slice(a, word.chars)) orelse break;
            if (try self.decoder().readingsOf(a, text, shown.syllables, word.syllables, false, self.settings.tone_tolerance) == null) break;
            cut = word;
        }
        const c = cut orelse return null;
        if (c.syllables.end == 0) return null;
        var wanted: std.ArrayList(u8) = .empty;
        for (shown.syllables[0..c.syllables.end]) |s| try wanted.appendSlice(a, s.keys);
        var w: usize = 0;
        var cut_index: usize = 0;
        for (self.composition.keys(), 0..) |key, index| {
            const english = for (shown.english_spans) |span| {
                if (span.keys.contains(index)) break span;
            } else null;
            if (english) |span| {
                if (!span.exact) return null;
                continue;
            }
            if (!key.isSymbol()) continue;
            if (w >= wanted.items.len or key.key != wanted.items[w]) return null;
            w += 1;
            cut_index = index + 1;
            if (w == wanted.items.len) break;
        }
        if (w != wanted.items.len) return null;
        const keys = self.composition.keys();
        if (cut_index < keys.len and keys[cut_index].isTone()) cut_index += 1;
        if (c.chars.end > shown.utf16_len) return null;
        const judged = (try self.judgedHead(shown, c)) orelse shown;
        const chunk = try unicode.utf16Slice(self.result_arena.allocator(), judged.text, 0, c.chars.end);
        if (chunk.len == 0) return null;
        const owned = try self.result_arena.allocator().dupe(u8, chunk);
        // The rest of the composition continues after the committed chunk.
        self.noteCommitted(owned, judged);
        self.composition.dropHead(cut_index);
        self.clearRetypeBefore();
        self.candidates = &.{};
        self.settled_pins.clear();
        self.setPinnedPick(null);
        self.selected = 0;
        try self.refresh(false);
        return owned;
    }

    /// Part 76 (experimental, only with `Lexicon.rerank26_head`): the head `commitSettledHead` is about to commit has never
    /// been seen by the reranker, and Return will only judge what follows it. Judge every finished syllable now, the
    /// ones after the head serving as context; null keeps `shown`. Toned one-character syllables only, and the
    /// other reading must have a word boundary at the same place.
    fn judgedHead(self: *Session, shown: Candidate, cut: Span) !?Candidate {
        const dec = self.decoder();
        const rr = dec.rerank26 orelse return null;
        if (!dec.rerank26_head or self.selected != 0 or self.segment_texts != null or self.showingComplete()) return null;
        const n = shown.syllables.len;
        if (shown.english_spans.len != 0 or shown.runs.len != 1 or shown.utf16_len != n or cut.chars.end != cut.syllables.end) return null;
        var done: u32 = 0; // finished syllables
        while (done < n and shown.syllables[done].tone != null) done += 1;
        if (done < cut.syllables.end and dec.rerank26_toneless_head) {
            done = @intCast(if (n > cut.syllables.end) n - 1 else n);
        }
        if (done < cut.syllables.end) return null;
        const a = self.arena();
        const user_lex = self.engine.activeUserLexicon(self.settings);
        var opts: Lexicon.DecodeOptions = .{
            .fuzzy = self.settings.fuzzyRepair(),
            .tone_tolerance = self.settings.tone_tolerance,
            .user_lexicon = user_lex,
            .before = self.beforeContext(),
        };
        self.reuseBeams(&opts, user_lex);
        const list = try dec.decodeSegments(a, try self.composition.segments(a), (try self.composition.parsed(a)).pending, opts);
        var entries: std.ArrayList(rerank26.Entry) = .empty;
        var from: std.ArrayList(Candidate) = .empty;
        // Readings that differ only after the head stay in: one of them winning keeps a head that is fine (706 sentences
        // over 24 characters: +28 / -7 with them, +27 / -11 without).
        next: for (list) |c| {
            if (c.english_spans.len != 0 or c.utf16_len != n or c.syllables.len != n) continue;
            for (c.alignment) |w| {
                if (w.syllables.end == cut.syllables.end and w.chars.end == cut.chars.end) break;
            } else continue :next;
            try entries.append(a, .{ .text = (try c.slice(a, .{ .start = 0, .end = done })).?, .score = c.score, .repairs = @intCast(c.repairs), .unresolved = @intCast(c.unresolved) });
            try from.append(a, c);
        }
        const head_has_toneless = blk: {
            for (shown.syllables[0..done]) |syl| if (syl.tone == null) break :blk true;
            break :blk false;
        };
        const picked = (try rr.chooseWithProposalsFor(a, entries.items, &.{}, null, (try shown.slice(a, .{ .start = 0, .end = done })).?, head_has_toneless, self.engine.io)) orelse return null;
        return from.items[picked];
    }

    /// Panel click (or any host-side pick) on row `index` of the view.
    pub fn pick(self: *Session, index: usize) !void {
        self.settings = self.engine.settings;
        if (self.symbol_menu) |menu| {
            if (index < menu.count) try self.applyMenuChoice(index);
            self.symbol_menu = null;
            return;
        }
        if (self.segment_texts) |texts| if (index < texts.len) {
            try self.pinAdvance(index);
            return;
        };
        if (index >= self.candidates.len) return;
        try self.noteUnpicked();
        self.selected = index;
        self.setPinnedPick(self.candidates[index].text);
        self.explicit_pick = true;
        self.selecting = false;
    }

    /// Commit what is shown (focus loss, client request).
    pub fn commit(self: *Session) !?[]const u8 {
        _ = self.result_arena.reset(.{ .retain_with_limit = arena_retain_limit });
        self.settings = self.engine.settings;
        const text = try self.commitText(false);
        // Focus loss or a client reset (every adapter calls this then, with
        // or without a composition): the next text goes somewhere else.
        self.forgetBefore();
        return text;
    }

    pub fn resetModifierState(self: *Session) void {
        self.engine.shift_tap.reset();
    }

    // MARK: Key handling

    fn pass(self: *Session, committing: bool) !KeyResult {
        return .{ .consumed = false, .commit = if (committing) try self.commitText(false) else null };
    }

    fn toggleEnglish(self: *Session) !KeyResult {
        const text = try self.commitText(false);
        self.engine.english = !self.engine.english;
        self.latin_mode = false;
        return .{ .consumed = true, .commit = text, .mode_changed = true };
    }

    fn setPinnedPick(self: *Session, text: ?[]const u8) void {
        if (self.pinned_pick) |p| self.gpa.free(p);
        self.pinned_pick = if (text) |t| self.gpa.dupe(u8, t) catch null else null;
    }

    fn clearRetypeBefore(self: *Session) void {
        if (self.retype_before) |r| self.gpa.free(r);
        self.retype_before = null;
    }

    fn noteUnpicked(self: *Session) !void {
        if (self.unpicked_top != null or self.candidates.len == 0) return;
        self.unpicked_top = try self.candidates[0].deepCopy(self.pick_arena.allocator());
    }

    fn typeKey(self: *Session, event: KeyEvent) !KeyResult {
        const kind = event.kind;
        const mods = event.mods;
        const shift = mods & mod_shift != 0;
        const chord = mods & (mod_command | mod_control | mod_option) != 0;
        // A mark survives only its own gestures.
        const mark_gesture = (shift and (kind == .left or kind == .right)) or kind == .escape or (kind == .enter and !shift);
        if (self.mark != null and (!mark_gesture or chord)) self.mark = null;
        const text = event.text orelse "";
        const after_latin_run = self.latin_run_closed;
        self.latin_run_closed = false;
        if ((kind == .character or kind == .other) and text.len == 0) return .handled;
        if (kind == .space and shift) return self.toggleEnglish();
        if (self.engine.english or mods & mod_caps_lock != 0) return self.pass(true);
        const latin_toggle = event.isChar("`") and !shift;
        const latin_char = self.latin_mode and !chord and kind == .character and !latin_toggle and
            text.len == 1 and composition_mod.isLatinChar(text[0]);
        // Read before any non-letter key closes the run below.
        const shift_run_open = self.latin_mode and self.latin_from_shift;
        if (!latin_char and !latin_toggle and kind != .space and kind != .backspace and kind != .escape) {
            self.latin_mode = false;
        }
        if (self.symbol_menu) |*menu_ptr| {
            var menu = menu_ptr.*;
            const count = menu.count;
            if (!chord) {
                switch (kind) {
                    .down, .up => {
                        const index = (menu.selected + (if (kind == .down) @as(usize, 1) else count - 1)) % count;
                        return self.stepMenu(&menu, index);
                    },
                    .page_up, .page_down => {
                        if (self.pageTarget(menu.selected, count, kind == .page_down)) |index| return self.stepMenu(&menu, index);
                        if (menu.selecting) return .beeped;
                        menu.selecting = true;
                        self.symbol_menu = menu;
                        return .handled;
                    },
                    .escape => {
                        self.symbol_menu = null;
                        return .handled;
                    },
                    .left, .right => if (menu.selecting and !shift and self.settings.arrows_turn_pages and count > self.settings.page_size) {
                        if (self.pageTarget(menu.selected, count, kind == .right)) |index| return self.stepMenu(&menu, index);
                        return .beeped;
                    },
                    .enter => if (menu.selecting and !shift and self.settings.return_confirms_selection) {
                        self.symbol_menu = null;
                        return .handled;
                    },
                    else => {},
                }
                if (menu.selecting and !shift) if (event.characterLabel()) |label| {
                    const slot = try selectionSlot(self.arena(), label, self.settings.candidate_keys, self.settings.page_size);
                    if (slot == null) if (pageDirection(label)) |forward| if (self.pageTarget(menu.selected, count, forward)) |index| {
                        return self.stepMenu(&menu, index);
                    };
                    if (slot) |s| {
                        const global = (menu.selected / self.settings.page_size) * self.settings.page_size + s;
                        if (global >= count) return .beeped;
                        try self.applyMenuChoice(global);
                        self.symbol_menu = null;
                        return .handled;
                    }
                };
            }
            self.symbol_menu = null;
        }
        // Destructive editing never commits first.
        if (kind == .backspace) return self.backspaceKey(mods);
        if (kind == .forward_delete) {
            if (self.composition.isEmpty()) return self.pass(false);
            const at = self.composition.caret orelse return self.pass(true);
            if (chord) return self.pass(true);
            var range = Range.of(at, at + 1);
            if (try self.layout()) |l| {
                for (l.syllable_keys) |r| if (r.start == at) {
                    range = r;
                    break;
                };
            }
            self.composition.removeKeys(range.start, range.end);
            self.settled_pins.clear();
            self.clearRetypeBefore();
            try self.refresh(false);
            return .handled;
        }
        if (kind == .down or kind == .up) {
            if (self.composition.isEmpty()) return self.pass(false);
            if (self.segment_texts) |texts| if (texts.len > 0) {
                self.segment_selected = (self.segment_selected + (if (kind == .down) @as(usize, 1) else texts.len - 1)) % texts.len;
                self.selecting = true;
                return .handled;
            };
            if (self.candidates.len > 1) {
                try self.selectCandidate((self.selected + (if (kind == .down) @as(usize, 1) else self.candidates.len - 1)) % self.candidates.len);
                self.selecting = true;
                return .handled;
            }
            return self.pass(true);
        }
        if (kind == .page_up or kind == .page_down) {
            if (self.composition.isEmpty()) return self.pass(false);
            if (chord) return self.pass(true);
            return self.page(kind == .page_down);
        }
        if ((kind == .left or kind == .right) and chord) {
            // Cmd+Left/Right (bindable: cursorStart/cursorEnd) jump to the
            // first word / leave the cursor walk, caret back at the end.
            if (mods & (mod_command | mod_control | mod_option | mod_shift) == mod_command and !self.composition.isEmpty()) {
                const moved = if (kind == .left) try self.cursorToStart() else try self.cursorToEnd();
                return if (moved) .handled else .beeped;
            }
            if (mods & (mod_command | mod_control) == 0 and !self.composition.isEmpty()) {
                if (try self.moveWord(kind == .right)) |moved| return if (moved) .handled else .beeped;
            }
            return self.pass(true);
        }
        if ((kind == .left or kind == .right) and shift) {
            if (self.composition.isEmpty()) return self.pass(false);
            return if (try self.extendMark(kind == .right)) .handled else .beeped;
        }
        if (kind == .left or kind == .right) {
            if (self.composition.isEmpty()) return self.pass(false);
            // Grid panel: an armed list of 2+ pages is columns; they wrap
            // like Tab and never fall through to the cursor.
            if (self.settings.arrows_turn_pages and self.selecting) {
                const count = if (self.segment_texts) |texts| texts.len else self.candidates.len;
                if (count > self.settings.page_size) return self.page(kind == .right);
            }
            const moved = if (kind == .left) try self.moveCursorBack() else try self.moveCursorForward();
            return if (moved) .handled else .beeped;
        }
        if (kind == .escape) {
            if (self.composition.isEmpty()) return self.pass(false);
            if (self.mark != null) {
                const visible = (try self.markView(self.arena())) != null;
                self.mark = null;
                if (visible) return .handled;
            }
            if (self.selecting and self.segment_texts != null) {
                self.selecting = false;
                return .handled;
            }
            if (self.selecting or self.segment_texts != null or self.composition.caret != null) {
                self.selecting = false;
                self.cursor = null;
                self.clearSegment();
                try self.returnCaretToEnd();
                return .handled;
            }
            self.clear(true);
            self.forgetBefore();
            return .handled;
        }
        // Ctrl (± Shift) on a mark key types the mark (macOS Zhuyin parity);
        // every other chord goes to the app.
        const ctrl_mark = kind == .character and mods & (mod_command | mod_option) == 0 and
            punctuation.output(event.label, shift, true) != null;
        if (chord and !ctrl_mark) return self.pass(true);
        if (kind == .enter) {
            if (self.composition.isEmpty()) return self.pass(false);
            if (self.mark != null) return self.fileMark();
            if (shift) return .{ .consumed = true, .commit = try self.commitText(true) };
            if (self.settings.return_confirms_selection and (self.selecting or self.segment_texts != null)) {
                if (self.segment_texts != null) {
                    try self.confirmSegment(self.segment_selected);
                } else self.selecting = false;
                return .handled;
            }
            if (self.segment_texts) |texts| if (self.segment_selected < texts.len) {
                try self.pinAdvance(self.segment_selected);
                self.selected = 0;
            };
            // A Shift-tap run open at Return becomes English mode: the tap
            // showed 英, so accepting must not quietly return to 中.
            const keep_english = shift_run_open;
            const committed = try self.commitText(false);
            if (keep_english) self.engine.english = true;
            return .{ .consumed = true, .commit = committed, .mode_changed = keep_english };
        }
        if (latin_toggle and !self.engine.english) {
            self.latin_mode = !self.latin_mode;
            if (self.latin_mode) {
                self.latin_from_shift = false;
                self.selecting = false;
            }
            self.latin_run_closed = !self.latin_mode;
            return .{ .consumed = true, .latin_toggled = true };
        }
        const page_size = self.settings.page_size;
        if (self.selecting and !self.composition.isEmpty() and !shift) if (event.characterLabel()) |label| {
            if ((try selectionSlot(self.arena(), label, self.settings.candidate_keys, page_size)) == null) {
                if (pageDirection(label)) |forward| return self.page(forward);
            }
        };
        if (self.selecting and !self.composition.isEmpty() and !shift) if (event.zhuyinLabel()) |label| {
            if (try selectionSlot(self.arena(), &.{label}, self.settings.candidate_keys, page_size)) |slot| {
                if (self.segment_texts) |texts| {
                    const global = (self.segment_selected / page_size) * page_size + slot;
                    if (global >= texts.len) return .beeped;
                    try self.pinAdvance(global);
                    return .handled;
                }
                const global = (self.selected / page_size) * page_size + slot;
                if (global >= self.candidates.len) return .beeped;
                try self.selectCandidate(global);
                self.selecting = false;
                return .handled;
            }
        };
        // CJK punctuation pins the current pick and continues.
        if (kind == .character and !latin_char) {
            const before = self.composition.beforeCaret();
            const lits = try self.arena().alloc(?[]const u8, before.len);
            for (before, lits) |k, *l| l.* = k.literalText();
            const ctrl = mods & mod_control != 0;
            if (punctuation.smartQuote(event.label, shift, ctrl, lits) orelse punctuation.output(event.label, shift, ctrl)) |punct| {
                if (self.hasSelected()) self.setPinnedPick(self.candidates[self.selected].text);
                const tail = try self.composition.splitAtCaret(self.gpa);
                const ok = try self.composition.appendLiteral(self.gpa, punct);
                try self.composition.joinTail(self.gpa, tail);
                if (!ok) return .beeped;
                try self.refresh(false);
                var menu: SymbolMenu = .{};
                menu.count = punctuation.choices(punct, &menu.storage).len;
                self.symbol_menu = if (menu.count > 1) menu else null;
                return .handled;
            }
        }
        // Latin characters append verbatim (Latin run, or Shift-hold letters).
        if ((latin_char or (shift and event.letterLabel() != null)) and text.len == 1) {
            const ch = text[0];
            if (latin_char or (ch < 0x80 and std.ascii.isAlphabetic(ch))) {
                const tail = try self.composition.splitAtCaret(self.gpa);
                if (latin_char) try self.autoGapBefore(.{ .latin = ch });
                const ok = try self.composition.appendLatin(self.gpa, text);
                try self.composition.joinTail(self.gpa, tail);
                if (!ok) return .beeped;
                try self.refresh(false);
                return .handled;
            }
        }
        if (shift and (event.zhuyinLabel() == null or self.composition.isEmpty())) return self.pass(true);
        if (event.zhuyinLabel()) |label| {
            if (label == ' ') {
                if (self.composition.isEmpty()) {
                    // A space after English keeps `<latin>`; after Chinese it
                    // ends the clause.
                    if (self.before != .latin) self.forgetBefore();
                    return .{ .consumed = true, .commit = " " };
                }
                if (!pendingIn(self.composition.beforeCaret()) and self.hasSelected()) {
                    self.setPinnedPick(self.candidates[self.selected].text);
                }
                // In an open Latin run (Shift tap, `) the user has switched
                // to English: Space is a literal space, not tone 1 for the
                // syllable still pending before it.
                const gap = self.latin_mode and pendingIn(self.composition.beforeCaret());
                const tail = try self.composition.splitAtCaret(self.gpa);
                const ok = if (gap) try self.composition.appendGap(self.gpa, .typed) else try self.composition.appendSpace(self.gpa);
                try self.composition.joinTail(self.gpa, tail);
                if (!ok) return .beeped;
                try self.refresh(false);
                return .handled;
            }
            {
                const tail = try self.composition.splitAtCaret(self.gpa);
                if (after_latin_run and keyboard.isSymbol(label)) try self.autoGapBefore(.{ .key = label });
                const ok = try self.composition.append(self.gpa, label);
                try self.composition.joinTail(self.gpa, tail);
                if (ok) {
                    try self.refresh(false);
                    return .handled;
                }
            }
            // A tone with no pending syllable is a late or corrected tone.
            if (keyboard.isTone(label)) {
                const tail = try self.composition.splitAtCaret(self.gpa);
                const ok = try self.composition.retoneLast(self.gpa, label);
                try self.composition.joinTail(self.gpa, tail);
                if (ok) {
                    try self.refresh(false);
                    return .handled;
                }
            }
            return .beeped;
        }
        return self.pass(true);
    }

    /// Auto space (`Settings.auto_space`): a gap before `next`, about to be
    /// appended, when it starts the other script (call between
    /// `splitAtCaret` and the append). Callers limit it to explicit Latin
    /// runs: a letter typed in one, or the first Zhuyin key after one closed.
    fn autoGapBefore(self: *Session, next: Key) !void {
        if (!self.settings.auto_space) return;
        const keys = self.composition.keys();
        if (keys.len + 2 > composition_mod.max_keys) return;
        if (Composition.autoGapFits(keys, next)) _ = try self.composition.appendGap(self.gpa, .auto);
    }

    fn backspaceKey(self: *Session, mods: u32) !KeyResult {
        if (self.composition.isEmpty()) return self.pass(false);
        const mid_caret = self.composition.caret != null;
        if (mid_caret) {
            self.clearRetypeBefore();
        } else if (self.retype_before == null) {
            self.retype_before = try self.gpa.dupe(Key, self.composition.keys());
        }
        const last: ?Syllable = if (self.hasSelected() and self.candidates[self.selected].syllables.len > 0)
            self.candidates[self.selected].syllables[self.candidates[self.selected].syllables.len - 1]
        else
            null;
        const before = try self.syllableBeforeCaret();
        // An inserted English reading (`complete_texts`) carries no syllables
        // of the composition, and without them `erase` deletes back to the
        // previous tone key: in toneless typing the whole run (這個featu6 + ⌫
        // emptied the composition). There Backspace removes one key.
        const english_shown = self.hasSelected() and self.isComplete(self.candidates[self.selected].text);
        self.selected = 0;
        self.settled_pins.clear();
        if (!self.explicit_pick) self.setPinnedPick(null);
        if (mods & mod_command != 0 and !mid_caret) {
            self.clear(true);
        } else if (mods & mod_command != 0) {
            const tail = try self.composition.splitAtCaret(self.gpa);
            self.composition.clear();
            try self.composition.joinTail(self.gpa, tail);
            try self.refresh(false);
        } else if (mods & mod_option != 0) {
            const tail = try self.composition.splitAtCaret(self.gpa);
            self.composition.deleteLastWord();
            try self.composition.joinTail(self.gpa, tail);
            try self.refresh(false);
        } else if (mid_caret) {
            if (before) |r| {
                self.composition.removeKeys(r.start, r.end);
            } else {
                const tail = try self.composition.splitAtCaret(self.gpa);
                self.composition.erase();
                try self.composition.joinTail(self.gpa, tail);
            }
            try self.refresh(false);
        } else {
            var body_buf: [composition_mod.max_keys]u8 = undefined;
            const body = self.composition.trailingBody(&body_buf);
            const matches = if (last) |l| l.keys.len <= body.len and std.mem.eql(u8, body[body.len - l.keys.len ..], l.keys) else false;
            if (matches) {
                self.composition.eraseTailSyllable(last.?.keys.len);
                if (!self.composition.pendingNonEmpty()) self.composition.erase();
            } else if (english_shown) {
                self.composition.backspace();
            } else {
                self.composition.erase();
            }
            try self.refresh(false);
        }
        if (composition_mod.Composition.hasTrailingLatin(self.composition.beforeCaret())) self.latin_mode = true;
        return .handled;
    }

    fn stepMenu(self: *Session, menu: *SymbolMenu, index: usize) !KeyResult {
        menu.selected = index;
        menu.selecting = true;
        self.symbol_menu = menu.*;
        try self.applyMenuChoice(index);
        return .handled;
    }

    fn applyMenuChoice(self: *Session, index: usize) !void {
        const menu = self.symbol_menu orelse return;
        if (index >= menu.count) return;
        const tail = try self.composition.splitAtCaret(self.gpa);
        _ = try self.composition.replaceLastLiteral(self.gpa, menu.storage[index]);
        try self.composition.joinTail(self.gpa, tail);
        try self.refresh(false);
    }

    /// The same row one page over (clamped), wrapping; null on one page.
    fn pageTarget(self: *const Session, current: usize, count: usize, forward: bool) ?usize {
        const size = self.settings.page_size;
        if (count <= size) return null;
        const pages = (count + size - 1) / size;
        const next = (current / size + (if (forward) @as(usize, 1) else pages - 1)) % pages;
        return @min(next * size + current % size, count - 1);
    }

    fn page(self: *Session, forward: bool) !KeyResult {
        if (self.segment_texts) |texts| {
            // When candidates are hidden, the first Tab/PageDown opens the
            // list at the current choice. Do not silently move to another
            // page before the user has had a chance to use a selection key.
            if (!self.selecting and !self.settings.auto_show_candidates) {
                self.selecting = true;
                return .handled;
            }
            const index = self.pageTarget(self.segment_selected, texts.len, forward) orelse {
                if (self.selecting) return .beeped;
                self.selecting = true;
                return .handled;
            };
            self.segment_selected = index;
            self.selecting = true;
            return .handled;
        }
        // Match the hidden-list behavior for multi-page whole-sentence lists:
        // opening the list must not also advance its highlight.
        if (!self.selecting and !self.settings.auto_show_candidates) {
            self.selecting = true;
            return .handled;
        }
        const index = self.pageTarget(self.selected, self.candidates.len, forward) orelse {
            if (self.selecting or self.candidates.len <= 1) return .beeped;
            self.selecting = true;
            return .handled;
        };
        try self.selectCandidate(index);
        self.selecting = true;
        return .handled;
    }

    fn selectCandidate(self: *Session, index: usize) !void {
        try self.noteUnpicked();
        self.selected = index;
        self.setPinnedPick(self.candidates[index].text);
        self.explicit_pick = true;
    }

    // MARK: Decode and commit

    fn previewText(self: *Session, gpa: Allocator) ![]const u8 {
        const converted = if (self.hasSelected()) self.candidates[self.selected].text else "";
        if (self.isComplete(converted)) return converted;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(gpa, converted);
        for (self.raw_tail) |k| if (keyboard.symbol(k)) |s| try out.appendSlice(gpa, s);
        return out.items;
    }

    fn caretOffset(self: *Session, preedit: []const u8) !u32 {
        const len = unicode.utf16Len(preedit);
        if (self.segment_caret) |focused| return @min(focused, len);
        if (self.composition.caret) |at| if (try self.layout()) |l| return @min(l.offsets[at], len);
        return len;
    }

    fn refresh(self: *Session, keep_cursor: bool) !void {
        const previous = self.candidates;
        // An edit took away the key an auto space stood before.
        _ = self.composition.dropStrayAutoGaps();
        self.mark = null;
        const settings = self.settings;
        const dec = self.decoder();
        dec.channel = self.engine.activeChannel(settings);
        dec.repair_cost_offset = settings.repair_strength.costOffset();
        dec.repair_valid_readings = settings.repair_strength.repairsValidReadings();
        self.noteRetype();
        // A whole-sentence pick becomes positional pins before re-decoding.
        if (!keep_cursor and self.pinned_pick != null and self.selected != 0 and self.hasSelected() and
            !self.isComplete(self.candidates[self.selected].text) and !self.isComplete(self.candidates[0].text))
        {
            try self.session_pins.pinDifferences(self.candidates[self.selected], self.candidates[0]);
            try self.learn_pins.pinDifferences(self.candidates[self.selected], self.candidates[0]);
            self.settled_pins.clear();
        }
        // Switch arenas: `previous` stays readable in the old one.
        self.cur = ~self.cur;
        _ = self.arenas[self.cur].reset(.{ .retain_with_limit = arena_retain_limit });
        const a = self.arena();
        const user_lex = self.engine.activeUserLexicon(settings);
        const live = try self.livePreview(a, user_lex);
        self.raw_tail = live.raw_tail;
        self.unread_tail = live.unread_tail;
        self.candidates = live.candidates;
        self.complete_texts = &.{};
        if (settings.mixed_english and self.composition.caret == null) if (self.engine.englishLexicon()) |english| {
            self.mixed_run_cache.checkStamp(.{
                .fuzzy = settings.fuzzyRepair(),
                .tone_tolerance = settings.tone_tolerance,
                .repair_cost_offset = dec.repair_cost_offset,
                .repair_valid_readings = dec.repair_valid_readings,
                .has_channel = dec.channel != null,
                .learning_revision = self.engine.learning_revision,
                .user_lex_ptr = if (user_lex) |u| @intFromPtr(u) else 0,
                .user_lex_count = if (user_lex) |u| u.count() else 0,
                .user_dict_revision = dec.user_dict_revision,
            });
            if (dec.channel != null) self.mixed_run_cache.clear();
            if (try english_mod.applyEnglishCached(dec, a, live.candidates, self.composition.keys(), english, settings.fuzzyRepair(), settings.tone_tolerance, user_lex, &self.mixed_run_cache)) |mixed| {
                self.candidates = mixed.candidates;
                self.complete_texts = mixed.complete_texts;
            }
        };
        if (self.composition.caret != null or !dec.settle_enabled) {
            self.settled_pins.clear();
        } else if (self.candidates.len > 0 and !self.isComplete(self.candidates[0].text)) {
            const settled = try UserLexicon.settled(self.gpa, self.candidates[0], settle_distance, settle_distance + dec.settle_single_extra, try self.settleEligible(a, self.candidates[0]));
            self.settled_pins.deinit();
            self.settled_pins = settled;
        } else if (self.candidates.len > 0 and self.isComplete(self.candidates[0].text)) {
            self.settled_pins.clear();
        }
        if (self.pinned_pick != null and self.pinned_pick.?.len > 0) {
            const pin = self.pinned_pick.?;
            var exact: ?usize = null;
            var extended: ?usize = null;
            for (self.candidates, 0..) |c, i| {
                if (exact == null and unicode.equal(c.text, pin)) exact = i;
                if (extended == null and std.mem.startsWith(u8, c.text, pin)) extended = i;
            }
            if (exact) |e| {
                self.selected = e;
            } else if (extended) |e| {
                self.selected = e;
            } else {
                self.selected = 0;
                self.setPinnedPick(null);
                self.explicit_pick = false;
            }
        } else if (!sameTexts(self.candidates, previous) or !self.hasSelected()) {
            self.selected = 0;
        }
        if (!keep_cursor) {
            self.cursor = null;
            self.selecting = false;
        }
        if (self.cursor != null) {
            try self.focusSegment();
        } else self.clearSegment();
    }

    /// Which words of `top` may settle: the clean head of each run, every
    /// word up to the first one whose characters are not a clean reading of
    /// its own syllables (the test `commitSettledHead` uses). A word read
    /// through a repair or left raw may sit on a syllable split the whole
    /// input no longer prefers (土耳其 over ㄊㄧ|ㄦ|ㄑㄧ, where 天氣 reads ㄊㄧㄦ
    /// as one mistyped ㄊㄧㄢ). Words after it stay unsettled too: settled
    /// characters are pinned by offset in the run, and an offset behind an
    /// unsettled word assumes that word's length (及 at offset 3 exists only
    /// after 土耳其), so it would hold the old split all the same.
    fn settleEligible(self: *Session, a: Allocator, top: Candidate) !?[]const bool {
        const dec = self.decoder();
        if (!dec.settle_requires_clean) return null;
        const out = try a.alloc(bool, top.alignment.len);
        // Words of the last run this close to its end never settle
        // (`UserLexicon.settled`; earlier runs settle whole): no need to
        // read them, nor the words after them.
        const last_run: ?Range = if (top.runs.len > 0) top.runs[top.runs.len - 1] else null;
        var blocked_run: ?usize = null;
        for (top.alignment, out) |word, *ok| {
            ok.* = false;
            if (last_run) |r| if (r.contains(word.syllables.start) and
                @as(i64, word.syllables.end) > @as(i64, r.end) - @as(i64, @intCast(settle_distance))) break;
            const run = top.runIndex(word.syllables.start) orelse continue;
            if (blocked_run != null and blocked_run.? == run) continue;
            blocked_run = run;
            if (word.chars.end > top.utf16_len) continue;
            const text = (try top.slice(a, word.chars)) orelse continue;
            if ((try dec.readingsOf(a, text, top.syllables, word.syllables, false, self.settings.tone_tolerance)) == null) continue;
            ok.* = true;
            blocked_run = null;
        }
        return out;
    }

    fn sameTexts(a: []const Candidate, b: []const Candidate) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!unicode.equal(x.text, y.text)) return false;
        return true;
    }

    /// Everything besides the keys, pins and context that a cached beam depends on.
    fn decodeStamp(self: *Session, user_lex: ?*const UserLexicon) Lexicon.RunCache.Stamp {
        const settings = self.settings;
        const dec = self.decoder();
        return .{
            .fuzzy = settings.fuzzyRepair(),
            .tone_tolerance = settings.tone_tolerance,
            .repair_cost_offset = dec.repair_cost_offset,
            .repair_valid_readings = dec.repair_valid_readings,
            .has_channel = dec.channel != null,
            .learning_revision = self.engine.learning_revision,
            .user_lex_ptr = if (user_lex) |u| @intFromPtr(u) else 0,
            .user_lex_count = if (user_lex) |u| u.count() else 0,
            .user_dict_revision = dec.user_dict_revision,
        };
    }

    /// Part 59 (`Lexicon.commit_reuse`): let a commit-time decode read and leave its columns in the live beam caches.
    /// They are matched on syllables, pins, context and stamp, so the result is that of a fresh decode; the reranker's
    /// pool decode then finds every column of the revision decode just made.
    fn reuseBeams(self: *Session, opts: *Lexicon.DecodeOptions, user_lex: ?*const UserLexicon) void {
        const dec = self.decoder();
        if (!dec.commit_reuse or dec.channel != null) return;
        opts.beam_cache = &self.beam_cache;
        opts.lane_beam_cache = &self.lane_beam_cache;
        opts.variant_beam_caches = &self.variant_beam_caches;
        opts.beam_stamp = self.decodeStamp(user_lex);
    }

    const Live = struct { candidates: []Candidate, raw_tail: []const u8, unread_tail: usize };

    /// Candidates for everything converted so far plus the raw tail.
    fn livePreview(self: *Session, a: Allocator, user_lex: ?*const UserLexicon) !Live {
        // `live_cache_cands` lives in the previous refresh arena, which the
        // next flip resets: disarm the entry before anything here can fail,
        // and re-arm it only once it points into the current arena `a`.
        const cache_armed = self.live_cache_valid;
        self.live_cache_valid = false;
        const settings = self.settings;
        const dec = self.decoder();
        const pending = (try self.composition.parsed(a)).pending;
        const cut = try dec.livePendingCut(a, pending, settings.fuzzyRepair(), settings.tone_tolerance);
        const clean_cut = if (settings.fuzzyRepair()) try dec.livePendingCut(a, pending, false, settings.tone_tolerance) else cut;
        // Explicit pins win: settled pins are dropped from runs with one.
        // Fast path (99.9% of typing): no explicit session pins -> borrow
        // `settled_pins` directly without copying its hash map on every key.
        var pins_owned: UserLexicon = undefined;
        var has_owned_pins = false;
        defer if (has_owned_pins) pins_owned.deinit();
        const pins: *const UserLexicon = if (self.session_pins.isEmpty())
            &self.settled_pins
        else blk: {
            pins_owned = UserLexicon.init(self.gpa);
            has_owned_pins = true;
            var explicit_runs: std.StringHashMapUnmanaged(void) = .empty;
            for (self.session_pins.entries.keys()) |key| try explicit_runs.put(a, firstRunPart(key), {});
            {
                var it = self.settled_pins.entries.iterator();
                while (it.next()) |e| {
                    if (explicit_runs.contains(firstRunPart(e.key_ptr.*))) continue;
                    try copyTexts(&pins_owned, e.key_ptr.*, e.value_ptr);
                }
            }
            {
                var it = self.session_pins.entries.iterator();
                while (it.next()) |e| {
                    pins_owned.remove(e.key_ptr.*);
                    try copyTexts(&pins_owned, e.key_ptr.*, e.value_ptr);
                }
            }
            if (self.held) |held| {
                const until = held.until(self.composition.keys());
                for (held.chars, held.offsets, 0..) |char, unshifted, i| {
                    const offset = unshifted + if (i >= held.right) held.shift else 0;
                    if (offset >= until) continue;
                    const key = try std.fmt.allocPrint(a, "{d}#@{d}", .{ held.run, offset });
                    try pins_owned.setSingle(key, char, .{ .count = 1, .updated_at = 0 });
                }
            }
            break :blk &pins_owned;
        };
        const segments = try self.composition.segments(a);
        const before_ctx = self.beforeContext();
        const live_stamp = self.decodeStamp(user_lex);
        var live_key: std.ArrayList(u8) = .empty;
        const can_live_cache = dec.channel == null;
        if (can_live_cache) {
            try appendLiveCacheKey(&live_key, a, segments, pending[0..cut], before_ctx, pins);
            for (self.splits.items) |s| try live_key.print(a, "{d}#{d}@{s}|{s}\x1d", .{ s.run, s.start, s.keys, s.lens });
            if (cache_armed and std.meta.eql(self.live_cache_stamp, live_stamp) and std.mem.eql(u8, self.live_cache_key.items, live_key.items)) {
                const copy = try a.alloc(Candidate, self.live_cache_cands.len);
                for (self.live_cache_cands, copy) |c, *dst| dst.* = try c.deepCopy(a);
                self.live_cache_cands = copy;
                self.live_cache_valid = true;
                return .{ .candidates = copy, .raw_tail = try a.dupe(u8, pending[cut..]), .unread_tail = pending.len - clean_cut };
            }
        }
        var candidates = try dec.decodeSegments(a, segments, pending[0..cut], .{
            .fuzzy = settings.fuzzyRepair(),
            .tone_tolerance = settings.tone_tolerance,
            .user_lexicon = user_lex,
            .locked = if (pins.isEmpty()) null else pins,
            .splits = self.splits.items,
            .before = before_ctx,
            .rerank_electra = false,
            .beam_cache = if (can_live_cache) &self.beam_cache else null,
            .lane_beam_cache = if (can_live_cache) &self.lane_beam_cache else null,
            .variant_beam_caches = if (can_live_cache) &self.variant_beam_caches else null,
            .beam_stamp = live_stamp,
        });
        if (!pins.isEmpty() and candidates.len > 0) {
            const floor = candidates[0].score - user_lexicon.pin_bonus / 2;
            var kept: std.ArrayList(Candidate) = .empty;
            for (candidates) |c| if (c.score > floor) try kept.append(a, c);
            candidates = kept.items;
        }
        if (can_live_cache and candidates.len <= 24) store: {
            self.live_cache_key.clearRetainingCapacity();
            self.live_cache_key.appendSlice(self.gpa, live_key.items) catch break :store;
            self.live_cache_stamp = live_stamp;
            self.live_cache_cands = candidates;
            self.live_cache_valid = true;
        }
        return .{ .candidates = candidates, .raw_tail = try a.dupe(u8, pending[cut..]), .unread_tail = pending.len - clean_cut };
    }

    fn appendLiveCacheKey(buf: *std.ArrayList(u8), a: Allocator, segments: []const @import("composition.zig").Segment, cut_pending: []const u8, before_ctx: Lexicon.Before, pins: *const UserLexicon) !void {
        switch (before_ctx) {
            .start => try buf.append(a, 0),
            .latin => try buf.append(a, 1),
            .word => |w| {
                try buf.append(a, 2);
                try buf.append(a, @intCast(@min(w.len, 255)));
                try buf.appendSlice(a, w);
            },
        }
        for (segments) |seg| switch (seg) {
            .syllable => |s| {
                try buf.append(a, 1);
                var len_b: [4]u8 = undefined;
                std.mem.writeInt(u32, &len_b, @intCast(s.keys.len), .little);
                try buf.appendSlice(a, &len_b);
                try buf.appendSlice(a, s.keys);
                try buf.append(a, s.tone orelse 0);
            },
            .punct => |p| {
                try buf.append(a, 2);
                var len_b: [4]u8 = undefined;
                std.mem.writeInt(u32, &len_b, @intCast(p.len), .little);
                try buf.appendSlice(a, &len_b);
                try buf.appendSlice(a, p);
            },
            .latin => |l| {
                try buf.append(a, 3);
                var len_b: [4]u8 = undefined;
                std.mem.writeInt(u32, &len_b, @intCast(l.len), .little);
                try buf.appendSlice(a, &len_b);
                try buf.appendSlice(a, l);
            },
        };
        try buf.append(a, 0xFE);
        try buf.appendSlice(a, cut_pending);
        try buf.append(a, 0xFF);
        var it = pins.entries.iterator();
        while (it.next()) |e| {
            try buf.appendSlice(a, e.key_ptr.*);
            try buf.append(a, 0x1F);
            var tit = e.value_ptr.iterator();
            while (tit.next()) |t| {
                try buf.appendSlice(a, t.key_ptr.*);
                try buf.append(a, 0x1E);
            }
            try buf.append(a, 0x1D);
        }
    }

    /// `key.split(separator: "#").first` (empty pieces skipped).
    fn firstRunPart(key: []const u8) []const u8 {
        var it = std.mem.tokenizeScalar(u8, key, '#');
        return it.next() orelse "";
    }

    fn copyTexts(into: *UserLexicon, key: []const u8, texts: *const user_lexicon.Texts) !void {
        var it = texts.iterator();
        while (it.next()) |t| try into.put(key, t.key_ptr.*, t.value_ptr.*);
    }

    /// A single changed symbol key, once the keys are back at their
    /// pre-Backspace length, is a re-type.
    fn noteRetype(self: *Session) void {
        const before = self.retype_before orelse return;
        if (self.composition.caret != null) return self.clearRetypeBefore();
        const now = self.composition.keys();
        if (now.len == 0) return self.clearRetypeBefore();
        if (now.len < before.len) return;
        defer self.clearRetypeBefore();
        var diff: ?usize = null;
        for (before, now[0..before.len], 0..) |x, y, i| {
            if (x.eql(y)) continue;
            if (diff != null) return;
            diff = i;
        }
        const i = diff orelse return;
        if (!before[i].isSymbol() or !now[i].isSymbol()) return;
        self.retypes.append(self.gpa, .{ .typed = before[i].key, .intended = now[i].key }) catch {};
    }

    fn beforeContext(self: *const Session) Lexicon.Before {
        if (!self.engine.decoder.committed_context) return .start;
        return switch (self.before) {
            .start => .start,
            .latin => .latin,
            .word => .{ .word = self.before_word[0..self.before_len] },
        };
    }

    fn forgetBefore(self: *Session) void {
        self.before = .start;
        self.before_len = 0;
    }

    /// Record `text`, just committed, as the next composition's left
    /// context. `shown` is the candidate it came from (or null for raw
    /// keys): its word ending where `text` ends is the context; text ending
    /// in an ASCII letter or digit is `<latin>`; anything else (punctuation,
    /// Zhuyin, a symbol) starts a new clause.
    fn noteCommitted(self: *Session, text: []const u8, shown: ?Candidate) void {
        self.forgetBefore();
        if (text.len == 0) return;
        const last = text[text.len - 1];
        if (last < 0x80) {
            if (std.ascii.isAlphanumeric(last)) self.before = .latin;
            return;
        }
        const c = shown orelse return;
        if (!std.mem.startsWith(u8, c.text, text)) return;
        const end = unicode.utf16Len(text);
        for (c.alignment) |span| {
            if (span.chars.end != end or span.chars.isEmpty()) continue;
            const word = unicode.utf16Slice(self.arena(), c.text, span.chars.start, span.chars.end) catch return;
            if (word.len == 0 or word.len > max_before_bytes) return;
            // A raw reading (an unresolved syllable) is not a word.
            if (word[0] < 0x80 or isZhuyin(word)) return;
            @memcpy(self.before_word[0..word.len], word);
            self.before_len = @intCast(word.len);
            self.before = .word;
            return;
        }
    }

    fn isZhuyin(text: []const u8) bool {
        var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
        while (it.nextCodepoint()) |cp| if ((cp >= 0x3105 and cp <= 0x312F) or (cp >= 0x02C7 and cp <= 0x02D9)) return true;
        return false;
    }

    /// The reading a commit takes instead of the shown one, or null to
    /// commit what is shown. Settled pins hold earlier words of the run
    /// being typed so the list only varies near the cursor; later keys may
    /// make the whole run read differently (步行 → 不行 once 約略十分鐘
    /// follows). At commit the run is re-decoded with those automatic pins
    /// released, and the new reading wins when it beats the shown text by
    /// `Lexicon.commit_revise_margin` nats (shown text outside the new list:
    /// never). Never after any pick, pin, open list or syllable cursor; pins
    /// of earlier runs (closed by punctuation, a space or Latin) stay; text
    /// with a raw tail or an English reading commits as shown.
    fn revisedCommit(self: *Session) !?Candidate {
        const dec = self.decoder();
        self.commit_list = null;
        const margin = dec.commit_revise_margin;
        const has_electra = dec.electra_model != null and dec.electra_eval != null and dec.electra_weight > 0;
        const has_syl_no_judge = dec.rerank26 == null and dec.syl_enc != null and dec.syl_enc_w > 0;
        if (!self.settings.commit_revision or std.math.isInf(margin) or (!has_electra and !has_syl_no_judge and self.settled_pins.isEmpty())) return null;
        if (self.explicit_pick or !self.session_pins.isEmpty() or self.selecting or self.cursor != null or
            self.segment_texts != null or self.composition.caret != null or self.symbol_menu != null or
            self.raw_tail.len != 0 or !self.hasSelected() or self.selected != 0 or self.showingComplete()) return null;
        const shown = self.candidates[self.selected];
        if (shown.runs.len == 0 or shown.english_spans.len != 0) return null;
        const all_toned = blk: {
            for (shown.syllables) |s| if (s.tone == null) break :blk false;
            break :blk true;
        };
        const a = self.arena();
        // Fast path when no pins settled yet: live candidates already hold the
        // full un-pinned beam (minus ELECTRA), so rerank directly with zero re-decode.
        if (self.settled_pins.isEmpty() and !has_syl_no_judge) {
            if (!has_electra or !all_toned or shown.runs.len != 1 or self.candidates.len < 2) return null;
            if (self.candidates[0].score - self.candidates[1].score > dec.electra_margin) return null;
            const copy = try a.dupe(Candidate, self.candidates);
            dec.rerankElectra(copy, self.beforeContext(), .none);
            const top = copy[0];
            if (unicode.equal(top.text, shown.text) or top.english_spans.len != 0 or top.utf16_len != shown.utf16_len) return null;
            for (copy[1..]) |c| if (unicode.equal(c.text, shown.text)) {
                return if (top.score - c.score >= dec.electra_commit_margin) top else null;
            };
            return null;
        }
        const last_run = shown.runs.len - 1;
        // Keep the settled pins of earlier runs only.
        var pins = UserLexicon.init(self.gpa);
        defer pins.deinit();
        var released = false;
        if (last_run == 0) {
            released = true;
        } else {
            var it = self.settled_pins.entries.iterator();
            while (it.next()) |e| {
                const run = std.fmt.parseInt(usize, firstRunPart(e.key_ptr.*), 10) catch continue;
                if (run >= last_run) {
                    released = true;
                    continue;
                }
                try copyTexts(&pins, e.key_ptr.*, e.value_ptr);
            }
        }
        if (!released) return null;
        const settings = self.settings;
        const pending = (try self.composition.parsed(a)).pending;
        const cut = try dec.livePendingCut(a, pending, settings.fuzzyRepair(), settings.tone_tolerance);
        if (cut != pending.len) return null;
        const user_lex = self.engine.activeUserLexicon(settings);
        const share = dec.commit_one_decode and dec.rerank26 != null and pins.isEmpty();
        const skip_rec = dec.commit_revise_skip_recover and shown.repairs == 0 and shown.unresolved == 0;
        var opts: Lexicon.DecodeOptions = .{
            .fuzzy = settings.fuzzyRepair(),
            .tone_tolerance = settings.tone_tolerance,
            .user_lexicon = user_lex,
            .locked = if (pins.isEmpty()) null else &pins,
            .before = self.beforeContext(),
            .recover = !skip_rec or share,
            .allow_partial_toneless_search = !all_toned and share and dec.rerank26_toneless_partial_prune,
            .use_syl_enc = dec.syl_enc_w > 0 and (dec.syl_enc != null or dec.syl_enc_cur != null),
        };
        self.reuseBeams(&opts, user_lex);
        var revised: []const Candidate = try dec.decodeSegments(a, try self.composition.segments(a), pending, opts);
        if (share) {
            self.commit_list = revised;
            // The judge needs the recovery lane (slips that read cleanly); the revision of a clean preview must not see it.
            if (skip_rec) {
                var clean: std.ArrayList(Candidate) = .empty;
                for (revised) |c| if (!c.recovered) try clean.append(a, c);
                revised = clean.items;
            }
        }
        if (revised.len == 0) return null;
        // Part 102: when 8L judge is off and S_calm encoder is active, apply the same S_calm + A1
        // encoder rerank (`s_plain + w_e * enc_a1`) over the Return pool without requiring the 8L judge.
        if (has_syl_no_judge and dec.syl_enc_calm and revised.len >= 2) {
            if (try self.buildSylEncContext(a, shown)) |sc| {
                const pick_idx = try rerank26.chooseSylEncOnly(a, revised, shown.text, sc);
                if (pick_idx) |pi| {
                    const cand = revised[pi];
                    if (!unicode.equal(cand.text, shown.text) and cand.english_spans.len == 0 and cand.utf16_len == shown.utf16_len) return cand;
                }
                return null;
            }
        }
        const top = revised[0];
        if (unicode.equal(top.text, shown.text) or top.english_spans.len != 0 or top.utf16_len != shown.utf16_len) return null;
        const eff_margin = if (has_electra and all_toned) dec.electra_commit_margin else margin;
        // Shown text outside the new list is a beam artifact, not evidence
        // against it (the pins only steered the search): keep it.
        for (revised[1..]) |c| if (unicode.equal(c.text, shown.text)) {
            return if (top.score - c.score >= eff_margin) top else null;
        };
        return null;
    }

    /// Part 18 local re-decode (off unless `Lexicon.local_redecode_positions`
    /// > 0). The text about to be committed (`revised`, else the preview) is
    /// scored by the MSED discriminator per character; around each of its most
    /// suspicious characters a 3-syllable span is re-decoded with every other
    /// character pinned as settled text, so the beam searches only that span
    /// with the context on both sides fixed and the usual reranks. The best
    /// span reading replaces the commit when it beats the committed text in
    /// the same list by `Lexicon.local_redecode_margin`. Same guards as
    /// `revisedCommit`, plus: fully toned, one run, one character per syllable.
    fn localRefine(self: *Session, revised: ?Candidate) !?Candidate {
        const dec = self.decoder();
        const positions = dec.local_redecode_positions;
        if (positions == 0 or dec.electra_model == null or dec.electra_eval == null) return null;
        if (!self.settings.commit_revision or self.explicit_pick or !self.session_pins.isEmpty() or self.selecting or
            self.cursor != null or self.segment_texts != null or self.composition.caret != null or self.symbol_menu != null or
            self.raw_tail.len != 0 or !self.hasSelected() or self.selected != 0 or self.showingComplete()) return null;
        const base = revised orelse self.candidates[self.selected];
        const lists = (try self.localLists(base, positions)) orelse return null;
        var best: ?Candidate = null;
        var best_gain: f64 = dec.local_redecode_margin;
        for (lists) |local| {
            if (local.len == 0) continue;
            const top = local[0];
            if (unicode.equal(top.text, base.text) or top.english_spans.len != 0 or top.utf16_len != base.utf16_len) continue;
            for (local[1..]) |c| if (unicode.equal(c.text, base.text)) {
                const gain = top.score - c.score;
                if (gain >= best_gain) {
                    best_gain = gain;
                    best = top;
                }
                break;
            };
        }
        return best;
    }

    /// MSED per-character logits of `text` (`n` characters; higher = looks replaced), or null when it cannot be scored.
    fn suspicion(self: *Session, text: []const u8, n: usize) !?[]f32 {
        const dec = self.decoder();
        const table = dec.electra_model orelse return null;
        const eval = dec.electra_eval orelse return null;
        const a = self.arena();
        const max_n = @min(table.max_seq - 2, electra_rerank.Evaluator.max_logit_tokens);
        const tokens = try a.alloc(u16, n);
        if (eval.encodeUtf8(text, tokens) != n) return null;
        // Longer text is covered by a head and a tail window, keeping the larger logit where they overlap.
        const logits = try a.alloc(f32, n);
        @memset(logits, -std.math.inf(f32));
        var scratch: [electra_rerank.Evaluator.max_logit_tokens]f32 = undefined;
        var start: usize = 0;
        while (true) {
            const len = @min(max_n, n - start);
            if (!eval.tokenLogits(table, tokens[start..][0..len], scratch[0..len])) return null;
            for (0..len) |i| logits[start + i] = @max(logits[start + i], scratch[i]);
            if (start + len >= n) break;
            start = n - max_n;
        }
        return logits;
    }

    /// Character indices, most suspicious first.
    fn suspicionOrder(a: std.mem.Allocator, logits: []const f32) ![]usize {
        const order = try a.alloc(usize, logits.len);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, logits, struct {
            fn gt(lg: []const f32, x: usize, y: usize) bool {
                return lg[x] > lg[y] or (lg[x] == lg[y] and x < y);
            }
        }.gt);
        return order;
    }

    /// Part 70 (experimental, only with `Lexicon.rerank26_propose`): `shown` with one of the characters the reranker
    /// itself finds most suspicious replaced by another of the same reading, best unigram scores first. Scores are
    /// relative to `shown`: `w` of the unigram difference minus `off`. Reaches names and rare words that no lexicon
    /// word supplies.
    const Homophones = struct {
        session: *Session,
        shown: Candidate,
        out: std.ArrayList(Candidate) = .empty,

        /// The small MSED finds some character suspicious enough for a pass the gate would skip.
        fn alone(ctx: *anyopaque) anyerror!bool {
            const self: *Homophones = @ptrCast(@alignCast(ctx));
            const least = self.session.decoder().rerank26_propose.alone_min;
            if (least == -std.math.inf(f64)) return true;
            const logits = (try self.session.suspicion(self.shown.text, self.shown.syllables.len)) orelse return false;
            for (logits) |v| if (v >= least) return true;
            return false;
        }

        fn make(ctx: *anyopaque, a: std.mem.Allocator, logits: []const f32) anyerror![]const rerank26.Entry {
            const self: *Homophones = @ptrCast(@alignCast(ctx));
            const dec = self.session.decoder();
            const p = dec.rerank26_propose;
            const shown = self.shown;
            const chars = try unicode.characters(a, shown.text);
            if (chars.len != logits.len) return &.{};
            const starts = try a.alloc(usize, chars.len);
            var at: usize = 0;
            for (chars, starts) |c, *s| {
                s.* = at;
                at += c.len;
            }
            for ((try suspicionOrder(a, logits))[0..@min(p.positions, chars.len)]) |j| {
                if (logits[j] < p.min_logit) break;
                const options = try dec.segmentOptions(a, shown.syllables, .{ .start = @intCast(j), .end = @intCast(j + 1) }, false, false);
                var own: f64 = -13; // about the rarest unigram score of the lexicon
                for (options) |o| if (unicode.equal(o.text, chars[j])) {
                    own = o.score;
                    break;
                };
                var taken: usize = 0;
                for (options) |o| {
                    if (taken >= p.per) break;
                    // One BMP Han character, as everything the packed pass was trained on.
                    if (o.text.len != 3 or chars[j].len != 3 or unicode.equal(o.text, chars[j]) or unicode.characterCount(o.text) != 1) continue;
                    var c = shown;
                    c.text = try std.mem.concat(a, u8, &.{ shown.text[0..starts[j]], o.text, shown.text[starts[j] + 3 ..] });
                    c.score = p.w * (o.score - own) - p.off;
                    try self.out.append(a, c);
                    taken += 1;
                }
            }
            const entries = try a.alloc(rerank26.Entry, self.out.items.len);
            for (self.out.items, entries) |c, *e| e.* = .{ .text = c.text, .score = c.score, .repairs = @intCast(c.repairs), .unresolved = 0 };
            return entries;
        }
    };

    /// Null unless `shown` can take homophone proposals: one run, one character per syllable.
    fn homophoneProposer(h: *Homophones) ?rerank26.Reranker.Proposer {
        const p = h.session.decoder().rerank26_propose;
        const c = h.shown;
        const n = c.syllables.len;
        if (p.positions == 0 or n < 2 or c.runs.len != 1 or c.unresolved != 0 or n != c.utf16_len or n != unicode.characterCount(c.text)) return null;
        return .{ .ctx = h, .make = &Homophones.make, .alone = if (p.alone_min == std.math.inf(f64)) null else &Homophones.alone };
    }

    /// The Part 18 span re-decodes around the `positions` most suspicious characters of `base` (MSED per-character
    /// logits), one decode list per position, or null when `base` is not fully toned, one run, one character per
    /// syllable, or no MSED is loaded. Shared by `localRefine` and the Part 42 reranker pool.
    fn localLists(self: *Session, base: Candidate, positions: usize) !?[]const []const Candidate {
        const dec = self.decoder();
        if (dec.electra_model == null or dec.electra_eval == null) return null;
        if (base.runs.len != 1 or base.english_spans.len != 0 or base.unresolved != 0) return null;
        for (base.syllables) |syl| if (syl.tone == null) return null;
        const a = self.arena();
        const chars = try unicode.characters(a, base.text);
        const n = chars.len;
        if (n < 2 or n != base.syllables.len or n != base.utf16_len) return null;
        const logits = (try self.suspicion(base.text, n)) orelse return null;
        const order = try suspicionOrder(a, logits);
        const settings = self.settings;
        const pending = (try self.composition.parsed(a)).pending;
        const segments = try self.composition.segments(a);
        const user_lex = self.engine.activeUserLexicon(settings);
        const lists = try a.alloc([]const Candidate, @min(positions, n));
        for (order[0..@min(positions, n)], lists) |j, *out| {
            const lo = j -| 1;
            const hi = @min(n, j + 2);
            var pins = UserLexicon.init(self.gpa);
            defer pins.deinit();
            for (chars, 0..) |ch, i| {
                if (i >= lo and i < hi) continue;
                const key = try std.fmt.allocPrint(a, "0#@{d}", .{i});
                try pins.setSingle(key, ch, .{ .count = 1, .updated_at = 0 });
            }
            const local = try dec.decodeSegments(a, segments, pending, .{
                .fuzzy = settings.fuzzyRepair(),
                .tone_tolerance = settings.tone_tolerance,
                .user_lexicon = user_lex,
                .locked = &pins,
                .before = self.beforeContext(),
                // A clean commit needs no recovery lane (as `revisedCommit`).
                .recover = !(dec.commit_revise_skip_recover and base.repairs == 0 and base.unresolved == 0),
            });
            out.* = local;
        }
        return lists;
    }

    /// Part 26 experimental reranker (lab notebook Part 26; null unless
    /// `Lexicon.rerank26` is set, which only `misstype-dev` does). Rescores
    /// the commit's pool with a separate model and may replace the commit
    /// under the Part 25 gate. Same guards as `revisedCommit`: never after a
    /// pick, pin, open list or cursor, nor with a raw tail, English, or any
    /// toneless syllable. The
    /// pool comes from the live list plus the shipped MSED rerank when no pin
    /// has settled, else from a fresh decode (`rerank26_redecode` forces it).
    fn dropSpec(self: *Session) void {
        if (self.spec_shown) |b| self.gpa.free(b);
        if (self.spec_choice) |b| self.gpa.free(b);
        self.spec_shown = null;
        self.spec_choice = null;
        self.spec_keep = false;
    }

    /// Part 37 (experimental, only with `Lexicon.rerank26`): compute now what the reranker would decide if the
    /// next key event committed, so that commit can reuse it. Pure with respect to the visible state; a later key
    /// event makes it stale (`key_gen`). Returns whether the reranker ran.
    pub fn speculate(self: *Session) !bool {
        self.dropSpec();
        const rr = self.decoder().rerank26 orelse return false;
        if (self.composition.isEmpty()) return false;
        defer self.commit_list = null;
        var revised = try self.revisedCommit();
        if (try self.localRefine(revised)) |c| revised = c;
        if (self.rerank26Guards(revised) == null) return false;
        const shown = (self.rerank26Guards(revised)).?;
        const before = rr.stats.scored;
        const got = try self.rerank26Commit(revised);
        rr.stats.spec_runs += 1;
        rr.stats.spec_scored += rr.stats.scored - before;
        // Part 47: a cancelled run scored nothing meaningful; keep no decision, so Return computes as usual.
        if (electra_rerank.Base.cancel_requested.load(.acquire)) return false;
        self.spec_shown = try self.gpa.dupe(u8, shown.text);
        if (got) |c| self.spec_choice = try self.gpa.dupe(u8, c.text) else self.spec_keep = true;
        self.spec_gen = self.key_gen;
        return rr.stats.scored != before;
    }

    /// The text the reranker would revise, or null when a guard skips it.
    fn rerank26Guards(self: *Session, revised: ?Candidate) ?Candidate {
        if (self.explicit_pick or !self.session_pins.isEmpty() or self.selecting or self.cursor != null or
            self.segment_texts != null or self.composition.caret != null or self.symbol_menu != null or
            self.raw_tail.len != 0 or !self.hasSelected() or self.selected != 0 or self.showingComplete()) return null;
        const shown = revised orelse self.candidates[self.selected];
        if (shown.runs.len == 0 or shown.english_spans.len != 0) return null;
        if (!self.decoder().rerank26_toneless) for (shown.syllables) |syl| if (syl.tone == null) return null;
        return shown;
    }

    /// Part 102: build `rerank26.SylEncContext` for `shown` (hitting the runner's 1-entry cache
    /// on single-clause sentences for zero extra forward pass, and evaluating each Chinese clause
    /// independently for multi-clause commits).
    fn buildSylEncContext(self: *Session, a: Allocator, shown: Candidate) !?rerank26.SylEncContext {
        const dec = self.decoder();
        const runner = dec.syl_enc orelse return null;
        if (!dec.syl_enc_calm or dec.syl_enc_w <= 0 or shown.runs.len == 0) return null;

        // Map UTF-16 offsets of `shown.text` to codepoint indices (exact for BMP + surrogate pairs).
        const utf16_to_cp = try a.alloc(usize, shown.utf16_len + 1);
        var u16_pos: usize = 0;
        var cp_pos: usize = 0;
        var it = (std.unicode.Utf8View.init(shown.text) catch return null).iterator();
        while (it.nextCodepoint()) |cp| {
            const units: usize = if (cp > 0xFFFF) 2 else 1;
            if (u16_pos <= shown.utf16_len) utf16_to_cp[u16_pos] = cp_pos;
            if (units == 2 and u16_pos + 1 <= shown.utf16_len) utf16_to_cp[u16_pos + 1] = cp_pos;
            u16_pos += units;
            cp_pos += 1;
        }
        if (u16_pos != shown.utf16_len) return null;
        utf16_to_cp[u16_pos] = cp_pos;

        const n_runs = shown.runs.len;
        const run_res = try a.alloc(?syl_enc.RunResult, n_runs);
        const run_starts = try a.alloc(usize, n_runs);
        const run_lens = try a.alloc(usize, n_runs);
        @memset(run_res, null);
        @memset(run_starts, 0);
        @memset(run_lens, 0);

        var any_active = false;
        for (shown.runs, 0..) |r, ri| {
            if (r.isEmpty() or r.end > shown.syllables.len or r.len() > runner.table.max_len) continue;
            var c_start: u32 = std.math.maxInt(u32);
            var c_end: u32 = 0;
            for (shown.alignment) |sp| {
                if (sp.syllables.start >= r.start and sp.syllables.end <= r.end) {
                    if (sp.chars.start < c_start) c_start = sp.chars.start;
                    if (sp.chars.end > c_end) c_end = sp.chars.end;
                }
            }
            if (c_start >= c_end or c_end > shown.utf16_len) continue;
            const cp_s = utf16_to_cp[c_start];
            const cp_e = utf16_to_cp[c_end];
            if (cp_e - cp_s != r.len()) continue;
            if (try runner.evalRun(shown.syllables[r.start..r.end])) |er| {
                run_res[ri] = if (n_runs > 1) try syl_enc.Runner.dupeResult(a, er) else er;
                run_starts[ri] = cp_s;
                run_lens[ri] = cp_e - cp_s;
                any_active = true;
            }
        }
        if (!any_active) return null;

        // Style classification matching Part 98A / Part 99: 0=none, 1=part, 2=full.
        var n_toned: usize = 0;
        for (shown.syllables) |s| if (s.tone != null) {
            n_toned += 1;
        };
        const w_j: f64 = 0.8;
        const w_e: f64 = if (n_toned == shown.syllables.len) 0.5 else if (n_toned == 0 and cp_pos <= 9) 0.3 else 0.2;
        const stick: f64 = if (n_toned == shown.syllables.len or (n_toned == 0 and cp_pos <= 9)) 2.0 else 1.5;
        const tau: f64 = 2.0;

        return .{
            .runner = runner,
            .w_search = dec.syl_enc_w,
            .runs = run_res,
            .run_cp_starts = run_starts,
            .run_cp_lens = run_lens,
            .w_j = w_j,
            .w_e = w_e,
            .stick = stick,
            .tau = tau,
        };
    }

    fn rerank26Commit(self: *Session, revised: ?Candidate) !?Candidate {
        const dec = self.decoder();
        const rr = dec.rerank26 orelse return null;
        if (self.explicit_pick or !self.session_pins.isEmpty() or self.selecting or self.cursor != null or
            self.segment_texts != null or self.composition.caret != null or self.symbol_menu != null or
            self.raw_tail.len != 0 or !self.hasSelected() or self.selected != 0 or self.showingComplete()) return null;
        const shown = revised orelse self.candidates[self.selected];
        if (shown.runs.len == 0 or shown.english_spans.len != 0) return null;
        // Like the shipped MSED rerank: never revise toneless or partly toned
        // text the typist has already read in the preview.
        const all_toned = blk: {
            for (shown.syllables) |syl| if (syl.tone == null) break :blk false;
            break :blk true;
        };
        if (!all_toned and !dec.rerank26_toneless) return null;
        // Part 37: a decision speculated for exactly this state (only the committing event since).
        if (self.spec_shown) |ss| if (self.spec_gen +% 1 == self.key_gen and std.mem.eql(u8, ss, shown.text)) {
            rr.stats.spec_hits += 1;
            if (self.spec_keep) return null;
            if (self.spec_choice) |want| for (self.candidates) |c| {
                if (std.mem.eql(u8, c.text, want)) {
                    if (c.english_spans.len != 0 or c.utf16_len != shown.utf16_len) return null;
                    return c;
                }
            };
        };
        const a = self.arena();
        const t0 = std.Io.Clock.Timestamp.now(self.engine.io, .awake);
        const partial_wide = !all_toned and dec.rerank26_toneless_partial_prune;
        const use_syl_enc = dec.syl_enc_w > 0 and (dec.syl_enc != null or dec.syl_enc_cur != null);
        const list: []const Candidate = if (self.settled_pins.isEmpty() and !dec.rerank26_redecode and !partial_wide and !use_syl_enc) blk: {
            const copy = try a.dupe(Candidate, self.candidates);
            dec.rerankElectra(copy, self.beforeContext(), .none);
            break :blk copy;
        } else if (self.commit_list) |list| list else blk: {
            const settings = self.settings;
            const pending = (try self.composition.parsed(a)).pending;
            const user_lex = self.engine.activeUserLexicon(settings);
            var opts: Lexicon.DecodeOptions = .{
                .fuzzy = settings.fuzzyRepair(),
                .tone_tolerance = settings.tone_tolerance,
                .user_lexicon = user_lex,
                .before = self.beforeContext(),
                .allow_partial_toneless_search = partial_wide,
                .use_syl_enc = use_syl_enc,
            };
            self.reuseBeams(&opts, user_lex);
            break :blk try dec.decodeSegments(a, try self.composition.segments(a), pending, opts);
        };
        const entries = try a.alloc(rerank26.Entry, list.len);
        for (list, entries) |c, *e| e.* = .{ .text = c.text, .score = c.score, .repairs = @intCast(c.repairs), .unresolved = @intCast(c.unresolved) };
        const extra = try self.rerank26Extra(shown, list);
        const xe = try a.alloc(rerank26.Entry, extra.len);
        for (extra, xe) |c, *e| e.* = .{ .text = c.text, .score = c.score, .repairs = @intCast(c.repairs), .unresolved = @intCast(c.unresolved) };
        const list_ns: u64 = @intCast(t0.untilNow(self.engine.io).raw.nanoseconds);
        const syl_ctx = try self.buildSylEncContext(a, shown);
        var h: Homophones = .{ .session = self, .shown = shown };
        const picked = try rr.chooseWithProposalsForSyl(a, entries, xe, homophoneProposer(&h), shown.text, !all_toned, syl_ctx, self.engine.io);
        if (rr.record) try rr.stats.stages.append(rr.gpa, .{
            self.revise_ns, list_ns, @as(u64, @intCast(t0.untilNow(self.engine.io).raw.nanoseconds)) - list_ns, @intFromBool(!self.settled_pins.isEmpty()),
        });
        const chosen = picked orelse return null;
        const c = if (chosen < list.len) list[chosen] else if (chosen < list.len + extra.len) extra[chosen - list.len] else h.out.items[chosen - list.len - extra.len];
        if (c.english_spans.len != 0 or c.utf16_len != shown.utf16_len) return null;
        return c;
    }

    /// Part 42: span re-decode alternatives of `shown` for the reranker pool (empty unless
    /// `Lexicon.rerank26_local`). A local list's score difference to `shown` is moved onto the live list's scale:
    /// score = score of `shown` in `list` + (alternative − `shown`, both in the same span re-decode).
    fn rerank26Extra(self: *Session, shown: Candidate, list: []const Candidate) ![]const Candidate {
        const dec = self.decoder();
        if (dec.rerank26_local == 0) return &.{};
        var base_main: ?f64 = null;
        for (list) |c| if (unicode.equal(c.text, shown.text)) {
            base_main = c.score;
            break;
        };
        const bm = base_main orelse return &.{};
        const lists = (try self.localLists(shown, dec.rerank26_local)) orelse return &.{};
        const a = self.arena();
        var out: std.ArrayList(Candidate) = .empty;
        for (lists) |local| {
            var base_local: ?f64 = null;
            for (local) |c| if (unicode.equal(c.text, shown.text)) {
                base_local = c.score;
                break;
            };
            const bl = base_local orelse continue;
            var taken: usize = 0;
            for (local) |c| {
                if (taken >= dec.rerank26_local_per) break;
                if (unicode.equal(c.text, shown.text) or c.english_spans.len != 0 or c.utf16_len != shown.utf16_len) continue;
                taken += 1;
                var seen = false;
                for (out.items) |o| if (unicode.equal(o.text, c.text)) {
                    seen = true;
                    break;
                };
                if (seen) continue;
                var cc = c;
                cc.score = bm + (c.score - bl);
                try out.append(a, cc);
            }
        }
        return out.items;
    }

    fn commitText(self: *Session, raw: bool) !?[]const u8 {
        if (self.composition.isEmpty()) return null;
        const r = self.result_arena.allocator();
        const learnable = !raw and self.raw_tail.len == 0 and self.hasSelected() and !self.showingComplete();
        const t0 = std.Io.Clock.Timestamp.now(self.engine.io, .awake);
        defer self.commit_list = null;
        var revised = if (raw) null else try self.revisedCommit();
        if (self.decoder().rerank26) |rr| if (rr.record) {
            self.revise_ns = @intCast(t0.untilNow(self.engine.io).raw.nanoseconds);
        };
        if (!raw) if (try self.localRefine(revised)) |c| {
            revised = c;
        };
        if (!raw) if (try self.rerank26Commit(revised)) |c| {
            revised = c;
        };
        var text: []const u8 = if (raw) try self.composition.rawPhonetic(r) else if (revised) |c| try r.dupe(u8, c.text) else try r.dupe(u8, try self.previewText(r));
        if (text.len == 0) {
            const a = self.arena();
            const parsed = try self.composition.parsed(a);
            const decoded = try self.decoder().decodeSegments(a, try self.composition.segments(a), parsed.pending, .{
                .fuzzy = self.settings.fuzzyRepair(),
                .tone_tolerance = self.settings.tone_tolerance,
                .user_lexicon = self.engine.activeUserLexicon(self.settings),
                .locked = if (self.session_pins.isEmpty()) null else &self.session_pins,
                .splits = self.splits.items,
                .before = self.beforeContext(),
            });
            text = if (decoded.len > 0) try r.dupe(u8, decoded[0].text) else try self.composition.rawPhonetic(r);
        }
        text = unicode.trimTrailingWhitespace(text);
        if (text.len == 0) return null;
        const corrected = self.explicit_pick and (self.selected != 0 or !self.learn_pins.isEmpty());
        if (self.settings.user_learning and corrected and learnable) {
            const words = try user_lexicon.learnedWords(self.arena(), self.candidates[self.selected], &self.learn_pins, if (self.selected == 0) null else self.candidates[0]);
            try self.engine.learn(words);
        }
        const committed: ?Candidate = if (revised) |c| c else if (!raw and self.hasSelected()) self.candidates[self.selected] else null;
        if (self.settings.user_learning and self.settings.channel_learning and learnable) {
            var evidence = try self.channelEvidence(committed.?, if (corrected) self.unpicked_top else null, corrected);
            try self.engine.observeChannel(&evidence);
        }
        self.noteCommitted(text, committed);
        self.clear(false);
        return text;
    }

    /// Drop the composition and every pick; an open Latin run survives
    /// Esc and delete-all (`keep_latin`).
    fn clear(self: *Session, keep_latin: bool) void {
        self.composition.clear();
        self.candidates = &.{};
        self.raw_tail = &.{};
        self.unread_tail = 0;
        self.complete_texts = &.{};
        self.resetPicks();
        self.selected = 0;
        if (!keep_latin) self.latin_mode = false;
        self.clearRetypeBefore();
        self.retypes.clearRetainingCapacity();
        self.unpicked_top = null;
        _ = self.pick_arena.reset(.free_all);
        self.mixed_run_cache.clear();
        self.beam_cache.clear();
        self.lane_beam_cache.clear();
        for (&self.variant_beam_caches) |*vc| vc.clear();
        self.live_cache_valid = false;
        self.live_cache_cands = &.{};
        _ = self.arenas[1 - self.cur].reset(.free_all);
        _ = self.arenas[self.cur].reset(.{ .retain_with_limit = arena_idle_limit });
        _ = self.view_arena.reset(.{ .retain_with_limit = arena_idle_limit });
    }

    fn resetPicks(self: *Session) void {
        self.settled_pins.clear();
        self.selecting = false;
        self.symbol_menu = null;
        self.setPinnedPick(null);
        self.explicit_pick = false;
        self.cursor = null;
        self.mark = null;
        self.clearSegment();
        self.session_pins.clear();
        self.learn_pins.clear();
        self.clearSplits();
        self.dropHeld();
        self.selected = 0;
    }

    /// Mixed-English recognition already renders the last key as English.
    fn tailShownAsEnglish(self: *const Session) bool {
        if (!self.hasSelected()) return false;
        const keys = self.composition.keys();
        if (keys.len == 0) return false;
        for (self.candidates[self.selected].english_spans) |span| {
            if (span.keys.contains(keys.len - 1)) return true;
        }
        return false;
    }

    fn looksLikeMistypedEnglish(self: *const Session) bool {
        return self.unread_tail > 3 or (self.hasSelected() and self.candidates[self.selected].unresolved > 0);
    }

    // MARK: Channel evidence

    /// Intended symbol keys per syllable of `candidate` (null where the
    /// text is no dictionary word).
    fn intendedKeys(self: *Session, a: Allocator, c: Candidate) ![]?[]const u8 {
        const out = try a.alloc(?[]const u8, c.syllables.len);
        @memset(out, null);
        for (c.alignment) |span| {
            if (span.chars.end > c.utf16_len or span.syllables.end > c.syllables.len) continue;
            const word = try unicode.utf16Slice(a, c.text, span.chars.start, span.chars.end);
            const path = (try self.decoder().readingsOf(a, word, c.syllables, span.syllables, true, true)) orelse continue;
            var parts = std.mem.splitScalar(u8, path, '-');
            var offset: usize = 0;
            while (parts.next()) |reading| : (offset += 1) {
                var keys: std.ArrayList(u8) = .empty;
                var it = unicode.scalars(reading);
                var i: usize = 0;
                while (it.nextCodepoint()) |_| {
                    const w = it.i - i;
                    if (keyboard.keyForSymbol(reading[i .. i + w])) |k| try keys.append(a, k);
                    i = it.i;
                }
                out[span.syllables.start + offset] = keys.items;
            }
        }
        return out;
    }

    fn channelEvidence(self: *Session, committed: Candidate, unpicked: ?Candidate, explicit: bool) !channel_mod.Evidence {
        const a = self.arena();
        var evidence: channel_mod.Evidence = .{ .explicit = explicit, .retypes = self.retypes.items };
        const intended = try self.intendedKeys(a, committed);
        for (intended, 0..) |maybe, index| {
            const keys = maybe orelse continue;
            try evidence.intended.appendSlice(a, keys);
            if (channel_mod.substitution(committed.syllables[index].keys, keys)) |pair| try evidence.repaired.append(a, pair);
        }
        if (unpicked) |u| if (!unicode.equal(u.text, committed.text) and sameKeys(u.syllables, committed.syllables)) {
            for (try self.intendedKeys(a, u), 0..) |maybe, index| {
                const keys = maybe orelse continue;
                const own = intended[index] orelse continue;
                if (!std.mem.eql(u8, own, committed.syllables[index].keys)) continue;
                if (channel_mod.substitution(committed.syllables[index].keys, keys)) |pair| try evidence.reverts.append(a, pair);
            }
        };
        return evidence;
    }

    fn sameKeys(a: []const Syllable, b: []const Syllable) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x.keys, y.keys)) return false;
        return true;
    }

    // MARK: Syllable cursor

    fn focusFrame(self: *const Session) ?Candidate {
        if (!self.hasSelected()) return null;
        const top = self.candidates[self.selected];
        if (top.unresolved != 0 or self.isComplete(top.text) or top.alignment.len == 0) return null;
        const end = top.alignment[top.alignment.len - 1].syllables.end;
        if (end == 0 or top.syllables.len != end) return null;
        return top;
    }

    /// Text `top` shows over a syllable span.
    fn spanTextOf(self: *Session, span: Range, top: Candidate) !?[]const u8 {
        const start = top.charOffset(span.start) orelse return null;
        const end = if (span.end >= top.syllables.len) top.utf16_len else (top.charOffset(span.end) orelse return null);
        if (start > end) return null;
        return try top.slice(self.arena(), Range.of(start, end));
    }

    fn clearSegment(self: *Session) void {
        self.segment_texts = null;
        self.segment_options = &.{};
        self.segment_selected = 0;
        self.segment_caret = null;
    }

    fn focusSegment(self: *Session) !void {
        self.clearSegment();
        const a = self.arena();
        const c = self.cursor orelse return self.dropCursor();
        const top = self.focusFrame() orelse return self.dropCursor();
        const word = top.wordAt(c) orelse return self.dropCursor();
        const caret = self.cursorCaret(c, top) orelse return self.dropCursor();
        const run = top.run(c);
        var options: std.ArrayList(CursorOption) = .empty;
        for (try cursorOptions(self.decoder(), a, top.syllables, c, run, self.settings.fuzzyRepair(), self.settings.tone_tolerance)) |o| {
            if (self.settings.cursor_candidates.lists(o.span, c)) try options.append(a, o);
        }
        // Other divisions of the same keys: likely ones above the single
        // characters, the rest below the first few, which fill pages.
        const singles = for (options.items, 0..) |o, i| {
            if (o.span.len() == 1) break i;
        } else options.items.len;
        const rows = try self.divisionOptions(a, top, c);
        var near: usize = 0;
        while (near < @min(rows.len, 2) and rows[near].score >= likely_division) near += 1;
        try options.insertSlice(a, @min(options.items.len, singles + 5), rows[near..]);
        try options.insertSlice(a, singles, rows[0..near]);
        const lists = self.settings.cursor_candidates.lists(word.syllables, c);
        const shown_word: ?[]const u8 = if (lists) try top.slice(a, word.chars) else null;
        const shown_char: ?[]const u8 = if (top.charOffset(c)) |off| try top.slice(a, Range.of(off, off + 1)) else null;
        if (shown_word) |sw| {
            const listed = for (options.items) |o| {
                if (o.division == null and o.span.eql(word.syllables) and unicode.equal(o.text, sw)) break true;
            } else false;
            if (!listed) {
                var at = options.items.len;
                for (options.items, 0..) |o, i| if (o.span.len() < word.syllables.len()) {
                    at = i;
                    break;
                };
                try options.insert(a, at, .{ .text = sw, .span = word.syllables, .score = -std.math.inf(f64) });
            }
        }
        var current: ?usize = null;
        if (shown_word) |sw| for (options.items, 0..) |o, i| if (o.division == null and o.span.eql(word.syllables) and unicode.equal(o.text, sw)) {
            current = i;
            break;
        };
        if (current == null) if (shown_char) |sc| for (options.items, 0..) |o, i| if (o.division == null and o.span.eql(Range.of(c, c + 1)) and unicode.equal(o.text, sc)) {
            current = i;
            break;
        };
        const cur = current orelse return self.dropCursor();
        const texts = try a.alloc([]const u8, options.items.len);
        for (options.items, texts) |o, *t| t.* = o.text;
        self.segment_options = options.items;
        self.segment_texts = texts;
        self.segment_selected = cur;
        self.segment_caret = caret;
        // Typing goes where the caret shows.
        const l = try self.layout();
        self.composition.moveCaret(if (l) |lay| lay.keyIndex(self.cursorBoundary(c)) else null);
    }

    /// What the keys around the cursor spell when divided into other
    /// syllables (說 ㄕㄨㄛ as 是我 ㄕ|ㄨㄛ, 是我 as 說), best first: no word
    /// list of the shown syllables reaches those. Each division is read with
    /// its neighbors and ranked against the others by that reading.
    fn divisionOptions(self: *Session, a: Allocator, top: Candidate, c: usize) ![]const CursorOption {
        const run = top.run(c) orelse return &.{};
        const dec = self.decoder();
        const tolerance = self.settings.tone_tolerance;
        var out: std.ArrayList(CursorOption) = .empty;
        for (1..max_divided + 1) |length| {
            for (c + 1 -| length..c + 1) |start| {
                const span = Range.of(start, start + length);
                if (start < run.start or span.end > run.end or !self.settings.cursor_candidates.lists(span, c)) continue;
                const shown = top.syllables[span.start..span.end];
                const toned = for (shown[0 .. shown.len - 1]) |s| {
                    if (s.tone != null) break true;
                } else false;
                if (toned) continue;
                const before = top.syllables[@max(run.start, span.start -| division_context)..span.start];
                const after = top.syllables[span.end..@min(run.end, span.end + division_context)];
                const base = try self.readDivided(a, before, shown, after);
                for (try dec.otherDivisions(a, shown, tolerance)) |syllables| {
                    const read = (try self.readDivided(a, before, syllables, after)) orelse continue;
                    try out.append(a, .{
                        .text = read.text,
                        .span = span,
                        .score = read.score - if (base) |b| b.score else 0,
                        .division = .{ .syllables = syllables, .words = read.words },
                    });
                }
            }
        }
        std.mem.sort(CursorOption, out.items, {}, struct {
            fn lt(_: void, x: CursorOption, y: CursorOption) bool {
                return if (x.score == y.score) unicode.lessThan(x.text, y.text) else x.score > y.score;
            }
        }.lt);
        // Each division's reading, then words that fill it: the reading may
        // be 是為 where 視為 is wanted.
        var rows: std.ArrayList(CursorOption) = .empty;
        // A run toned throughout rarely divides wrong: only likely ones may
        // move its characters down the list.
        const all_toned = for (top.syllables[run.start..run.end]) |s| {
            if (s.tone == null) break false;
        } else true;
        for (out.items[0..@min(out.items.len, max_divisions)]) |o| {
            if (all_toned and o.score < likely_division) break;
            try rows.append(a, o);
            const syllables = o.division.?.syllables;
            const all = Range.of(0, syllables.len);
            var added: usize = 0;
            for (try dec.segmentOptions(a, syllables, all, false, tolerance)) |w| {
                if (added == division_words) break;
                const listed = for (rows.items) |r| {
                    if (unicode.equal(r.text, w.text)) break true;
                } else false;
                if (listed) continue;
                added += 1;
                const words = try a.dupe(Division.Word, &.{.{ .text = w.text, .syllables = all }});
                try rows.append(a, .{ .text = w.text, .span = o.span, .score = o.score, .division = .{ .syllables = syllables, .words = words } });
            }
        }
        return rows.items;
    }

    const Divided = struct { text: []const u8, score: f64, words: []const Division.Word };

    /// The best reading of `middle`, as divided, between its neighbors.
    fn readDivided(self: *Session, a: Allocator, before: []const Syllable, middle: []const Syllable, after: []const Syllable) !?Divided {
        const syllables = try std.mem.concat(a, Syllable, &.{ before, middle, after });
        const top = for (try self.decoder().decodeComposition(a, syllables, &.{}, .{
            .fuzzy = false,
            .recover = false,
            .tone_tolerance = self.settings.tone_tolerance,
            .rerank_electra = false,
        })) |c| {
            if (sameKeys(c.syllables, syllables)) break c;
        } else return null;
        if (top.unresolved != 0) return null;
        const span = Range.of(before.len, before.len + middle.len);
        var words: std.ArrayList(Division.Word) = .empty;
        var text: std.ArrayList(u8) = .empty;
        for (top.alignment) |word| {
            if (!word.syllables.overlaps(span)) continue;
            const whole = word.syllables.start >= span.start and word.syllables.end <= span.end;
            if (!whole and word.chars.len() != word.syllables.len()) return null;
            const lo = @max(word.syllables.start, span.start);
            const hi = @min(word.syllables.end, span.end);
            // A word reaching outside is pinned by its characters inside.
            const step: u32 = if (whole) hi - lo else 1;
            var i = lo;
            while (i < hi) : (i += step) {
                const chars = if (whole) word.chars else Range.of(word.chars.start + i - word.syllables.start, word.chars.start + i - word.syllables.start + 1);
                const piece = (try top.slice(a, chars)) orelse return null;
                try text.appendSlice(a, piece);
                try words.append(a, .{ .text = piece, .syllables = Range.of(i - span.start, i + step - span.start) });
            }
        }
        return .{ .text = text.items, .score = top.score, .words = words.items };
    }

    /// Characters of one run held in place, by UTF-16 offset in the run.
    const Held = struct {
        arena: std.heap.ArenaAllocator,
        run: usize,
        offsets: []const i64,
        chars: []const []const u8,
        /// The first character right of the pick, and how far those have
        /// moved because the text next to the pick grew or shrank.
        right: usize,
        shift: i64 = 0,
        /// Offset where the run ended, and the keys then.
        end: i64,
        keys: []const Key,

        /// Held characters end here once the composition is `now`. Typing
        /// on frees the last few, which the new keys may still change, and
        /// an edit frees everything from it on (a character takes at least
        /// one key).
        fn until(self: Held, now: []const Key) i64 {
            var same: usize = 0;
            while (same < @min(now.len, self.keys.len) and now[same].eql(self.keys[same])) same += 1;
            const end = self.end + self.shift;
            if (same == now.len and same == self.keys.len) return end;
            return end - settle_distance - @as(i64, @intCast(self.keys.len - same));
        }
    };

    fn dropHeld(self: *Session) void {
        if (self.held) |held| held.arena.deinit();
        self.held = null;
    }

    /// Hold what `top` shows in the run of a pick, but for `hold_margin`
    /// characters on each side, which follow the pick.
    fn holdRest(self: *Session, option: CursorOption, top: Candidate) !void {
        const run = top.runIndex(option.span.start) orelse return;
        const start: i64 = top.charOffset(top.runs[run].start) orelse return;
        const first: i64 = top.charOffset(option.span.start) orelse return;
        const last = top.wordAt(option.span.end - 1) orelse return;
        const end: i64 = if (last.chars.len() == last.syllables.len())
            (top.charOffset(option.span.end - 1) orelse return) + 1
        else
            last.chars.end;
        const grown = @as(i64, unicode.utf16Len(option.text)) - (end - first);
        const run_end: i64 = (top.wordAt(top.runs[run].end - 1) orelse return).chars.end;
        var memory: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        var offsets: std.ArrayList(i64) = .empty;
        var chars: std.ArrayList([]const u8) = .empty;
        var right: usize = 0;
        var unit = start;
        while (unit < run_end) : (unit += 1) {
            if (unit >= first - hold_margin and unit < end + hold_margin) continue;
            const char = (try top.slice(a, Range.of(@intCast(unit), @intCast(unit + 1)))) orelse continue;
            if (unit < end) right += 1;
            try chars.append(a, try a.dupe(u8, char));
            try offsets.append(a, unit - start + if (unit >= end) grown else 0);
        }
        const keys = try a.dupe(Key, self.composition.keys());
        self.dropHeld();
        self.held = .{
            .arena = memory,
            .run = run,
            .offsets = offsets.items,
            .chars = chars.items,
            .right = right,
            .end = run_end - start + grown,
            .keys = keys,
        };
    }

    /// The characters next to a pick may divide into one more or one fewer
    /// (八十五還 with 把 picked is 把書還): let what is held right of them move
    /// along when the whole then reads better. The same characters are held
    /// either way, so the scores compare.
    fn fitHeld(self: *Session) !void {
        if (self.held == null or self.held.?.right == self.held.?.offsets.len) return;
        const user_lex = self.engine.activeUserLexicon(self.settings);
        var best: i64 = 0;
        var best_score = -std.math.inf(f64);
        for ([_]i64{ 0, -1, 1 }) |shift| {
            self.held.?.shift = shift;
            const live = try self.livePreview(self.arena(), user_lex);
            if (live.candidates.len == 0 or live.candidates[0].score <= best_score) continue;
            best = shift;
            best_score = live.candidates[0].score;
        }
        self.held.?.shift = best;
    }

    fn clearSplits(self: *Session) void {
        for (self.splits.items) |s| self.freeSplit(s);
        self.splits.clearRetainingCapacity();
    }

    fn freeSplit(self: *Session, split: Split) void {
        self.gpa.free(split.keys);
        self.gpa.free(split.lens);
    }

    /// Hold `syllables` for the keys of `span`. What an earlier pick divided
    /// outside the span stays.
    fn holdDivision(self: *Session, top: Candidate, span: Range, syllables: []const Syllable) !void {
        const a = self.arena();
        const run = top.runIndex(span.start) orelse return;
        var start: usize = 0;
        for (top.syllables[top.runs[run].start..span.start]) |s| start += s.keys.len;
        var end = start;
        for (syllables) |s| end += s.keys.len;
        var next: std.ArrayList(Split) = .empty;
        for (self.splits.items) |old| {
            if (old.run != run or old.start >= end or old.start + old.keys.len <= start) {
                try next.append(a, old);
                continue;
            }
            // Spans end on shown boundaries, which are the old pick's too.
            for ([_]bool{ true, false }) |left| {
                var lens: std.ArrayList(u8) = .empty;
                var from: ?usize = null;
                var at = old.start;
                for (old.lens) |len| {
                    if (if (left) at + len <= start else at >= end) {
                        from = from orelse at;
                        try lens.append(a, len);
                    }
                    at += len;
                }
                const first = from orelse continue;
                var size: usize = 0;
                for (lens.items) |len| size += len;
                try next.append(a, .{ .run = run, .start = first, .keys = old.keys[first - old.start ..][0..size], .lens = lens.items });
            }
        }
        var keys: std.ArrayList(u8) = .empty;
        const lens = try a.alloc(u8, syllables.len);
        for (syllables, lens) |s, *len| {
            try keys.appendSlice(a, s.keys);
            len.* = @intCast(s.keys.len);
        }
        try next.append(a, .{ .run = run, .start = start, .keys = keys.items, .lens = lens });
        std.mem.sort(Split, next.items, {}, struct {
            fn lt(_: void, x: Split, y: Split) bool {
                return if (x.run == y.run) x.start < y.start else x.run < y.run;
            }
        }.lt);
        var owned: std.ArrayList(Split) = .empty;
        errdefer {
            for (owned.items) |s| self.freeSplit(s);
            owned.deinit(self.gpa);
        }
        try owned.ensureTotalCapacity(self.gpa, next.items.len);
        for (next.items) |s| {
            const own_keys = try self.gpa.dupe(u8, s.keys);
            errdefer self.gpa.free(own_keys);
            owned.appendAssumeCapacity(.{ .run = s.run, .start = s.start, .keys = own_keys, .lens = try self.gpa.dupe(u8, s.lens) });
        }
        self.clearSplits();
        self.splits.deinit(self.gpa);
        self.splits = owned;
    }

    fn dropCursor(self: *Session) void {
        self.cursor = null;
        self.composition.moveCaret(null);
    }

    fn cursorCaret(self: *const Session, c: usize, top: Candidate) ?u32 {
        if (self.settings.cursor_candidates != .ending_at) return top.charOffset(c);
        const word = top.wordAt(c) orelse return null;
        if (word.chars.len() != word.syllables.len()) return word.chars.end;
        return word.chars.start + @as(u32, @intCast(c + 1 - word.syllables.start));
    }

    fn cursorBoundary(self: *const Session, c: usize) usize {
        return if (self.settings.cursor_candidates == .ending_at) c + 1 else c;
    }

    fn moveCursorBack(self: *Session) !bool {
        const top = self.focusFrame() orelse return false;
        const end = top.alignment[top.alignment.len - 1].syllables.end;
        if (end == 0) return false;
        const from: usize = self.cursor orelse (try self.caretBoundary()) orelse end;
        self.cursor = if (from == 0) 0 else from - 1;
        self.selecting = false;
        try self.focusSegment();
        return true;
    }

    fn cursorToStart(self: *Session) !bool {
        _ = self.focusFrame() orelse return false;
        if (self.cursor == 0) return false;
        self.cursor = 0;
        self.selecting = false;
        try self.focusSegment();
        return self.cursor != null;
    }

    /// Leaves the cursor walk without confirming (like Escape); false when
    /// already at the end with nothing open.
    fn cursorToEnd(self: *Session) !bool {
        if (self.cursor == null and self.composition.caret == null and !self.selecting and self.segment_texts == null) return false;
        self.selecting = false;
        self.cursor = null;
        self.clearSegment();
        try self.returnCaretToEnd();
        return true;
    }

    fn moveCursorForward(self: *Session) !bool {
        const top = self.focusFrame() orelse return false;
        const end: i64 = top.alignment[top.alignment.len - 1].syllables.end;
        var current: i64 = undefined;
        if (self.cursor) |c| {
            current = @intCast(c);
        } else if (try self.caretBoundary()) |b| {
            current = if (self.settings.cursor_candidates == .ending_at) @as(i64, @intCast(b)) - 1 else @intCast(b);
        } else return false;
        self.selecting = false;
        if (current + 1 >= end) {
            self.cursor = null;
            self.clearSegment();
            try self.returnCaretToEnd();
            return true;
        }
        self.cursor = @intCast(current + 1);
        try self.focusSegment();
        return true;
    }

    // MARK: Insertion caret

    fn layout(self: *Session) !?Layout {
        if (!self.hasSelected() or self.showingComplete()) return null;
        return Layout.init(self.arena(), self.composition.keys(), self.composition.caret, self.candidates[self.selected], self.raw_tail.len);
    }

    fn caretBoundary(self: *Session) !?usize {
        const at = self.composition.caret orelse return null;
        const l = (try self.layout()) orelse return null;
        return l.boundary(at);
    }

    fn syllableBeforeCaret(self: *Session) !?Range {
        const at = self.composition.caret orelse return null;
        const l = (try self.layout()) orelse return null;
        const b = l.boundary(at);
        if (b == 0 or l.syllable_keys[b - 1].end != at) return null;
        return l.syllable_keys[b - 1];
    }

    fn moveWord(self: *Session, forward: bool) !?bool {
        const l = (try self.layout()) orelse return null;
        const count = self.composition.keys().len;
        const at = self.composition.caret orelse count;
        var target: ?usize = null;
        if (forward) {
            for (l.word_ends) |e| if (e > at) {
                target = e;
                break;
            };
        } else {
            var i = l.word_starts.len;
            while (i > 0) {
                i -= 1;
                if (l.word_starts[i] < at) {
                    target = l.word_starts[i];
                    break;
                }
            }
        }
        const t = target orelse return false;
        self.cursor = null;
        self.selecting = false;
        self.clearSegment();
        if (t >= count) {
            try self.returnCaretToEnd();
        } else self.composition.moveCaret(t);
        const before = self.composition.beforeCaret();
        var i = before.len;
        self.latin_mode = false;
        while (i > 0) {
            i -= 1;
            if (before[i].isSpace()) continue;
            self.latin_mode = before[i] == .latin;
            break;
        }
        return true;
    }

    fn returnCaretToEnd(self: *Session) !void {
        if (self.composition.caret == null) return;
        self.composition.moveCaret(null);
        try self.refresh(false);
    }

    /// A pick on a focused word: pin it and focus the next word, so
    /// consecutive corrections need no arrow keys.
    fn pinAdvance(self: *Session, index: usize) !void {
        const option = (try self.pinSegment(index, false)) orelse return;
        self.cursor = option.span.end;
        // The walk parks the caret on the cursor (`focusSegment`), and a
        // mid-composition caret ends a syllable: decoding with it there reads
        // a toneless run as one raw syllable (ㄑㄨㄥㄅㄚㄐㄧㄢ after picking 簡報
        // in 請把健保寄給我). A pick is not an edit; the refresh parks the
        // caret again at the new cursor, as Return's `confirmSegment` does.
        self.composition.moveCaret(null);
        try self.fitHeld();
        try self.refresh(true);
    }

    /// Return on a focused word: keep the highlighted option and end the
    /// cursor walk, caret back at the end. One press, wherever the cursor
    /// is; the next Return commits. Walking past a word without changing it
    /// does not pin it.
    fn confirmSegment(self: *Session, index: usize) !void {
        const picked = try self.pinSegment(index, true);
        self.cursor = null;
        self.selecting = false;
        self.clearSegment();
        self.composition.moveCaret(null);
        if (picked != null) try self.fitHeld();
        try self.refresh(false);
    }

    fn pinSegment(self: *Session, index: usize, only_if_changed: bool) !?CursorOption {
        if (index >= self.segment_options.len) return null;
        const top = self.focusFrame() orelse return null;
        const option = self.segment_options[index];
        if (option.division) |division| {
            try self.noteUnpicked();
            try self.holdDivision(top, option.span, division.syllables);
            try self.holdRest(option, top);
            // Which keys made a syllable is no word choice to learn from.
            try self.learn_pins.pinDivision(option, top, false);
            try self.session_pins.pinDivision(option, top, true);
            self.settled_pins.clear();
            self.setPinnedPick(null);
            self.explicit_pick = true;
            var picked = option;
            picked.span.end = option.span.start + @as(u32, @intCast(division.syllables.len));
            return picked;
        }
        const shown = try self.spanTextOf(option.span, top);
        const changed = shown == null or !unicode.equal(shown.?, option.text);
        if (only_if_changed and !changed) return null;
        try self.noteUnpicked();
        if (changed) try self.learn_pins.pin(option, top);
        try self.session_pins.pin(option, top);
        try self.holdRest(option, top);
        self.settled_pins.clear();
        self.setPinnedPick(null);
        self.explicit_pick = true;
        return option;
    }

    // MARK: Phrase marking

    fn extendMark(self: *Session, forward: bool) !bool {
        const top = self.focusFrame() orelse return false;
        const end: i64 = top.alignment[top.alignment.len - 1].syllables.end;
        if (end <= 0) return false;
        var next = self.mark orelse blk: {
            const start: i64 = if (self.cursor) |c| @intCast(self.cursorBoundary(c)) else if (try self.caretBoundary()) |b| @intCast(b) else end;
            break :blk MarkState{ .anchor = start, .head = start };
        };
        const head = next.head + (if (forward) @as(i64, 1) else -1);
        if (head < 0 or head > end) return false;
        next.head = head;
        self.mark = next;
        self.selecting = false;
        self.cursor = null;
        self.clearSegment();
        return true;
    }

    const MarkedView = struct { mark: Mark, caret: u32 };

    fn markView(self: *Session, a: Allocator) !?MarkedView {
        const marked = self.mark orelse return null;
        if (marked.anchor == marked.head) return null;
        const top = self.focusFrame() orelse return null;
        const lo: usize = @intCast(@min(marked.anchor, marked.head));
        const hi: usize = @intCast(@max(marked.anchor, marked.head));
        const start = markOffset(top, lo) orelse return null;
        const end = markOffset(top, hi) orelse return null;
        const caret = markOffset(top, @intCast(marked.head)) orelse return null;
        if (start > end) return null;
        const span = Range.of(lo, hi);
        const phrase = try self.markedPhrase(a, span, top);
        const action: MarkAction = if (span.len() > user_dictionary.max_syllables)
            .too_long
        else if (span.len() < user_dictionary.min_syllables)
            .too_short
        else if (phrase) |p|
            (if (self.engine.user_dictionary.contains(p.reading, p.text)) .remove else .add)
        else
            .unavailable;
        return .{
            .mark = .{
                .range = Range.of(start, end),
                .text = if (phrase) |p| p.text else "",
                .reading = if (phrase) |p| p.reading else "",
                .action = action,
            },
            .caret = caret,
        };
    }

    fn markOffset(top: Candidate, boundary: usize) ?u32 {
        if (boundary >= top.syllables.len) {
            return if (top.alignment.len > 0) top.alignment[top.alignment.len - 1].chars.end else null;
        }
        return top.charOffset(boundary);
    }

    const Phrase = struct { text: []const u8, reading: []const u8 };

    fn markedPhrase(self: *Session, a: Allocator, span: Range, top: Candidate) !?Phrase {
        if (span.isEmpty()) return null;
        const run = top.run(span.start) orelse return null;
        if (span.end > run.end) return null;
        var chars: std.ArrayList(u8) = .empty;
        var readings: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (top.alignment) |word| {
            if (!word.syllables.overlaps(span)) continue;
            const text = (try top.slice(a, word.chars)) orelse return null;
            const letters = try unicode.characters(a, text);
            if (letters.len != word.syllables.len()) return null;
            const path = (try self.decoder().readingsOf(a, text, top.syllables, word.syllables, self.settings.fuzzyRepair(), self.settings.tone_tolerance)) orelse return null;
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, path, '-');
            while (it.next()) |p| try parts.append(a, p);
            var index = word.syllables.start;
            while (index < word.syllables.end) : (index += 1) {
                if (!span.contains(index)) continue;
                try chars.appendSlice(a, letters[index - word.syllables.start]);
                if (count > 0) try readings.append(a, '-');
                try readings.appendSlice(a, parts.items[index - word.syllables.start]);
                count += 1;
            }
        }
        if (count != span.len()) return null;
        return .{ .text = chars.items, .reading = readings.items };
    }

    fn fileMark(self: *Session) !KeyResult {
        const a = self.arena();
        const marked = (try self.markView(a)) orelse {
            self.mark = null;
            return .beeped;
        };
        var dictionary = try self.engine.user_dictionary.clone();
        switch (marked.mark.action) {
            .add => _ = try dictionary.add(marked.mark.reading, marked.mark.text, user_dictionary.default_weight),
            .remove => _ = dictionary.remove(marked.mark.reading, marked.mark.text),
            else => {
                dictionary.deinit();
                return .beeped;
            },
        }
        try self.engine.setUserDictionary(dictionary, true);
        self.settled_pins.clear();
        self.setPinnedPick(null);
        try self.refresh(false);
        return .handled;
    }
};

/// Whether `keys` (a caret-free head) end in pending symbol keys.
fn pendingIn(keys: []const Key) bool {
    var i = keys.len;
    while (i > 0) {
        i -= 1;
        return keys[i].isSymbol();
    }
    return false;
}

/// Characters on each side of a pick that may still follow it; text farther
/// away stays as shown.
const hold_margin = 2;

/// Divisions offered at the cursor: at most this many, of at most
/// `max_divided` shown syllables, read with `division_context` neighbors on
/// each side, each with up to `division_words` more words. One is likely
/// when its reading scores at most this far below the shown one.
const max_divisions = 4;
const division_words = 2;
const likely_division: f64 = -6;
const max_divided = 3;
const division_context = 3;

/// Every word covering syllable `cursor`: longest spans first, then
/// earlier starts, each span best-first (multi-syllable spans keep 4, and up
/// to 4 more in the typed tones).
pub fn cursorOptions(dec: *const Lexicon, a: Allocator, syllables: []const Syllable, cursor: usize, within: ?Range, fuzzy: bool, tone_tolerance: bool) ![]CursorOption {
    var bounds = within orelse Range.of(0, syllables.len);
    bounds.start = @min(bounds.start, @as(u32, @intCast(syllables.len)));
    bounds.end = @min(bounds.end, @as(u32, @intCast(syllables.len)));
    var out: std.ArrayList(CursorOption) = .empty;
    if (!bounds.contains(cursor)) return out.items;
    var length: usize = @min(8, bounds.len());
    while (length >= 1) : (length -= 1) {
        const first = @max(@as(i64, bounds.start), @as(i64, @intCast(cursor)) - @as(i64, @intCast(length)) + 1);
        const last = @min(@as(i64, @intCast(cursor)), @as(i64, bounds.end) - @as(i64, @intCast(length)));
        if (first <= last) {
            var start = first;
            while (start <= last) : (start += 1) {
                const span = Range.of(@intCast(start), @as(usize, @intCast(start)) + length);
                const words = try dec.segmentOptions(a, syllables, span, fuzzy, tone_tolerance);
                // Four words per span, plus up to four more in exactly the typed
                // tones: frequent words one tone away must not push those out
                // (閑適 behind 閒事, 顯示, 賢士, 閒適).
                var extra: usize = 0;
                for (words, 0..) |w, i| {
                    if (length > 1 and i >= 4) {
                        if (!w.as_typed or extra == 4) continue;
                        extra += 1;
                    }
                    try out.append(a, .{ .text = w.text, .span = span, .score = w.score });
                }
            }
        }
        if (length == 1) break;
    }
    return out.items;
}

test "session retains engine and frees refresh and selection allocations" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄋㄧˇ\t你\t-5\nㄋㄧˇ\t妳\t-6\nㄏㄠˇ\t好\t-4\nㄋㄧˇ-ㄏㄠˇ\t你好\t-6\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    const session = try Session.create(engine);
    defer session.destroy();
    engine.release(); // The session owns the remaining reference.
    for ("su3cl3") |key| {
        const label = [_]u8{key};
        _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
        _ = try session.view();
    }
    try std.testing.expectEqualStrings("你好", (try session.view()).preedit);
    _ = try session.handle(.{ .kind = .left, .timestamp = 1001 });
    _ = try session.view();
    try session.pick(0);
    _ = try session.handle(.{ .kind = .backspace, .timestamp = 1002 });
    _ = try session.commit();
    try std.testing.expectEqualStrings("", (try session.view()).preedit);
}

test "a typo inside a toneless run stays converted when a key ends the run" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄐㄧㄣ\t今\t-4\nㄖㄢˊ\t然\t-4\nㄊㄧㄢ\t天\t-4\nㄑㄧˋ\t氣\t-4\nㄏㄣˇ\t很\t-4\nㄏㄠˇ\t好\t-4\nㄋㄧˇ\t你\t-4\nㄐㄧㄣ-ㄊㄧㄢ\t今天\t-3\nㄊㄧㄢ-ㄑㄧˋ\t天氣\t-3\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();
    // wb0 (ㄊㄖㄢ) for wu0; each ending closes the run another way.
    for ([_][]const u8{ "3", " ", "," }, [_][]const u8{ "", "", "，" }) |end, tail| {
        const session = try Session.create(engine);
        defer session.destroy();
        for ("rupwb0wu0fucpcl") |key| {
            const label = [_]u8{key};
            _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
        }
        const before = try a.dupe(u8, (try session.view()).preedit);
        defer a.free(before);
        try std.testing.expect(std.mem.endsWith(u8, before, "天氣很好"));
        _ = try session.handle(.{
            .kind = if (end[0] == ' ') .space else .character,
            .label = end,
            .text = end,
            .mods = if (end[0] == ',') mod_shift else 0,
            .timestamp = 1001,
        });
        const want = try std.mem.concat(a, u8, &.{ before, tail });
        defer a.free(want);
        try std.testing.expectEqualStrings(want, (try session.view()).preedit);
    }
    // 注音文 stays raw.
    const session = try Session.create(engine);
    defer session.destroy();
    for ("cccc3") |key| {
        const label = [_]u8{key};
        _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
    }
    try std.testing.expectEqualStrings("ㄏㄏㄏㄏˇ", (try session.view()).preedit);
}

test "words in the typed tones stay listed behind frequent words one tone away" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄒㄧㄢˇ\t顯\t-4\nㄒㄧㄢˊ\t閒\t-5\nㄕˋ\t是\t-3\nㄒㄧㄢˇ-ㄕˋ\t顯示\t-2\nㄒㄧㄢˋ-ㄕˋ\t現世\t-2.1\nㄒㄧㄢ-ㄕˋ\t先世\t-2.2\nㄒㄧㄢˊ-ㄕˋ\t閒事\t-2\nㄒㄧㄢˊ-ㄕˋ\t賢士\t-2.1\nㄒㄧㄢˊ-ㄕˋ\t閒適\t-2.2\nㄒㄧㄢˊ-ㄕˋ\t閑適\t-15\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();
    const session = try Session.create(engine);
    defer session.destroy();
    for ("vu06g4") |key| {
        const label = [_]u8{key};
        _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
    }
    _ = try session.handle(.{ .kind = .left, .timestamp = 1001 });
    const view = try session.view();
    const at = for (view.candidates, 0..) |text, i| {
        if (std.mem.eql(u8, text, "閑適")) break i;
    } else return error.TestExpectedListed;
    try session.pick(at);
    try std.testing.expectEqualStrings("閑適", (try session.view()).preedit);
}

test "a pick divides the keys into other syllables and holds them" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄊㄚ\t他\t-3\nㄕㄨㄛ\t說\t-3\nㄕˋ\t是\t-4\nㄨㄛˇ\t我\t-4\nㄉㄜ˙\t的\t-2\nㄉㄜ˙\t得\t-3\nㄍㄠ\t高\t-4\nㄍㄠ\t糕\t-5\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();
    const T = struct {
        fn type_(s: *Session, keys: []const u8) !void {
            for (keys) |key| {
                const label = [_]u8{key};
                _ = try s.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
            }
        }
        fn left(s: *Session, n: usize) !void {
            for (0..n) |_| _ = try s.handle(.{ .kind = .left, .timestamp = 1001 });
        }
        fn pick(s: *Session, text: []const u8) !void {
            for ((try s.view()).candidates, 0..) |t, i| {
                if (std.mem.eql(u8, t, text)) return s.pick(i);
            }
            return error.TestExpectedListed;
        }
        fn shows(s: *Session, text: []const u8) !void {
            try std.testing.expectEqualStrings(text, (try s.view()).preedit);
        }
    };
    const session = try Session.create(engine);
    defer session.destroy();
    // 他說的高 for 他是我得糕: the later picks move with the longer text.
    try T.type_(session, "w8gji2kel");
    try T.shows(session, "他說的高");
    try T.left(session, 1);
    try T.pick(session, "糕");
    try T.left(session, 2);
    try T.pick(session, "得");
    _ = try session.handle(.{ .kind = .escape, .timestamp = 1001 });
    try T.left(session, 3);
    try T.pick(session, "是我");
    try T.shows(session, "他是我得糕");
    // Typing on, and the tone that ends the run, keep it.
    _ = try session.handle(.{ .kind = .escape, .timestamp = 1001 });
    try T.type_(session, "2k7");
    try T.shows(session, "他是我得糕的");
    // And back: two shown syllables joined into one.
    try T.left(session, 5);
    try T.pick(session, "說");
    try T.shows(session, "他說得糕的");
    _ = try session.commit();
    try std.testing.expectEqual(@as(usize, 0), session.splits.items.len);
}

test "a pick holds the text away from it, and typing on frees the end" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄊㄚ\t他\t-3\nㄊㄚ\t她\t-4\nㄉㄜ˙\t的\t-2\nㄍㄠ\t高\t-4\nㄍㄠ\t糕\t-5\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();
    const session = try Session.create(engine);
    defer session.destroy();
    const T = struct {
        fn type_(s: *Session, keys: []const u8) !void {
            for (keys) |key| {
                const label = [_]u8{key};
                _ = try s.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
            }
        }
    };
    try T.type_(session, "w8w8w82kelelelelel"); // 他他他的高高高高高
    for (0..6) |_| _ = try session.handle(.{ .kind = .left, .timestamp = 1001 });
    for ((try session.view()).candidates, 0..) |text, i| if (std.mem.eql(u8, text, "的")) {
        try session.pick(i);
        break;
    };
    const held = session.held.?;
    // Two characters on each side of 的 (offset 3) stay free.
    try std.testing.expectEqualSlices(i64, &.{ 0, 6, 7, 8 }, held.offsets);
    try std.testing.expectEqual(@as(i64, 9), held.until(session.composition.keys()));
    _ = try session.handle(.{ .kind = .escape, .timestamp = 1001 });
    try T.type_(session, "2");
    try std.testing.expectEqual(@as(i64, 6), session.held.?.until(session.composition.keys()));
    // Backspace to where the pick was made holds all again; past it, less.
    _ = try session.handle(.{ .kind = .backspace, .timestamp = 1002 });
    try std.testing.expectEqual(@as(i64, 9), session.held.?.until(session.composition.keys()));
    _ = try session.handle(.{ .kind = .backspace, .timestamp = 1002 });
    try std.testing.expectEqual(@as(i64, 5), session.held.?.until(session.composition.keys()));
    _ = try session.commit();
    try std.testing.expect(session.held == null);
}

test "first page key opens a multi-page list without advancing it" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const rows = [_][]const u8{
        "ㄋㄧˇ\t候選0\t-1",
        "ㄋㄧˇ\t候選1\t-2",
        "ㄋㄧˇ\t候選2\t-3",
        "ㄋㄧˇ\t候選3\t-4",
        "ㄋㄧˇ\t候選4\t-5",
        "ㄋㄧˇ\t候選5\t-6",
        "ㄋㄧˇ\t候選6\t-7",
        "ㄋㄧˇ\t候選7\t-8",
        "ㄋㄧˇ\t候選8\t-9",
    };
    const dec = try Lexicon.create(a, &rows, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    engine.settings.auto_show_candidates = false;
    const session = try Session.create(engine);
    defer session.destroy();
    engine.release();

    for ("su3") |key| {
        const label = [_]u8{key};
        _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = 1000 });
    }
    var view = try session.view();
    try std.testing.expectEqual(@as(usize, 0), view.selected);
    try std.testing.expect(view.candidates.len > 8);

    _ = try session.handle(.{ .kind = .page_down, .timestamp = 1001 });
    view = try session.view();
    try std.testing.expect(view.keys_active);
    try std.testing.expectEqual(@as(usize, 0), view.selected);

    const key = [_]u8{'s'};
    _ = try session.handle(.{ .kind = .character, .label = &key, .text = &key, .timestamp = 1002 });
    view = try session.view();
    try std.testing.expectEqual(@as(usize, 1), view.selected);
    try std.testing.expectEqualStrings("候選1", view.preedit);
}

test "1000 sessions with cursor edits and commits release all memory" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const dec = try Lexicon.create(a, &.{"ㄋㄧˇ\t你\t-5\nㄋㄧˇ\t妳\t-6\nㄏㄠˇ\t好\t-4\nㄋㄧˇ-ㄏㄠˇ\t你好\t-6\n"}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();
    engine.settings.auto_commit_syllables = 6;
    // SafeAllocator captures stack traces per alloc/free in Debug, so 1000
    // sessions takes ~25-35s (~80% of the entire suite) without catching leaks
    // that 20 sessions (including two 64-repeat auto-commit runs) miss. Keep
    // all 1000 iterations in optimized test runs (CI zig-core ReleaseFast).
    const is_debug = @import("builtin").mode == .debug;
    const iterations: usize = if (is_debug) 20 else 1000;
    const long_every: usize = if (is_debug) 10 else 100;
    for (0..iterations) |iteration| {
        const session = try Session.create(engine);
        defer session.destroy();
        const repeats: usize = if (iteration % long_every == 0) 64 else 2;
        for (0..repeats) |_| for ("su3cl3") |key| {
            const label = [_]u8{key};
            _ = try session.handle(.{ .kind = .character, .label = &label, .text = &label, .timestamp = @floatFromInt(iteration + 1000) });
            _ = try session.view();
        };
        _ = try session.handle(.{ .kind = .left, .timestamp = 2001 });
        try session.pick(0);
        _ = try session.handle(.{ .kind = .backspace, .timestamp = 2002 });
        _ = try session.commit();
        try std.testing.expectEqualStrings("", (try session.view()).preedit);
    }
}

test "cross-keystroke BeamCache matches uncached decode across typing, settle, and backspace" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄋㄧˇ\t你\t-4.0\n" ++
        "ㄋㄧˇ\t妳\t-5.0\n" ++
        "ㄏㄠˇ\t好\t-4.0\n" ++
        "ㄋㄧˇ-ㄏㄠˇ\t你好\t-5.0\n" ++
        "ㄇㄚ˙\t嗎\t-4.0\n" ++
        "ㄨㄛˇ\t我\t-4.0\n" ++
        "ㄐㄧㄣ\t今\t-4.0\n" ++
        "ㄊㄧㄢ\t天\t-4.0\n" ++
        "ㄐㄧㄣ-ㄊㄧㄢ\t今天\t-4.5\n" ++
        "ㄏㄣˇ\t很\t-4.0\n" ++
        "ㄎㄞ\t開\t-4.0\n" ++
        "ㄒㄧㄣ\t心\t-4.0\n" ++
        "ㄎㄞ-ㄒㄧㄣ\t開心\t-4.5\n";
    const dec = try Lexicon.create(a, &.{tsv}, "");
    const engine = try Engine.create(a, threaded.io(), dec);
    defer engine.release();

    const s_cached = try Session.create(engine);
    defer s_cached.destroy();
    const s_fresh = try Session.create(engine);
    defer s_fresh.destroy();

    // Type 9 syllables (triggers settled_pins growth across keys), then backspace twice, then retype.
    const seq = "su3cl3a87ji3rup w0 c/3d9 vu ";
    var ts: f64 = 1000;
    for (seq) |ch| {
        ts += 0.05;
        const ev: KeyEvent = if (ch == ' ')
            .{ .kind = .space, .timestamp = ts }
        else
            .{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts };
        _ = try s_cached.handle(ev);
        s_fresh.beam_cache.clear();
        s_fresh.lane_beam_cache.clear();
        for (&s_fresh.variant_beam_caches) |*vc| vc.clear();
        _ = try s_fresh.handle(ev);
        const vc = try s_cached.view();
        const vf = try s_fresh.view();
        try std.testing.expectEqualStrings(vf.preedit, vc.preedit);
        try std.testing.expectEqual(vf.candidates.len, vc.candidates.len);
        for (vf.candidates, vc.candidates) |e, g| try std.testing.expectEqualStrings(e, g);
    }
    try std.testing.expect(s_cached.beam_cache.valid);
    for (0..3) |_| {
        ts += 0.05;
        _ = try s_cached.handle(.{ .kind = .backspace, .timestamp = ts });
        s_fresh.beam_cache.clear();
        s_fresh.lane_beam_cache.clear();
        for (&s_fresh.variant_beam_caches) |*vc| vc.clear();
        _ = try s_fresh.handle(.{ .kind = .backspace, .timestamp = ts });
        const vc = try s_cached.view();
        const vf = try s_fresh.view();
        try std.testing.expectEqualStrings(vf.preedit, vc.preedit);
        try std.testing.expectEqual(vf.candidates.len, vc.candidates.len);
    }
}

test "commit_reuse commits the same text as fresh commit-time decodes across typing, edits and learning (Part 59)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄋㄧˇ\t你\t-4.0\n" ++
        "ㄋㄧˇ\t妳\t-4.1\n" ++
        "ㄏㄠˇ\t好\t-4.0\n" ++
        "ㄋㄧˇ-ㄏㄠˇ\t你好\t-5.0\n" ++
        "ㄇㄚ˙\t嗎\t-4.0\n" ++
        "ㄨㄛˇ\t我\t-4.0\n" ++
        "ㄐㄧㄣ\t今\t-4.0\n" ++
        "ㄐㄧㄣ\t金\t-3.9\n" ++
        "ㄊㄧㄢ\t天\t-4.0\n" ++
        "ㄐㄧㄣ-ㄊㄧㄢ\t今天\t-4.5\n" ++
        "ㄏㄣˇ\t很\t-4.0\n" ++
        "ㄎㄞ\t開\t-4.0\n" ++
        "ㄒㄧㄣ\t心\t-4.0\n" ++
        "ㄒㄧㄣ\t新\t-3.9\n" ++
        "ㄎㄞ-ㄒㄧㄣ\t開心\t-4.5\n";
    var engines: [2]*Engine = undefined;
    var sessions: [2]*Session = undefined;
    for (0..2) |i| {
        const dec = try Lexicon.create(a, &.{tsv}, "");
        dec.commit_reuse = i == 1;
        engines[i] = try Engine.create(a, threaded.io(), dec);
        sessions[i] = try Session.create(engines[i]);
    }
    defer for (0..2) |i| {
        sessions[i].destroy();
        engines[i].release();
    };
    // Keys, then `<` backspace, `[` left, `]` right, `!` Return; the last runs follow what earlier commits taught.
    const seqs = [_][]const u8{
        "su3cl3a87ji3rup wu0 c/3d9 vup !",
        "su3cl3a87ji3rup wu0 c/3d9 vup <<<vup !",
        "su3cl3a87ji3rup wu0 [[[su3]]]d9 vup !",
        "sucla8jirupwu0c/d9vup!",
        "su3cl3a87ji3rup wu0 c/3d9 vup !",
    };
    var ts: f64 = 1000;
    var commits: usize = 0;
    for (seqs) |seq| for (seq) |ch| {
        ts += 0.05;
        const ev: KeyEvent = switch (ch) {
            ' ' => .{ .kind = .space, .timestamp = ts },
            '<' => .{ .kind = .backspace, .timestamp = ts },
            '[' => .{ .kind = .left, .timestamp = ts },
            ']' => .{ .kind = .right, .timestamp = ts },
            '!' => .{ .kind = .enter, .timestamp = ts },
            else => .{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts },
        };
        const want = try sessions[0].handle(ev);
        const got = try sessions[1].handle(ev);
        try std.testing.expectEqual(want.commit == null, got.commit == null);
        if (want.commit) |w| {
            try std.testing.expectEqualStrings(w, got.commit.?);
            commits += 1;
        }
        const vw = try sessions[0].view();
        const vg = try sessions[1].view();
        try std.testing.expectEqualStrings(vw.preedit, vg.preedit);
        try std.testing.expectEqual(vw.candidates.len, vg.candidates.len);
        for (vw.candidates, vg.candidates) |x, y| try std.testing.expectEqualStrings(x, y);
    };
    try std.testing.expectEqual(seqs.len, commits);
}

test "rerank26_toneless gates toneless and partial commits (Part 83)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄋㄧˇ\t你\t-4.0\n" ++
        "ㄋㄧˇ\t泥\t-4.1\n" ++
        "ㄏㄠˇ\t好\t-4.0\n" ++
        "ㄏㄠˋ\t號\t-4.1\n";
    for ([_]bool{ false, true }) |allow_toneless| {
        const dec = try Lexicon.create(a, &.{tsv}, "");
        const rr = try rerank26.Reranker.create(a, try rerank26.testModelDims(a, 83, 16, 32), 1, false);
        rr.gate = .{ .tau = std.math.inf(f64) };
        dec.rerank26 = rr;
        dec.rerank26_toneless = allow_toneless;
        const engine = try Engine.create(a, threaded.io(), dec);
        defer engine.release();
        const s = try Session.create(engine);
        defer s.destroy();
        var ts: f64 = 1000;
        // Partial tones: first syllable toned (su3), second syllable toneless (cl).
        for ("su3cl") |ch| {
            ts += 0.05;
            _ = try s.handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts });
        }
        try std.testing.expectEqual(allow_toneless, try s.speculate());
        ts += 0.05;
        const res = try s.handle(.{ .kind = .enter, .timestamp = ts });
        try std.testing.expect(res.commit != null);
        // When off, neither speculate nor Return reaches the reranker; when on, both do (speculate hits once, Return reuses it).
        try std.testing.expectEqual(@as(u64, if (allow_toneless) 1 else 0), rr.stats.returns);
    }
}

test "rerank26_toneless_partial_prune leaves full-tone commits untouched (Part 84)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄋㄧˇ\t你\t-4.0\n" ++
        "ㄋㄧˇ\t泥\t-4.1\n" ++
        "ㄏㄠˇ\t好\t-4.0\n" ++
        "ㄏㄠˋ\t號\t-4.1\n" ++
        "ㄇㄚ˙\t嗎\t-4.0\n" ++
        "ㄨㄛˇ\t我\t-4.0\n";
    var commits: [2][]const u8 = undefined;
    var engines: [2]*Engine = undefined;
    var sessions: [2]*Session = undefined;
    for (0..2) |i| {
        const dec = try Lexicon.create(a, &.{tsv}, "");
        const rr = try rerank26.Reranker.create(a, try rerank26.testModelDims(a, 84, 16, 32), 1, false);
        rr.gate = .{ .tau = std.math.inf(f64) };
        dec.rerank26 = rr;
        dec.rerank26_toneless = true;
        dec.rerank26_toneless_partial_prune = i == 1;
        dec.rerank26_toneless_head = i == 1;
        engines[i] = try Engine.create(a, threaded.io(), dec);
        sessions[i] = try Session.create(engines[i]);
    }
    defer for (0..2) |i| {
        sessions[i].destroy();
        engines[i].release();
    };
    var ts: f64 = 1000;
    for ("su3cl3a87ji3") |ch| {
        ts += 0.05;
        for (0..2) |i| _ = try sessions[i].handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts });
    }
    ts += 0.05;
    for (0..2) |i| commits[i] = (try sessions[i].handle(.{ .kind = .enter, .timestamp = ts })).commit.?;
    try std.testing.expectEqualStrings(commits[0], commits[1]);
}

test "rerank26_toneless_partial_nn_max and toneless_skip leave full-tone commits untouched (Part 89)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄋㄧˇ\t你\t-4.0\n" ++
        "ㄋㄧˇ\t泥\t-4.1\n" ++
        "ㄏㄠˇ\t好\t-4.0\n" ++
        "ㄏㄠˋ\t號\t-4.1\n" ++
        "ㄇㄚ˙\t嗎\t-4.0\n" ++
        "ㄨㄛˇ\t我\t-4.0\n";
    var commits: [2][]const u8 = undefined;
    var engines: [2]*Engine = undefined;
    var sessions: [2]*Session = undefined;
    var rrs: [2]*rerank26.Reranker = undefined;
    const never_skip: rerank26.SkipModel = .{ .mu = @splat(0), .sd = @splat(1), .w = @splat(0), .thr = 0.0 };
    const always_skip: rerank26.SkipModel = .{ .mu = @splat(0), .sd = @splat(1), .w = @splat(0), .thr = 1.0 };
    for (0..2) |i| {
        const dec = try Lexicon.create(a, &.{tsv}, "");
        const rr = try rerank26.Reranker.create(a, try rerank26.testModelDims(a, 89, 16, 32), 1, false);
        rr.gate = .{ .tau = std.math.inf(f64), .skip = never_skip, .toneless_skip = if (i == 1) always_skip else null };
        dec.rerank26 = rr;
        dec.rerank26_toneless = true;
        dec.rerank26_toneless_partial_prune = true;
        dec.rerank26_toneless_head = true;
        dec.rerank26_toneless_partial_nn_max = if (i == 1) 5 else 0;
        engines[i] = try Engine.create(a, threaded.io(), dec);
        sessions[i] = try Session.create(engines[i]);
        rrs[i] = rr;
    }
    defer for (0..2) |i| {
        sessions[i].destroy();
        engines[i].release();
    };
    var ts: f64 = 1000;
    // Full-tone commit: both configs must score identically (0 skipped).
    for ("su3cl3a87ji3") |ch| {
        ts += 0.05;
        for (0..2) |i| _ = try sessions[i].handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts });
    }
    ts += 0.05;
    for (0..2) |i| commits[i] = (try sessions[i].handle(.{ .kind = .enter, .timestamp = ts })).commit.?;
    try std.testing.expectEqualStrings(commits[0], commits[1]);
    try std.testing.expectEqual(@as(u64, 0), rrs[1].stats.skipped);
    try std.testing.expectEqual(rrs[0].stats.scored, rrs[1].stats.scored);
    // Partial-tone commit (omit tone on last syllable): config 1 skips via toneless_skip.
    for ("su3cl3a87ji") |ch| {
        ts += 0.05;
        for (0..2) |i| _ = try sessions[i].handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts });
    }
    ts += 0.05;
    for (0..2) |i| _ = try sessions[i].handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expectEqual(@as(u64, 0), rrs[0].stats.skipped);
    try std.testing.expectEqual(@as(u64, 1), rrs[1].stats.skipped);
}

test "slip_recovery_cache matches uncached across toneless typing, backspace, and mid-sentence edits (Part 91B)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄨㄛˇ\t我\t-3.5\n" ++
        "ㄐㄧㄣ\t今\t-3.8\n" ++
        "ㄊㄧㄢ\t天\t-3.7\n" ++
        "ㄧㄠˋ\t要\t-3.6\n" ++
        "ㄑㄩˋ\t去\t-3.6\n" ++
        "ㄇㄞˇ\t買\t-4.0\n" ++
        "ㄇㄞˋ\t賣\t-4.2\n" ++
        "ㄉㄨㄥ\t東\t-3.9\n" ++
        "ㄒㄧ\t西\t-3.9\n" ++
        "ㄐㄧㄣ ㄊㄧㄢ\t今天\t-2.5\n" ++
        "ㄉㄨㄥ ㄒㄧ\t東西\t-2.6\n";
    var engines: [2]*Engine = undefined;
    var sessions: [2]*Session = undefined;
    for (0..2) |i| {
        const dec = try Lexicon.create(a, &.{tsv}, "");
        dec.slip_recovery = true;
        dec.slip_recovery_cache = i == 1;
        engines[i] = try Engine.create(a, threaded.io(), dec);
        sessions[i] = try Session.create(engines[i]);
    }
    defer for (0..2) |i| {
        sessions[i].destroy();
        engines[i].release();
    };
    const Step = union(enum) { ch: u8, bs, left, right, enter };
    // Pure toneless sentence with stray key, backspace, left cursor, mid-sentence edit, and Return.
    const seq = [_]Step{
        .{ .ch = 'j' }, .{ .ch = 'i' }, // 我
        .{ .ch = 'r' }, .{ .ch = 'u' }, .{ .ch = 'p' }, // 今
        .{ .ch = 'w' }, .{ .ch = 'u' }, .{ .ch = '0' }, // 天
        .{ .ch = 'u' }, .{ .ch = 'l' }, // 要
        .{ .ch = 'f' }, .{ .ch = 'm' }, // 去
        .{ .ch = 'a' }, .{ .ch = '9' }, // 買
        .{ .ch = '2' }, .{ .ch = 'j' }, .{ .ch = '/' }, // 東
        .{ .ch = 'v' }, .{ .ch = 'u' }, // 西
        .bs,            .bs,
        .{ .ch = 'v' }, .{ .ch = 'u' },
        .left,          .left,
        .{ .ch = 'f' }, .{ .ch = 'm' },
        .bs,            .bs,
        .right,         .right,
        .enter,
    };
    var ts: f64 = 1000;
    for (seq) |step| {
        ts += 0.05;
        const ev: KeyEvent = switch (step) {
            .ch => |c| .{ .kind = .character, .label = &.{c}, .text = &.{c}, .timestamp = ts },
            .bs => .{ .kind = .backspace, .timestamp = ts },
            .left => .{ .kind = .left, .timestamp = ts },
            .right => .{ .kind = .right, .timestamp = ts },
            .enter => .{ .kind = .enter, .timestamp = ts },
        };
        const r0 = try sessions[0].handle(ev);
        const r1 = try sessions[1].handle(ev);
        try std.testing.expectEqualStrings(r0.commit orelse "", r1.commit orelse "");
        try std.testing.expectEqual(sessions[0].candidates.len, sessions[1].candidates.len);
        for (sessions[0].candidates, sessions[1].candidates) |c0, c1| {
            try std.testing.expectEqualStrings(c0.text, c1.text);
            try std.testing.expectEqual(c0.score, c1.score);
        }
    }
}

test "syl_enc_w=0 is untouched and syl_enc_w>0 biases Return search only (Part 94A)" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄇㄞˇ\t買\t-3.5\n" ++
        "ㄇㄞˋ\t賣\t-4.0\n" ++
        "ㄉㄨㄥ\t東\t-3.5\n" ++
        "ㄒㄧ\t西\t-3.5\n";
    const dec = try Lexicon.create(a, &.{tsv}, "");
    const rr = try rerank26.Reranker.create(a, try rerank26.testModelDims(a, 94, 16, 32), 1, false);
    rr.gate = .{ .w = 0, .stick = -1e9, .tau = -std.math.inf(f64) };
    dec.rerank26 = rr;
    dec.rerank26_toneless = true;
    const pos0_e = [_]Lexicon.SylEncEntry{ .{ .cp = '賣', .lp = -0.05 }, .{ .cp = '買', .lp = -5.0 } };
    const pos1_e = [_]Lexicon.SylEncEntry{.{ .cp = '東', .lp = -0.05 }};
    const pos2_e = [_]Lexicon.SylEncEntry{.{ .cp = '西', .lp = -0.05 }};
    const pos_arr = [_]Lexicon.SylEncPos{
        .{ .floor_lp = -10.0, .entries = &pos0_e },
        .{ .floor_lp = -10.0, .entries = &pos1_e },
        .{ .floor_lp = -10.0, .entries = &pos2_e },
    };
    dec.syl_enc_cur = &pos_arr;
    dec.syl_enc_w = 1.0;
    const eng = try Engine.create(a, threaded.io(), dec);
    defer eng.release();
    const s = try Session.create(eng);
    defer s.destroy();
    var ts: f64 = 1000;
    for ("a92j/vu") |ch| {
        ts += 0.05;
        _ = try s.handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = ts });
    }
    // Live preview stays unaffected by Return-only syl_enc.
    try std.testing.expectEqualStrings("買東西", s.candidates[0].text);
    // At Return, syl_enc boosts 賣東西 above 買東西.
    ts += 0.05;
    const r = try s.handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expectEqualStrings("賣東西", r.commit.?);
}

test "Part 102 native syl_enc: 0 passes on ordinary keys, multi-clause, mixed EN, long > max_len, pinned text" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init_single_threaded;
    const tsv =
        "ㄇㄞˇ\t買\t-3.5\n" ++
        "ㄇㄞˋ\t賣\t-4.0\n" ++
        "ㄉㄨㄥ\t東\t-3.5\n" ++
        "ㄒㄧ\t西\t-3.5\n";
    // Build a small synthetic MSSY v1 model (max_len=4) with base keys "a9","2j/","vu"
    const mssy_bytes = try syl_enc.buildTestModelForSession(a, &.{ "", "a9", "2j/", "vu" }, &.{ 0, 0, '買', '賣', '東', '西' }, 4);
    const runner = try syl_enc.Runner.createOwned(a, mssy_bytes);

    const dec = try Lexicon.create(a, &.{tsv}, "");
    dec.syl_enc = runner;
    dec.syl_enc_w = 0.08;
    dec.syl_enc_calm = true;
    const rr = try rerank26.Reranker.create(a, try rerank26.testModelDims(a, 102, 16, 32), 1, false);
    rr.gate = .{ .w = 0.7, .stick = 1.5, .tau = 2.0 };
    dec.rerank26 = rr;
    dec.rerank26_toneless = true;

    const eng = try Engine.create(a, threaded.io(), dec);
    defer eng.release();
    const s = try Session.create(eng);
    defer s.destroy();

    var ts: f64 = 1000;
    const typeKeys = struct {
        fn go(sess: *Session, t: *f64, ks: []const u8) !void {
            for (ks) |ch| {
                t.* += 0.05;
                _ = try sess.handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .timestamp = t.* });
            }
        }
    }.go;

    // 1. Ordinary keys must NEVER run the encoder; Return runs it once (and rerank26 hits the cache!).
    try typeKeys(s, &ts, "a932j/ vu ");
    try std.testing.expectEqual(@as(u64, 0), runner.passes);
    ts += 0.05;
    const c1 = try s.handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expect(c1.commit != null);
    try std.testing.expectEqual(@as(u64, 1), runner.passes);

    // 2. Multi-clause input (`a，b` with comma): 1 encoder pass per clause (none on ordinary keys before clause boundary).
    const p_before_multi = runner.passes;
    try typeKeys(s, &ts, "a932j/ ");
    try std.testing.expectEqual(p_before_multi, runner.passes);
    ts += 0.05;
    const c2a = try s.handle(.{ .kind = .character, .label = "，", .text = "，", .timestamp = ts });
    try typeKeys(s, &ts, "vu a94");
    ts += 0.05;
    const c2b = try s.handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expect(c2a.commit != null or c2b.commit != null);
    try std.testing.expect(runner.passes >= p_before_multi + 2);

    // 2b. Mixed Chinese + English: ASCII letters with Shift stay intact between clauses, no crash.
    try typeKeys(s, &ts, "a932j/ ");
    for ("OK") |ch| {
        ts += 0.05;
        _ = try s.handle(.{ .kind = .character, .label = &.{ch}, .text = &.{ch}, .mods = mod_shift, .timestamp = ts });
    }
    try typeKeys(s, &ts, "vu ");
    ts += 0.05;
    const c2m = try s.handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expect(c2m.commit != null);
    try std.testing.expect(std.mem.indexOf(u8, c2m.commit.?, "OK") != null);

    // 3. Long sentence (> max_len = 4): cleanly skips encoder without crashing or running passes.
    const p_before_long = runner.passes;
    try typeKeys(s, &ts, "a932j/ vu a932j/ ");
    ts += 0.05;
    const c3 = try s.handle(.{ .kind = .enter, .timestamp = ts });
    try std.testing.expect(c3.commit != null);
    try std.testing.expectEqual(p_before_long, runner.passes);

    // 4. Pinned / explicitly picked candidate: rerank26Guards skips revision and preserves user pick.
    const p_before_pin = runner.passes;
    try typeKeys(s, &ts, "a932j/ vu ");
    if (s.candidates.len >= 2) {
        const want = try a.dupe(u8, s.candidates[1].text);
        defer a.free(want);
        _ = try s.pick(1);
        ts += 0.05;
        const c4 = try s.handle(.{ .kind = .enter, .timestamp = ts });
        try std.testing.expectEqualStrings(want, c4.commit.?);
        try std.testing.expectEqual(p_before_pin, runner.passes);
    }
}
