//! A commit read from a clone, as returned by `ClonedRepo.branchCommits`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Parsed from the raw commit object, so `isMerge` reflects the parents the commit really has, even when it sits on a
/// shallow boundary and its parents were never fetched.
///
/// Text is kept exactly as stored, so may not be valid UTF-8 (eg: a commit with an `encoding` header).
pub const GitCommit = struct {
    /// The commit's full hex object id.
    id: []const u8,
    /// The author's name, like `git show -s --format=%an`.
    author_name: []const u8,
    /// The author's email address, like `git show -s --format=%ae`.
    author_email: []const u8,
    /// The full commit message (subject and body) exactly as stored, like `git show -s --format=%B`.
    message: []const u8,
    /// The full hex ids of the commit's parents, in order, like `git show -s --format=%P`. Read from the commit
    /// object itself, so they are listed even when they were never fetched.
    parents: []const []const u8,

    /// Whether the commit has more than one parent.
    pub fn isMerge(self: GitCommit) bool {
        return self.parents.len > 1;
    }

    /// Parses the raw bytes of commit object `id`: its headers, a blank line, then its message.
    /// Everything is copied, free it with `deinit`.
    pub fn parse(allocator: Allocator, id: []const u8, raw: []const u8) error{ InvalidCommit, OutOfMemory }!GitCommit {
        const headers, const message = std.mem.cut(u8, raw, "\n\n") orelse .{ raw, "" };

        var parents: std.ArrayList([]const u8) = .empty;
        defer parents.deinit(allocator);
        var author: ?[]const u8 = null;
        // Continuation lines of multi-line headers (eg: `gpgsig`) start with a space, so never match.
        var lines = std.mem.splitScalar(u8, headers, '\n');
        while (lines.next()) |line| {
            if (std.mem.cutPrefix(u8, line, "parent ")) |parent| {
                try parents.append(allocator, std.mem.trim(u8, parent, &std.ascii.whitespace));
            } else if (std.mem.cutPrefix(u8, line, "author ")) |ident| {
                if (author == null) author = ident;
            }
        }
        const name, const email = splitIdent(author orelse return error.InvalidCommit) orelse return error.InvalidCommit;
        return dupeCommit(allocator, .{ .id = id, .author_name = name, .author_email = email, .message = message, .parents = parents.items });
    }

    pub fn deinit(self: GitCommit, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.author_name);
        allocator.free(self.author_email);
        allocator.free(self.message);
        for (self.parents) |parent| allocator.free(parent);
        allocator.free(self.parents);
    }
};

/// Frees commits returned by `ClonedRepo.branchCommits`.
pub fn freeCommits(allocator: Allocator, commits: []const GitCommit) void {
    for (commits) |commit| commit.deinit(allocator);
    allocator.free(commits);
}

fn dupeCommit(allocator: Allocator, commit: GitCommit) Allocator.Error!GitCommit {
    const id = try allocator.dupe(u8, commit.id);
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, commit.author_name);
    errdefer allocator.free(name);
    const email = try allocator.dupe(u8, commit.author_email);
    errdefer allocator.free(email);
    const message = try allocator.dupe(u8, commit.message);
    errdefer allocator.free(message);
    const parents = try allocator.alloc([]const u8, commit.parents.len);
    var filled: usize = 0;
    errdefer {
        for (parents[0..filled]) |parent| allocator.free(parent);
        allocator.free(parents);
    }
    for (commit.parents, parents) |parent, *slot| {
        slot.* = try allocator.dupe(u8, parent);
        filled += 1;
    }
    return .{ .id = id, .author_name = name, .author_email = email, .message = message, .parents = parents };
}

/// Splits an ident, `Name <email> <timestamp> <tz>`, into its name and email the way git does: the email runs from
/// the first `<` to the next `>`.
fn splitIdent(ident: []const u8) ?struct { []const u8, []const u8 } {
    const open = std.mem.findScalar(u8, ident, '<') orelse return null;
    const close = std.mem.findScalarPos(u8, ident, open, '>') orelse return null;
    return .{ std.mem.trim(u8, ident[0..open], &std.ascii.whitespace), ident[open + 1 .. close] };
}

const testing = std.testing;

fn parse(raw: []const u8) !GitCommit {
    return GitCommit.parse(testing.allocator, "abc", raw);
}

test "parses a commit" {
    const commit = try parse("tree t\nparent p\nauthor Jane Doe <jane@example.com> 1 +0000\ncommitter C <c@x> 1 +0000\n\nsubject\n\nbody\n");
    defer commit.deinit(testing.allocator);
    try testing.expectEqualStrings("abc", commit.id);
    try testing.expectEqualStrings("Jane Doe", commit.author_name);
    try testing.expectEqualStrings("jane@example.com", commit.author_email);
    try testing.expectEqualStrings("subject\n\nbody\n", commit.message);
    try testing.expectEqual(1, commit.parents.len);
    try testing.expectEqualStrings("p", commit.parents[0]);
    try testing.expect(!commit.isMerge());
}

test "counts every parent and skips multi-line headers" {
    const commit = try parse("tree t\nparent a\nparent b\nauthor A <a@x> 1 +0000\ncommitter C <c@x> 1 +0000\ngpgsig -----BEGIN-----\n parent c\n author B <b@x>\n -----END-----\n\nmerge\n");
    defer commit.deinit(testing.allocator);
    try testing.expect(commit.isMerge());
    try testing.expectEqual(2, commit.parents.len);
    try testing.expectEqualStrings("a", commit.parents[0]);
    try testing.expectEqualStrings("b", commit.parents[1]);
    try testing.expectEqualStrings("a@x", commit.author_email);
}

test "a root commit without a message is not a merge" {
    const commit = try parse("tree t\nauthor <> 1 +0000\ncommitter C <c@x> 1 +0000");
    defer commit.deinit(testing.allocator);
    try testing.expect(!commit.isMerge());
    try testing.expectEqual(0, commit.parents.len);
    try testing.expectEqualStrings("", commit.author_name);
    try testing.expectEqualStrings("", commit.author_email);
    try testing.expectEqualStrings("", commit.message);
}

test "rejects a commit without a valid author" {
    for ([_][]const u8{ "tree t\ncommitter C <c@x> 1 +0000\n\nm\n", "tree t\nauthor nobody 1 +0000\n\nm\n" }) |raw| {
        try testing.expectError(error.InvalidCommit, parse(raw));
    }
}

test "parse does not leak on out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            const commit = try GitCommit.parse(allocator, "abc", "tree t\nparent a\nparent b\nauthor A <a@x> 1 +0000\n\nm\n");
            commit.deinit(allocator);
        }
    }.run, .{});
}
