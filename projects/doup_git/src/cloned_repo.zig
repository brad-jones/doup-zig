//! A repository that `Git.clone` just cloned, with operations that act on it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const remote_url = @import("remote_url.zig");
const ref_name = @import("ref_name.zig");
const git_cli = @import("git_cli.zig");
const Git = @import("git.zig").Git;
const Auth = @import("auth.zig").Auth;
const Identity = @import("identity.zig").Identity;
const CloneOptions = @import("clone_options.zig").CloneOptions;
const commit_mod = @import("commit.zig");
const GitCommit = commit_mod.GitCommit;
const remote_heads = @import("remote_heads.zig");
const RemoteHeads = remote_heads.RemoteHeads;
const RemoteTips = remote_heads.RemoteTips;
const SshAgent = @import("ssh_agent.zig").SshAgent;
const TmpDir = @import("tmp_dir.zig").TmpDir;
const Worktree = @import("worktree.zig").Worktree;

/// Who has committed to one of `origin`'s branches & how it relates to the default branch, from
/// `ClonedRepo.branchStatus`. Free it with `deinit`.
pub const BranchStatus = struct {
    /// As for `ClonedRepo.branchAuthors`: sorted and free of duplicates, empty when the branch has no commits of its
    /// own.
    authors: []const []const u8,
    /// As for `ClonedRepo.branchIsBehind`.
    behind: bool,

    pub fn deinit(self: BranchStatus, allocator: Allocator) void {
        freeStrings(allocator, self.authors);
    }
};

/// Frees a list of strings returned by a `ClonedRepo` function, eg: `listRemoteBranches`.
pub fn freeStrings(allocator: Allocator, strings: []const []const u8) void {
    for (strings) |s| allocator.free(s);
    allocator.free(strings);
}

