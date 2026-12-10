//! Plugins end to end on zwasm, from the WAT fixtures in `fixtures/`, built by `task build:plugin-host:fixtures` (which
//! the test tasks depend on, see `scripts/build-fixtures.ts`): what runs, & that what can't (yet) says exactly why.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const doup_config = @import("doup_config");
const doup_wkg = @import("doup_wkg");
const host = @import("doup_plugin_host");

/// A dir holding every fixture, a client & resolver for them, & the zwasm runtime.
const Fixture = struct {
    tmp: testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8,
    dir: []const u8,
    env: std.process.Environ.Map,
    packages: doup_wkg.PackageClient,
    zwasm: *host.ZwasmRuntime,
    diag: host.Diagnostics,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        self.dir = self.buf[0..try self.tmp.dir.realPath(testing.io, &self.buf)];
        inline for (.{ "platform.wasm", "ecosystem_host_api.wasm", "not_a_component.wasm" }) |name| {
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = @embedFile("fixtures/" ++ name) });
        }
        self.env = .init(testing.allocator);
        self.packages = try .init(testing.allocator, testing.io, &self.env, .{});
        self.zwasm = try .create(testing.allocator, testing.io);
        self.diag = .init(testing.allocator);
    }

    fn deinit(self: *Fixture) void {
        self.diag.deinit();
        self.zwasm.destroy();
        self.packages.deinit();
        self.env.deinit();
        self.tmp.cleanup();
    }

    fn resolver(self: *Fixture) host.ModuleResolver {
        return .{ .io = testing.io, .packages = &self.packages, .search_dirs = &.{self.dir} };
    }

    fn loadPlatform(self: *Fixture, plugin: doup_config.repo.DoupRepoPlugin, network: *const host.PluginNetwork) host.Error!host.PlatformPlugin {
        return host.PlatformPlugin.load(testing.allocator, testing.io, &self.env, self.zwasm.runtime(), plugin, self.resolver(), network, &self.diag);
    }

    fn message(self: *Fixture) ![]const u8 {
        return std.fmt.allocPrint(self.diag.arena.allocator(), "{f}", .{self.diag});
    }
};

test "a platform plugin is compiled, instantiated & configured by zwasm" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var plugin = try f.loadPlatform(.{ .use = "platform.wasm" }, &.none);
    defer plugin.deinit();
    try testing.expect(std.mem.startsWith(u8, plugin.digest, "sha256:"));

    // Its exports are `async func`s, which zwasm can't call yet.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.RuntimeUnsupported, plugin.listOpenPrs(arena.allocator(), "doup/", &f.diag));
    try testing.expect(std.mem.indexOf(u8, try f.message(), "`async func`") != null);
    try testing.expectEqualStrings("list-open-prs", f.diag.detail.@"export".?);
}

test "a plugin that rejects its config fails to load, with its own error" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var with = try std.json.parseFromSlice(doup_config.repo.With, testing.allocator, "{\"token\":\"x\"}", .{});
    defer with.deinit();
    try testing.expectError(error.Configure, f.loadPlatform(.{ .use = "platform.wasm", .with = with.value }, &.none));
    const guest = f.diag.detail.guest.?;
    try testing.expectEqual(host.GuestErrorKind.invalid_config, guest.kind);
    try testing.expectEqualStrings("bad config", guest.message);
    try testing.expectEqualStrings("{\"token\":\"x\"}", guest.causes[0]);
}

test "what zwasm can't do yet is refused, saying why" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // An import an embedder can't provide.
    try testing.expectError(error.RuntimeUnsupported, host.EcosystemPlugin.load(testing.allocator, testing.io, &f.env, f.zwasm.runtime(), .{ .use = "ecosystem_host_api.wasm" }, f.resolver(), &.none, &f.diag));
    try testing.expect(std.mem.indexOf(u8, try f.message(), "doup:plugin/host-api#host-version") != null);

    // Requests that must go through doup's proxy.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const settings = try host.ProxySettings.create(testing.allocator, testing.io, &env, .{ .cache = null });
    defer settings.destroy();
    var network = try host.PluginNetwork.init(testing.allocator, testing.io, "platform", .{
        .plugin = .{ .use = "platform.wasm" },
        .secrets = &.{},
        .network = .{ .proxied = .{ .allow = &.{}, .bot_allow = &.{}, .deny = &.{}, .cache = false } },
    }, settings, null);
    defer network.deinit();
    try testing.expectError(error.RuntimeUnsupported, f.loadPlatform(.{ .use = "platform.wasm" }, &network));
    try testing.expect(std.mem.indexOf(u8, try f.message(), "doup's proxy") != null);
}

