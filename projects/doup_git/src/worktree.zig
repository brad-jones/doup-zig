//! A linked worktree of a `ClonedRepo` with one branch checked out, made by `ClonedRepo.worktreeAdd`, in which to
//! commit changes and push them to `origin`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const git_cli = @import("git_cli.zig");
const ClonedRepo = @import("cloned_repo.zig").ClonedRepo;
const SshAgent = @import("ssh_agent.zig").SshAgent;
const TmpDir = @import("tmp_dir.zig").TmpDir;

/// Call `remove` when done, then `deinit`. If `deinit` is called without `remove`, the worktree is still removed from
/// disk and unregistered from the clone, on a best-effort basis.
///
/// Holds its own copy of the clone's handle, so it may outlive the `ClonedRepo` it was made from.
pub const Worktree = struct {
    repo: ClonedRepo,
    /// The branch checked out in the worktree, and pushed to on `origin`.
    branch: []const u8,
    /// The worktree's working tree, `<temp dir>/worktree`.
    path: []const u8,
    /// An always empty hooks path, `<temp dir>/hooks`, so the user's own hooks (eg: a global `core.hooksPath`) never
    /// run here.
    hooks_path: []const u8,
    /// What `origin`'s branch was last seen to point at: when the worktree was added, then after each push. `null`
    /// when the branch did not exist.
    lease: ?[]const u8,
    /// Holds the worktree & the hooks path, `null` once removed.
    dir: ?TmpDir,

    /// A handle to a worktree of `repo` in a new temp dir, which git is yet to create.
    pub fn create(repo: ClonedRepo, branch: []const u8, lease: ?[]const u8, diag: ?*Diagnostics) Error!Worktree {
        const gpa = repo.git.gpa;
        var copy = try repo.dupe();
        errdefer copy.deinit();
        const dir = TmpDir.create(gpa, repo.git.io, repo.git.env, "doup-worktree-") catch |err| return errors.fileSystem(diag, "doup-worktree-*", err);
        errdefer dir.deinit(gpa, repo.git.io);
        const owned_branch = try gpa.dupe(u8, branch);
        errdefer gpa.free(owned_branch);
        const path = try dir.join(gpa, "worktree");
        errdefer gpa.free(path);
        const hooks_path = try dir.join(gpa, "hooks");
        errdefer gpa.free(hooks_path);
        return .{
            .repo = copy,
            .branch = owned_branch,
            .path = path,
            .hooks_path = hooks_path,
            .lease = if (lease) |l| try gpa.dupe(u8, l) else null,
            .dir = dir,
        };
    }

    pub fn ref(self: Worktree) git_cli.WorktreeRef {
        return .{ .path = self.path, .hooks_path = self.hooks_path, .repo_path = self.repo.path, .identity = self.repo.identity, .branch = self.branch };
    }

    /// Stages every change in the worktree (new, modified and deleted files) and commits it to the branch as the
    /// clone's `Identity`, like `git add --all && git commit --no-verify`, unsigned. Returns the new commit's full hex
    /// id, which the caller owns.
    ///
    /// Fails with `EmptyCommitMessage` when `message` is blank, `NothingToCommit` when the worktree has no changes, or
    /// another `Error` when the commit can't be made.
    pub fn commit(self: *Worktree, allocator: Allocator, message: []const u8, diag: ?*Diagnostics) Error![]u8 {
        if (std.mem.trim(u8, message, &std.ascii.whitespace).len == 0) return errors.fail(diag, error.EmptyCommitMessage, .{});
        var arena_state: std.heap.ArenaAllocator = .init(self.repo.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const git = self.repo.git;

        _ = try git_cli.run(git, arena, try git_cli.inWorktree(arena, self.ref(), &.{ "add", "--all" }), .none, diag);
        // Exits 1 when something is staged.
        const diff = try git_cli.exec(git, arena, try git_cli.inWorktree(arena, self.ref(), &.{ "diff", "--cached", "--quiet" }), diag);
        switch (diff.term) {
            .exited => |code| switch (code) {
                0 => return errors.fail(diag, error.NothingToCommit, .{}),
                1 => {},
                else => return git_cli.failure(diag, .none, diff),
            },
            else => return git_cli.failure(diag, .none, diff),
        }
        _ = try git_cli.run(git, arena, try git_cli.commitInvocation(arena, self.ref(), message), .none, diag);
        return allocator.dupe(u8, try self.branchTip(arena, diag));
    }

    /// Pushes the branch to the same name on `origin`, creating it there if needed, like `git push origin <branch>`.
    /// Only a fast-forward is allowed; use `pushForce` to overwrite.
    ///
    /// Fails with `PushRejected` when `origin` refuses the update, eg: it is not a fast-forward.
    pub fn push(self: *Worktree, diag: ?*Diagnostics) Error!void {
        return self.pushAs(.fast_forward, diag);
    }

    /// Overwrites the branch on `origin` with the worktree's, like `git push
    /// --force-with-lease=refs/heads/<branch>:<lease> origin <branch>`.
    ///
    /// The lease is the tip `origin` had when the worktree was added, or that this worktree last pushed. So a branch
    /// someone else has pushed to since is never overwritten, and neither is one created by someone else when the
    /// lease is that it did not exist.
    ///
    /// Fails with `StaleLease` when `origin`'s branch no longer matches the lease, or `PushRejected` when `origin`
    /// refuses the update for another reason.
    pub fn pushForce(self: *Worktree, diag: ?*Diagnostics) Error!void {
        return self.pushAs(.{ .force_with_lease = self.lease }, diag);
    }

    fn pushAs(self: *Worktree, mode: git_cli.Push, diag: ?*Diagnostics) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.repo.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const repo = self.repo;
        // Pushing this exact id means the new lease is exactly what was pushed.
        const id = try self.branchTip(arena, diag);
        {
            const agent = try SshAgent.forAuth(repo.git.gpa, repo.git.io, repo.git.env, repo.auth, diag);
            defer if (agent) |a| a.stop();
            const invocation = try git_cli.pushInvocation(arena, self.ref(), .{ .path = repo.path, .url = repo.url, .auth = repo.auth }, id, mode, agent, diag);
            _ = try git_cli.run(repo.git, arena, invocation, .{ .push = .{ .url = repo.url, .branch = self.branch } }, diag);
        }
        const lease = try repo.git.gpa.dupe(u8, id);
        if (self.lease) |old| repo.git.gpa.free(old);
        self.lease = lease;
    }

    fn branchTip(self: *Worktree, arena: Allocator, diag: ?*Diagnostics) Error![]const u8 {
        const tip = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{self.branch});
        const stdout = try git_cli.run(self.repo.git, arena, try git_cli.inWorktree(arena, self.ref(), &.{ "rev-parse", "--verify", "--end-of-options", tip }), .none, diag);
        return std.mem.trim(u8, stdout, &std.ascii.whitespace);
    }

    /// Removes the worktree from disk and unregisters it from the clone, like `git worktree remove --force`, discarding
    /// anything not pushed. The branch itself is left in the clone. Still call `deinit` afterwards.
    ///
    /// When git can't remove the worktree, it is still removed on a best-effort basis by `deinit`.
    pub fn remove(self: *Worktree, diag: ?*Diagnostics) Error!void {
        const dir = self.dir orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(self.repo.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var invocation = try git_cli.inWorktree(arena, self.ref(), &.{ "worktree", "remove", "--force", self.path });
        invocation.cwd = self.repo.path;
        _ = try git_cli.run(self.repo.git, arena, invocation, .none, diag);
        dir.deinit(self.repo.git.gpa, self.repo.git.io);
        self.dir = null;
    }

    /// Frees the handle. Unless `remove` was called, first does on disk what `git worktree remove --force` does:
    /// deletes the worktree's admin dir in the clone (`.git/worktrees/<id>`), which its `.git` file points at, then the
    /// worktree itself, so the branch can be checked out again.
    pub fn deinit(self: *Worktree) void {
        const gpa = self.repo.git.gpa;
        const io = self.repo.git.io;
        if (self.dir) |dir| {
            if (adminDir(gpa, io, self.path)) |admin| {
                defer gpa.free(admin);
                if (Io.Dir.cwd().deleteTree(io, admin)) |_| {} else |_| {}
            }
            dir.deinit(gpa, io);
        }
        gpa.free(self.branch);
        gpa.free(self.path);
        gpa.free(self.hooks_path);
        if (self.lease) |lease| gpa.free(lease);
        self.repo.deinit();
        self.* = undefined;
    }
};

