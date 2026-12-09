//! Convert environment variables into a nested JSON value, the same way .NET's configuration reads them: the prefix
//! and a single `_`, then a path whose segments are separated by `__`.
//!
//! Examples (prefix = "APP"):
//!   APP_GIT_BACKEND=x       -> {"git_backend":"x"}
//!   APP_FOO__BAR=baz        -> {"foo":{"bar":"baz"}}
//!   APP_LIST__0=a           -> {"list":["a"]}
//!   APP_LIST__1__KEY_PATH=x -> {"list":[null,{"key_path":"x"}]}
//!
//! A single `_` is always part of a key, so keys may contain `_` at any depth.
//!
//! Limitations:
//! - Values are always strings; schemas accept numeric strings wherever they take a number.
//! - Names are lowercased, so fields containing capitals can't be targeted.
//! - Every var sharing the prefix becomes a key, and the schemas reject keys they don't know
//!   (other than in `with` config), so eg: `DOUP_BOT_LOG` fails validation.
//! - A segment that is empty, or starts or ends with `_`, is an error rather than being guessed at,
//!   eg: `APP__X` (the old form of `APP_X`), `APP_X___Y` or `APP_X__`.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;

/// Numeric segments above this are treated as plain object keys, so a stray `FOO_999999999=x` can't make us
/// allocate a gigantic array.
pub const max_array_index = 65_535;

/// The separator between path segments.
const separator = "__";

const Segment = union(enum) {
    key: []const u8,
    index: usize,
};

/// Builds a value from the vars in `env` starting with `<prefix>_`, then, if given, merges vars starting with
/// `<scope>_` over the top, eg: prefix `DOUP_REPO` with scope `DOUP_REPO_0`.
///
/// Vars that look like a scope (`<prefix>_<n>_...`) are left out of the prefix layer, as no config's top-level key is
/// a number; this frees `<prefix>_<n>` up for use as a scope.
///
/// Everything is allocated with `arena`, nothing is freed individually.
pub fn layeredValue(
    arena: Allocator,
    env: *const Environ.Map,
    prefix: []const u8,
    scope: ?[]const u8,
    diag: ?*Diagnostics,
) errors.Error!json.Value {
    const needle = try needleFor(arena, prefix);
    var base: std.ArrayList(usize) = .empty;
    for (env.keys(), 0..) |name, i| {
        if (std.mem.startsWith(u8, name, needle) and isScoped(name[needle.len..])) continue;
        try base.append(arena, i);
    }
    var result = try valueOf(arena, env, base.items, prefix, diag);
    if (scope) |s| {
        var all: std.ArrayList(usize) = .empty;
        for (0..env.keys().len) |i| try all.append(arena, i);
        try merge(arena, &result, try valueOf(arena, env, all.items, s, diag));
    }
    return result;
}

/// Same as `layeredValue`, without a scope.
pub fn value(arena: Allocator, env: *const Environ.Map, prefix: []const u8, diag: ?*Diagnostics) errors.Error!json.Value {
    var all: std.ArrayList(usize) = .empty;
    for (0..env.keys().len) |i| try all.append(arena, i);
    return valueOf(arena, env, all.items, prefix, diag);
}

fn needleFor(arena: Allocator, prefix: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}_", .{std.mem.trimEnd(u8, prefix, "_")});
}

/// Whether `rest` (what follows `<prefix>_`) is `<n>` or starts `<n>_`, eg: `0_PLATFORM__USE`.
fn isScoped(rest: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, rest, '_') orelse rest.len;
    return end > 0 and allDigits(rest[0..end]);
}