test "modules that aren't plugins of the world fail to load" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectError(error.Load, f.loadPlatform(.{ .use = "not_a_component.wasm" }, &.none));
    try testing.expect(std.mem.indexOf(u8, try f.message(), "core module") != null);

    try testing.expectError(error.Load, host.EcosystemPlugin.load(testing.allocator, testing.io, &f.env, f.zwasm.runtime(), .{ .use = "platform.wasm" }, f.resolver(), &.none, &f.diag));
    try testing.expect(std.mem.indexOf(u8, try f.message(), "does not export `discover-deps`") != null);

    try testing.expectError(error.NotFound, f.loadPlatform(.{ .use = "missing.wasm" }, &.none));
}

test "the fixtures are analyzed as zwasm sees them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const platform = try host.zwasm_runtime.analyze(arena.allocator(), @embedFile("fixtures/platform.wasm"));
    try testing.expectEqual(@as(usize, 0), platform.blockers.len);
    try testing.expect(!platform.findExport("configure").?.is_async);
    try testing.expect(platform.findExport("inspect-branches").?.is_async);

    const ecosystem = try host.zwasm_runtime.analyze(arena.allocator(), @embedFile("fixtures/ecosystem_host_api.wasm"));
    try testing.expectEqual(@as(usize, 1), ecosystem.blockers.len);
    try testing.expectError(error.NotAComponent, host.zwasm_runtime.analyze(arena.allocator(), @embedFile("fixtures/not_a_component.wasm")));
    try testing.expectError(error.InvalidComponent, host.zwasm_runtime.analyze(arena.allocator(), "not wasm at all"));
}

test "a locked package plugin is resolved from its registry & cache" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A local registry, with the platform fixture published as `test:platform@0.1.0`.
    const registry = try std.fs.path.join(a, &.{ f.dir, "registry" });
    const package_dir = try std.fs.path.join(a, &.{ registry, "test", "platform" });
    try Io.Dir.cwd().createDirPath(testing.io, package_dir);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ package_dir, "0.1.0.wasm" }), .data = @embedFile("fixtures/platform.wasm") });
    var config: doup_wkg.Config = .empty(testing.allocator);
    try config.mergeToml(try std.fmt.allocPrint(a, "[namespace_registries]\ntest = \"local\"\n[registry.local.local]\nroot = \"{s}\"", .{registry}), "test", null);
    var packages: doup_wkg.PackageClient = try .init(testing.allocator, testing.io, &f.env, .{ .config = config, .cache_dir = try std.fs.path.join(a, &.{ f.dir, "cache" }) });
    defer packages.deinit();

    var lock: doup_config.lock.DoupLockFile = .init(testing.allocator);
    defer lock.deinit();
    const spec: doup_config.repo.PackageSpec = .{ .name = "test:platform", .requirement = "^0.1" };
    try lock.insert(spec, try packages.lock(a, spec, null));

    const resolver: host.ModuleResolver = .{ .io = testing.io, .packages = &packages, .lock = &lock };
    const module = try resolver.resolve(a, .{ .use = "test:platform@^0.1" }, &f.diag);
    try testing.expectEqualStrings(lock.packages.items[0].versions.items[0].digest, module.digest);

    var plugin = try host.PlatformPlugin.load(testing.allocator, testing.io, &f.env, f.zwasm.runtime(), .{ .use = "test:platform@^0.1" }, resolver, &.none, &f.diag);
    defer plugin.deinit();
    try testing.expectEqualStrings(module.digest, plugin.digest);
}

test "a real doup plugin can't run on zwasm yet (DOUP_TEST_NETWORK=1)" {
    const enabled = testing.environ.getAlloc(testing.allocator, "DOUP_TEST_NETWORK") catch return error.SkipZigTest;
    defer testing.allocator.free(enabled);
    if (!std.mem.eql(u8, enabled, "1")) return error.SkipZigTest;

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var config: doup_wkg.Config = try .init(testing.allocator);
    try config.mergeToml(doup_wkg.config.builtin_toml, "<built in>", null);
    var packages: doup_wkg.PackageClient = try .init(testing.allocator, testing.io, &f.env, .{ .config = config, .cache_dir = try std.fs.path.join(a, &.{ f.dir, "cache" }) });
    defer packages.deinit();
    var lock: doup_config.lock.DoupLockFile = .init(testing.allocator);
    defer lock.deinit();
    const spec: doup_config.repo.PackageSpec = .{ .name = "doup:platform-plugin-github", .requirement = "*" };
    try lock.insert(spec, try packages.lock(a, spec, null));

    const resolver: host.ModuleResolver = .{ .io = testing.io, .packages = &packages, .lock = &lock };
    const module = try resolver.resolve(a, .{ .use = "doup:platform-plugin-github" }, &f.diag);
    const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, module.path, a, .unlimited);
    const analysis = try host.zwasm_runtime.analyze(a, bytes);
    var found = false;
    for (analysis.blockers) |blocker| found = found or std.mem.indexOf(u8, blocker, "waitable-set.wait") != null;
    try testing.expect(found);
}
