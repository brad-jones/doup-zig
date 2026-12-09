//! Shells out to the `git` executable found on `PATH`: building each invocation, running it, & reading what it says.
//!
//! git always runs with `LC_ALL=C` (so its messages can be classified) & `GIT_TERMINAL_PROMPT=0` (so it never
//! prompts). Secrets only ever go in its env, never in args that `ps` can show.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const remote_url = @import("remote_url.zig");
const auth_mod = @import("auth.zig");
const Auth = auth_mod.Auth;
const Identity = @import("identity.zig").Identity;
const CloneOptions = @import("clone_options.zig").CloneOptions;
const GitCommit = @import("commit.zig").GitCommit;
const SshAgent = @import("ssh_agent.zig").SshAgent;
const Git = @import("git.zig").Git;

pub const EnvVar = [2][]const u8;

pub const Invocation = struct {
    /// Everything after `git`.
    args: []const []const u8,
    /// Where git runs, the current dir by default.
    cwd: ?[]const u8 = null,
    /// Added to (or replacing) the env git runs with.
    env: []const EnvVar = &.{},
    /// Written to git's stdin, which is otherwise empty.
    stdin: ?[]const u8 = null,
};

pub const Output = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

/// Runs git, returning how it exited & what it printed, allocated with `arena`.
pub fn exec(git: Git, arena: Allocator, invocation: Invocation, diag: ?*Diagnostics) Error!Output {
    const io = git.io;
    var env = try git.env.clone(arena);
    try env.put("LC_ALL", "C");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    for (invocation.env) |entry| try env.put(entry[0], entry[1]);
    const argv = try arena.alloc([]const u8, invocation.args.len + 1);
    argv[0] = "git";
    @memcpy(argv[1..], invocation.args);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (invocation.cwd) |cwd| .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = if (invocation.stdin != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => {
            // A missing dir to run in looks the same as a missing git.
            if (invocation.cwd) |cwd| Io.Dir.cwd().access(io, cwd, .{}) catch |cause| return errors.fileSystem(diag, cwd, cause);
            return errors.fail(diag, error.GitNotInstalled, .{});
        },
        else => return errors.fail(diag, error.CommandFailed, .{ .cause = err }),
    };
    defer child.kill(io);

    // Written while stdout is read, so neither pipe can fill up and block git.
    var feeder: ?Io.Future(void) = null;
    errdefer if (feeder) |*f| f.cancel(io);
    if (invocation.stdin) |input| {
        const pipe = child.stdin.?;
        child.stdin = null;
        feeder = io.concurrent(feed, .{ io, pipe, input }) catch blk: {
            // Without concurrency, input that fits in the pipe's buffer is still fine.
            feed(io, pipe, input);
            break :blk null;
        };
    }

    // SAFETY: both are filled in by `multi_reader.init`, as in `std.process.run`.
    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    // SAFETY: as above.
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    while (multi_reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        error.Canceled => return error.Canceled,
        else => return errors.fail(diag, error.CommandFailed, .{ .cause = err }),
    }
    multi_reader.checkAnyError() catch |err| return errors.fail(diag, error.CommandFailed, .{ .cause = err });

    const term = child.wait(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return errors.fail(diag, error.CommandFailed, .{ .cause = err }),
    };
    if (feeder) |*f| {
        f.await(io);
        feeder = null;
    }
    return .{ .term = term, .stdout = try multi_reader.toOwnedSlice(0), .stderr = try multi_reader.toOwnedSlice(1) };
}

fn feed(io: Io, pipe: Io.File, input: []const u8) void {
    defer pipe.close(io);
    // Only fails when git stopped reading, ie: it failed, which how it exits reports.
    if (pipe.writeStreamingAll(io, input)) |_| {} else |_| {}
}

