//! The entrypoint for Git operations: cloning a repo, or finding one that's already checked out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const remote_url = @import("remote_url.zig");
const git_cli = @import("git_cli.zig");
const CloneOptions = @import("clone_options.zig").CloneOptions;
const ClonedRepo = @import("cloned_repo.zig").ClonedRepo;
const LocalRepo = @import("local_repo.zig").LocalRepo;
const SshAgent = @import("ssh_agent.zig").SshAgent;

/// Everything the Git operations need from the outside world. A plain value, copied into each `ClonedRepo`.
///
/// ```zig
/// const git: Git = .{ .gpa = init.gpa, .io = init.io, .env = init.environ_map };
/// ```
pub const Git = struct {
    /// For the handles it returns (`ClonedRepo`, `Worktree`) & scratch work. Results that a function returns are
    /// allocated with the allocator passed to it instead.
    gpa: Allocator,
    /// Must support concurrency (eg: `std.Io.Threaded`) to authenticate with an SSH key, as the in-memory ssh-agent
    /// serves git's ssh while git runs.
    io: Io,
    /// The env git runs with, eg: `std.process.Init.environ_map`, so tests can isolate git from the user's config. Must
    /// outlive this & everything made with it.
    env: *const Environ.Map,

    /// Clones a repository as described by `options`, returning a handle to the new clone. Free it with `deinit`.
    ///
    /// Fails with:
    /// - `InvalidUrl`, `AuthMismatch`, `EmptyBranch`, `InvalidDepth`, `InvalidIdentity` or `DestinationNotEmpty`
    ///   when `options` are invalid, before anything is cloned.
    /// - `BranchNotFound`, `RepositoryNotFound`, `AuthenticationFailed`, `RemoteUnreachable` or another `Error` when
    ///   the clone fails. git removes what it created, & leaves an existing destination empty.
    pub fn clone(git: Git, options: CloneOptions, diag: ?*Diagnostics) Error!ClonedRepo {
        try validate(git, options, diag);
        var arena_state: std.heap.ArenaAllocator = .init(git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Must outlive git, which signs through the agent.
        const agent = try SshAgent.forAuth(git.gpa, git.io, git.env, options.auth, diag);
        defer if (agent) |a| a.stop();
        const invocation = try git_cli.cloneInvocation(arena, options, agent, diag);
        _ = try git_cli.run(git, arena, invocation, .{ .clone = .{
            .url = options.url,
            .branch = options.branch,
            .destination = options.destination,
        } }, diag);
        return ClonedRepo.init(git, options);
    }

    /// Finds the git repository checked out at, or above, `dir` & reads its `origin` remote, like `git -C <dir>
    /// rev-parse --show-toplevel` then `git config --get remote.origin.url`, without changing it. A relative `dir` is
    /// taken from the current dir. Works from a subdir of the working tree, & in a linked worktree. Free the result
    /// with `LocalRepo.deinit(allocator)`.
    ///
    /// Fails with:
    /// - `NotARepo` when `dir` is not inside a working tree (a bare repo's dir included).
    /// - `NoOrigin` when the repository has no `origin` remote.
    /// - `FileSystem` when `dir` does not exist, or another `Error` when the repository can't be read.
    pub fn discoverLocal(git: Git, allocator: Allocator, dir: []const u8, diag: ?*Diagnostics) Error!LocalRepo {
        var arena_state: std.heap.ArenaAllocator = .init(git.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const absolute = if (std.fs.path.isAbsolute(dir)) dir else blk: {
            const cwd = std.process.currentPathAlloc(git.io, arena) catch |err| return errors.fileSystem(diag, ".", err);
            break :blk try std.fs.path.resolveAlloc(arena, &.{ cwd, dir });
        };
        const stat = Io.Dir.cwd().statFile(git.io, absolute, .{}) catch |err| return errors.fileSystem(diag, absolute, err);
        if (stat.kind != .directory) return errors.fail(diag, error.NotARepo, .{ .path = absolute });

        const toplevel = try git_cli.run(git, arena, .{ .args = &.{ "rev-parse", "--show-toplevel" }, .cwd = absolute }, .{ .discover = absolute }, diag);
        // Empty, rather than an error, inside a bare repository's dir on some versions of git.
        const root = std.mem.trimEnd(u8, toplevel, "\r\n");
        if (root.len == 0) return errors.fail(diag, error.NotARepo, .{ .path = absolute });

        const output = try git_cli.exec(git, arena, .{ .args = &.{ "config", "--get", "remote.origin.url" }, .cwd = root }, diag);
        // `--get` exits 1, saying nothing, when the key is not set.
        const origin = switch (output.term) {
            .exited => |code| if (code == 0) std.mem.trimEnd(u8, output.stdout, "\r\n") else if (code == 1) "" else return git_cli.failure(diag, .none, output),
            else => return git_cli.failure(diag, .none, output),
        };
        if (origin.len == 0) return errors.fail(diag, error.NoOrigin, .{ .path = root });
        return LocalRepo.init(allocator, root, origin);
    }
};

/// Checks done up front, so bad input is refused before anything touches the disk or network.
fn validate(git: Git, options: CloneOptions, diag: ?*Diagnostics) Error!void {
    const kind = remote_url.classify(options.url) catch return errors.fail(diag, error.InvalidUrl, .{ .url = options.url });
    if (options.auth) |auth| {
        const matches = switch (auth) {
            .https => kind == .http,
            .ssh => kind == .ssh,
        };
        if (!matches) return errors.fail(diag, error.AuthMismatch, .{ .url = options.url, .auth = auth.kind() });
    }
    if (options.branch) |branch| if (std.mem.trim(u8, branch, &std.ascii.whitespace).len == 0) {
        return errors.fail(diag, error.EmptyBranch, .{});
    };
    if (options.depth == 0) return errors.fail(diag, error.InvalidDepth, .{});
    if (!options.identity.isValid()) {
        return errors.fail(diag, error.InvalidIdentity, .{ .name = options.identity.name, .email = options.identity.email });
    }
    try ensureEmptyDestination(git.io, options.destination, diag);
}

fn ensureEmptyDestination(io: Io, path: []const u8, diag: ?*Diagnostics) Error!void {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => return errors.fail(diag, error.DestinationNotEmpty, .{ .path = path }),
        else => return errors.fileSystem(diag, path, err),
    };
    defer dir.close(io);
    var it = dir.iterate();
    const entry = it.next(io) catch |err| return errors.fileSystem(diag, path, err);
    if (entry != null) return errors.fail(diag, error.DestinationNotEmpty, .{ .path = path });
}

const testing = std.testing;

fn testGit(env: *const Environ.Map) Git {
    return .{ .gpa = testing.allocator, .io = testing.io, .env = env };
}

fn expectInvalid(expected: anyerror, options: CloneOptions) !void {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(expected, validate(testGit(&env), options, &diag));
}

const https_auth: @import("auth.zig").Auth = .{ .https = .{ .user = "u", .pass = "p" } };
const ssh_auth: @import("auth.zig").Auth = .{ .ssh = .{ .key = "k" } };

test "validates before cloning" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.AuthMismatch, testGit(&env).clone(.{ .url = "git@github.com:a/b.git", .destination = "/tmp/never", .auth = https_auth }, null));
}

