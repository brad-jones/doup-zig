//! `PackageClient` end to end: locking & fetching from local registries & a (local, fake) OCI registry, the cache, &
//! everything that can go wrong. None of it needs the network.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const doup_wkg = @import("doup_wkg");
const doup_config = @import("doup_config");
const support = @import("support/registry.zig");
const PackageClient = doup_wkg.PackageClient;
const PackageSpec = doup_config.repo.PackageSpec;

fn spec(name: []const u8, requirement: []const u8) PackageSpec {
    return .{ .name = name, .requirement = requirement };
}

/// A temp dir with its absolute path.
const Tmp = struct {
    tmp: testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8,
    path: []const u8,

    fn init(self: *Tmp) !void {
        self.tmp = testing.tmpDir(.{});
        self.path = self.buf[0..try self.tmp.dir.realPath(testing.io, &self.buf)];
    }

    fn deinit(self: *Tmp) void {
        self.tmp.cleanup();
    }
};

/// A client whose `test` namespace resolves to the local registry at `registry`, caching in `cache`.
fn localClient(env: *const std.process.Environ.Map, registry: []const u8, cache: []const u8) !PackageClient {
    var config: doup_wkg.Config = .empty(testing.allocator);
    errdefer config.deinit();
    const toml = try std.fmt.allocPrint(testing.allocator,
        \\[namespace_registries]
        \\test = "local.test"
        \\[registry."local.test"]
        \\default = "local"
        \\[registry."local.test".local]
        \\root = "{s}"
    , .{registry});
    defer testing.allocator.free(toml);
    try config.mergeToml(toml, "test", null);
    return .init(testing.allocator, testing.io, env, .{ .config = config, .cache_dir = cache });
}

fn emptyEnv() !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(testing.allocator);
    try env.put("DOCKER_CONFIG", "/does/not/exist");
    return env;
}

test "locks the highest matching version, then fetches it from the cache alone" {
    var registry: Tmp = undefined;
    try registry.init();
    defer registry.deinit();
    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try support.publishLocal(testing.io, registry.path, "test", "plugin", "0.1.0", "old");
    try support.publishLocal(testing.io, registry.path, "test", "plugin", "0.1.1", "newer");
    try support.publishLocal(testing.io, registry.path, "test", "plugin", "0.2.0", "breaking");

    var client = try localClient(&env, registry.path, cache.path);
    defer client.deinit();
    const locked = try client.lock(a, spec("test:plugin", "^0.1.0"), null);
    try testing.expectEqualStrings("0.1.1", locked.version);
    try testing.expectEqual(@as(u64, 5), locked.size);
    try testing.expectEqualStrings(&support.digestOf("newer"), locked.digest);
    try testing.expectEqualStrings("^0.1.0", locked.requirement);

    // A fresh client, with a registry that doesn't exist, proves a locked package comes from the cache alone.
    var fresh = try localClient(&env, "/does/not/exist", cache.path);
    defer fresh.deinit();
    const path = try fresh.fetch(a, spec("test:plugin", "^0.1.0"), locked, null);
    try testing.expect(std.mem.startsWith(u8, path, cache.path));
    const content = try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
    try testing.expectEqualStrings("newer", content);
}

test "content that doesn't match the lock is rejected" {
    var registry: Tmp = undefined;
    try registry.init();
    defer registry.deinit();
    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var other_cache: Tmp = undefined;
    try other_cache.init();
    defer other_cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try support.publishLocal(testing.io, registry.path, "test", "plugin", "1.0.0", "original");
    var client = try localClient(&env, registry.path, cache.path);
    defer client.deinit();
    var locked = try client.lock(a, spec("test:plugin", "1"), null);

    // Republished with different content, as a mutable OCI tag could be.
    try support.publishLocal(testing.io, registry.path, "test", "plugin", "1.0.0", "tampered");
    var other = try localClient(&env, registry.path, other_cache.path);
    defer other.deinit();
    var diag: doup_wkg.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.Download, other.fetch(a, spec("test:plugin", "1"), locked, &diag));

    // Larger than it was locked with.
    locked.size = 2;
    locked.digest = &support.digestOf("tampered");
    try testing.expectError(error.Download, other.fetch(a, spec("test:plugin", "1"), locked, &diag));
    try testing.expectEqualStrings("its content is larger than the size it was locked with", diag.detail.message.?);

    locked.digest = "not-a-digest";
    try testing.expectError(error.InvalidDigest, other.fetch(a, spec("test:plugin", "1"), locked, &diag));
}