/// Runs git & returns its stdout, turning a failure into the error `classifier` reads from stderr, or else
/// `CommandFailed`.
pub fn run(git: Git, arena: Allocator, invocation: Invocation, classifier: Classifier, diag: ?*Diagnostics) Error![]u8 {
    const output = try exec(git, arena, invocation, diag);
    if (output.term.success()) return output.stdout;
    return failure(diag, classifier, output);
}

/// The error a failed git run means.
pub fn failure(diag: ?*Diagnostics, classifier: Classifier, output: Output) Error {
    if (classify(diag, classifier, output.stderr)) |err| return err;
    return errors.fail(diag, error.CommandFailed, .{ .term = output.term, .stderr = std.mem.trim(u8, output.stderr, &std.ascii.whitespace) });
}

/// How to read a failure from git's stderr, as git exits 128 for nearly everything.
pub const Classifier = union(enum) {
    /// Nothing special, just `CommandFailed`.
    none,
    /// Failures reaching a remote, its URL.
    remote: []const u8,
    clone: struct { url: []const u8, branch: ?[]const u8, destination: []const u8 },
    fetch_branch: struct { url: []const u8, branch: []const u8 },
    push: struct { url: []const u8, branch: []const u8 },
    /// Failures finding the repo containing a dir.
    discover: []const u8,
};

/// The error `stderr` means for `classifier`, recorded in `diag`, or `null` when it means nothing in particular.
pub fn classify(diag: ?*Diagnostics, classifier: Classifier, stderr: []const u8) ?Error {
    switch (classifier) {
        .none => return null,
        .remote => |url| return classifyRemote(diag, url, stderr),
        .clone => |c| {
            if (c.branch) |branch| if (contains(stderr, "remote branch") and contains(stderr, "not found")) {
                return errors.fail(diag, error.BranchNotFound, .{ .branch = branch });
            };
            if (contains(stderr, "already exists and is not an empty directory")) {
                return errors.fail(diag, error.DestinationNotEmpty, .{ .path = c.destination });
            }
            return classifyRemote(diag, c.url, stderr);
        },
        .fetch_branch => |f| {
            // The first is git's own message; smart HTTP (eg: GitHub) only reports the broken response.
            if (contains(stderr, "no commits selected for shallow requests") or contains(stderr, "error processing shallow info")) {
                return errors.fail(diag, error.NoUniqueCommits, .{ .branch = f.branch });
            }
            if (contains(stderr, "couldn't find remote ref")) return errors.fail(diag, error.BranchNotFound, .{ .branch = f.branch });
            return classifyRemote(diag, f.url, stderr);
        },
        .push => |p| {
            // git reports each refused ref as ` ! [rejected] <src> -> <dst> (<reason>)`, or `[remote rejected]` when
            // `origin` refused it, even with `--quiet`.
            var lines = std.mem.splitScalar(u8, stderr, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
                if (!std.mem.startsWith(u8, line, "! [") or std.mem.find(u8, line, "rejected]") == null) continue;
                const reason = if (std.mem.findScalarLast(u8, line, '(')) |open|
                    (if (std.mem.endsWith(u8, line, ")")) line[open + 1 .. line.len - 1] else line)
                else
                    line;
                if (std.mem.eql(u8, reason, "stale info")) return errors.fail(diag, error.StaleLease, .{ .branch = p.branch });
                return errors.fail(diag, error.PushRejected, .{ .branch = p.branch, .reason = reason });
            }
            return classifyRemote(diag, p.url, stderr);
        },
        .discover => |dir| {
            for ([_][]const u8{ "not a git repository", "must be run in a work tree", "cannot use bare repository" }) |needle| {
                if (contains(stderr, needle)) return errors.fail(diag, error.NotARepo, .{ .path = dir });
            }
            return null;
        },
    }
}

