//! Replay one contiguous stream of SQLite tokens. Each semantic action
//! consumes the original SQLite captures in RHS order. Actions without
//! a result contribute to the root too, including statement side effects.
//! Leaves and internal nodes use the first 64 bits of BLAKE3 so values fit
//! in one stack word. The final root covers all leaves then all actions.

/// Either compute the digest on reduction or record the same node for replay.
pub fn Sink(comptime deferred: bool) type {
    return struct {
        gpa: Allocator,
        words: ArrayList(u64) = .empty,
        next: usize = 0,
        accepted: bool = false,

        fn clear(sink: *@This(), tokens: usize) void {
            sink.words.clearRetainingCapacity();
            sink.next = tokens;
            sink.accepted = false;
        }

        /// The first word identifies the production. The rest are its captures.
        pub fn reduce(sink: *@This(), node: []const u64) !u64 {
            if (deferred) {
                // Record [length, rule number, references...] in postorder.
                // Leaf references precede the first reduction in this index space.
                const record = try sink.words.addManyAsSlice(sink.gpa, 1 + node.len);
                record[0] = node.len;
                @memcpy(record[1..], node);
                sink.next += 1;
                return sink.next - 1;
            }
            const value = digest(node);
            try sink.words.append(sink.gpa, value);
            return value;
        }
    };
}

noinline fn digest(node: []const u64) u64 {
    var value: u64 = undefined;
    Blake3.hash(std.mem.sliceAsBytes(node), std.mem.asBytes(&value), .{});
    return value;
}

fn resolve(tape: []u64, hashes: *ArrayList(u64), gpa: Allocator) !void {
    var rest = tape;
    while (rest.len != 0) {
        const node = rest[1..][0..rest[0]];
        for (node[1..]) |*child| {
            if (child.* >= hashes.items.len) return error.InvalidReference;
            child.* = hashes.items[child.*];
        }
        try hashes.append(gpa, digest(node));
        rest = rest[node.len + 1 ..];
    }
}

/// The tokenizer computes the leaf hash before either parser is timed.
const Token = struct { kind: u8, value: u64 };

extern fn next_token(cursor: *[*]const u8, previous: c_int, kind: *c_int) c_int;

fn makeToken(kind: u8, span: []const u8) Token {
    var leaf = Blake3.init(.{});
    leaf.update(&.{ 0, kind });
    leaf.update(span);
    var value: u64 = undefined;
    leaf.final(std.mem.asBytes(&value));
    return .{ .kind = kind, .value = value };
}

// SQLite accepts an unterminated block comment at EOF. Discard trailing
// trivia so such a comment cannot swallow the next script.
fn tokenize(gpa: Allocator, tokens: *ArrayList(Token), sql: [:0]const u8) !usize {
    var cursor: [*]const u8 = sql.ptr;
    var kind: c_int = 0;
    var end: usize = 0;
    while (true) {
        const n = next_token(&cursor, kind, &kind);
        if (n < 0) return 0;
        if (n == 0) break;
        end = @intFromPtr(cursor) - @intFromPtr(sql.ptr);
        const len: usize = @intCast(n);
        try tokens.append(gpa, makeToken(@intCast(kind), (cursor - len)[0..len]));
    }
    return end;
}

fn parse(
    comptime deferred: bool,
    parser: anytype,
    tokens: []const Token,
) !void {
    for (tokens, 0..) |token, i| {
        const value = if (deferred) i else token.value;
        try parser.parse(@fromBackingInt(@intCast(token.kind)), value);
    }
    try parser.finalize();
}

fn accepts(parser: anytype, sink: *Sink(true), tokens: []const Token) !bool {
    defer parser.reset();
    sink.clear(tokens.len);
    parse(true, parser, tokens) catch |err| switch (err) {
        error.InvalidSql => return false,
        else => return err,
    };
    return sink.accepted;
}

fn corpus(init: Init) ![]Token {
    const gpa = init.gpa;
    const scripts = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        "scripts",
        gpa,
        .unlimited,
    );
    defer gpa.free(scripts);
    var sink: Sink(true) = .{ .gpa = gpa };
    defer sink.words.deinit(gpa);
    var before: OldDeferred = undefined;
    try before.init(gpa, &sink);
    defer before.deinit();
    var after: NewDeferred = undefined;
    try after.init(gpa, &sink);
    defer after.deinit();
    var tokens: ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, scripts, 0);
    var accepted: usize = 0;
    var skipped: usize = 0;
    var brick: ArrayList(u8) = .empty;
    defer brick.deinit(gpa);
    const semi = @backingInt(TokenKind.SEMI);
    while (it.next()) |sql| {
        const start = tokens.items.len;
        const end = try tokenize(gpa, &tokens, sql.ptr[0..sql.len :0]);
        if (end != 0) {
            const terminated = tokens.items[tokens.items.len - 1].kind == semi;
            if (!terminated) try tokens.append(gpa, makeToken(semi, ";"));
            const batch = tokens.items[start..];
            const ok = try accepts(&before, &sink, batch);
            if (ok != try accepts(&after, &sink, batch)) return error.AcceptanceMismatch;
            if (ok) {
                accepted += 1;
                try brick.appendSlice(gpa, sql[0..end]);
                try brick.appendSlice(gpa, if (terminated) "\n" else ";\n");
                continue;
            }
        }
        skipped += 1;
        tokens.shrinkRetainingCapacity(start);
    }
    if (accepted == 0) return error.EmptyCorpus;
    const sql = try brick.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(sql);
    var replay: ArrayList(Token) = .empty;
    defer replay.deinit(gpa);
    if (try tokenize(gpa, &replay, sql) == 0 or
        replay.items.len != tokens.items.len) return error.BrickMismatch;
    for (tokens.items, replay.items) |a, b| {
        if (a.kind != b.kind or a.value != b.value) return error.BrickMismatch;
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = "brick.sql",
        .data = sql,
    });
    print("{d} scripts accepted, {d} skipped, {d} SQL bytes, {d} tokens\n", .{
        accepted, skipped, sql.len, tokens.items.len,
    });
    return replay.toOwnedSlice(gpa);
}

