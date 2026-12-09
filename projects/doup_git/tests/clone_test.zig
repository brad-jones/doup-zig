//! Cloning, & asking `origin` about its branches.

const std = @import("std");
const testing = std.testing;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");
const Fixture = support.Fixture;

test "lists remote branches sorted" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try support.expectStrings(&.{ "feature", "main" }, branches);
}

test "lists branches a shallow single-branch clone did not fetch" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try support.expectStrings(&.{ "feature", "main" }, branches);
}

test "lists branches created on the remote after cloning" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    f.addBranch("later");
    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try support.expectStrings(&.{ "feature", "later", "main" }, branches);
}

test "reports a remote that has gone away" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    try std.Io.Dir.cwd().deleteTree(testing.io, f.path("origin.git"));
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.RepositoryNotFound, repo.listRemoteBranches(testing.allocator, &diag), &diag, null);
}

test "reads the default branch" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const default = try repo.defaultBranch(testing.allocator, null);
    defer testing.allocator.free(default);
    try testing.expectEqualStrings("main", default);
}

test "lists every remote head at once" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("doup/same");
    var repo = try f.shallowClone();
    defer repo.deinit();
    const heads = try repo.remoteHeads(testing.allocator, null);
    defer heads.deinit(testing.allocator);
    try testing.expectEqualStrings("main", heads.default_branch);
    try testing.expectEqualStrings(f.tip("main").?, heads.default_tip);
    try testing.expectEqual(3, heads.heads.len);
    for ([_][]const u8{ "doup/same", "feature", "main" }, heads.heads) |name, head| try testing.expectEqualStrings(name, head.name);
    try testing.expectEqualStrings(f.tip("feature").?, heads.tipOf("feature").?);
    try testing.expectEqualStrings(heads.default_tip, heads.tipOf("doup/same").?);
}

test "clones the default branch with full history" {
    const f = try Fixture.init();
    defer f.deinit();
    const dest = f.path("clone");
    var repo = try f.clone(.{ .url = f.url, .destination = dest }, null);
    defer repo.deinit();
    const readme = try support.read(f.path("clone/README"));
    defer testing.allocator.free(readme);
    try testing.expectEqualStrings("two\n", readme);
    try testing.expectEqualStrings("main", f.headBranch(dest));
    try testing.expect(!support.exists(f.path("clone/feature.txt")));
    try testing.expectEqual(2, f.commitCount(dest));
}

test "clones a named branch" {
    const f = try Fixture.init();
    defer f.deinit();
    const dest = f.path("clone");
    var repo = try f.clone(.{ .url = f.url, .destination = dest, .branch = "feature" }, null);
    defer repo.deinit();
    try testing.expectEqualStrings("feature", f.headBranch(dest));
    try testing.expect(support.exists(f.path("clone/feature.txt")));
}

test "makes a shallow clone" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    try testing.expect(support.exists(f.path("clone/.git/shallow")));
    try testing.expectEqual(1, f.commitCount(repo.path));
}

test "clones into an existing empty directory" {
    const f = try Fixture.init();
    defer f.deinit();
    const dest = f.path("clone");
    try std.Io.Dir.cwd().createDirPath(testing.io, dest);
    var repo = try f.clone(.{ .url = f.url, .destination = dest }, null);
    defer repo.deinit();
    try testing.expectEqualStrings("main", f.headBranch(dest));
}

test "reports a missing repository" {
    const f = try Fixture.init();
    defer f.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const url = support.fileUrl(f.arena_state.allocator(), f.path("missing.git"));
    try support.expectError(error.RepositoryNotFound, f.clone(.{ .url = url, .destination = f.path("clone") }, &diag), &diag, null);
    try testing.expect(!support.exists(f.path("clone")));
}

test "reports an unknown branch and cleans up" {
    const f = try Fixture.init();
    defer f.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, f.clone(.{ .url = f.url, .destination = f.path("clone"), .branch = "nope" }, &diag), &diag, "nope");
    try testing.expect(!support.exists(f.path("clone")));
}

test "keeps an existing destination empty after a failure" {
    const f = try Fixture.init();
    defer f.deinit();
    const dest = f.path("clone");
    try std.Io.Dir.cwd().createDirPath(testing.io, dest);
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, f.clone(.{ .url = f.url, .destination = dest, .branch = "nope" }, &diag), &diag, "nope");
    var dir = try std.Io.Dir.cwd().openDir(testing.io, dest, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    try testing.expectEqual(null, try it.next(testing.io));
}

test "reports a clone whose dir has gone" {
    const f = try Fixture.init();
    defer f.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    try std.Io.Dir.cwd().deleteTree(testing.io, f.path("clone"));
    try support.expectError(error.FileSystem, repo.listRemoteBranches(testing.allocator, &diag), &diag, null);
    try testing.expectEqualStrings(f.path("clone"), diag.detail.path.?);
}