/// The failures reaching any remote can have.
fn classifyRemote(diag: ?*Diagnostics, url: []const u8, stderr: []const u8) ?Error {
    const auth_failed = [_][]const u8{
        "authentication failed",     "could not read username",      "could not read password",
        "terminal prompts disabled", "invalid username or password", "permission denied (publickey",
        "returned error: 401",       "returned error: 403",
    };
    const not_found = [_][]const u8{ "repository not found", "does not appear to be a git repository", "returned error: 404" };
    const unreachable_ = [_][]const u8{
        "could not resolve host",                "connection refused", "timed out", "network is unreachable", "unable to access",
        "could not read from remote repository",
    };
    if (containsAny(stderr, &auth_failed)) return errors.fail(diag, error.AuthenticationFailed, .{ .url = url });
    if (containsAny(stderr, &not_found) or (contains(stderr, "fatal: repository '") and contains(stderr, "' not found"))) {
        return errors.fail(diag, error.RepositoryNotFound, .{ .url = url });
    }
    if (containsAny(stderr, &unreachable_)) return errors.fail(diag, error.RemoteUnreachable, .{ .url = url, .reason = lastLine(stderr) });
    return null;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (contains(haystack, needle)) return true;
    return false;
}

fn lastLine(stderr: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (line.len > 0) return std.mem.cutPrefix(u8, line, "fatal: ") orelse line;
    }
    return "";
}

/// The env a git command reaching `url` with `auth` needs. HTTPS credentials go in an `extraheader` through
/// `GIT_CONFIG_*`, SSH auth through the agent.
pub fn remoteEnv(arena: Allocator, url: []const u8, auth: ?Auth, agent: ?*const SshAgent, diag: ?*Diagnostics) Error![]const EnvVar {
    var env: std.ArrayList(EnvVar) = .empty;
    if (auth) |a| switch (a) {
        .https => |https| {
            const key = (remote_url.extraHeaderKey(arena, url) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidUrl => return errors.fail(diag, error.InvalidUrl, .{ .url = url }),
            }) orelse return errors.fail(diag, error.InvalidUrl, .{ .url = url });
            // The user's credential helpers are cleared (an empty `credential.helper` resets the list), as git would
            // otherwise fetch the user's own credentials when the header is refused, & then erase them as rejected.
            try env.appendSlice(arena, &.{
                .{ "GIT_CONFIG_COUNT", "2" },
                .{ "GIT_CONFIG_KEY_0", key },
                .{ "GIT_CONFIG_VALUE_0", try auth_mod.basicAuthHeader(arena, https.user, https.pass) },
                .{ "GIT_CONFIG_KEY_1", "credential.helper" },
                .{ "GIT_CONFIG_VALUE_1", "" },
                .{ "GCM_INTERACTIVE", "never" },
            });
        },
        .ssh => {},
    };
    if (agent) |a| try env.appendSlice(arena, &a.envVars());
    return env.items;
}

/// A clone, to reach its `origin` from.
pub const Remote = struct {
    /// The clone's working tree, where git runs.
    path: []const u8,
    url: []const u8,
    auth: ?Auth,
};

pub fn cloneInvocation(arena: Allocator, options: CloneOptions, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "clone", "--quiet" });
    if (options.branch) |branch| try args.append(arena, try std.fmt.allocPrint(arena, "--branch={s}", .{branch}));
    if (options.depth) |depth| try args.append(arena, try std.fmt.allocPrint(arena, "--depth={d}", .{depth}));
    try args.appendSlice(arena, &.{ "--", options.url, options.destination });
    return .{ .args = args.items, .env = try remoteEnv(arena, options.url, options.auth, agent, diag) };
}

fn inRemote(arena: Allocator, remote: Remote, args: []const []const u8, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    return .{ .args = args, .cwd = remote.path, .env = try remoteEnv(arena, remote.url, remote.auth, agent, diag) };
}

pub fn lsRemoteInvocation(arena: Allocator, remote: Remote, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    return inRemote(arena, remote, &.{ "ls-remote", "--heads", "origin" }, agent, diag);
}