test "the available versions are listed when none match" {
    var registry: Tmp = undefined;
    try registry.init();
    defer registry.deinit();
    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try support.publishLocal(testing.io, registry.path, "test", "plugin", "0.2.0", "b");
    try support.publishLocal(testing.io, registry.path, "test", "plugin", "0.1.0", "a");
    var client = try localClient(&env, registry.path, cache.path);
    defer client.deinit();
    var diag: doup_wkg.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.NoMatchingVersion, client.lock(a, spec("test:plugin", "1"), &diag));
    const available = diag.detail.available.?;
    try testing.expectEqual(@as(usize, 2), available.len);
    try testing.expectEqualStrings("0.1.0", available[0]);
    try testing.expectEqualStrings("0.2.0", available[1]);

    try testing.expectError(error.PackageNotFound, client.lock(a, spec("test:missing", "*"), &diag));
    try testing.expectError(error.NoRegistry, client.lock(a, spec("acme:plugin", "*"), &diag));
    try testing.expectError(error.InvalidReference, client.lock(a, spec("not a package", "*"), &diag));
}

test "packages are locked & fetched from an OCI registry, through its bearer challenge" {
    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const oci = try support.FakeOci.start(testing.allocator, testing.io);
    defer oci.stop();
    oci.prefix = "acme/";
    try oci.publish("acme/test/plugin", "0.1.0", "first");
    try oci.publish("acme/test/plugin", "0.2.0", "second");
    var host_buf: [64]u8 = undefined;
    const host = oci.host(&host_buf);

    // `test` maps to the registry by name, so its metadata (& so the prefix) is discovered.
    var config: doup_wkg.Config = .empty(testing.allocator);
    const toml = try std.fmt.allocPrint(a,
        \\[namespace_registries]
        \\test = "{s}"
        \\[registry."{s}".oci]
        \\protocol = "http"
    , .{ host, host });
    try config.mergeToml(toml, "test", null);
    var client: PackageClient = try .init(testing.allocator, testing.io, &env, .{ .config = config, .cache_dir = cache.path });
    defer client.deinit();

    var diag: doup_wkg.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const locked = client.lock(a, spec("test:plugin", "*"), &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    try testing.expectEqualStrings("0.2.0", locked.version);
    try testing.expectEqualStrings(&support.digestOf("second"), locked.digest);
    try testing.expectEqual(@as(u64, 6), locked.size);
    try testing.expectEqual(@as(u32, 1), oci.blobRequests());

    // Cached, so not downloaded again.
    const path = try client.fetch(a, spec("test:plugin", "*"), locked, null);
    try testing.expectEqualStrings("second", try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited));
    try testing.expectEqual(@as(u32, 1), oci.blobRequests());

    // An explicit `registry` (`host/prefix`) is OCI at that host, with packages under the prefix.
    var other_cache: Tmp = undefined;
    try other_cache.init();
    defer other_cache.deinit();
    // Only the base config's settings for the host itself (here, plain HTTP) carry over.
    var base: doup_wkg.Config = try .init(testing.allocator);
    try base.mergeToml(try std.fmt.allocPrint(a, "[registry.\"{s}\".oci]\nprotocol = \"http\"", .{host}), "base", null);
    var explicit: PackageClient = try .init(testing.allocator, testing.io, &env, .{ .config = base, .cache_dir = other_cache.path });
    defer explicit.deinit();
    var with_registry = spec("test:plugin", "^0.1");
    with_registry.registry = try std.fmt.allocPrint(a, "{s}/acme", .{host});
    const explicit_locked = try explicit.lock(a, with_registry, &diag);
    try testing.expectEqualStrings("0.1.0", explicit_locked.version);

    with_registry.registry = try std.fmt.allocPrint(a, "{s}/elsewhere", .{host});
    try testing.expectError(error.PackageNotFound, explicit.lock(a, with_registry, &diag));
    try testing.expectEqualStrings(host, diag.detail.registry.?);
}