/// The clone's `Auth` is kept in memory, as it is never written into the clone itself, so that later operations can
/// reach the remote with the same credentials. Likewise its `Identity` is only ever handed to the commands that commit,
/// never written to config.
///
/// Every function that reaches `origin` & returns data allocates it with the `allocator` it is passed. Each fails with
/// `GitNotInstalled` when git is not on `PATH`, & `AuthenticationFailed`, `RepositoryNotFound` or `RemoteUnreachable`
/// when `origin` can't be reached, as well as the errors it lists.
///
/// Operations on one clone must not run concurrently, other than `branchStatusIsolated`, which never touches the clone.
pub const ClonedRepo = struct {
    git: Git,
    /// The clone's working tree.
    path: []const u8,
    /// The URL the repository was cloned from, which is its `origin` remote.
    url: []const u8,
    /// The credentials the repository was cloned with, reused to reach `origin`.
    auth: ?Auth,
    /// Who commits made in this clone's worktrees are attributed to.
    identity: Identity,

    /// A handle to the clone `options` describes, copying what it needs with `git.gpa`.
    pub fn init(git: Git, options: CloneOptions) Allocator.Error!ClonedRepo {
        return dupe(.{
            .git = git,
            .path = options.destination,
            .url = options.url,
            .auth = options.auth,
            .identity = options.identity,
        });
    }

    /// A copy owning all of its memory, allocated with `repo.git.gpa`.
    pub fn dupe(repo: ClonedRepo) Allocator.Error!ClonedRepo {
        const gpa = repo.git.gpa;
        const path = try gpa.dupe(u8, repo.path);
        errdefer gpa.free(path);
        const url = try gpa.dupe(u8, repo.url);
        errdefer gpa.free(url);
        const name = try gpa.dupe(u8, repo.identity.name);
        errdefer gpa.free(name);
        const email = try gpa.dupe(u8, repo.identity.email);
        errdefer gpa.free(email);
        return .{
            .git = repo.git,
            .path = path,
            .url = url,
            .auth = if (repo.auth) |a| try a.dupe(gpa) else null,
            .identity = .{ .name = name, .email = email },
        };
    }

    /// Frees the handle, zeroing its credentials. The clone itself is left on disk.
    pub fn deinit(self: *ClonedRepo) void {
        const gpa = self.git.gpa;
        gpa.free(self.path);
        gpa.free(self.url);
        if (self.auth) |a| a.deinit(gpa);
        gpa.free(self.identity.name);
        gpa.free(self.identity.email);
        self.* = undefined;
    }

    /// Never prints a secret.
    pub fn format(self: ClonedRepo, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("ClonedRepo{{ .path = \"{s}\", .url = \"{f}\", .auth = ", .{ self.path, remote_url.redact(self.url) });
        if (self.auth) |a| try w.print("{f}", .{a}) else try w.writeAll("null");
        try w.print(", .identity = \"{s} <{s}>\" }}", .{ self.identity.name, self.identity.email });
    }

    fn remote(self: ClonedRepo) git_cli.Remote {
        return .{ .path = self.path, .url = self.url, .auth = self.auth };
    }

    /// The ssh-agent for the clone's auth, if it is SSH auth. Stop it once git is done.
    fn startAgent(self: ClonedRepo, diag: ?*Diagnostics) Error!?*SshAgent {
        return SshAgent.forAuth(self.git.gpa, self.git.io, self.git.env, self.auth, diag);
    }

    /// Runs git `args` in the clone itself, without touching the remote.
    fn local(self: ClonedRepo, arena: Allocator, args: []const []const u8, diag: ?*Diagnostics) Error![]u8 {
        return git_cli.run(self.git, arena, .{ .args = args, .cwd = self.path }, .none, diag);
    }

    /// Lists every branch on the `origin` remote, like `git ls-remote --heads origin`.
    ///
    /// The remote itself is asked, not the clone's tracking refs, so branches a shallow or single-branch clone did not
    /// fetch are included. Names are short (`main`, not `refs/heads/main`), sorted and free of duplicates. Free the
    /// result with `freeStrings`.
    pub fn listRemoteBranches(self: ClonedRepo, allocator: Allocator, diag: ?*Diagnostics) Error![]const []const u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const agent = try self.startAgent(diag);
        defer if (agent) |a| a.stop();
        const invocation = try git_cli.lsRemoteInvocation(arena, self.remote(), agent, diag);
        const stdout = try git_cli.run(self.git, arena, invocation, .{ .remote = self.url }, diag);
        return sortedUnique(allocator, try git_cli.parseLsRemote(arena, stdout));
    }

    /// The short name of `origin`'s default branch, the branch its `HEAD` points at (eg: `main`). Caller owns the
    /// result.
    ///
    /// Fails with `NoDefaultBranch` when `origin`'s `HEAD` does not point at a branch.
    pub fn defaultBranch(self: ClonedRepo, allocator: Allocator, diag: ?*Diagnostics) Error![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const tips = try self.remoteTips(arena_state.allocator(), null, diag);
        return allocator.dupe(u8, tips.default_branch);
    }

    /// `origin`'s default branch & the tip of every one of its branches, like `git ls-remote --symref origin HEAD
    /// 'refs/heads/*'`, from a single request. Free it with `deinit`.
    ///
    /// Pass it to `branchStatusAt` to inspect many branches without asking `origin` for each one's tip.
    ///
    /// Fails as `defaultBranch` does.
    pub fn remoteHeads(self: ClonedRepo, allocator: Allocator, diag: ?*Diagnostics) Error!RemoteHeads {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const agent = try self.startAgent(diag);
        defer if (agent) |a| a.stop();
        const invocation = try git_cli.lsRemoteHeadsInvocation(arena, self.remote(), agent, diag);
        const stdout = try git_cli.run(self.git, arena, invocation, .{ .remote = self.url }, diag);
        return try RemoteHeads.parse(allocator, stdout) orelse errors.fail(diag, error.NoDefaultBranch, .{ .url = self.url });
    }

    /// Asks `origin` for its default branch and the tips of it and of `branch`, allocated with `arena`.
    fn remoteTips(self: ClonedRepo, arena: Allocator, branch: ?[]const u8, diag: ?*Diagnostics) Error!RemoteTips {
        const agent = try self.startAgent(diag);
        defer if (agent) |a| a.stop();
        const invocation = try git_cli.lsRemoteTipsInvocation(arena, self.remote(), branch, agent, diag);
        const stdout = try git_cli.run(self.git, arena, invocation, .{ .remote = self.url }, diag);
        const heads = try RemoteHeads.parse(arena, stdout) orelse return errors.fail(diag, error.NoDefaultBranch, .{ .url = self.url });
        return heads.tips(branch);
    }

    /// Fetches the commits `branch` on `origin` has on top of `origin`'s default branch into
    /// `refs/remotes/origin/<branch>`, whatever state the clone is in.
    ///
    /// Only those commits are fetched, and without file contents: like `git fetch --filter=blob:none
    /// --shallow-exclude=<default branch>`. The clone therefore becomes a partial clone (`remote.origin.promisor`), and
    /// the fetched commits are shallow where `branch` leaves the default branch. That includes any merge commit that
    /// merged the default branch into `branch`, so history behind such a merge is not fetched (see `branchCommits`).
    ///
    /// When `branch`'s tip is the default branch's tip (including when `branch` *is* the default branch) there is
    /// nothing to fetch, so nothing is fetched.
    ///
    /// Fails with:
    /// - `EmptyBranch` when `branch` is blank.
    /// - `BranchNotFound` when `origin` has no such branch.
    /// - `NoUniqueCommits` when `branch` is behind the default branch, so has no commits of its own (eg: it was
    ///   merged).
    pub fn branchFetch(self: ClonedRepo, branch: []const u8, diag: ?*Diagnostics) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        _ = try self.fetchUnique(arena_state.allocator(), branch, diag);
    }

    /// Lists the commits on `origin`'s `branch` that are not on its default branch, newest first (like `git log
    /// origin/HEAD..origin/<branch>`), after fetching them with `branchFetch`. Free the result with
    /// `commit.freeCommits`.
    ///
    /// Empty when `branch`'s tip is the default branch's tip, including for the default branch itself.
    ///
    /// The walk stops at a merge commit that merged the default branch into `branch`, so commits behind it are not
    /// listed. Such a commit is still listed, with `GitCommit.isMerge` set, so callers can tell when the list may be
    /// incomplete.
    ///
    /// Fails as `branchFetch` does, or with `InvalidCommit` when a fetched commit can't be read.
    pub fn branchCommits(self: ClonedRepo, allocator: Allocator, branch: []const u8, diag: ?*Diagnostics) Error![]GitCommit {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (try self.fetchUnique(arena, branch, diag) == null) return allocator.alloc(GitCommit, 0);
        return self.trackingCommits(allocator, arena, branch, diag);
    }

    /// The email addresses of the authors of `branchCommits`, sorted and free of duplicates (like `git show -s
    /// --format=%ae`, without applying a mailmap). Free the result with `freeStrings`.
    ///
    /// Fails as `branchCommits` does.
    pub fn branchAuthors(self: ClonedRepo, allocator: Allocator, branch: []const u8, diag: ?*Diagnostics) Error![]const []const u8 {
        const commits = try self.branchCommits(self.git.gpa, branch, diag);
        defer commit_mod.freeCommits(self.git.gpa, commits);
        return authorsOf(allocator, commits);
    }

    /// Whether `origin`'s `branch` is behind its default branch, ie: does not contain the default branch's tip, so a
    /// pull request from it is not tested against the latest default branch.
    ///
    /// A branch is *not* behind when its tip is the default branch's tip, or when one of its own commits (see
    /// `branchCommits`) has the default branch's tip as a parent. That is either a branch built directly on top of the
    /// default branch, or one the default branch was later merged into. Every other branch is behind, including one
    /// with no commits of its own.
    ///
    /// Fails with `EmptyBranch` when `branch` is blank, `BranchNotFound` when `origin` has no such branch, or another
    /// `Error` when the remote can't be reached or the fetched commits can't be read.
    pub fn branchIsBehind(self: ClonedRepo, branch: []const u8, diag: ?*Diagnostics) Error!bool {
        const status = try self.branchStatus(self.git.gpa, branch, diag);
        defer status.deinit(self.git.gpa);
        return status.behind;
    }

    /// Both `branchAuthors` and `branchIsBehind` for `branch`, fetching it only once. Free it with `deinit`.
    ///
    /// Unlike `branchAuthors`, a branch strictly behind the default branch (eg: merged) is not an error: it has no
    /// authors and is behind.
    ///
    /// Fails as `branchIsBehind` does.
    pub fn branchStatus(self: ClonedRepo, allocator: Allocator, branch: []const u8, diag: ?*Diagnostics) Error!BranchStatus {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try requireBranch(branch, diag);
        const tips = try self.remoteTips(arena, branch, diag);
        return self.statusAt(allocator, arena, branch, tips, diag);
    }

    /// Like `branchStatus`, but with the tips `heads` (from `remoteHeads`) has, instead of asking `origin` for them
    /// again. Only the fetch reaches `origin`, and none at all when `branch` is at the default branch's tip.
    ///
    /// When `branch` has moved since `heads` was listed, its new commits are what's fetched, but whether it is behind
    /// is still judged against the default branch's tip in `heads`.
    ///
    /// Fails as `branchStatus` does, & with `BranchNotFound` when `heads` has no such branch, or it has been deleted
    /// since.
    pub fn branchStatusAt(self: ClonedRepo, allocator: Allocator, branch: []const u8, heads: RemoteHeads, diag: ?*Diagnostics) Error!BranchStatus {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        try requireBranch(branch, diag);
        return self.statusAt(allocator, arena_state.allocator(), branch, heads.tips(branch), diag);
    }

    /// Like `branchStatusAt`, but `branch` is fetched into a throwaway repository rather than this clone, which is left
    /// untouched. So, unlike every other operation, it may run alongside anything else, including other calls to it &
    /// operations on this clone, eg: with `std.Io.Group`.
    ///
    /// The throwaway repository reaches `origin` with this clone's URL & credentials, & is deleted before returning.
    /// Nothing is created, or fetched, when `branch` is at the default branch's tip. It doesn't leave a tracking ref
    /// behind to lease a later deletion, so pass the listed tip to `deleteRemoteBranchAt`.
    ///
    /// Fails as `branchStatusAt` does, or with `FileSystem` when the throwaway repository can't be created.
    pub fn branchStatusIsolated(self: ClonedRepo, allocator: Allocator, branch: []const u8, heads: RemoteHeads, diag: ?*Diagnostics) Error!BranchStatus {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try requireBranch(branch, diag);
        const tips = heads.tips(branch);
        const tip = tips.branch_tip orelse return errors.fail(diag, error.BranchNotFound, .{ .branch = branch });
        if (std.mem.eql(u8, tip, tips.default_tip)) return .{ .authors = try allocator.alloc([]const u8, 0), .behind = false };

        const dir = TmpDir.create(self.git.gpa, self.git.io, self.git.env, "doup-inspect-") catch |err| return errors.fileSystem(diag, "doup-inspect-*", err);
        defer dir.deinit(self.git.gpa, self.git.io);
        const throwaway = try self.scratch(arena, dir.path);
        try self.initScratch(arena, throwaway, diag);
        return throwaway.statusAt(allocator, arena, branch, tips, diag);
    }

    /// A handle, borrowing from this one & `arena`, to an empty repository at `path` that reaches `origin` like this
    /// clone does.
    fn scratch(self: ClonedRepo, arena: Allocator, path: []const u8) Error!ClonedRepo {
        // A clone records a relative local path as an absolute one, so it still works from elsewhere.
        const is_relative_path = if (remote_url.classify(self.url)) |kind|
            kind == .other and std.mem.find(u8, self.url, "://") == null and !std.fs.path.isAbsolute(self.url)
        else |_|
            false;
        const url = if (is_relative_path) blk: {
            const cwd = std.process.currentPathAlloc(self.git.io, arena) catch break :blk self.url;
            break :blk try std.fs.path.resolveAlloc(arena, &.{ cwd, self.url });
        } else self.url;
        return .{ .git = self.git, .path = path, .url = url, .auth = self.auth, .identity = self.identity };
    }

    /// Creates the empty repository `scratch` describes, with this clone's object format & nothing checked out. Like
    /// `git init --object-format=<this clone's> <path>` then `git remote add origin <url>`.
    fn initScratch(self: ClonedRepo, arena: Allocator, scratch_repo: ClonedRepo, diag: ?*Diagnostics) Error!void {
        const object_format = std.mem.trim(u8, try self.local(arena, &.{ "rev-parse", "--show-object-format" }, diag), &std.ascii.whitespace);
        const format_arg = try std.fmt.allocPrint(arena, "--object-format={s}", .{object_format});
        // No template, so none of the user's hooks are installed to run while fetching.
        _ = try self.local(arena, &.{ "init", "--quiet", "--template=", format_arg, "--", scratch_repo.path }, diag);
        _ = try scratch_repo.local(arena, &.{ "remote", "add", "--", "origin", scratch_repo.url }, diag);
    }

    fn statusAt(self: ClonedRepo, allocator: Allocator, arena: Allocator, branch: []const u8, tips: RemoteTips, diag: ?*Diagnostics) Error!BranchStatus {
        const default_tip = self.fetchUniqueAt(arena, branch, tips, diag) catch |err| switch (err) {
            error.NoUniqueCommits => {
                if (diag) |d| d.reset();
                return .{ .authors = try allocator.alloc([]const u8, 0), .behind = true };
            },
            else => return err,
        } orelse return .{ .authors = try allocator.alloc([]const u8, 0), .behind = false };

        const commits = try self.trackingCommits(self.git.gpa, arena, branch, diag);
        defer commit_mod.freeCommits(self.git.gpa, commits);
        return .{ .authors = try authorsOf(allocator, commits), .behind = !anyHasParent(commits, default_tip) };
    }

    /// Fetches `branch`'s own commits, returning the default branch's tip they were fetched against, or `null` when
    /// there is nothing to fetch because `branch`'s tip is that tip.
    fn fetchUnique(self: ClonedRepo, arena: Allocator, branch: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
        try requireBranch(branch, diag);
        const tips = try self.remoteTips(arena, branch, diag);
        return self.fetchUniqueAt(arena, branch, tips, diag);
    }

    /// `fetchUnique` with `origin`'s tips already known.
    fn fetchUniqueAt(self: ClonedRepo, arena: Allocator, branch: []const u8, tips: RemoteTips, diag: ?*Diagnostics) Error!?[]const u8 {
        const tip = tips.branch_tip orelse return errors.fail(diag, error.BranchNotFound, .{ .branch = branch });
        if (std.mem.eql(u8, tip, tips.default_tip)) return null;
        const agent = try self.startAgent(diag);
        defer if (agent) |a| a.stop();
        const invocation = try git_cli.fetchBranchInvocation(arena, self.remote(), branch, tips.default_branch, agent, diag);
        _ = try git_cli.run(self.git, arena, invocation, .{ .fetch_branch = .{ .url = self.url, .branch = branch } }, diag);
        return tips.default_tip;
    }

    /// Lists the commits reachable from the local `refs/remotes/origin/<branch>`, newest first like `git rev-list`,
    /// without touching the remote. Raw objects are read, as `git log` hides the parents of commits on a shallow
    /// boundary.
    fn trackingCommits(self: ClonedRepo, allocator: Allocator, arena: Allocator, branch: []const u8, diag: ?*Diagnostics) Error![]GitCommit {
        const tracking = try std.fmt.allocPrint(arena, "refs/remotes/origin/{s}", .{branch});
        const ids = try self.local(arena, &.{ "rev-list", tracking, "--" }, diag);
        if (ids.len == 0) return allocator.alloc(GitCommit, 0);
        const objects = try git_cli.run(self.git, arena, .{ .args = &.{ "cat-file", "--batch" }, .cwd = self.path, .stdin = ids }, .none, diag);
        return git_cli.parseCatFileBatch(allocator, objects, diag);
    }

    /// The full hex id of the local `refs/remotes/origin/<branch>`, or `null` when the clone has no such ref, without
    /// touching the remote.
    fn trackingTip(self: ClonedRepo, arena: Allocator, branch: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
        const tracking = try std.fmt.allocPrint(arena, "refs/remotes/origin/{s}^{{commit}}", .{branch});
        const output = try git_cli.exec(self.git, arena, .{ .args = &.{ "rev-parse", "--quiet", "--verify", "--end-of-options", tracking }, .cwd = self.path }, diag);
        return switch (output.term) {
            .exited => |code| switch (code) {
                0 => std.mem.trim(u8, output.stdout, &std.ascii.whitespace),
                // `--verify --quiet` exits 1, saying nothing, when the ref does not exist.
                1 => null,
                else => git_cli.failure(diag, .none, output),
            },
            else => git_cli.failure(diag, .none, output),
        };
    }

    /// Deletes `branch` on `origin`, like `git push --force-with-lease origin :<branch>`, unless someone has pushed to
    /// it since doup last looked at it.
    ///
    /// The lease is the tip last fetched into `refs/remotes/origin/<branch>` (eg: by `branchAuthors`), so a branch
    /// vetted before deleting it is only deleted while it still holds what was vetted. A branch that was never fetched
    /// is leased at the tip `origin` has just before deleting it. The local `refs/remotes/origin/<branch>` is deleted
    /// too. `pre-push` hooks never run.
    ///
    /// A branch that does not exist on `origin`, or is deleted by someone else meanwhile, is not an error: there is
    /// nothing left to delete.
    ///
    /// Fails with:
    /// - `EmptyBranch` or `InvalidBranch` when `branch` is not a valid name.
    /// - `DeleteDefaultBranch` when `branch` is `origin`'s default branch.
    /// - `StaleLease` when `origin`'s branch has moved since it was last fetched.
    /// - `PushRejected` when `origin` refuses the deletion, eg: it is protected.
    pub fn deleteRemoteBranch(self: ClonedRepo, branch: []const u8, diag: ?*Diagnostics) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try validateBranch(branch, diag);
        const tips = try self.remoteTips(arena, branch, diag);
        if (std.mem.eql(u8, tips.default_branch, branch)) return errors.fail(diag, error.DeleteDefaultBranch, .{ .branch = branch });
        const remote_tip = tips.branch_tip orelse return;
        const lease = try self.trackingTip(arena, branch, diag) orelse remote_tip;
        return self.deleteRemoteBranchAt(branch, lease, diag);
    }

    /// Like `deleteRemoteBranch`, but with the lease given rather than looked up: `origin`'s `branch` is only deleted
    /// while it is still at `lease`. Pass the tip the branch was vetted at.
    ///
    /// `origin` is only reached to push the deletion (& to check the branch is gone, should the lease fail), so
    /// `origin`'s default branch is not looked up & refused here, unlike `deleteRemoteBranch`. Most remotes refuse to
    /// delete it themselves.
    ///
    /// The clone is only written to when it has a tracking ref for `branch` to delete, ie: when `branch` was fetched
    /// into it (eg: by `branchStatus`, but not `branchStatusIsolated`).
    ///
    /// Fails as `deleteRemoteBranch` does, other than with `DeleteDefaultBranch`.
    pub fn deleteRemoteBranchAt(self: ClonedRepo, branch: []const u8, lease: []const u8, diag: ?*Diagnostics) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try validateBranch(branch, diag);
        self.pushDelete(arena, branch, lease, diag) catch |err| switch (err) {
            // A lease also fails when the branch is already gone, which is what was wanted.
            error.StaleLease => {
                const tips = try self.remoteTips(arena, branch, diag);
                if (tips.branch_tip != null) return errors.fail(diag, error.StaleLease, .{ .branch = branch });
                if (diag) |d| d.reset();
            },
            else => return err,
        };
    }

    /// Deletes `branch` on `origin` as long as it is still at `lease`, then deletes the local
    /// `refs/remotes/origin/<branch>` if the clone has it.
    fn pushDelete(self: ClonedRepo, arena: Allocator, branch: []const u8, lease: []const u8, diag: ?*Diagnostics) Error!void {
        {
            const agent = try self.startAgent(diag);
            defer if (agent) |a| a.stop();
            const invocation = try git_cli.deleteInvocation(arena, self.remote(), branch, lease, agent, diag);
            _ = try git_cli.run(self.git, arena, invocation, .{ .push = .{ .url = self.url, .branch = branch } }, diag);
        }
        // Push only prunes the tracking ref when the fetch refspec covers it, which a single-branch clone's does not.
        // Only deleted when there is one, as deleting a ref locks `packed-refs`.
        if (try self.trackingTip(arena, branch, diag) == null) return;
        const tracking = try std.fmt.allocPrint(arena, "refs/remotes/origin/{s}", .{branch});
        _ = try self.local(arena, &.{ "update-ref", "-d", tracking }, diag);
    }

    /// Checks out `branch` in a new linked worktree in a temp dir, like `git worktree add --no-track -B <branch> <tmp>
    /// HEAD`, leaving this clone's own working tree alone. Free it with `Worktree.deinit` (after `remove`, or not).
    ///
    /// The branch starts at the clone's `HEAD` (the default branch, unless the clone was made with
    /// `CloneOptions.branch`), replacing any local branch of that name. `origin`'s tip of `branch` is recorded first,
    /// as the lease for `Worktree.pushForce`.
    ///
    /// Hooks never run in the worktree and its commits are never signed, whatever the user's git config says.
    ///
    /// Fails with `EmptyBranch` or `InvalidBranch` when `branch` is not a valid name, or another `Error` when the
    /// remote can't be reached or the worktree can't be created, eg: because `branch` is already checked out in this
    /// clone.
    pub fn worktreeAdd(self: ClonedRepo, branch: []const u8, diag: ?*Diagnostics) Error!Worktree {
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        try validateBranch(branch, diag);
        const tips = try self.remoteTips(arena_state.allocator(), branch, diag);
        return self.worktreeAddAt(branch, tips.branch_tip, diag);
    }

    /// Like `worktreeAdd`, but with the lease given rather than looked up, so `origin` is not reached:
    /// `Worktree.pushForce` only overwrites `origin`'s `branch` while it is still at `lease`, or while it still does
    /// not exist when `lease` is `null`.
    ///
    /// Pass the tip the branch was vetted at (eg: by `branchStatusIsolated`), so a branch that someone pushed to since
    /// is never overwritten.
    ///
    /// Fails as `worktreeAdd` does.
    pub fn worktreeAddAt(self: ClonedRepo, branch: []const u8, lease: ?[]const u8, diag: ?*Diagnostics) Error!Worktree {
        try validateBranch(branch, diag);
        var worktree = try Worktree.create(self, branch, lease, diag);
        errdefer worktree.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(self.git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        _ = try git_cli.run(self.git, arena, try git_cli.worktreeAddInvocation(arena, worktree.ref()), .none, diag);
        return worktree;
    }
};

