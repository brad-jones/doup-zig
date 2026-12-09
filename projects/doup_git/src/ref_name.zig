//! git's rules for branch names (`git check-ref-format --branch`), and making any text into a valid part of one.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Whether git accepts `branch` as a branch name, like `git check-ref-format --branch <branch>`: `refs/heads/<branch>`
/// must be a valid ref name (see `git help check-ref-format`), `branch` must not start with `-` & must not be `HEAD`.
pub fn isValidBranch(branch: []const u8) bool {
    if (branch.len == 0 or branch[0] == '-' or std.mem.eql(u8, branch, "HEAD")) return false;
    var components = std.mem.splitScalar(u8, branch, '/');
    while (components.next()) |component| if (!isValidComponent(component)) return false;
    return branch[branch.len - 1] != '.';
}

fn isValidComponent(component: []const u8) bool {
    if (component.len == 0 or component[0] == '.' or std.mem.endsWith(u8, component, ".lock")) return false;
    var previous: u8 = 0;
    for (component) |c| {
        switch (c) {
            0...0x20, 0x7f, ':', '?', '[', '\\', '^', '~', '*' => return false,
            '.' => if (previous == '.') return false,
            '{' => if (previous == '@') return false,
            else => {},
        }
        previous = c;
    }
    return true;
}

/// Makes `input` into a nonempty, valid partial ref name, replacing (or dropping) whatever git would refuse: a port of
/// gitoxide's `gix_validate::reference::name_partial_or_sanitize` (v0.13.2), so the result is byte for byte the same.
/// Lossy, eg: `a b` & `a~b` both give `a-b`. Caller owns the result.
pub fn sanitizePartial(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(allocator, @max(input.len, 1));
    errdefer out.deinit(allocator);

    var previous: u8 = 0;
    var component_start: usize = 0;
    var component_end: usize = 0;
    for (input, 0..) |byte, pos| {
        switch (byte) {
            '\\', '^', ':', '[', '?', ' ', '~', 0...0x1f, 0x7f, '*' => out.appendAssumeCapacity('-'),
            '.' => if (previous == '.') {} else if (previous == '/') out.appendAssumeCapacity('-') else {
                appendOther(&out, input, byte, pos, &component_start, &component_end);
            },
            '{' => if (previous == '@') out.appendAssumeCapacity('-') else {
                appendOther(&out, input, byte, pos, &component_start, &component_end);
            },
            '/' => if (previous == '/') {} else appendOther(&out, input, byte, pos, &component_start, &component_end),
            else => appendOther(&out, input, byte, pos, &component_start, &component_end),
        }
        previous = byte;
    }

    while (out.items.len > 0 and out.items[out.items.len - 1] == '/') _ = out.pop();
    while (out.items.len > 0 and out.items[0] == '/') _ = out.orderedRemove(0);
    if (out.items.len > 0 and out.items[0] == '.') out.items[0] = '-';
    if (out.items.len > 0 and out.items[out.items.len - 1] == '.') out.items[out.items.len - 1] = '-';
    // `@` alone is shorthand for `HEAD`, so is replaced too, & an empty name becomes `-`.
    if (std.mem.eql(u8, out.items, "@")) out.items[0] = '-';
    if (out.items.len == 0) out.appendAssumeCapacity('-');
    return out.toOwnedSlice(allocator);
}

/// The catch-all arm of gitoxide's sanitiser: keeps the byte, stripping `.lock` suffixes at the end of components.
fn appendOther(out: *std.ArrayList(u8), input: []const u8, byte: u8, pos: usize, component_start: *usize, component_end: *usize) void {
    if (byte == '/') {
        component_start.* = component_end.*;
        component_end.* = pos;
        if (std.mem.endsWith(u8, input[component_start.*..component_end.*], ".lock")) stripLockSuffixes(out);
    }
    out.appendAssumeCapacity(if (pos == 0 and byte == '.') '-' else byte);
    if (pos == input.len - 1 and std.mem.endsWith(u8, input[component_end.* + 1 ..], ".lock")) stripLockSuffixes(out);
}