pub fn lsRemoteTipsInvocation(arena: Allocator, remote: Remote, branch: ?[]const u8, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "ls-remote", "--symref", "origin", "HEAD" });
    if (branch) |b| try args.append(arena, try std.fmt.allocPrint(arena, "refs/heads/{s}", .{b}));
    return inRemote(arena, remote, args.items, agent, diag);
}

pub fn lsRemoteHeadsInvocation(arena: Allocator, remote: Remote, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    return inRemote(arena, remote, &.{ "ls-remote", "--symref", "origin", "HEAD", "refs/heads/*" }, agent, diag);
}

pub fn fetchBranchInvocation(arena: Allocator, remote: Remote, branch: []const u8, exclude: []const u8, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    const args = try arena.dupe([]const u8, &.{
        "fetch",
        "--quiet",
        "--no-tags",
        "--filter=blob:none",
        try std.fmt.allocPrint(arena, "--shallow-exclude=refs/heads/{s}", .{exclude}),
        "origin",
        try std.fmt.allocPrint(arena, "+refs/heads/{s}:refs/remotes/origin/{s}", .{ branch, branch }),
    });
    return inRemote(arena, remote, args, agent, diag);
}

/// Deletes `branch` on `origin` with a lease. `--no-verify` as the user's `pre-push` hook (eg: from a global
/// `core.hooksPath`) must never run.
pub fn deleteInvocation(arena: Allocator, remote: Remote, branch: []const u8, lease: []const u8, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    const args = try arena.dupe([]const u8, &.{
        "push",
        "--quiet",
        "--no-verify",
        try std.fmt.allocPrint(arena, "--force-with-lease=refs/heads/{s}:{s}", .{ branch, lease }),
        "origin",
        try std.fmt.allocPrint(arena, ":refs/heads/{s}", .{branch}),
    });
    return inRemote(arena, remote, args, agent, diag);
}

/// A linked worktree, to run git in.
pub const WorktreeRef = struct {
    /// The worktree's working tree.
    path: []const u8,
    /// An always empty hooks path.
    hooks_path: []const u8,
    /// The clone's working tree.
    repo_path: []const u8,
    identity: Identity,
    branch: []const u8,
};

/// Runs git `args` in `worktree` as the clone's identity, with an empty hooks path so none of the user's hooks run.
pub fn inWorktree(arena: Allocator, worktree: WorktreeRef, args: []const []const u8) Allocator.Error!Invocation {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "core.hooksPath={s}", .{worktree.hooks_path}) });
    try all.appendSlice(arena, args);
    return .{ .args = all.items, .cwd = worktree.path, .env = try arena.dupe(EnvVar, &worktree.identity.envVars()) };
}

/// `git worktree add --no-track -B <branch> <path> HEAD`, run in the clone.
pub fn worktreeAddInvocation(arena: Allocator, worktree: WorktreeRef) Allocator.Error!Invocation {
    var invocation = try inWorktree(arena, worktree, &.{ "worktree", "add", "--quiet", "--no-track", "-B", worktree.branch, worktree.path, "HEAD" });
    invocation.cwd = worktree.repo_path;
    return invocation;
}

pub fn commitInvocation(arena: Allocator, worktree: WorktreeRef, message: []const u8) Allocator.Error!Invocation {
    const message_arg = try std.fmt.allocPrint(arena, "--message={s}", .{message});
    return inWorktree(arena, worktree, &.{ "-c", "commit.gpgsign=false", "commit", "--quiet", "--no-verify", message_arg });
}

pub const Push = union(enum) {
    fast_forward,
    /// Overwrite the branch as long as `origin` still has it at this id, or not at all for `null`.
    force_with_lease: ?[]const u8,
};

