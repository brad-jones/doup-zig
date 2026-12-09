//! Test fixtures for the integration tests: a bare repo on disk to clone from, served over `file://` so `--depth` and
//! `--shallow-exclude` are honoured, plus helpers to inspect clones with the real `git`.
//!
//! Every git command (the fixture's & the ones `doup_git` runs) is isolated from the developer's own git config: its
//! global config is `<fixture>/gitconfig` & its system config is ignored.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_git = @import("doup_git");

pub const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    /// The fixture's own dir, absolute & canonical, outside any other repo.
    dir: []const u8,
    /// `file://` URL of `origin.git`, the bare repo to clone.
    url: []const u8,
    /// The env `doup_git` runs git with.
    env: std.process.Environ.Map,

    /// `main` has two commits (README is "two"); `feature` adds `feature.txt` on top.
    pub fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();

        self.env = try testing.environ.createMap(testing.allocator);
        errdefer self.env.deinit();

        // In the system's temp dir, like any clone doup makes, so no other repo is found above it.
        const base = tempBase(&self.env);
        var random: [8]u8 = undefined;
        testing.io.random(&random);
        const created = try std.fs.path.join(a, &.{ base, try std.fmt.allocPrint(a, "doup-git-test-{s}", .{&std.fmt.bytesToHex(random, .lower)}) });
        try Io.Dir.cwd().createDirPath(testing.io, created);
        self.dir = try Io.Dir.cwd().realPathFileAlloc(testing.io, created, a);
        try self.env.put("GIT_CONFIG_GLOBAL", self.path("gitconfig"));
        try self.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try self.write("gitconfig", "");

        const src = self.path("src");
        try Io.Dir.cwd().createDirPath(testing.io, src);
        self.git(src, &.{ "init", "-q", "-b", "main" });
        try self.write("src/README", "one\n");
        self.git(src, &.{ "add", "." });
        self.git(src, &.{ "commit", "-q", "-m", "one" });
        try self.write("src/README", "two\n");
        self.git(src, &.{ "commit", "-q", "-am", "two" });
        self.git(src, &.{ "checkout", "-q", "-b", "feature" });
        try self.write("src/feature.txt", "feature\n");
        self.git(src, &.{ "add", "." });
        self.git(src, &.{ "commit", "-q", "-m", "feature" });
        self.git(src, &.{ "checkout", "-q", "main" });
        self.git(self.dir, &.{ "clone", "-q", "--bare", "src", "origin.git" });
        self.git(self.dir, &.{ "--git-dir=origin.git", "config", "uploadpack.allowFilter", "true" });

        self.url = fileUrl(a, self.path("origin.git"));
        return self;
    }

    pub fn deinit(self: *Fixture) void {
        if (Io.Dir.cwd().deleteTree(testing.io, self.dir)) |_| {} else |_| {}
        self.env.deinit();
        self.arena_state.deinit();
        testing.allocator.destroy(self);
    }

    /// What `doup_git` runs with.
    pub fn gitApi(self: *Fixture) doup_git.Git {
        return .{ .gpa = testing.allocator, .io = testing.io, .env = &self.env };
    }

    /// Clones as described by `options`, recording why it failed in `diag`.
    pub fn clone(self: *Fixture, options: doup_git.CloneOptions, diag: ?*doup_git.Diagnostics) !doup_git.ClonedRepo {
        return self.gitApi().clone(options, diag);
    }

    /// A `--depth 1` clone of `main` into `<fixture>/clone`.
    pub fn shallowClone(self: *Fixture) !doup_git.ClonedRepo {
        return self.clone(.{ .url = self.url, .destination = self.path("clone"), .depth = 1 }, null);
    }

    /// The absolute path of `name` in the fixture's dir.
    pub fn path(self: *Fixture, name: []const u8) []const u8 {
        return std.fs.path.join(self.arena_state.allocator(), &.{ self.dir, name }) catch @panic("OOM");
    }

    /// Writes `data` to `name` in the fixture's dir.
    pub fn write(self: *Fixture, name: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = self.path(name), .data = data });
    }

    /// Creates `branch` on the remote, pointing at `main`.
    pub fn addBranch(self: *Fixture, branch: []const u8) void {
        self.git(self.dir, &.{ "--git-dir=origin.git", "branch", branch, "main" });
    }

    /// Commits on top of `branch` on the remote as `author`, creating `branch` from `main` if needed.
    pub fn commit(self: *Fixture, branch: []const u8, author: []const u8, message: []const u8) void {
        self.inSrc(branch, author, &.{ "commit", "-q", "--allow-empty", "-m", message });
    }

    /// Merges `main` into `branch` on the remote as `author`.
    pub fn mergeMainInto(self: *Fixture, branch: []const u8, author: []const u8) void {
        self.inSrc(branch, author, &.{ "merge", "-q", "--no-ff", "--no-edit", "main" });
    }

    /// The full id `branch` points at on the remote, if it exists.
    pub fn tip(self: *Fixture, branch: []const u8) ?[]const u8 {
        const a = self.arena_state.allocator();
        const result = self.gitOutput(self.dir, "doup@example.com", &.{ "--git-dir=origin.git", "rev-parse", "-q", "--verify", std.fmt.allocPrint(a, "refs/heads/{s}", .{branch}) catch @panic("OOM") });
        if (!result.term.success()) return null;
        return std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
    }

    /// `git show -s --format=<format> <rev>` on the remote.
    pub fn show(self: *Fixture, rev: []const u8, format: []const u8) []const u8 {
        const a = self.arena_state.allocator();
        return self.gitStdout(self.dir, &.{ "--git-dir=origin.git", "show", "-s", std.fmt.allocPrint(a, "--format={s}", .{format}) catch @panic("OOM"), rev });
    }

    /// Every file in `rev`'s tree on the remote, as `name=contents` lines, sorted by name.
    pub fn files(self: *Fixture, rev: []const u8) []const u8 {
        const a = self.arena_state.allocator();
        var out: std.ArrayList(u8) = .empty;
        var names = std.mem.tokenizeScalar(u8, self.gitStdout(self.dir, &.{ "--git-dir=origin.git", "ls-tree", "-r", "--name-only", rev }), '\n');
        while (names.next()) |name| {
            const blob = self.gitStdout(self.dir, &.{ "--git-dir=origin.git", "cat-file", "blob", std.fmt.allocPrint(a, "{s}:{s}", .{ rev, name }) catch @panic("OOM") });
            out.print(a, "{s}={s}", .{ name, blob }) catch @panic("OOM");
        }
        return out.items;
    }

    /// Runs git in `cwd` as the fixture, failing the test if it fails.
    pub fn git(self: *Fixture, cwd: []const u8, args: []const []const u8) void {
        _ = self.gitStdout(cwd, args);
    }

    /// Runs git in `cwd` as the fixture, returning its stdout & failing the test if it fails.
    pub fn gitStdout(self: *Fixture, cwd: []const u8, args: []const []const u8) []const u8 {
        const result = self.gitOutput(cwd, "doup@example.com", args);
        if (!result.term.success()) std.debug.panic("git {f}: {s}", .{ fmtArgs(args), result.stderr });
        return result.stdout;
    }

    /// Runs git in `cwd` as the fixture, with commits authored by `email`.
    pub fn gitOutput(self: *Fixture, cwd: []const u8, email: []const u8, args: []const []const u8) std.process.RunResult {
        const a = self.arena_state.allocator();
        var env = self.env.clone(a) catch @panic("OOM");
        env.put("GIT_AUTHOR_NAME", "doup") catch @panic("OOM");
        env.put("GIT_AUTHOR_EMAIL", email) catch @panic("OOM");
        env.put("GIT_COMMITTER_NAME", "doup") catch @panic("OOM");
        env.put("GIT_COMMITTER_EMAIL", "doup@example.com") catch @panic("OOM");
        const argv = std.mem.concat(a, []const u8, &.{ &.{"git"}, args }) catch @panic("OOM");
        return std.process.run(a, testing.io, .{ .argv = argv, .cwd = .{ .path = cwd }, .environ_map = &env }) catch |err| std.debug.panic("git {f}: {t}", .{ fmtArgs(args), err });
    }

    /// Runs `args` in the source repo on `branch`, then pushes it to the remote.
    fn inSrc(self: *Fixture, branch: []const u8, author: []const u8, args: []const []const u8) void {
        const a = self.arena_state.allocator();
        const src = self.path("src");
        const origin = self.path("origin.git");
        const start = std.fmt.allocPrint(a, "refs/heads/{s}", .{branch}) catch @panic("OOM");
        self.git(src, &.{ "checkout", "-q", "--detach" });
        self.git(src, &.{ "fetch", "-q", "--prune", origin, "+refs/heads/*:refs/heads/*" });
        const known = self.gitOutput(src, "doup@example.com", &.{ "rev-parse", "-q", "--verify", start }).term.success();
        self.git(src, &.{ "checkout", "-q", "-B", branch, if (known) start else "refs/heads/main" });
        const result = self.gitOutput(src, author, args);
        if (!result.term.success()) std.debug.panic("git {f}: {s}", .{ fmtArgs(args), result.stderr });
        self.git(src, &.{ "push", "-q", origin, std.fmt.allocPrint(a, "+{s}:{s}", .{ branch, branch }) catch @panic("OOM") });
    }

    /// The branch the clone at `repo` has checked out, read straight from `.git/HEAD`.
    pub fn headBranch(self: *Fixture, repo: []const u8) []const u8 {
        const a = self.arena_state.allocator();
        const head = Io.Dir.cwd().readFileAlloc(testing.io, std.fs.path.join(a, &.{ repo, ".git/HEAD" }) catch @panic("OOM"), a, .unlimited) catch @panic("no HEAD");
        return std.mem.cutPrefix(u8, std.mem.trim(u8, head, &std.ascii.whitespace), "ref: refs/heads/") orelse @panic("detached HEAD");
    }

    pub fn commitCount(self: *Fixture, repo: []const u8) u32 {
        return std.fmt.parseInt(u32, std.mem.trim(u8, self.gitStdout(repo, &.{ "rev-list", "--count", "HEAD" }), &std.ascii.whitespace), 10) catch @panic("not a count");
    }

    /// The worktrees registered in the clone at `repo`, its own included.
    pub fn worktreeCount(self: *Fixture, repo: []const u8) usize {
        var count: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, self.gitStdout(repo, &.{ "worktree", "list", "--porcelain" }), '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "worktree ")) count += 1;
        }
        return count;
    }

    /// The branch checked out in a working tree, which may be a linked worktree.
    pub fn checkedOut(self: *Fixture, worktree: []const u8) []const u8 {
        return std.mem.trim(u8, self.gitStdout(worktree, &.{ "symbolic-ref", "--short", "HEAD" }), &std.ascii.whitespace);
    }

    /// The full id the clone at `repo` has in `refs/remotes/origin/<branch>`, if it has one.
    pub fn trackingTip(self: *Fixture, repo: []const u8, branch: []const u8) ?[]const u8 {
        const a = self.arena_state.allocator();
        const result = self.gitOutput(repo, "doup@example.com", &.{ "rev-parse", "-q", "--verify", std.fmt.allocPrint(a, "refs/remotes/origin/{s}", .{branch}) catch @panic("OOM") });
        if (!result.term.success()) return null;
        return std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
    }
};