fn stripLockSuffixes(out: *std.ArrayList(u8)) void {
    while (std.mem.endsWith(u8, out.items, ".lock")) out.shrinkRetainingCapacity(out.items.len - ".lock".len);
}

const testing = std.testing;

test "isValidBranch follows git's rules" {
    for ([_][]const u8{ "main", "doup/cargo/next/serde-4ef397e7", "a.b", "@", "a@b", "ü", "x/y.z" }) |name| {
        try testing.expect(isValidBranch(name));
    }
    for ([_][]const u8{
        "",     " ",      "-x",       "HEAD",  "a..b", ".a",  "a/.b", "a.",  "a/",  "/a",
        "a//b", "a.lock", "a.lock/b", "a b",   "a~b",  "a^b", "a:b",  "a?b", "a[b", "a\\b",
        "a*b",  "a@{b",   "a\x01",    "a\x7f",
    }) |name| {
        try testing.expect(!isValidBranch(name));
    }
}

// Every input, checked against the real `git check-ref-format --branch`, run outside any repo so it doesn't expand
// `@{-1}` & the like.
test "isValidBranch agrees with git" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const inputs = [_][]const u8{
        "main",         "a.b",      "@",        "a@b",
        "ü",
        "-x",           "HEAD",     "a..b",     ".a",
        "a/.b",         "a.",       "a/",       "a//b",
        "a.lock",       "a.lock/b", "a b",      "a~b",
        "a^b",          "a:b",      "a?b",      "a[b",
        "a\\b",         "a*b",      "a@{b",     "a/HEAD",
        "refs/heads/x", "@{-1}x",   "a.lock.b",
    };
    for (inputs) |input| {
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "git", "check-ref-format", "--branch", input },
            .cwd = .{ .path = "/" },
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        if (isValidBranch(input) != result.term.success()) {
            std.debug.print("'{s}': isValidBranch={} git={}\n", .{ input, isValidBranch(input), result.term.success() });
            return error.TestUnexpectedResult;
        }
    }
}

fn expectSanitized(expected: []const u8, input: []const u8) !void {
    const out = try sanitizePartial(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

test "sanitizePartial matches gitoxide" {
    try expectSanitized("serde", "serde");
    try expectSanitized("ns-pkg", "ns:pkg");
    try expectSanitized("-", "..");
    try expectSanitized("-hidden", ".hidden");
    try expectSanitized("trailing-", "trailing.");
    try expectSanitized("x", "x.lock");
    try expectSanitized("a.b", "a..b");
    try expectSanitized("-", "@");
    try expectSanitized("@-u}", "@{u}");
    try expectSanitized("-", "*");
    try expectSanitized("-", "");
    try expectSanitized("-", "/");
    try expectSanitized("a-b", "a\\b");
    try expectSanitized("ü-", "ü?");
    try expectSanitized("a/b", "/a//b/");
    try expectSanitized("a/-b", "a/.b");
    try expectSanitized("x/y", "x.lock/y");
    try expectSanitized("x", "x.lock.lock");
}

test "sanitizePartial always gives a valid branch part" {
    for ([_][]const u8{ "ns:pkg", "..", ".hidden", "trailing.", "x.lock", "a..b", "@", "@{u}", "*", "", "/", "a\\b", "ü?", "a/.lock", "...lock" }) |value| {
        const out = try sanitizePartial(testing.allocator, value);
        defer testing.allocator.free(out);
        const branch = try std.mem.concat(testing.allocator, u8, &.{ "doup/", out });
        defer testing.allocator.free(branch);
        if (!isValidBranch(branch)) {
            std.debug.print("'{s}' => '{s}'\n", .{ value, branch });
            return error.TestUnexpectedResult;
        }
    }
}