/// Pushes exactly `id`, so what is returned is what was pushed.
pub fn pushInvocation(arena: Allocator, worktree: WorktreeRef, remote: Remote, id: []const u8, mode: Push, agent: ?*const SshAgent, diag: ?*Diagnostics) Error!Invocation {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "push", "--quiet", "--no-verify" });
    switch (mode) {
        .fast_forward => {},
        .force_with_lease => |lease| try args.append(arena, try std.fmt.allocPrint(arena, "--force-with-lease=refs/heads/{s}:{s}", .{ worktree.branch, lease orelse "" })),
    }
    try args.appendSlice(arena, &.{ "origin", try std.fmt.allocPrint(arena, "{s}:refs/heads/{s}", .{ id, worktree.branch }) });
    var invocation = try inWorktree(arena, worktree, args.items);
    invocation.env = try std.mem.concat(arena, EnvVar, &.{ invocation.env, try remoteEnv(arena, remote.url, remote.auth, agent, diag) });
    return invocation;
}

/// Reads branch names from `git ls-remote --heads` lines, `<oid>\trefs/heads/<name>`. Borrows from `stdout`.
pub fn parseLsRemote(arena: Allocator, stdout: []const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        _, const name = std.mem.cutScalar(u8, line, '\t') orelse continue;
        if (std.mem.cutPrefix(u8, std.mem.trimEnd(u8, name, " \t\r"), "refs/heads/")) |branch| try names.append(arena, branch);
    }
    return names.items;
}

/// Reads `git cat-file --batch` output: per object, `<id> <type> <size>\n<content>\n`. Free the result with
/// `commit.freeCommits`.
pub fn parseCatFileBatch(allocator: Allocator, stdout: []const u8, diag: ?*Diagnostics) Error![]GitCommit {
    var commits: std.ArrayList(GitCommit) = .empty;
    errdefer {
        for (commits.items) |commit| commit.deinit(allocator);
        commits.deinit(allocator);
    }
    var rest = stdout;
    while (rest.len > 0) {
        const header_end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var fields = std.mem.splitScalar(u8, rest[0..header_end], ' ');
        const id = fields.next().?;
        const kind = fields.next();
        const size_text = fields.next();
        if (kind == null or !std.mem.eql(u8, kind.?, "commit") or size_text == null) return invalidCommit(diag, id);
        const size = std.fmt.parseInt(usize, size_text.?, 10) catch return invalidCommit(diag, id);
        if (rest.len < header_end + 1 + size) return invalidCommit(diag, id);
        const content = rest[header_end + 1 ..][0..size];
        try commits.append(allocator, GitCommit.parse(allocator, id, content) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCommit => return invalidCommit(diag, id),
        });
        rest = if (rest.len >= header_end + 2 + size) rest[header_end + 2 + size ..] else "";
    }
    return commits.toOwnedSlice(allocator);
}

fn invalidCommit(diag: ?*Diagnostics, id: []const u8) Error {
    return errors.fail(diag, error.InvalidCommit, .{ .id = id });
}

const testing = std.testing;

fn envOf(invocation: Invocation, key: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (invocation.env) |entry| if (std.mem.eql(u8, entry[0], key)) {
        found = entry[1];
    };
    return found;
}

fn expectArgs(expected: []const []const u8, invocation: Invocation) !void {
    try testing.expectEqual(expected.len, invocation.args.len);
    for (expected, invocation.args) |e, a| try testing.expectEqualStrings(e, a);
}

fn expectNoSecretInArgs(invocation: Invocation) !void {
    for (invocation.args) |arg| try testing.expect(std.mem.find(u8, arg, "hunter2") == null);
}

const https_auth: Auth = .{ .https = .{ .user = "user", .pass = "hunter2" } };
const https_remote: Remote = .{ .path = "/tmp/b", .url = "https://github.com/a/b.git", .auth = https_auth };

test "builds a plain clone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try cloneInvocation(arena.allocator(), .{ .url = "https://github.com/a/b.git", .destination = "/tmp/b" }, null, null);
    try expectArgs(&.{ "clone", "--quiet", "--", "https://github.com/a/b.git", "/tmp/b" }, invocation);
    try testing.expectEqual(null, envOf(invocation, "GIT_CONFIG_COUNT"));
    try testing.expectEqual(null, envOf(invocation, "GIT_SSH_COMMAND"));
}

