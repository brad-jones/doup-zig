//! Naming of the branches doup pushes its dependency updates to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ref_name = @import("ref_name.zig");

/// Every branch doup creates starts with this prefix, any branch without it is never touched by doup.
pub const branch_prefix = "doup/";

/// Segments longer than this are truncated, keeping well clear of the 255 byte filename limit most filesystems impose
/// on loose refs.
const max_segment_len = 100;

/// Number of bytes of the SHA-256 digest kept, rendered as twice as many hex chars.
const hash_bytes = 4;

/// The branch a dependency update is pushed to:
///
/// `doup/<plugin>/<next|latest>/<dependency>-<hash>`
///
/// - `<hash>` is a short SHA-256 of the dependency's identity: the plugin's name (so moving a wasm module or bumping a
///   package version keeps the branch), the dependency's name and its registry. It alone keeps distinct dependencies
///   on distinct branches.
/// - `<plugin>` & `<dependency>` are just for humans, sanitised with git's own rules (lossy, which the hash makes safe)
///   and with `/` replaced by `-`.
/// - Every branch is exactly this deep, as git refuses a branch that is the prefix "directory" of another (eg:
///   `doup/go/next/a/b` vs `doup/go/next/a/b/v2`).
///
/// ```zig
/// const branch: UpdateBranch = .{ .plugin = try plugin.name(arena), .dependency = "serde", .latest = true };
/// const name = try branch.allocName(arena); // "doup/cargo/latest/serde-4ef397e7"
/// ```
pub const UpdateBranch = struct {
    /// The plugin's name, as given by `doup_config.DoupRepoPlugin.name`, eg: `cargo`.
    plugin: []const u8,
    /// The dependency's name.
    dependency: []const u8,
    /// The registry the dependency comes from, if not the ecosystem's default.
    registry: ?[]const u8 = null,
    /// Updating to the latest (likely breaking) version rather than the next one, these get a branch of their own.
    latest: bool = false,

    /// The branch name, always one git accepts. Caller owns the result.
    pub fn allocName(self: UpdateBranch, allocator: Allocator) Allocator.Error![]u8 {
        const plugin = try segment(allocator, self.plugin);
        defer allocator.free(plugin);
        const dependency = try segment(allocator, self.dependency);
        defer allocator.free(dependency);
        const kind = if (self.latest) "latest" else "next";
        const hash = identityHash(self.plugin, self.dependency, self.registry);
        return std.fmt.allocPrint(allocator, branch_prefix ++ "{s}/{s}/{s}-{s}", .{ plugin, kind, dependency, &hash });
    }
};

/// Turns `value` into a single, nonempty, valid ref component.
fn segment(allocator: Allocator, value: []const u8) Allocator.Error![]u8 {
    const flat = try allocator.dupe(u8, value);
    defer allocator.free(flat);
    std.mem.replaceScalar(u8, flat, '/', '-');
    // The sanitiser only ever replaces or drops ASCII bytes, so valid UTF-8 in means valid UTF-8 out.
    const sanitized = try ref_name.sanitizePartial(allocator, flat);
    if (sanitized.len <= max_segment_len) return sanitized;
    defer allocator.free(sanitized);
    var end: usize = max_segment_len;
    while (end > 0 and sanitized[end] & 0xc0 == 0x80) end -= 1;
    // Again, as truncating may leave the segment ending in `.` or `.lock`.
    return ref_name.sanitizePartial(allocator, sanitized[0..end]);
}

/// A short, stable hash of a dependency's identity, the parts NUL separated so they can't run into each other.
fn identityHash(plugin: []const u8, dependency: []const u8, registry: ?[]const u8) [hash_bytes * 2]u8 {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    hasher.update(plugin);
    hasher.update(&.{0});
    hasher.update(dependency);
    if (registry) |r| {
        hasher.update(&.{0});
        hasher.update(r);
    }
    const digest = hasher.finalResult();
    return std.fmt.bytesToHex(digest[0..hash_bytes], .lower);
}

const testing = std.testing;

/// The branch name, checked to be one git accepts. Caller owns the result.
fn branch(plugin: []const u8, dependency: []const u8, registry: ?[]const u8, latest: bool) ![]u8 {
    const name = try (UpdateBranch{ .plugin = plugin, .dependency = dependency, .registry = registry, .latest = latest }).allocName(testing.allocator);
    if (!ref_name.isValidBranch(name)) {
        std.log.warn("'{s}' is not a valid branch name", .{name});
        return error.TestUnexpectedResult;
    }
    return name;
}

