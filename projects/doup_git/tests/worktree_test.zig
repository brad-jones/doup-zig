//! Worktrees: committing changes & pushing them to `origin`, with or without a lease.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");
const Fixture = support.Fixture;

const branch = "doup/cargo/serde";

fn write(worktree: doup_git.Worktree, name: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(testing.allocator, &.{ worktree.path, name });
    defer testing.allocator.free(path);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = contents });
}

fn commit(worktree: *doup_git.Worktree, message: []const u8) ![]u8 {
    return worktree.commit(testing.allocator, message, null);
}

test "adds a worktree on a new branch at the clone's HEAD" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone"), .branch = "feature" }, null);
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    try testing.expect(!std.mem.eql(u8, worktree.path, repo.path));
    try testing.expectEqualStrings(branch, worktree.branch);
    try testing.expectEqualStrings(branch, f.checkedOut(worktree.path));
    const feature = try std.fs.path.join(testing.allocator, &.{ worktree.path, "feature.txt" });
    defer testing.allocator.free(feature);
    try testing.expect(support.exists(feature));
    try testing.expectEqualStrings("feature", f.headBranch(repo.path));
    try testing.expectEqual(2, f.worktreeCount(repo.path));

    const path = try testing.allocator.dupe(u8, worktree.path);
    defer testing.allocator.free(path);
    try worktree.remove(null);
    try testing.expect(!support.exists(path));
    try testing.expectEqual(1, f.worktreeCount(repo.path));
    try testing.expectEqual(null, f.tip(branch)); // nothing is pushed until asked
}

test "commits every change and pushes a new branch" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone"), .branch = "feature", .depth = 1 }, null);
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    try write(worktree, "README", "three\n");
    try write(worktree, "new.txt", "new\n");
    const feature = try std.fs.path.join(testing.allocator, &.{ worktree.path, "feature.txt" });
    defer testing.allocator.free(feature);
    try Io.Dir.cwd().deleteFile(testing.io, feature);

    const id = try commit(&worktree, "chore(doup): update serde");
    defer testing.allocator.free(id);
    try worktree.push(null);
    try testing.expectEqualStrings(id, f.tip(branch).?);
    try testing.expectEqualStrings("README=three\nnew.txt=new\n", f.files(id));
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "doup[bot] <doup[bot]@users.noreply.github.com>\ndoup[bot] <doup[bot]@users.noreply.github.com>\n{s}\nchore(doup): update serde\n\n",
        .{f.tip("feature").?},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, f.show(id, "%an <%ae>%n%cn <%ce>%n%P%n%B"));
}

test "commits as the configured identity" {
    const f = try Fixture.init();
    defer f.deinit();
    const identity: doup_git.Identity = try .init("Jane Doe", "jane@example.com");
    var repo = try f.clone(.{ .url = f.url, .destination = f.path("clone"), .identity = identity }, null);
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    try write(worktree, "README", "three\n");
    const id = try commit(&worktree, "x");
    defer testing.allocator.free(id);
    try worktree.push(null);
    try testing.expectEqualStrings("Jane Doe <jane@example.com> Jane Doe <jane@example.com>\n", f.show(id, "%an <%ae> %cn <%ce>"));
}

test "refuses to commit nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.NothingToCommit, worktree.commit(testing.allocator, "x", &diag), &diag, null);
    try write(worktree, "README", "three\n");
    try support.expectError(error.EmptyCommitMessage, worktree.commit(testing.allocator, " \n", &diag), &diag, null);
}

test "rejects invalid branch names" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.EmptyBranch, repo.worktreeAdd(" ", &diag), &diag, null);
    for ([_][]const u8{ "a..b", "-x", "a b", "x.lock" }) |name| {
        try support.expectError(error.InvalidBranch, repo.worktreeAdd(name, &diag), &diag, name);
    }
}

test "push does not overwrite but pushForce does" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "someone@example.com", "theirs");
    const theirs = f.tip(branch).?;
    var repo = try f.shallowClone();
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    try write(worktree, "README", "three\n");
    const id = try commit(&worktree, "ours");
    defer testing.allocator.free(id);

    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.PushRejected, worktree.push(&diag), &diag, branch);
    try testing.expectEqualStrings(theirs, f.tip(branch).?);

    try worktree.pushForce(null);
    try testing.expectEqualStrings(id, f.tip(branch).?);
}

test "pushForce refuses a branch moved since the worktree was added" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "someone@example.com", "theirs");
    var repo = try f.shallowClone();
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    f.commit(branch, "someone@example.com", "moved");
    const moved = f.tip(branch).?;
    try write(worktree, "README", "three\n");
    testing.allocator.free(try commit(&worktree, "ours"));
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.StaleLease, worktree.pushForce(&diag), &diag, branch);
    try testing.expectEqualStrings(moved, f.tip(branch).?);
}

test "pushForce refuses a branch created since the worktree was added" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    f.commit(branch, "someone@example.com", "created");
    const created = f.tip(branch).?;
    try write(worktree, "README", "three\n");
    testing.allocator.free(try commit(&worktree, "ours"));
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try support.expectError(error.StaleLease, worktree.pushForce(&diag), &diag, branch);
    try testing.expectEqualStrings(created, f.tip(branch).?);
}