test "passes branch and depth as single args" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try cloneInvocation(arena.allocator(), .{ .url = "https://github.com/a/b.git", .destination = "/tmp/b", .branch = "-x", .depth = 3 }, null, null);
    try expectArgs(&.{ "clone", "--quiet", "--branch=-x", "--depth=3", "--", "https://github.com/a/b.git", "/tmp/b" }, invocation);
}

test "https auth goes in an extra header, not the args" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try cloneInvocation(arena.allocator(), .{ .url = "https://github.com/a/b.git", .destination = "/tmp/b", .auth = https_auth }, null, null);
    try expectNoSecretInArgs(invocation);
    try testing.expectEqualStrings("2", envOf(invocation, "GIT_CONFIG_COUNT").?);
    try testing.expectEqualStrings("http.https://github.com/.extraheader", envOf(invocation, "GIT_CONFIG_KEY_0").?);
    try testing.expectEqualStrings("Authorization: Basic dXNlcjpodW50ZXIy", envOf(invocation, "GIT_CONFIG_VALUE_0").?);
    // The user's own credential helpers never run, so never erase the user's credentials when the token is refused.
    try testing.expectEqualStrings("credential.helper", envOf(invocation, "GIT_CONFIG_KEY_1").?);
    try testing.expectEqualStrings("", envOf(invocation, "GIT_CONFIG_VALUE_1").?);
}

test "builds ls-remote against origin in the clone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heads = try lsRemoteInvocation(a, https_remote, null, null);
    try expectArgs(&.{ "ls-remote", "--heads", "origin" }, heads);
    try testing.expectEqualStrings("/tmp/b", heads.cwd.?);
    try testing.expectEqualStrings("Authorization: Basic dXNlcjpodW50ZXIy", envOf(heads, "GIT_CONFIG_VALUE_0").?);

    try expectArgs(&.{ "ls-remote", "--symref", "origin", "HEAD", "refs/heads/doup/x" }, try lsRemoteTipsInvocation(a, https_remote, "doup/x", null, null));
    try expectArgs(&.{ "ls-remote", "--symref", "origin", "HEAD" }, try lsRemoteTipsInvocation(a, https_remote, null, null, null));
    try expectArgs(&.{ "ls-remote", "--symref", "origin", "HEAD", "refs/heads/*" }, try lsRemoteHeadsInvocation(a, https_remote, null, null));
}

test "builds a blobless branch fetch that excludes the default branch" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try fetchBranchInvocation(arena.allocator(), https_remote, "-x", "main", null, null);
    try expectArgs(&.{ "fetch", "--quiet", "--no-tags", "--filter=blob:none", "--shallow-exclude=refs/heads/main", "origin", "+refs/heads/-x:refs/remotes/origin/-x" }, invocation);
    try expectNoSecretInArgs(invocation);
    try testing.expectEqualStrings("/tmp/b", invocation.cwd.?);
}

test "builds a leased branch delete in the clone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const invocation = try deleteInvocation(arena.allocator(), https_remote, "doup/x", "2222", null, null);
    try expectArgs(&.{ "push", "--quiet", "--no-verify", "--force-with-lease=refs/heads/doup/x:2222", "origin", ":refs/heads/doup/x" }, invocation);
    try testing.expectEqualStrings("/tmp/b", invocation.cwd.?);
    try testing.expectEqualStrings("Authorization: Basic dXNlcjpodW50ZXIy", envOf(invocation, "GIT_CONFIG_VALUE_0").?);
}

const test_worktree: WorktreeRef = .{
    .path = "/tmp/wt/worktree",
    .hooks_path = "/tmp/wt/hooks",
    .repo_path = "/tmp/b",
    .identity = .default,
    .branch = "doup/x",
};