fn allDigits(text: []const u8) bool {
    for (text) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

/// Builds the value of the vars at `indexes` of `env` that start with `<prefix>_`.
fn valueOf(
    arena: Allocator,
    env: *const Environ.Map,
    indexes: []const usize,
    prefix: []const u8,
    diag: ?*Diagnostics,
) errors.Error!json.Value {
    const needle = try needleFor(arena, prefix);
    const names = env.keys();
    const values = env.values();

    // Sort so output is deterministic (env order is arbitrary).
    var matched: std.ArrayList(usize) = .empty;
    for (indexes) |i| if (std.mem.startsWith(u8, names[i], needle)) try matched.append(arena, i);
    std.mem.sort(usize, matched.items, names, struct {
        fn lessThan(keys: [][]const u8, a: usize, b: usize) bool {
            return std.mem.lessThan(u8, keys[a], keys[b]);
        }
    }.lessThan);

    var root: json.Value = .null;
    for (matched.items) |i| {
        const path = try parsePath(arena, names[i][needle.len..]) orelse
            return errors.fail(diag, error.InvalidEnvVar, .{ .env_var = .{ .name = names[i] } });
        try insert(arena, &root, path, .{ .string = try arena.dupe(u8, values[i]) });
    }
    if (root == .null) root = .{ .object = .empty };
    return root;
}

/// Splits `text` (what follows `<prefix>_`) into segments, or `null` if any is invalid.
fn parsePath(arena: Allocator, text: []const u8) Allocator.Error!?[]const Segment {
    var segments: std.ArrayList(Segment) = .empty;
    var it = std.mem.splitSequence(u8, text, separator);
    while (it.next()) |part| {
        if (part.len == 0 or part[0] == '_' or part[part.len - 1] == '_') return null;
        if (allDigits(part)) {
            if (std.fmt.parseInt(usize, part, 10)) |index| {
                if (index <= max_array_index) {
                    try segments.append(arena, .{ .index = index });
                    continue;
                }
            } else |_| {}
        }
        try segments.append(arena, .{ .key = try std.ascii.allocLowerString(arena, part) });
    }
    return segments.items;
}

/// Recursively walks `path`, creating objects/arrays as needed. If the existing node has the wrong shape (eg: a
/// string where an object is needed), it is replaced; since vars are processed in sorted order, the result is
/// deterministic.
fn insert(arena: Allocator, node: *json.Value, path: []const Segment, leaf: json.Value) Allocator.Error!void {
    if (path.len == 0) {
        node.* = leaf;
        return;
    }
    switch (path[0]) {
        .key => |key| {
            if (node.* != .object) node.* = .{ .object = .empty };
            const entry = try node.object.getOrPut(arena, key);
            if (!entry.found_existing) entry.value_ptr.* = .null;
            try insert(arena, entry.value_ptr, path[1..], leaf);
        },
        .index => |index| {
            if (node.* != .array) node.* = .{ .array = .init(arena) };
            while (node.array.items.len <= index) try node.array.append(.null);
            try insert(arena, &node.array.items[index], path[1..], leaf);
        },
    }
}

/// Overlays `over` onto `base`. Objects merge by key and arrays by index; a `null` in `over` means "no override"
/// (sparse array padding), anything else replaces.
pub fn merge(arena: Allocator, base: *json.Value, over: json.Value) Allocator.Error!void {
    switch (over) {
        .null => {},
        .object => |entries| if (base.* == .object) {
            var it = entries.iterator();
            while (it.next()) |entry| {
                const slot = try base.object.getOrPut(arena, entry.key_ptr.*);
                if (slot.found_existing) {
                    try merge(arena, slot.value_ptr, entry.value_ptr.*);
                } else {
                    slot.value_ptr.* = entry.value_ptr.*;
                }
            }
        } else {
            base.* = over;
        },
        .array => |items| if (base.* == .array) {
            for (items.items, 0..) |item, i| {
                if (i < base.array.items.len) {
                    try merge(arena, &base.array.items[i], item);
                } else {
                    try base.array.append(item);
                }
            }
        } else {
            base.* = over;
        },
        else => base.* = over,
    }
}

const testing = std.testing;

/// Parses `text` as JSON & checks it equals `actual`.
pub fn expectJson(expected: []const u8, actual: json.Value) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const want = try json.parseFromSliceLeaky(json.Value, arena.allocator(), expected, .{});
    const want_text = try json.Stringify.valueAlloc(arena.allocator(), want, .{});
    const got_text = try json.Stringify.valueAlloc(arena.allocator(), actual, .{});
    try testing.expectEqualStrings(want_text, got_text);
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    env: Environ.Map,

    fn init(pairs: []const [2][]const u8) !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.* = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator) };
        for (pairs) |pair| try self.env.put(pair[0], pair[1]);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn run(self: *Fixture, prefix: []const u8) !json.Value {
        return value(self.arena.allocator(), &self.env, prefix, null);
    }

    fn layered(self: *Fixture, prefix: []const u8, scope: ?[]const u8) !json.Value {
        return layeredValue(self.arena.allocator(), &self.env, prefix, scope, null);
    }
};