const big_content: [256 * 1024]u8 = @splat('x');

test "concurrent fetches of the same content share one download" {
    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const oci = try support.FakeOci.start(testing.allocator, testing.io);
    defer oci.stop();
    try oci.publish("test/plugin", "1.0.0", &big_content);
    var host_buf: [64]u8 = undefined;
    const host = oci.host(&host_buf);
    var config: doup_wkg.Config = .empty(testing.allocator);
    try config.mergeToml(try std.fmt.allocPrint(a,
        \\[namespace_registries]
        \\test = {{ registry = "fake", metadata = {{ preferredProtocol = "oci", oci = {{ registry = "{s}" }} }} }}
        \\[registry.fake.oci]
        \\protocol = "http"
    , .{host}), "test", null);
    var client: PackageClient = try .init(testing.allocator, testing.io, &env, .{ .config = config, .cache_dir = cache.path });
    defer client.deinit();

    const locked: doup_config.lock.LockedVersion = .{ .requirement = "1", .version = "1.0.0", .digest = &support.digestOf(&big_content), .size = 256 * 1024 };
    const Fetch = struct {
        fn run(c: *PackageClient, l: doup_config.lock.LockedVersion, out: *anyerror![]const u8) void {
            out.* = c.fetch(std.heap.page_allocator, spec("test:plugin", "1"), l, null);
        }
    };
    var results: [4]anyerror![]const u8 = undefined;
    var group: Io.Group = .init;
    for (&results) |*result| try group.concurrent(testing.io, Fetch.run, .{ &client, locked, result });
    try group.await(testing.io);
    for (results) |result| {
        const path = try result;
        defer std.heap.page_allocator.free(path);
        try testing.expect(std.mem.startsWith(u8, path, cache.path));
    }
    try testing.expectEqual(@as(u32, 1), oci.blobRequests());
}

test "a real doup plugin is locked & fetched from ghcr.io (DOUP_TEST_NETWORK=1)" {
    const enabled = testing.environ.getAlloc(testing.allocator, "DOUP_TEST_NETWORK") catch return error.SkipZigTest;
    defer testing.allocator.free(enabled);
    if (!std.mem.eql(u8, enabled, "1")) return error.SkipZigTest;

    var cache: Tmp = undefined;
    try cache.init();
    defer cache.deinit();
    var env = try emptyEnv();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Only wasm-pkg's defaults & the built in `doup` namespace, so the user's own wkg config can't change the result.
    var config: doup_wkg.Config = try .init(testing.allocator);
    try config.mergeToml(doup_wkg.config.builtin_toml, "<built in>", null);
    var client: PackageClient = try .init(testing.allocator, testing.io, &env, .{ .config = config, .cache_dir = cache.path });
    defer client.deinit();
    var diag: doup_wkg.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const locked = client.lock(a, spec("doup:platform-plugin-github", "^0.1"), &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    try testing.expect(std.mem.startsWith(u8, locked.version, "0.1."));
    const path = try client.fetch(a, spec("doup:platform-plugin-github", "^0.1"), locked, null);
    const content = try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
    try testing.expectEqual(locked.size, content.len);
    // A wasm component: the magic number, then the component layer.
    try testing.expectEqualSlices(u8, "\x00asm\x0d\x00\x01\x00", content[0..8]);
}