test "worktree commands disable hooks and commit as the identity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = try commitInvocation(a, test_worktree, "-m msg");
    try expectArgs(&.{ "-c", "core.hooksPath=/tmp/wt/hooks", "-c", "commit.gpgsign=false", "commit", "--quiet", "--no-verify", "--message=-m msg" }, commit);
    try testing.expectEqualStrings("/tmp/wt/worktree", commit.cwd.?);
    try testing.expectEqualStrings("doup[bot]@users.noreply.github.com", envOf(commit, "GIT_AUTHOR_EMAIL").?);
    try testing.expectEqualStrings("doup[bot]", envOf(commit, "GIT_COMMITTER_NAME").?);

    const add = try worktreeAddInvocation(a, test_worktree);
    try expectArgs(&.{ "-c", "core.hooksPath=/tmp/wt/hooks", "worktree", "add", "--quiet", "--no-track", "-B", "doup/x", "/tmp/wt/worktree", "HEAD" }, add);
    try testing.expectEqualStrings("/tmp/b", add.cwd.?);
}

test "builds pushes of an exact id with an optional lease" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ff = try pushInvocation(a, test_worktree, https_remote, "1111", .fast_forward, null, null);
    try expectNoSecretInArgs(ff);
    try testing.expectEqualStrings("Authorization: Basic dXNlcjpodW50ZXIy", envOf(ff, "GIT_CONFIG_VALUE_0").?);
    try testing.expectEqualStrings("doup[bot]", envOf(ff, "GIT_AUTHOR_NAME").?);
    try expectArgs(&.{ "-c", "core.hooksPath=/tmp/wt/hooks", "push", "--quiet", "--no-verify", "origin", "1111:refs/heads/doup/x" }, ff);
    const leased = try pushInvocation(a, test_worktree, https_remote, "1111", .{ .force_with_lease = "2222" }, null, null);
    try expectArgs(&.{ "-c", "core.hooksPath=/tmp/wt/hooks", "push", "--quiet", "--no-verify", "--force-with-lease=refs/heads/doup/x:2222", "origin", "1111:refs/heads/doup/x" }, leased);
    const absent = try pushInvocation(a, test_worktree, https_remote, "1111", .{ .force_with_lease = null }, null, null);
    try testing.expectEqualStrings("--force-with-lease=refs/heads/doup/x:", absent.args[5]);
}

test "parses branch names from ls-remote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const names = try parseLsRemote(arena.allocator(), "1111\trefs/heads/main\n2222\trefs/heads/feature/x\r\n3333\trefs/tags/v1\n\n");
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("main", names[0]);
    try testing.expectEqualStrings("feature/x", names[1]);
}

test "parses cat-file batch output" {
    const one = "tree t\nauthor A <a@x> 1 +0000\n\none\n";
    const two = "tree t\nparent p\nparent q\nauthor B <b@x> 1 +0000\n\ntwo";
    const stdout = try std.fmt.allocPrint(testing.allocator, "aaaa commit {d}\n{s}\nbbbb commit {d}\n{s}\n", .{ one.len, one, two.len, two });
    defer testing.allocator.free(stdout);
    const commits = try parseCatFileBatch(testing.allocator, stdout, null);
    defer @import("commit.zig").freeCommits(testing.allocator, commits);
    try testing.expectEqual(2, commits.len);
    try testing.expectEqualStrings("aaaa", commits[0].id);
    try testing.expectEqualStrings("bbbb", commits[1].id);
    try testing.expectEqualStrings("one\n", commits[0].message);
    try testing.expectEqualStrings("two", commits[1].message);
    try testing.expect(commits[1].isMerge());

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{ "aaaa missing\n", "aaaa blob 3\nabc\n", "aaaa commit 99\nshort\n" }) |bad| {
        try testing.expectError(error.InvalidCommit, parseCatFileBatch(testing.allocator, bad, &diag));
        try testing.expectEqualStrings("aaaa", diag.detail.id.?);
    }
}

