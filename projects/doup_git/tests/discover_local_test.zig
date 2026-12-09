//! Finding a repo that's already checked out.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");
const Fixture = support.Fixture;

fn discover(f: *Fixture, dir: []const u8, diag: ?*doup_git.Diagnostics) !doup_git.LocalRepo {
    return f.gitApi().discoverLocal(testing.allocator, dir, diag);
}

/// Checks both paths are the same dir, by identity rather than by name, as a path may be spelt many ways (eg: with
/// Windows' 8.3 short names, like `C:\Users\BRADJO~1`, which git spells out in full).
fn expectSamePath(expected: []const u8, actual: []const u8) !void {
    const e = try Io.Dir.cwd().statFile(testing.io, expected, .{});
    const a = try Io.Dir.cwd().statFile(testing.io, actual, .{});
    if (e.inode != a.inode) {
        std.debug.print("expected '{s}', found '{s}'\n", .{ expected, actual });
        return error.TestExpectedEqual;
    }
}

test "discovers a local repo from a subdir" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    try Io.Dir.cwd().createDirPath(testing.io, f.path("clone/a/b"));
    for ([_][]const u8{ f.path("clone"), f.path("clone/a/b") }) |dir| {
        const local = try discover(f, dir, null);
        defer local.deinit(testing.allocator);
        try expectSamePath(f.path("clone"), local.root);
        try testing.expectEqualStrings(f.url, local.origin);
    }
}

test "discovers a linked worktree" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    f.git(f.path("clone"), &.{ "worktree", "add", "-q", "--detach", "../linked" });
    const local = try discover(f, f.path("linked"), null);
    defer local.deinit(testing.allocator);
    try expectSamePath(f.path("linked"), local.root);
    try testing.expectEqualStrings(f.url, local.origin);
}

test "resolves a relative local origin" {
    const f = try Fixture.init();
    defer f.deinit();
    f.git(f.path("src"), &.{ "remote", "add", "origin", "../origin.git" });
    const local = try discover(f, f.path("src"), null);
    defer local.deinit(testing.allocator);
    try expectSamePath(f.path("origin.git"), local.origin);
}

test "reports a local repo without an origin" {
    const f = try Fixture.init();
    defer f.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.NoOrigin, discover(f, f.path("src"), &diag), &diag, null);
    try expectSamePath(f.path("src"), diag.detail.path.?);
}

test "reports a dir outside any working tree" {
    const f = try Fixture.init();
    defer f.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{ f.path("origin.git"), f.path("gitconfig"), f.dir }) |dir| {
        try support.expectError(error.NotARepo, discover(f, dir, &diag), &diag, null);
    }
    try support.expectError(error.FileSystem, discover(f, f.path("missing"), &diag), &diag, null);
}