test "the lease follows each push" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    {
        var worktree = try repo.worktreeAdd(branch, null);
        defer worktree.deinit();
        try write(worktree, "README", "three\n");
        testing.allocator.free(try commit(&worktree, "first"));
        try worktree.push(null);
        try write(worktree, "README", "four\n");
        const second = try commit(&worktree, "second");
        defer testing.allocator.free(second);
        try worktree.pushForce(null);
        try testing.expectEqualStrings(second, f.tip(branch).?);
        try worktree.remove(null);
    }

    // A new worktree resets the branch to HEAD, so this is the doup update case.
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    const readme = try std.fs.path.join(testing.allocator, &.{ worktree.path, "README" });
    defer testing.allocator.free(readme);
    const contents = try support.read(readme);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("two\n", contents);
    try write(worktree, "README", "five\n");
    const third = try commit(&worktree, "third");
    defer testing.allocator.free(third);
    try worktree.pushForce(null);
    try testing.expectEqualStrings(third, f.tip(branch).?);
    const parent = try std.fmt.allocPrint(testing.allocator, "{s}\n", .{f.tip("main").?});
    defer testing.allocator.free(parent);
    try testing.expectEqualStrings(parent, f.show(branch, "%P"));
    // Commits doup pushed are recognised as doup's own.
    const authors = try repo.branchAuthors(testing.allocator, branch, null);
    defer doup_git.freeStrings(testing.allocator, authors);
    try support.expectStrings(&.{repo.identity.email}, authors);
}

test "never runs hooks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    const ran = f.path("hook-ran");
    // Both the clone's own hooks & a global `core.hooksPath`. The fixture's `origin` is on this machine & reads the
    // same global config, so is given hooks of its own (none), as a real remote would have.
    try Io.Dir.cwd().createDirPath(testing.io, f.path("global-hooks"));
    try Io.Dir.cwd().createDirPath(testing.io, f.path("origin-hooks"));
    f.git(repo.path, &.{ "config", "--global", "core.hooksPath", f.path("global-hooks") });
    f.git(f.dir, &.{ "--git-dir=origin.git", "config", "core.hooksPath", f.path("origin-hooks") });
    for ([_][]const u8{ "clone/.git/hooks", "global-hooks" }) |dir| {
        for ([_][]const u8{ "post-checkout", "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-push", "reference-transaction" }) |hook| {
            const name = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, hook });
            defer testing.allocator.free(name);
            const script = try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho {s} >> '{s}'\nexit 1\n", .{ hook, ran });
            defer testing.allocator.free(script);
            try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = f.path(name), .data = script, .flags = .{ .permissions = .executable_file } });
        }
    }
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    try write(worktree, "README", "three\n");
    testing.allocator.free(try commit(&worktree, "x"));
    try worktree.push(null);
    if (support.exists(ran)) {
        const hooks = try support.read(ran);
        defer testing.allocator.free(hooks);
        std.debug.print("hooks ran: {s}\n", .{hooks});
        return error.TestUnexpectedResult;
    }
}

test "deinit without remove still removes the worktree" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    defer repo.deinit();
    var worktree = try repo.worktreeAdd(branch, null);
    try write(worktree, "untracked.txt", "x\n");
    const path = try testing.allocator.dupe(u8, worktree.path);
    defer testing.allocator.free(path);
    worktree.deinit();
    try testing.expect(!support.exists(path));
    try testing.expectEqual(1, f.worktreeCount(repo.path));
    // The branch is no longer checked out anywhere, so can be again.
    var again = try repo.worktreeAdd(branch, null);
    defer again.deinit();
    try again.remove(null);
}

test "pushForce honours a given lease" {
    const f = try Fixture.init();
    defer f.deinit();
    f.commit(branch, "someone@example.com", "theirs");
    const vetted = f.tip(branch).?;
    var repo = try f.shallowClone();
    defer repo.deinit();

    var worktree = try repo.worktreeAddAt(branch, vetted, null);
    try write(worktree, "README", "three\n");
    const ours = try commit(&worktree, "ours");
    defer testing.allocator.free(ours);
    try worktree.pushForce(null);
    try testing.expectEqualStrings(ours, f.tip(branch).?);
    try worktree.remove(null);
    worktree.deinit();

    // The branch has moved on from what was vetted, or was vetted as not existing.
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    for ([_]?[]const u8{ vetted, null }) |lease| {
        var again = try repo.worktreeAddAt(branch, lease, null);
        defer again.deinit();
        try write(again, "README", "four\n");
        testing.allocator.free(try commit(&again, "again"));
        try support.expectError(error.StaleLease, again.pushForce(&diag), &diag, branch);
        try testing.expectEqualStrings(ours, f.tip(branch).?);
        try again.remove(null);
    }
}

test "a worktree outlives the clone's handle" {
    const f = try Fixture.init();
    defer f.deinit();
    var repo = try f.shallowClone();
    var worktree = try repo.worktreeAdd(branch, null);
    defer worktree.deinit();
    repo.deinit();
    try write(worktree, "README", "three\n");
    const id = try commit(&worktree, "x");
    defer testing.allocator.free(id);
    try worktree.push(null);
    try testing.expectEqualStrings(id, f.tip(branch).?);
}