fn measure(
    comptime deferred: bool,
    parser: anytype,
    sink: *Sink(deferred),
    tokens: []const Token,
    io: std.Io,
) !u64 {
    sink.clear(tokens.len);
    const start = std.Io.Timestamp.now(io, .awake);
    try parse(deferred, parser, tokens);
    const ns = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    if (!sink.accepted) return error.NotAccepted;
    return @intCast(ns);
}

fn run(
    comptime deferred: bool,
    init: Init,
    tokens: []const Token,
    hashes: *ArrayList(u64),
) !void {
    const gpa = init.gpa;
    var sink: Sink(deferred) = .{ .gpa = gpa };
    defer sink.words.deinit(gpa);
    var before: if (deferred) OldDeferred else Old = undefined;
    try before.init(gpa, &sink);
    defer before.deinit();
    var after: if (deferred) NewDeferred else New = undefined;
    try after.init(gpa, &sink);
    defer after.deinit();

    // Warm both parsers and grow the shared output buffer outside the samples.
    _ = try measure(deferred, &before, &sink, tokens, init.io);
    const expected = try gpa.dupe(u64, sink.words.items);
    defer gpa.free(expected);
    if (deferred) {
        for (tokens) |token| try hashes.append(gpa, token.value);
        try resolve(sink.words.items, hashes, gpa);
        var root: [32]u8 = undefined;
        Blake3.hash(std.mem.sliceAsBytes(hashes.items), &root, .{});
        print("{d} actions, root {x}\n", .{ hashes.items.len - tokens.len, root });
    } else if (!std.mem.eql(u64, expected, hashes.items[tokens.len..])) {
        return error.HashMismatch;
    }

    _ = try measure(deferred, &after, &sink, tokens, init.io);
    if (!std.mem.eql(u64, expected, sink.words.items)) return error.WarmupMismatch;
    const pairs = if (deferred) 60 else 16;
    var times: [2][pairs]u64 = undefined;
    var ratios: [pairs]f64 = undefined;
    for (0..pairs) |i| {
        for (0..2) |j| {
            const which = (i + j) % 2;
            times[which][i] = if (which == 0)
                try measure(deferred, &before, &sink, tokens, init.io)
            else
                try measure(deferred, &after, &sink, tokens, init.io);
            if (!std.mem.eql(u64, expected, sink.words.items)) {
                return error.ResultMismatch;
            }
        }
        const base: f64 = @floatFromInt(times[0][i]);
        ratios[i] = @as(f64, @floatFromInt(times[1][i])) / base;
    }
    const mode = if (deferred) "Deferred BLAKE3" else "Inline BLAKE3";
    print("{s} ({d} pairs)\n", .{ mode, pairs });
    for (&times, [_][]const u8{ "old", "new" }) |*row, name| {
        std.mem.sort(u64, row, {}, std.sort.asc(u64));
        const median = @as(f64, @floatFromInt(row[pairs / 2 - 1] + row[pairs / 2])) / 2;
        print("  {s} median {d:.3} ms, {d:.2} ns/token\n", .{
            name, median / 1e6, median / @as(f64, @floatFromInt(tokens.len)),
        });
    }
    std.mem.sort(f64, &ratios, {}, std.sort.asc(f64));
    print("  paired change {d:.2}% (middle half {d:.2}% to {d:.2}%)\n", .{
        (ratios[pairs / 2 - 1] + ratios[pairs / 2]) * 50 - 100,
        ratios[pairs / 4] * 100 - 100,
        ratios[pairs * 3 / 4] * 100 - 100,
    });
}

/// Compare both templates on the same token stream and every captured value.
pub fn main(init: Init) !void {
    const tokens = try corpus(init);
    defer init.gpa.free(tokens);
    var hashes: ArrayList(u64) = .empty;
    defer hashes.deinit(init.gpa);
    try run(true, init, tokens, &hashes);
    try run(false, init, tokens, &hashes);
}

const std = @import("std");
const print = std.debug.print;
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const ArrayList = std.ArrayList;
const Init = std.process.Init;
const baseline = @import("old.zig");
const TokenKind = baseline.TokenKind;
const Old = baseline.Parser;
const New = @import("new.zig").Parser;
const OldDeferred = @import("old_deferred.zig").Parser;
const NewDeferred = @import("new_deferred.zig").Parser;
