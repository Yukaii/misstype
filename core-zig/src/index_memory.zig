//! Developer-only index construction accounting, not process RSS.
const std = @import("std");
const core = @import("misstype");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedResourceDirectoryAndMode;
    const dir = try Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    const mode = args[2];
    const english = std.mem.eql(u8, mode, "english");
    const full = std.mem.eql(u8, mode, "Chinese-full");
    if (!english and !full and !std.mem.eql(u8, mode, "Chinese") and !std.mem.eql(u8, mode, "Chinese-toneless")) return error.BadMode;
    const text = try dir.readFileAlloc(init.io, if (english) "english.tsv" else "lexicon.tsv", init.gpa, .unlimited);
    defer init.gpa.free(text);
    const supplement = if (english) try init.gpa.dupe(u8, "") else dir.readFileAlloc(init.io, "local_phrases.tsv", init.gpa, .unlimited) catch try init.gpa.dupe(u8, "");
    defer init.gpa.free(supplement);
    const places = if (full) dir.readFileAlloc(init.io, "place_names.tsv", init.gpa, .unlimited) catch try init.gpa.dupe(u8, "") else try init.gpa.dupe(u8, "");
    defer init.gpa.free(places);
    const tones = if (std.mem.eql(u8, mode, "Chinese-toneless") or full) dir.readFileAlloc(init.io, "toneless.tsv", init.gpa, .unlimited) catch try init.gpa.dupe(u8, "") else try init.gpa.dupe(u8, "");
    defer init.gpa.free(tones);
    var buf: [4096]u8 = undefined;
    var file: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &file.interface;
    const start = Io.Timestamp.now(init.io, .awake);
    if (english) {
        const lex = try core.english.EnglishLexicon.create(init.gpa, text);
        defer lex.destroy();
        const elapsed = start.durationTo(Io.Timestamp.now(init.io, .awake)).nanoseconds;
        const postings = lex.postings.len;
        const posting_capacity = lex.postings.len;
        var key_bytes: usize = 0;
        var it = lex.delete_index.keyIterator();
        while (it.next()) |key| key_bytes += key.len;
        try out.print("{{\"mode\":\"english\",\"arena_bytes\":{d},\"build_ms\":{d:.4},\"words\":{d},\"delete_keys\":{d},\"postings\":{d},\"posting_capacity\":{d},\"key_bytes\":{d}}}\n", .{
            lex.arena.queryCapacity(), @as(f64, @floatFromInt(elapsed)) / 1e6, lex.scores.count(), lex.delete_index.count(), postings, posting_capacity, key_bytes,
        });
    } else {
        const lex = try core.Lexicon.create(init.gpa, &.{ text, supplement, places }, tones);
        defer lex.destroy();
        const elapsed = start.durationTo(Io.Timestamp.now(init.io, .awake)).nanoseconds;
        const compact = lex.compactBytes();
        const arena = lex.arena.queryCapacity();
        try out.print("{{\"mode\":\"{s}\",\"arena_bytes\":{d},\"compact_bytes\":{d},\"total_bytes\":{d},\"build_ms\":{d:.4},\"nodes\":{d},\"readings\":{d},\"entries\":{d},\"text_bytes\":{d},\"rescored_entries\":{d}}}\n", .{
            mode, arena, compact, arena + compact, @as(f64, @floatFromInt(elapsed)) / 1e6, lex.base_node_count, lex.reading_names.items.len, lex.entry_count, lex.text_buf.len, lex.toneless_entry.len,
        });
    }
    try out.flush();
}