fn fmtArgs(args: []const []const u8) std.fmt.Alt([]const []const u8, formatArgs) {
    return .{ .data = args };
}

fn formatArgs(args: []const []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (args, 0..) |arg, i| try w.print("{s}{s}", .{ if (i == 0) "" else " ", arg });
}

/// A `file://` URL for the absolute `path`.
pub fn fileUrl(arena: Allocator, path: []const u8) []const u8 {
    const slashed = arena.dupe(u8, path) catch @panic("OOM");
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    return std.fmt.allocPrint(arena, "file://{s}{s}", .{ if (slashed[0] == '/') "" else "/", slashed }) catch @panic("OOM");
}

/// The system's temp dir, per `env`.
pub fn tempBase(env: *const std.process.Environ.Map) []const u8 {
    if (@import("builtin").os.tag == .windows) return env.get("TEMP") orelse env.get("TMP") orelse "C:\\Windows\\Temp";
    return env.get("TMPDIR") orelse "/tmp";
}

/// Whether `path` exists.
pub fn exists(path: []const u8) bool {
    Io.Dir.cwd().access(testing.io, path, .{}) catch return false;
    return true;
}

/// Reads the file at `path`, allocated with `testing.allocator`.
pub fn read(path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
}

/// Checks `result` failed with `expected`, & that `diag` names `branch`, if given.
pub fn expectError(expected: anyerror, result: anytype, diag: *doup_git.Diagnostics, branch: ?[]const u8) !void {
    if (result) |value| {
        std.log.warn("expected error.{s}, found {any}", .{ @errorName(expected), value });
        return error.TestExpectedError;
    } else |err| {
        if (err != expected) {
            std.log.warn("expected error.{s}, found error.{s}: {f}", .{ @errorName(expected), @errorName(err), diag.* });
            return error.TestUnexpectedError;
        }
    }
    if (branch) |b| try testing.expectEqualStrings(b, diag.detail.branch.?);
}

/// Checks `actual` holds exactly `expected`, in order.
pub fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    if (expected.len != actual.len) {
        std.log.warn("expected [{f}], found [{f}]", .{ fmtArgs(expected), fmtArgs(actual) });
        return error.TestExpectedEqual;
    }
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}
