//! `host-api.run` against a real Docker daemon: mounts, ownership, exit codes, the cache, & (with
//! `DOUP_TEST_PROXY_IMAGE`) the sidecar proxy that's a proxied container's only route anywhere.
//!
//! Skipped when no daemon is reachable or busybox can't be pulled.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const doup_docker = @import("doup_docker");
const doup_proxy = @import("doup_proxy");
const host = @import("doup_plugin_host");
const runner = host.container_runner;

const image = "docker.io/library/busybox:stable";

/// The dirs every container gets, & the env Docker is found with. `null` (skip) without Docker.
const Dirs = struct {
    env: std.process.Environ.Map,
    workspace: host.tmp_dir.TmpDir,
    init_dir: host.tmp_dir.TmpDir,
    cache: host.tmp_dir.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init(self: *Dirs) !void {
        self.env = try testing.environ.createMap(testing.allocator);
        errdefer self.env.deinit();
        var docker = doup_docker.Docker.connect(testing.allocator, testing.io, &self.env, null) catch {
            std.debug.print("skipped, docker is unavailable\n", .{});
            return error.SkipZigTest;
        };
        defer docker.deinit();
        if (!try docker.imageExists(image, null)) docker.pullImage(image, null) catch return error.SkipZigTest;
        self.workspace = try .create(testing.allocator, testing.io, &self.env, "doup-test-workspace-", false);
        self.init_dir = try .create(testing.allocator, testing.io, &self.env, "doup-test-init-", false);
        self.cache = try .create(testing.allocator, testing.io, &self.env, "doup-test-cache-", false);
        self.arena = .init(testing.allocator);
    }

    fn deinit(self: *Dirs) void {
        self.arena.deinit();
        self.cache.deinit(testing.allocator, testing.io);
        self.init_dir.deinit(testing.allocator, testing.io);
        self.workspace.deinit(testing.allocator, testing.io);
        self.env.deinit();
    }

    fn context(self: *Dirs) runner.Context {
        return .{ .gpa = testing.allocator, .io = testing.io, .env = &self.env };
    }

    fn policy(self: *Dirs, workspace_read_only: bool, network: runner.ContainerNetwork) runner.ContainerPolicy {
        return .{ .allowed = .{
            .plugin = "test",
            .mounts = .{ .workspace = self.workspace.path, .workspace_read_only = workspace_read_only, .init = self.init_dir.path, .cache = self.cache.path },
            .network = network,
        } };
    }

    fn run(self: *Dirs, policy_: runner.ContainerPolicy, command: []const []const u8) !host.wit.RunResult {
        return runner.run(self.context(), self.arena.allocator(), policy_, .{
            .image = image,
            .command = command,
            .env = &.{.{ "GREETING", "hello" }},
        });
    }
};

test "containers run against the mounted dirs, as the workspace's owner" {
    var d: Dirs = undefined;
    try d.init();
    defer d.deinit();
    const a = d.arena.allocator();
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try d.init_dir.join(a, "run.sh"), .data = "echo \"$GREETING from $(pwd)\" | tee out.txt\n" });
    const policy = d.policy(false, .none);

    const output = (try d.run(policy, &.{ "sh", "/container-init/run.sh" })).ok;
    try testing.expectEqualStrings("hello from /workspace\n", output.stdout);
    const out = try d.workspace.join(a, "out.txt");
    try testing.expectEqualStrings("hello from /workspace\n", try Io.Dir.cwd().readFileAlloc(testing.io, out, a, .unlimited));
    if (builtin.os.tag == .linux) {
        try testing.expectEqualStrings((try host.tmp_dir.owner(a, d.workspace.path)).?, (try host.tmp_dir.owner(a, out)).?);
    }

    // /container-init is read-only.
    const exited = (try d.run(policy, &.{ "touch", "/container-init/new" })).err.exited;
    try testing.expectEqual(@as(?i64, 1), exited.code);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, try d.init_dir.join(a, "new"), .{}));

    // The cache is writable & persists between runs.
    _ = (try d.run(policy, &.{ "sh", "-c", "echo cached > /container-cache/hit" })).ok;
    try testing.expectEqualStrings("cached\n", (try d.run(policy, &.{ "cat", "/container-cache/hit" })).ok.stdout);

    // No network at all.
    const offline = (try d.run(policy, &.{ "sh", "-c", "wget -T 2 -q -O- http://1.1.1.1/ || echo offline" })).ok;
    try testing.expect(std.mem.indexOf(u8, offline.stdout, "offline") != null);
}

test "a failed command keeps the tail of its stderr" {
    var d: Dirs = undefined;
    try d.init();
    defer d.deinit();
    const exited = (try d.run(d.policy(true, .none), &.{ "sh", "-c", "echo out; echo oops >&2; exit 3" })).err.exited;
    try testing.expectEqual(@as(?i64, 3), exited.code);
    try testing.expectEqualStrings("out\n", exited.stdout);
    try testing.expectEqualStrings("oops", exited.stderr);

    // An image that doesn't exist is a runtime error, not a crash.
    const missing = try runner.run(d.context(), d.arena.allocator(), d.policy(true, .none), .{ .image = "doup.invalid/nope:never", .command = &.{"true"} });
    try testing.expect(missing.err == .runtime);
}

test "proxied containers only reach the network through their proxy (DOUP_TEST_PROXY_IMAGE)" {
    const proxy_image = testing.environ.getAlloc(testing.allocator, "DOUP_TEST_PROXY_IMAGE") catch {
        std.debug.print("skipped, DOUP_TEST_PROXY_IMAGE is unset\n", .{});
        return error.SkipZigTest;
    };
    defer testing.allocator.free(proxy_image);
    var d: Dirs = undefined;
    try d.init();
    defer d.deinit();
    var proxy_cache = try host.tmp_dir.TmpDir.create(testing.allocator, testing.io, &d.env, "doup-test-proxy-cache-", false);
    defer proxy_cache.deinit(testing.allocator, testing.io);

    const sidecar: runner.Sidecar = .{
        .plugin = "test",
        .image = proxy_image,
        .session = .{ .id = "test", .allow = &.{"allowed.example"}, .cache = true },
        .cache = .{ .dir = proxy_cache.path, .options = .{} },
    };
    const script = "head -1 $SSL_CERT_FILE; echo $HTTP_PROXY; wget -q -O- http://denied.example/ 2>&1; " ++
        "env -u http_proxy -u HTTP_PROXY wget -T 3 -q -O- http://1.1.1.1/ >/dev/null 2>&1 || echo direct-failed";
    const result = try d.run(d.policy(false, .{ .proxied = &sidecar }), &.{ "sh", "-c", script });
    const stdout = switch (result) {
        .ok => |ok| ok.stdout,
        .err => |err| {
            std.debug.print("run failed: {any}\n", .{err});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expect(std.mem.indexOf(u8, stdout, "-----BEGIN CERTIFICATE-----") != null);
    try testing.expect(std.mem.indexOf(u8, stdout, "http://" ++ doup_proxy.proxy_alias ++ ":3128") != null);
    try testing.expect(std.mem.indexOf(u8, stdout, "403") != null);
    try testing.expect(std.mem.indexOf(u8, stdout, "direct-failed") != null);

    // The proxy & its network are gone.
    var docker = try doup_docker.Docker.connect(testing.allocator, testing.io, &d.env, null);
    defer docker.deinit();
    for (try docker.listNetworks(d.arena.allocator(), "dev.doup.managed=true", null)) |name| {
        try testing.expect(!std.mem.startsWith(u8, name, "doup-"));
    }
}
