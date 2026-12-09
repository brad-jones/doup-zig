//! A branch's own commits: fetching them, listing them & their authors, and whether the branch is behind.

const std = @import("std");
const testing = std.testing;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");
const Fixture = support.Fixture;
const GitCommit = doup_git.GitCommit;

fn expectMessages(expected: []const []const u8, commits: []const GitCommit) !void {
    try testing.expectEqual(expected.len, commits.len);
    for (expected, commits) |message, commit| try testing.expectEqualStrings(message, commit.message);
}

fn expectAuthors(repo: doup_git.ClonedRepo, branch: []const u8, expected: []const []const u8) !void {
    const authors = try repo.branchAuthors(testing.allocator, branch, null);
    defer doup_git.freeStrings(testing.allocator, authors);
    try support.expectStrings(expected, authors);
}

fn expectStatus(status: doup_git.BranchStatus, authors: []const []const u8, behind: bool) !void {
    defer status.deinit(testing.allocator);
    try support.expectStrings(authors, status.authors);
    try testing.expectEqual(behind, status.behind);
}

fn expectSameStatus(a: doup_git.BranchStatus, b: doup_git.BranchStatus) !void {
    defer a.deinit(testing.allocator);
    defer b.deinit(testing.allocator);
    try support.expectStrings(a.authors, b.authors);
    try testing.expectEqual(a.behind, b.behind);
}

test "lists only a branch's own commits from a shallow clone" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const commits = try repo.branchCommits(testing.allocator, "feature", null);
    defer doup_git.freeCommits(testing.allocator, commits);
    try expectMessages(&.{"feature\n"}, commits);
    try testing.expectEqualStrings("doup", commits[0].author_name);
    try testing.expectEqualStrings("doup@example.com", commits[0].author_email);
    try testing.expectEqual(40, commits[0].id.len);
    try testing.expect(!commits[0].isMerge());
    try expectAuthors(repo, "feature", &.{"doup@example.com"});
}

test "lists only a branch's own commits from a full clone" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone") }, null);
    defer repo.deinit();
    const commits = try repo.branchCommits(testing.allocator, "feature", null);
    defer doup_git.freeCommits(testing.allocator, commits);
    try expectMessages(&.{"feature\n"}, commits);
    // The default branch's own history must not be cut short.
    try testing.expectEqual(2, f.commitCount(repo.path));
}

test "lists authors sorted and deduplicated" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit("feature", "zed@example.com", "z1");
    f.commit("feature", "amy@example.com", "a1");
    f.commit("feature", "zed@example.com", "z2");
    var repo = try f.shallowClone();
    defer repo.deinit();
    const commits = try repo.branchCommits(testing.allocator, "feature", null);
    defer doup_git.freeCommits(testing.allocator, commits);
    try expectMessages(&.{ "z2\n", "a1\n", "z1\n", "feature\n" }, commits);
    try expectAuthors(repo, "feature", &.{ "amy@example.com", "doup@example.com", "zed@example.com" });
}

test "ignores commits added to the default branch later" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit("main", "late@example.com", "late");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try expectAuthors(repo, "feature", &.{"doup@example.com"});
}

test "fetches branches created or moved after cloning" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const before = try repo.branchCommits(testing.allocator, "feature", null);
    const before_len = before.len;
    doup_git.freeCommits(testing.allocator, before);
    try testing.expectEqual(1, before_len);
    f.commit("feature", "amy@example.com", "moved");
    f.commit("later", "bob@example.com", "created");
    const after = try repo.branchCommits(testing.allocator, "feature", null);
    defer doup_git.freeCommits(testing.allocator, after);
    try expectMessages(&.{ "moved\n", "feature\n" }, after);
    try expectAuthors(repo, "later", &.{"bob@example.com"});
}

test "stops at a merge from the default branch" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit("main", "late@example.com", "late");
    f.mergeMainInto("feature", "merger@example.com");
    f.commit("feature", "amy@example.com", "after");
    var repo = try f.shallowClone();
    defer repo.deinit();
    const commits = try repo.branchCommits(testing.allocator, "feature", null);
    defer doup_git.freeCommits(testing.allocator, commits);
    try testing.expectEqual(2, commits.len);
    try testing.expectEqualStrings("after\n", commits[0].message);
    try testing.expect(!commits[0].isMerge());
    try testing.expectEqualStrings("merger@example.com", commits[1].author_email);
    try testing.expect(commits[1].isMerge());
}

test "a branch at the default branch's tip has no commits" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("same");
    var repo = try f.shallowClone();
    defer repo.deinit();
    for ([_][]const u8{ "main", "same" }) |branch| {
        const commits = try repo.branchCommits(testing.allocator, branch, null);
        defer doup_git.freeCommits(testing.allocator, commits);
        try testing.expectEqual(0, commits.len);
        try expectAuthors(repo, branch, &.{});
        try repo.branchFetch(branch, null);
    }
}

test "reports a branch behind the default branch" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("merged");
    f.commit("main", "late@example.com", "late");
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.NoUniqueCommits, repo.branchCommits(testing.allocator, "merged", &diag), &diag, "merged");
}