/// Whether one of `commits` has `id` as a parent. The fetch stops where a branch leaves the default branch, but raw
/// commits keep their parent ids, so a commit built on (or merging in) the default branch's tip still names it.
fn anyHasParent(commits: []const GitCommit, id: []const u8) bool {
    for (commits) |commit| for (commit.parents) |parent| if (std.mem.eql(u8, parent, id)) return true;
    return false;
}

/// The email addresses of `commits`' authors, sorted and free of duplicates. Free the result with `freeStrings`.
fn authorsOf(allocator: Allocator, commits: []const GitCommit) Allocator.Error![]const []const u8 {
    const emails = try allocator.alloc([]const u8, commits.len);
    defer allocator.free(emails);
    for (commits, emails) |commit, *email| email.* = commit.author_email;
    return sortedUnique(allocator, emails);
}

/// A sorted, deduplicated copy of `names`. Free the result with `freeStrings`.
fn sortedUnique(allocator: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    const sorted = try allocator.dupe([]const u8, names);
    defer allocator.free(sorted);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var unique: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (unique.items) |s| allocator.free(s);
        unique.deinit(allocator);
    }
    for (sorted, 0..) |name, i| {
        if (i > 0 and std.mem.eql(u8, name, sorted[i - 1])) continue;
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try unique.append(allocator, copy);
    }
    return unique.toOwnedSlice(allocator);
}