test "nested objects" {
    const f = try Fixture.init(&.{.{ "APP_FOO__BAR", "baz" }});
    defer f.deinit();
    try expectJson("{\"foo\":{\"bar\":\"baz\"}}", try f.run("APP"));
}

test "single underscores are part of the key at any depth" {
    const f = try Fixture.init(&.{ .{ "APP_GIT_BACKEND", "grit" }, .{ "APP_REPOS__0__AUTH__KEY_PATH", "/k" } });
    defer f.deinit();
    try expectJson("{\"git_backend\":\"grit\",\"repos\":[{\"auth\":{\"key_path\":\"/k\"}}]}", try f.run("APP"));
}

test "arrays and deep nesting" {
    const f = try Fixture.init(&.{
        .{ "APP_LIST__0", "a" },
        .{ "APP_LIST__1", "b" },
        .{ "APP_A__B__C__D__E", "deep" },
        .{ "APP_USERS__0__NAME", "x" },
        .{ "APP_USERS__0__TAGS__0", "t" },
    });
    defer f.deinit();
    try expectJson(
        "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":\"deep\"}}}},\"list\":[\"a\",\"b\"],\"users\":[{\"name\":\"x\",\"tags\":[\"t\"]}]}",
        try f.run("APP"),
    );
}

test "prefix filters" {
    const f = try Fixture.init(&.{ .{ "APP_X", "1" }, .{ "OTHER_Y", "2" }, .{ "APPLE_Z", "3" }, .{ "DOUPBOT_X", "1" } });
    defer f.deinit();
    try expectJson("{\"x\":\"1\"}", try f.run("APP"));
    try expectJson("{}", try f.run("DOUP"));
}

test "invalid segments are rejected" {
    for ([_][]const u8{ "APP__GIT_BACKEND", "APP_X___Y", "APP_X____Y", "APP_X__", "APP_X_", "APP_" }) |name| {
        const f = try Fixture.init(&.{.{ name, "v" }});
        defer f.deinit();
        var diag: Diagnostics = .init(testing.allocator);
        defer diag.deinit();
        try testing.expectError(error.InvalidEnvVar, value(f.arena.allocator(), &f.env, "APP", &diag));
        try testing.expectEqualStrings(name, diag.detail.env_var.name);
    }
}

test "top level array" {
    const f = try Fixture.init(&.{.{ "FOO_0", "bar" }});
    defer f.deinit();
    try expectJson("[\"bar\"]", try f.run("FOO"));
}

test "indexes above the max are keys" {
    const f = try Fixture.init(&.{ .{ "APP_HUGE__65536", "x" }, .{ "APP_MAX__65535", "y" } });
    defer f.deinit();
    const v = try f.run("APP");
    try expectJson("{\"65536\":\"x\"}", v.object.get("huge").?);
    try testing.expectEqual(max_array_index + 1, v.object.get("max").?.array.items.len);
}

test "signed numbers are keys" {
    const f = try Fixture.init(&.{.{ "APP_LIST__+1", "x" }});
    defer f.deinit();
    try expectJson("{\"list\":{\"+1\":\"x\"}}", try f.run("APP"));
}