test "a branch on the default branch's tip is not behind" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("same");
    f.commit("feature", "amy@example.com", "more");
    var repo = try f.shallowClone();
    defer repo.deinit();
    for ([_][]const u8{ "main", "same", "feature" }) |branch| try testing.expect(!try repo.branchIsBehind(branch, null));
}

test "a branch is behind once the default branch moves on" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("merged");
    f.commit("main", "late@example.com", "late");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try testing.expect(try repo.branchIsBehind("feature", null));
    // Behind, with no commits of its own.
    try testing.expect(try repo.branchIsBehind("merged", null));
}

test "a branch with the default branch merged in is not behind" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit("main", "late@example.com", "late");
    f.mergeMainInto("feature", "merger@example.com");
    f.commit("feature", "amy@example.com", "after");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try testing.expect(!try repo.branchIsBehind("feature", null));
    f.commit("main", "later@example.com", "later");
    try testing.expect(try repo.branchIsBehind("feature", null));
}

test "reports a branch's status with one fetch" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("merged");
    f.commit("feature", "amy@example.com", "more");
    f.commit("main", "late@example.com", "late");
    var repo = try f.shallowClone();
    defer repo.deinit();
    try expectStatus(try repo.branchStatus(testing.allocator, "feature", null), &.{ "amy@example.com", "doup@example.com" }, true);
    // Unlike `branchAuthors`, a branch with no commits of its own is not an error.
    try expectStatus(try repo.branchStatus(testing.allocator, "merged", null), &.{}, true);
    try expectStatus(try repo.branchStatus(testing.allocator, "main", null), &.{}, false);
}

test "an unknown branch can not be behind" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, repo.branchIsBehind("nope", &diag), &diag, "nope");
}

test "reports a branch's status from listed heads" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("merged");
    f.addBranch("gone");
    f.commit("feature", "amy@example.com", "more");
    f.commit("main", "late@example.com", "late");
    var repo = try f.shallowClone();
    defer repo.deinit();
    const heads = try repo.remoteHeads(testing.allocator, null);
    defer heads.deinit(testing.allocator);

    for ([_][]const u8{ "feature", "merged", "main" }) |branch| {
        try expectSameStatus(try repo.branchStatusAt(testing.allocator, branch, heads, null), try repo.branchStatus(testing.allocator, branch, null));
    }

    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, repo.branchStatusAt(testing.allocator, "nope", heads, &diag), &diag, "nope");
    try support.expectError(error.EmptyBranch, repo.branchStatusAt(testing.allocator, " ", heads, &diag), &diag, null);

    // Deleted since it was listed, so the fetch finds nothing.
    f.commit("gone", "amy@example.com", "gone");
    const later = try repo.remoteHeads(testing.allocator, null);
    defer later.deinit(testing.allocator);
    try repo.deleteRemoteBranch("gone", null);
    try support.expectError(error.BranchNotFound, repo.branchStatusAt(testing.allocator, "gone", later, &diag), &diag, "gone");
}

fn isolatedStatus(repo: *const doup_git.ClonedRepo, branch: []const u8, heads: *const doup_git.RemoteHeads) doup_git.Error!doup_git.BranchStatus {
    return repo.branchStatusIsolated(testing.allocator, branch, heads.*, null);
}

test "reports a branch's status without touching the clone" {
    const f = try Fixture.init();
    defer f.deinit();
    f.addBranch("merged");
    f.addBranch("same-as-main");
    f.commit("feature", "amy@example.com", "more");
    f.commit("main", "late@example.com", "late");
    f.mergeMainInto("merging", "merger@example.com");
    var repo = try f.shallowClone();
    defer repo.deinit();
    const heads = try repo.remoteHeads(testing.allocator, null);
    defer heads.deinit(testing.allocator);
    const branches = [_][]const u8{ "feature", "merged", "main", "merging" };

    // All at once, as nothing is shared.
    var futures: [branches.len]std.Io.Future(doup_git.Error!doup_git.BranchStatus) = undefined;
    for (branches, &futures) |branch, *future| future.* = testing.io.async(isolatedStatus, .{ &repo, branch, &heads });
    var isolated: [branches.len]doup_git.BranchStatus = undefined;
    for (&futures, &isolated) |*future, *status| status.* = try future.await(testing.io);

    const fetched = f.gitStdout(repo.path, &.{ "for-each-ref", "refs/remotes/origin/" });
    try testing.expect(std.mem.find(u8, fetched, "feature") == null);

    for (branches, isolated) |branch, status| try expectSameStatus(status, try repo.branchStatus(testing.allocator, branch, null));

    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, repo.branchStatusIsolated(testing.allocator, "nope", heads, &diag), &diag, "nope");
    try support.expectError(error.EmptyBranch, repo.branchStatusIsolated(testing.allocator, " ", heads, &diag), &diag, null);
}

test "reports unknown and blank branches" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.BranchNotFound, repo.branchCommits(testing.allocator, "nope", &diag), &diag, "nope");
    try support.expectError(error.EmptyBranch, repo.branchFetch(" ", &diag), &diag, null);
}
