//! Deleting branches on `origin`, with a lease.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");
const Fixture = support.Fixture;

const branch = "doup/cargo/serde";

fn expectRemoteBranches(repo: doup_git.ClonedRepo, expected: []const []const u8) !void {
    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try support.expectStrings(expected, branches);
}

fn vet(repo: doup_git.ClonedRepo, name: []const u8) !void {
    doup_git.freeStrings(testing.allocator, try repo.branchAuthors(testing.allocator, name, null));
}

test "deletes a fetched branch" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "doup[bot]@users.noreply.github.com", "ours");
    var repo = try f.shallowClone();
    defer repo.deinit();
    // Vetting fetches the branch, so it becomes the lease.
    try vet(repo, branch);
    try testing.expectEqualStrings(f.tip(branch).?, f.trackingTip(repo.path, branch).?);

    try repo.deleteRemoteBranch(branch, null);
    try testing.expectEqual(null, f.tip(branch));
    try testing.expectEqual(null, f.trackingTip(repo.path, branch));
    try expectRemoteBranches(repo, &.{ "feature", "main" });
}

test "deletes a branch that was never fetched" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch(branch);
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    try repo.deleteRemoteBranch("feature", null);
    try repo.deleteRemoteBranch(branch, null);
    try testing.expectEqual(null, f.tip("feature"));
    try testing.expectEqual(null, f.tip(branch));
    // A full clone's tracking ref is deleted too.
    try testing.expectEqual(null, f.trackingTip(repo.path, "feature"));
    try expectRemoteBranches(repo, &.{"main"});
}

test "refuses to delete a branch moved since it was fetched" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "doup[bot]@users.noreply.github.com", "ours");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try vet(repo, branch);
    f.commit(branch, "someone@example.com", "theirs");
    const moved = f.tip(branch).?;

    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.StaleLease, repo.deleteRemoteBranch(branch, &diag), &diag, branch);
    try testing.expectEqualStrings(moved, f.tip(branch).?);
}

test "deleting a missing branch is not an error" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "doup[bot]@users.noreply.github.com", "ours");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try repo.deleteRemoteBranch("doup/never/existed", null);

    // Fetched, then deleted by someone else.
    try vet(repo, branch);
    var other = try f.clone(.{ .url = f.url, .destination = f.path("other") }, null);
    defer other.deinit();
    try other.deleteRemoteBranch(branch, null);
    try repo.deleteRemoteBranch(branch, null);
    try testing.expectEqual(null, f.tip(branch));
}

test "refuses to delete the default branch" {
    const f = try Fixture.init();
    defer f.deinit();
    const main = f.tip("main").?;
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.DeleteDefaultBranch, repo.deleteRemoteBranch("main", &diag), &diag, "main");
    try testing.expectEqualStrings(main, f.tip("main").?);
}

test "refuses to delete invalid branch names" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.EmptyBranch, repo.deleteRemoteBranch(" ", &diag), &diag, null);
    try support.expectError(error.InvalidBranch, repo.deleteRemoteBranch("a..b", &diag), &diag, "a..b");
}

test "deletes a branch at a given lease" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "doup[bot]@users.noreply.github.com", "ours");
    const vetted = f.tip(branch).?;
    var repo = try f.shallowClone();
    defer repo.deinit();
    f.commit(branch, "someone@example.com", "theirs");
    const moved = f.tip(branch).?;

    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.StaleLease, repo.deleteRemoteBranchAt(branch, vetted, &diag), &diag, branch);
    try testing.expectEqualStrings(moved, f.tip(branch).?);

    try repo.deleteRemoteBranchAt(branch, moved, null);
    try testing.expectEqual(null, f.tip(branch));
    // Already gone is what was wanted.
    try repo.deleteRemoteBranchAt(branch, moved, null);
    try support.expectError(error.InvalidBranch, repo.deleteRemoteBranchAt("a..b", moved, &diag), &diag, "a..b");
}

fn pushForce(worktree: *doup_git.Worktree) doup_git.Error!void {
    return worktree.pushForce(null);
}

fn deleteAt(repo: *const doup_git.ClonedRepo, name: []const u8, lease: []const u8) doup_git.Error!void {
    return repo.deleteRemoteBranchAt(name, lease, null);
}

test "pushes and deletes branches concurrently" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const branches = [_][]const u8{ "doup/c0", "doup/c1", "doup/c2", "doup/c3" };
    var worktrees: [branches.len]doup_git.Worktree = undefined;
    for (branches, &worktrees) |name, *worktree| {
        worktree.* = try repo.worktreeAddAt(name, null, null);
        const readme = try std.fs.path.join(testing.allocator, &.{ worktree.path, "README" });
        defer testing.allocator.free(readme);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = readme, .data = name });
        testing.allocator.free(try worktree.commit(testing.allocator, name, null));
    }
    defer for (&worktrees) |*worktree| worktree.deinit();

    var pushes: [branches.len]Io.Future(doup_git.Error!void) = undefined;
    for (&pushes, &worktrees) |*push, *worktree| push.* = testing.io.async(pushForce, .{worktree});
    for (&pushes) |*push| try push.await(testing.io);
    for (&worktrees) |*worktree| try worktree.remove(null);

    var tips: [branches.len][]const u8 = undefined;
    for (branches, &tips) |name, *tip| tip.* = f.tip(name).?;
    var deletes: [branches.len]Io.Future(doup_git.Error!void) = undefined;
    for (&deletes, branches, tips) |*delete, name, tip| delete.* = testing.io.async(deleteAt, .{ &repo, name, tip });
    for (&deletes) |*delete| try delete.await(testing.io);
    try expectRemoteBranches(repo, &.{ "feature", "main" });
}
