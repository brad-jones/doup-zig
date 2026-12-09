//! Clones from real remotes on GitHub, so these need network access.
//!
//! The SSH test needs a repo and a read-only deploy key for it. It is skipped unless `DOUP_TEST_SSH_URL` &
//! `DOUP_TEST_SSH_KEY` are set (eg: in `.env`, which `task` loads), and fails in CI (`CI` set) if they are missing.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const doup_git = @import("doup_git");
const support = @import("support/fixture.zig");

/// A temp dir to clone into, with the env git runs with: this process's own, as reaching GitHub may need the user's
/// proxies & certificates.
const Sandbox = struct {
    env: std.process.Environ.Map,
    dir: []const u8,

    fn init() !Sandbox {
        var env = try testing.environ.createMap(testing.allocator);
        errdefer env.deinit();
        var random: [8]u8 = undefined;
        testing.io.random(&random);
        const name = try std.fmt.allocPrint(testing.allocator, "doup-git-github-{s}", .{&std.fmt.bytesToHex(random, .lower)});
        defer testing.allocator.free(name);
        const dir = try std.fs.path.join(testing.allocator, &.{ support.tempBase(&env), name });
        errdefer testing.allocator.free(dir);
        try Io.Dir.cwd().createDirPath(testing.io, dir);
        return .{ .env = env, .dir = dir };
    }

    fn deinit(self: *Sandbox) void {
        if (Io.Dir.cwd().deleteTree(testing.io, self.dir)) |_| {} else |_| {}
        testing.allocator.free(self.dir);
        self.env.deinit();
    }

    fn git(self: *Sandbox) doup_git.Git {
        return .{ .gpa = testing.allocator, .io = testing.io, .env = &self.env };
    }

    fn path(self: *Sandbox, name: []const u8) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.dir, name });
    }
};

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

test "clones a public https repository" {
    var sandbox: Sandbox = try .init();
    defer sandbox.deinit();
    const dest = try sandbox.path("clone");
    defer testing.allocator.free(dest);
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var repo = sandbox.git().clone(.{ .url = "https://github.com/octocat/Hello-World.git", .destination = dest, .depth = 1 }, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    defer repo.deinit();

    const readme = try sandbox.path("clone/README");
    defer testing.allocator.free(readme);
    try testing.expect(support.exists(readme));

    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try testing.expect(contains(branches, "master"));
    const default = try repo.defaultBranch(testing.allocator, null);
    defer testing.allocator.free(default);
    try testing.expectEqualStrings("master", default);

    const commits = try repo.branchCommits(testing.allocator, "master", null);
    defer doup_git.freeCommits(testing.allocator, commits);
    try testing.expectEqual(0, commits.len);
    // `test` has commits of its own, which only a shallow-exclude fetch over HTTPS can find here.
    const authors = try repo.branchAuthors(testing.allocator, "test", null);
    defer doup_git.freeStrings(testing.allocator, authors);
    try testing.expect(authors.len > 0);
}

test "clones over ssh with an in-memory key" {
    const url = testing.environ.getAlloc(testing.allocator, "DOUP_TEST_SSH_URL") catch null;
    defer if (url) |u| testing.allocator.free(u);
    const key = testing.environ.getAlloc(testing.allocator, "DOUP_TEST_SSH_KEY") catch null;
    defer if (key) |k| testing.allocator.free(k);
    if (url == null or key == null or url.?.len == 0 or key.?.len == 0) {
        if (testing.environ.containsUnempty(testing.allocator, "CI") catch false) {
            std.debug.print("set DOUP_TEST_SSH_URL and DOUP_TEST_SSH_KEY to run\n", .{});
            return error.MissingSshTestRemote;
        }
        return error.SkipZigTest;
    }

    var sandbox: Sandbox = try .init();
    defer sandbox.deinit();
    const dest = try sandbox.path("clone");
    defer testing.allocator.free(dest);
    var diag: doup_git.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var repo = sandbox.git().clone(.{ .url = url.?, .destination = dest, .depth = 1, .auth = .{ .ssh = .{ .key = key.? } } }, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    defer repo.deinit();

    const readme = try sandbox.path("clone/README.md");
    defer testing.allocator.free(readme);
    try testing.expect(support.exists(readme));
    // The key is only held in memory, so this proves the clone's auth is reused.
    const branches = try repo.listRemoteBranches(testing.allocator, null);
    defer doup_git.freeStrings(testing.allocator, branches);
    try testing.expect(branches.len > 0);
    const default = try repo.defaultBranch(testing.allocator, null);
    defer testing.allocator.free(default);
    try testing.expect(default.len > 0);
}