test "accepts valid options and an existing empty destination" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try validate(testGit(&env), .{ .url = "git@github.com:a/b.git", .destination = dir }, null);
    const missing = try std.fs.path.join(testing.allocator, &.{ dir, "b" });
    defer testing.allocator.free(missing);
    try validate(testGit(&env), .{ .url = "https://github.com/a/b.git", .destination = missing, .branch = "main", .auth = https_auth }, null);
}

test "rejects a non-empty destination or a file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "x" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try expectInvalid(error.DestinationNotEmpty, .{ .url = "git@github.com:a/b.git", .destination = dir });
    const file = try std.fs.path.join(testing.allocator, &.{ dir, "file" });
    defer testing.allocator.free(file);
    try expectInvalid(error.DestinationNotEmpty, .{ .url = "git@github.com:a/b.git", .destination = file });
}

test "rejects invalid urls, mismatched auth, blank branches, no depth & bad identities" {
    try expectInvalid(error.InvalidUrl, .{ .url = "", .destination = "/tmp/never" });
    for ([_]struct { []const u8, @import("auth.zig").Auth }{
        .{ "git@github.com:a/b.git", https_auth },
        .{ "file:///srv/repo.git", https_auth },
        .{ "https://github.com/a/b.git", ssh_auth },
        .{ "/srv/repo.git", ssh_auth },
    }) |case| try expectInvalid(error.AuthMismatch, .{ .url = case[0], .destination = "/tmp/never", .auth = case[1] });
    try expectInvalid(error.EmptyBranch, .{ .url = "git@github.com:a/b.git", .destination = "/tmp/never", .branch = " " });
    try expectInvalid(error.InvalidDepth, .{ .url = "git@github.com:a/b.git", .destination = "/tmp/never", .depth = 0 });
    try expectInvalid(error.InvalidIdentity, .{ .url = "git@github.com:a/b.git", .destination = "/tmp/never", .identity = .{ .name = "a <b>", .email = "a@x" } });
}
