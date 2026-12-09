//! What `origin` says about its default branch & its branches, read from `git ls-remote --symref`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What `origin` says about its default branch and, optionally, one other branch.
pub const RemoteTips = struct {
    /// The short name of the branch `origin`'s `HEAD` points at.
    default_branch: []const u8,
    /// The full hex id of the commit at the tip of the default branch.
    default_tip: []const u8,
    /// The full hex id of the commit at the tip of the requested branch, when it exists.
    branch_tip: ?[]const u8 = null,
};

/// What `origin` says about its default branch and every one of its branches, all from one request.
/// Owns its memory, free it with `deinit`.
pub const RemoteHeads = struct {
    /// The short name of the branch `origin`'s `HEAD` points at.
    default_branch: []const u8,
    /// The full hex id of the commit at the tip of the default branch.
    default_tip: []const u8,
    /// Every branch, the default branch included, sorted by name.
    heads: []const Head,

    pub const Head = struct {
        /// The branch's short name, eg: `main`.
        name: []const u8,
        /// The full hex id of the commit at its tip.
        tip: []const u8,
    };

    pub fn deinit(self: RemoteHeads, allocator: Allocator) void {
        allocator.free(self.default_branch);
        allocator.free(self.default_tip);
        for (self.heads) |head| {
            allocator.free(head.name);
            allocator.free(head.tip);
        }
        allocator.free(self.heads);
    }

    /// The tip of `branch`, if `origin` has it.
    pub fn tipOf(self: RemoteHeads, branch: []const u8) ?[]const u8 {
        const index = std.sort.binarySearch(Head, self.heads, branch, struct {
            fn order(name: []const u8, head: Head) std.math.Order {
                return std.mem.order(u8, name, head.name);
            }
        }.order) orelse return null;
        return self.heads[index].tip;
    }

    /// These heads narrowed down to the default branch & `branch`. Borrows from `self`.
    pub fn tips(self: RemoteHeads, branch: ?[]const u8) RemoteTips {
        return .{
            .default_branch = self.default_branch,
            .default_tip = self.default_tip,
            .branch_tip = if (branch) |b| self.tipOf(b) else null,
        };
    }

    /// Reads `git ls-remote --symref origin HEAD <branch patterns>...` output, `null` when `HEAD` does not point at a
    /// branch with a commit. Everything is copied.
    pub fn parse(allocator: Allocator, stdout: []const u8) Allocator.Error!?RemoteHeads {
        var default_branch: ?[]const u8 = null;
        var default_tip: ?[]const u8 = null;
        var heads: std.ArrayList(Head) = .empty;
        defer heads.deinit(allocator);

        var lines = std.mem.splitScalar(u8, stdout, '\n');
        while (lines.next()) |raw| {
            const value, const name = std.mem.cutScalar(u8, std.mem.trimEnd(u8, raw, " \t\r"), '\t') orelse continue;
            if (std.mem.cutPrefix(u8, value, "ref: ")) |target| {
                if (std.mem.eql(u8, name, "HEAD")) default_branch = std.mem.cutPrefix(u8, target, "refs/heads/");
            } else if (std.mem.eql(u8, name, "HEAD")) {
                default_tip = value;
            } else if (std.mem.cutPrefix(u8, name, "refs/heads/")) |branch| {
                try heads.append(allocator, .{ .name = branch, .tip = value });
            }
        }
        std.mem.sort(Head, heads.items, {}, struct {
            fn lessThan(_: void, a: Head, b: Head) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);

        const branch = default_branch orelse return null;
        const tip = default_tip orelse return null;
        return try dupe(allocator, .{ .default_branch = branch, .default_tip = tip, .heads = heads.items });
    }
};

fn dupe(allocator: Allocator, heads: RemoteHeads) Allocator.Error!RemoteHeads {
    const default_branch = try allocator.dupe(u8, heads.default_branch);
    errdefer allocator.free(default_branch);
    const default_tip = try allocator.dupe(u8, heads.default_tip);
    errdefer allocator.free(default_tip);
    const copies = try allocator.alloc(RemoteHeads.Head, heads.heads.len);
    var filled: usize = 0;
    errdefer {
        for (copies[0..filled]) |head| {
            allocator.free(head.name);
            allocator.free(head.tip);
        }
        allocator.free(copies);
    }
    for (heads.heads, copies) |head, *copy| {
        const name = try allocator.dupe(u8, head.name);
        errdefer allocator.free(name);
        copy.* = .{ .name = name, .tip = try allocator.dupe(u8, head.tip) };
        filled += 1;
    }
    return .{ .default_branch = default_branch, .default_tip = default_tip, .heads = copies };
}

const testing = std.testing;

test "parses remote tips" {
    const stdout = "ref: refs/heads/main\tHEAD\n1111\tHEAD\n2222\trefs/heads/x/HEAD\n3333\trefs/heads/x\r\n";
    const heads = (try RemoteHeads.parse(testing.allocator, stdout)).?;
    defer heads.deinit(testing.allocator);
    const tips = heads.tips("x");
    try testing.expectEqualStrings("main", tips.default_branch);
    try testing.expectEqualStrings("1111", tips.default_tip);
    try testing.expectEqualStrings("3333", tips.branch_tip.?);
    try testing.expectEqual(null, heads.tips("y").branch_tip);
    try testing.expectEqual(null, heads.tips(null).branch_tip);
}

test "a detached or unborn HEAD has no default branch" {
    try testing.expectEqual(null, try RemoteHeads.parse(testing.allocator, "1111\tHEAD\n"));
    try testing.expectEqual(null, try RemoteHeads.parse(testing.allocator, "ref: refs/heads/main\tHEAD\n"));
    try testing.expectEqual(null, try RemoteHeads.parse(testing.allocator, "1111\trefs/heads/main\n"));
}

test "parses remote heads sorted by name" {
    const stdout = "ref: refs/heads/main\tHEAD\n1111\tHEAD\n1111\trefs/heads/main\n3333\trefs/heads/doup/x\r\n";
    const heads = (try RemoteHeads.parse(testing.allocator, stdout)).?;
    defer heads.deinit(testing.allocator);
    try testing.expectEqual(2, heads.heads.len);
    try testing.expectEqualStrings("doup/x", heads.heads[0].name);
    try testing.expectEqualStrings("main", heads.heads[1].name);
    try testing.expectEqualStrings("3333", heads.tipOf("doup/x").?);
    try testing.expectEqual(null, heads.tipOf("nope"));
}

test "parse does not leak on out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            const heads = (try RemoteHeads.parse(allocator, "ref: refs/heads/main\tHEAD\n1\tHEAD\n1\trefs/heads/main\n2\trefs/heads/b\n")).?;
            heads.deinit(allocator);
        }
    }.run, .{});
}