/// Checks `branch` isn't blank.
fn requireBranch(branch: []const u8, diag: ?*Diagnostics) Error!void {
    if (std.mem.trim(u8, branch, &std.ascii.whitespace).len == 0) return errors.fail(diag, error.EmptyBranch, .{});
}

/// Checks `branch` is a name a branch can have, before it is handed to git.
pub fn validateBranch(branch: []const u8, diag: ?*Diagnostics) Error!void {
    try requireBranch(branch, diag);
    if (!ref_name.isValidBranch(branch)) return errors.fail(diag, error.InvalidBranch, .{ .branch = branch });
}

const testing = std.testing;

test "format redacts secrets" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var repo = try ClonedRepo.init(.{ .gpa = testing.allocator, .io = testing.io, .env = &env }, .{
        .url = "https://u:secret@github.com/a/b.git",
        .destination = "/tmp/b",
        .auth = .{ .https = .{ .user = "u", .pass = "hunter2" } },
    });
    defer repo.deinit();
    var buf: [512]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf, "{f}", .{repo});
    try testing.expect(std.mem.find(u8, out, "secret") == null);
    try testing.expect(std.mem.find(u8, out, "hunter2") == null);
    try testing.expect(std.mem.find(u8, out, "doup[bot]") != null);
}

test "sortedUnique sorts and deduplicates" {
    const out = try sortedUnique(testing.allocator, &.{ "b", "a", "b", "c", "a" });
    defer freeStrings(testing.allocator, out);
    try testing.expectEqual(3, out.len);
    try testing.expectEqualStrings("a", out[0]);
    try testing.expectEqualStrings("b", out[1]);
    try testing.expectEqualStrings("c", out[2]);
}

test "validateBranch refuses blank and invalid names" {
    try testing.expectError(error.EmptyBranch, validateBranch(" ", null));
    try testing.expectError(error.InvalidBranch, validateBranch("a..b", null));
    try validateBranch("doup/x", null);
}