/// The admin dir that the linked worktree at `path` is registered under, from its `.git` file. Caller owns the result.
///
/// Only a dir directly under a `worktrees` dir is returned, so a damaged `.git` file can never point the caller at
/// anything else to delete.
pub fn adminDir(gpa: Allocator, io: Io, path: []const u8) ?[]u8 {
    const dot_git = std.fs.path.join(gpa, &.{ path, ".git" }) catch return null;
    defer gpa.free(dot_git);
    const contents = Io.Dir.cwd().readFileAlloc(io, dot_git, gpa, .limited(64 * 1024)) catch return null;
    defer gpa.free(contents);
    const gitdir = std.mem.trim(u8, std.mem.cutPrefix(u8, std.mem.trim(u8, contents, &std.ascii.whitespace), "gitdir:") orelse return null, &std.ascii.whitespace);
    if (gitdir.len == 0) return null;
    const admin = if (std.fs.path.isAbsolute(gitdir)) gpa.dupe(u8, gitdir) catch return null else std.fs.path.join(gpa, &.{ path, gitdir }) catch return null;
    const parent = std.fs.path.dirname(admin) orelse {
        gpa.free(admin);
        return null;
    };
    if (!std.mem.eql(u8, std.fs.path.basename(parent), "worktrees")) {
        gpa.free(admin);
        return null;
    }
    return admin;
}

const testing = std.testing;

test "only trusts admin dirs under worktrees" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "/repo/.git/worktrees/x", "/repo/.git/worktrees/x" },
        .{ "../repo/.git/worktrees/x", "../repo/.git/worktrees/x" },
        .{ "/repo/.git", null },
        .{ "/", null },
        .{ "/home/me", null },
    };
    for (cases) |case| {
        const contents = try std.fmt.allocPrint(testing.allocator, "gitdir: {s}\n", .{case[0]});
        defer testing.allocator.free(contents);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = contents });
        const admin = adminDir(testing.allocator, testing.io, dir);
        defer if (admin) |a| testing.allocator.free(a);
        if (case[1]) |expected| {
            const full = if (std.fs.path.isAbsolute(expected)) try testing.allocator.dupe(u8, expected) else try std.fs.path.join(testing.allocator, &.{ dir, expected });
            defer testing.allocator.free(full);
            try testing.expectEqualStrings(full, admin.?);
        } else {
            try testing.expectEqual(null, admin);
        }
    }
    try tmp.dir.deleteFile(testing.io, ".git");
    try testing.expectEqual(null, adminDir(testing.allocator, testing.io, dir));
}