fn expectClassified(expected: anyerror, classifier: Classifier, stderr: []const u8) !Diagnostics {
    var diag: Diagnostics = .init(testing.allocator);
    errdefer diag.deinit();
    try testing.expectEqual(expected, classify(&diag, classifier, stderr).?);
    if (diag.detail.url) |url| try testing.expect(std.mem.find(u8, url, "secret") == null);
    return diag;
}

test "classifies push failures" {
    const push: Classifier = .{ .push = .{ .url = "https://u:secret@github.com/a/b.git", .branch = "doup/x" } };
    var stale = try expectClassified(error.StaleLease, push, " ! [rejected]        1111 -> doup/x (stale info)\nerror: failed to push some refs");
    stale.deinit();
    var ff = try expectClassified(error.PushRejected, push, " ! [rejected]        1111 -> doup/x (fetch first)\nerror: failed to push some refs");
    defer ff.deinit();
    try testing.expectEqualStrings("fetch first", ff.detail.reason.?);
    var hook = try expectClassified(error.PushRejected, push, " ! [remote rejected] 1111 -> doup/x (protected branch hook declined)\n");
    defer hook.deinit();
    try testing.expectEqualStrings("protected branch hook declined", hook.detail.reason.?);
    var auth = try expectClassified(error.AuthenticationFailed, push, "fatal: Authentication failed for 'https://github.com/a/b.git/'");
    auth.deinit();
    try testing.expectEqual(null, classify(null, push, "fatal: something else"));
}

test "classifies fetch, clone and discover failures" {
    const fetch: Classifier = .{ .fetch_branch = .{ .url = "file:///srv/a.git", .branch = "doup/x" } };
    var shallow = try expectClassified(error.NoUniqueCommits, fetch, "fatal: no commits selected for shallow requests\n");
    shallow.deinit();
    var missing = try expectClassified(error.BranchNotFound, fetch, "fatal: couldn't find remote ref refs/heads/doup/x\n");
    missing.deinit();

    const clone: Classifier = .{ .clone = .{ .url = "file:///srv/a.git", .branch = "nope", .destination = "/tmp/b" } };
    var branch = try expectClassified(error.BranchNotFound, clone, "warning: Could not find remote branch nope to clone.\nfatal: Remote branch nope not found in upstream origin\n");
    branch.deinit();
    var dest = try expectClassified(error.DestinationNotEmpty, clone, "fatal: destination path '/tmp/b' already exists and is not an empty directory.\n");
    dest.deinit();

    var not_repo = try expectClassified(error.NotARepo, .{ .discover = "/tmp" }, "fatal: not a git repository (or any of the parent directories): .git\n");
    not_repo.deinit();
}

test "classifies failures reaching a remote" {
    const remote: Classifier = .{ .remote = "https://u:secret@github.com/a/b.git" };
    for ([_][]const u8{ "fatal: could not read Username for 'https://github.com': terminal prompts disabled", "Permission denied (publickey).", "The requested URL returned error: 403" }) |stderr| {
        var diag = try expectClassified(error.AuthenticationFailed, remote, stderr);
        diag.deinit();
    }
    for ([_][]const u8{ "remote: Repository not found.", "fatal: '/srv/a.git' does not appear to be a git repository", "fatal: repository 'https://x/' not found" }) |stderr| {
        var diag = try expectClassified(error.RepositoryNotFound, remote, stderr);
        diag.deinit();
    }
    var unreachable_ = try expectClassified(error.RemoteUnreachable, remote, "fatal: unable to access 'https://github.com/a/b.git/': Could not resolve host: github.com\n");
    defer unreachable_.deinit();
    try testing.expectEqualStrings("unable to access 'https://github.com/a/b.git/': Could not resolve host: github.com", unreachable_.detail.reason.?);
    try testing.expectEqual(null, classify(null, remote, "fatal: something else"));
}