test "conflicting paths resolve the same whatever the env order" {
    const vars = [_][2][]const u8{ .{ "APP_A", "x" }, .{ "APP_A__B", "y" }, .{ "APP_L__0", "z" }, .{ "APP_L__K", "w" } };
    const expected = "{\"a\":{\"b\":\"y\"},\"l\":{\"k\":\"w\"}}";
    const f = try Fixture.init(&vars);
    defer f.deinit();
    try expectJson(expected, try f.run("APP"));

    var reversed = vars;
    std.mem.reverse([2][]const u8, &reversed);
    const r = try Fixture.init(&reversed);
    defer r.deinit();
    try expectJson(expected, try r.run("APP"));
}

test "no matches gives an empty object" {
    const f = try Fixture.init(&.{.{ "A", "1" }});
    defer f.deinit();
    try expectJson("{}", try f.run("NOPE"));
}

test "layered without a scope skips scoped vars" {
    const f = try Fixture.init(&.{ .{ "APP_X", "1" }, .{ "APP_0_X", "2" }, .{ "APP_0__Y", "3" }, .{ "APP_0", "4" } });
    defer f.deinit();
    try expectJson("{\"x\":\"1\"}", try f.layered("APP", null));
}

test "layered with only scoped vars is an object" {
    const f = try Fixture.init(&.{.{ "APP_0_X", "1" }});
    defer f.deinit();
    try expectJson("{}", try f.layered("APP", "APP_1"));
}

test "layered scope wins over the prefix" {
    const f = try Fixture.init(&.{ .{ "APP_X", "1" }, .{ "APP_Y", "y" }, .{ "APP_0_X", "2" } });
    defer f.deinit();
    try expectJson("{\"x\":\"2\",\"y\":\"y\"}", try f.layered("APP", "APP_0"));
}

test "layered scope ignores other scopes" {
    const f = try Fixture.init(&.{ .{ "APP_X", "1" }, .{ "APP_10_X", "2" } });
    defer f.deinit();
    try expectJson("{\"x\":\"1\"}", try f.layered("APP", "APP_1"));
}

test "layered scope supports nesting" {
    const f = try Fixture.init(&.{.{ "APP_0_LIST__0__SOME_KEY", "v" }});
    defer f.deinit();
    try expectJson("{\"list\":[{\"some_key\":\"v\"}]}", try f.layered("APP", "APP_0"));
}

test "layered scope rejects the old double underscore form" {
    const f = try Fixture.init(&.{.{ "APP_0__LIST__0__USE", "v" }});
    defer f.deinit();
    try testing.expectError(error.InvalidEnvVar, f.layered("APP", "APP_0"));
}

fn testMerge(base: []const u8, over: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var b = try json.parseFromSliceLeaky(json.Value, arena.allocator(), base, .{});
    try merge(arena.allocator(), &b, try json.parseFromSliceLeaky(json.Value, arena.allocator(), over, .{}));
    try expectJson(expected, b);
}

test "merge overlays object keys" {
    try testMerge(
        "{\"a\":\"1\",\"b\":{\"c\":\"2\",\"d\":\"3\"}}",
        "{\"b\":{\"c\":\"9\"},\"e\":\"4\"}",
        "{\"a\":\"1\",\"b\":{\"c\":\"9\",\"d\":\"3\"},\"e\":\"4\"}",
    );
}

test "merge overlays arrays by index and appends" {
    try testMerge(
        "{\"l\":[{\"x\":\"1\"},{\"x\":\"2\"}]}",
        "{\"l\":[null,{\"x\":\"9\"},{\"x\":\"3\"}]}",
        "{\"l\":[{\"x\":\"1\"},{\"x\":\"9\"},{\"x\":\"3\"}]}",
    );
}

test "merge null does not override" {
    try testMerge("{\"a\":\"1\"}", "{\"a\":null}", "{\"a\":\"1\"}");
}

test "merge replaces on a shape mismatch" {
    try testMerge("{\"a\":{\"b\":\"1\"}}", "{\"a\":\"x\"}", "{\"a\":\"x\"}");
}