fn expectBranch(expected: []const u8, plugin: []const u8, dependency: []const u8, registry: ?[]const u8, latest: bool) !void {
    const name = try branch(plugin, dependency, registry, latest);
    defer testing.allocator.free(name);
    try testing.expectEqualStrings(expected, name);
}

fn expectDistinct(a: [4]?[]const u8, b: [4]?[]const u8) !void {
    const first = try branch(a[0].?, a[1].?, a[2], a[3] != null);
    defer testing.allocator.free(first);
    const second = try branch(b[0].?, b[1].?, b[2], b[3] != null);
    defer testing.allocator.free(second);
    try testing.expect(!std.mem.eql(u8, first, second));
}

// The same names the Rust crate gives, so branches made by either are found by both.
test "names the branch after the plugin and dependency" {
    try expectBranch("doup/cargo/next/anyhow-dd405dc2", "cargo", "anyhow", null, false);
    try expectBranch("doup/cargo/latest/anyhow-47f1ac8f", "cargo", "anyhow", "https://my.registry/index", true);
    try expectBranch("doup/cargo/latest/serde-4ef397e7", "cargo", "serde", null, true);
}

test "next and latest differ only by kind" {
    const next = try branch("cargo", "serde", null, false);
    defer testing.allocator.free(next);
    const latest = try branch("cargo", "serde", null, true);
    defer testing.allocator.free(latest);
    const replaced = try std.mem.replaceOwned(u8, testing.allocator, next, "/next/", "/latest/");
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings(latest, replaced);
}

test "every part of the identity changes the hash" {
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "cargo", "serde", null },
        .{ "npm", "serde", null },
        .{ "cargo", "serde_json", null },
        .{ "cargo", "serde", "" },
        .{ "cargo", "serde", "https://my.registry/index" },
    };
    var hashes: [cases.len][hash_bytes * 2]u8 = undefined;
    for (cases, &hashes) |case, *hash| hash.* = identityHash(case[0], case[1], case[2]);
    for (hashes, 0..) |a, i| for (hashes[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "distinguishes names that look alike" {
    try expectDistinct(.{ "npm", "a/b", null, null }, .{ "npm", "a-b", null, null });
    try expectDistinct(.{ "npm", "a b", null, null }, .{ "npm", "a~b", null, null });
    try expectDistinct(.{ "ns:pkg", "a", null, null }, .{ "ns-pkg", "a", null, null });
    try expectDistinct(.{ "cargo", "foo_latest", null, null }, .{ "cargo", "foo", null, "latest" });
}

test "never nests branches" {
    for ([_]struct { []const u8, bool }{ .{ "github.com/foo/bar", false }, .{ "github.com/foo/bar/v2", true } }) |case| {
        const name = try branch("go", case[0], null, case[1]);
        defer testing.allocator.free(name);
        try testing.expectEqual(3, std.mem.count(u8, name, "/"));
    }
}

test "sanitises every segment" {
    for ([_][]const u8{ "ns:pkg", "..", ".hidden", "trailing.", "x.lock", "a..b", "@", "@{u}", "*", "", "/", "a\\b", "ü?" }) |value| {
        testing.allocator.free(try branch(value, value, value, true));
    }
}

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime var out: [s.len * n]u8 = undefined;
    inline for (0..n) |i| out[i * s.len ..][0..s.len].* = s[0..s.len].*;
    const final = out;
    return &final;
}

test "truncates long segments" {
    const long = repeat("ü", 200);
    const name = try branch(long, long, null, false);
    defer testing.allocator.free(name);
    var segments = std.mem.splitScalar(u8, name, '/');
    _ = segments.next();
    try testing.expect(segments.next().?.len <= max_segment_len);
    _ = segments.next();
    try testing.expect(segments.next().?.len <= max_segment_len + 1 + hash_bytes * 2);

    // Truncating right after a `.` must not leave an invalid segment behind.
    const dotted = repeat("a", max_segment_len - 1) ++ "." ++ repeat("b", 10);
    testing.allocator.free(try branch(dotted, dotted, null, false));
}
