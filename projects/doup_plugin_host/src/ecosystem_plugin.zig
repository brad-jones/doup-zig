//! `EcosystemPlugin`: a loaded `ecosystem` plugin, which teaches doup about a package ecosystem (eg: cargo),
//! discovering & updating dependencies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_config = @import("doup_config");
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const wit = @import("wit.zig");
const Runtime = @import("runtime.zig").Runtime;
const SessionPool = @import("session_pool.zig").SessionPool;
const PluginNetwork = @import("network.zig").PluginNetwork;
const resolver = @import("resolver.zig");
const container_runner = @import("container_runner.zig");
const TmpDir = @import("tmp_dir.zig").TmpDir;
const Preopen = @import("policy.zig").Preopen;

/// A loaded ecosystem plugin. Each call gets a session of its own, granted only what that call needs. Safe to use from
/// many threads at once.
pub const EcosystemPlugin = struct {
    pool: SessionPool,
    /// See `DoupRepoPlugin.name`, attached to the log output of the containers it runs.
    name: []const u8,
    /// See `resolver.ResolvedModule.digest`.
    digest: []const u8,

    mutex: Io.Mutex = .init,
    /// Backs the `/container-cache` dir of every container it runs, made on first use & deleted with the plugin.
    container_cache: ?TmpDir = null,

    /// A handle for `plugin`, whose wasm module is `module` & who reaches the network with `network`, which must
    /// outlive it. `env` is what containers & temp dirs are found with.
    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, runtime: Runtime, plugin: doup_config.repo.DoupRepoPlugin, module: resolver.ResolvedModule, network: *const PluginNetwork) Allocator.Error!EcosystemPlugin {
        const context: container_runner.Context = .{ .gpa = gpa, .io = io, .env = env };
        var pool: SessionPool = try .init(gpa, runtime, .ecosystem, context, plugin, module.path, network);
        errdefer pool.deinit();
        const name = try plugin.name(gpa);
        errdefer gpa.free(name);
        return .{ .pool = pool, .name = name, .digest = try gpa.dupe(u8, module.digest) };
    }

    /// Like `init`, but first finds the plugin's module with `module_resolver` (downloading a package if need be),
    /// then checks a session out & straight back in, so that loading, instantiating & configuring it fail here rather
    /// than during real work. The warmed session stays pooled.
    pub fn load(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, runtime: Runtime, plugin: doup_config.repo.DoupRepoPlugin, module_resolver: resolver.ModuleResolver, network: *const PluginNetwork, diag: ?*Diagnostics) Error!EcosystemPlugin {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const module = try module_resolver.resolve(arena.allocator(), plugin, diag);
        var self = try init(gpa, io, env, runtime, plugin, module, network);
        errdefer self.deinit();
        self.pool.checkin(try self.pool.checkout(diag));
        return self;
    }

    pub fn deinit(self: *EcosystemPlugin) void {
        const gpa = self.pool.gpa;
        if (self.container_cache) |dir| dir.deinit(gpa, self.pool.context.io);
        self.pool.deinit();
        gpa.free(self.name);
        gpa.free(self.digest);
    }

    /// Lists the dependencies found in `workspace_dir`. The guest gets a read-only view of the workspace.
    pub fn discoverDeps(self: *EcosystemPlugin, arena: Allocator, workspace_dir: []const u8, diag: ?*Diagnostics) Error![]const wit.Dependency {
        var policy = self.pool.defaultPolicy();
        const preopens = [_]Preopen{.{ .host_path = workspace_dir, .guest_path = container_runner.workspace_dir }};
        policy.preopens = &preopens;
        return self.pool.call(arena, []const wit.Dependency, "discover-deps", .{}, policy, diag);
    }

    /// Looks up the versions available for `dependency`, `null` when it's already the latest. The guest may make
    /// HTTP calls, through its network, but has no other I/O.
    pub fn lookupVersions(self: *EcosystemPlugin, arena: Allocator, dependency: wit.Dependency, diag: ?*Diagnostics) Error!?wit.Versions {
        var policy = self.pool.defaultPolicy();
        policy.http = self.pool.network.http;
        return self.pool.call(arena, ?wit.Versions, "lookup-versions", .{dependency}, policy, diag);
    }

    /// Downloads the release notes of `dependency` up to `to`. The guest may make HTTP calls, through its network, but
    /// has no other I/O.
    pub fn fetchReleaseNotes(self: *EcosystemPlugin, arena: Allocator, dependency: wit.Dependency, to: []const u8, diag: ?*Diagnostics) Error![]const wit.ReleaseNote {
        var policy = self.pool.defaultPolicy();
        policy.http = self.pool.network.http;
        return self.pool.call(arena, []const wit.ReleaseNote, "fetch-release-notes", .{ dependency, to }, policy, diag);
    }

    /// Updates every occurrence of `dependency` in `workspace_dir` to version `to`.
    ///
    /// The guest gets a read-write view of the workspace, may make HTTP calls & may run containers, both through its
    /// network: each container gets a sidecar proxy of its own (see `network`). It also gets an empty, read-write
    /// `/container-init` dir that's mounted (read-only) into those containers, keeping its scripts, config, etc out of
    /// the workspace. It's deleted after the call.
    ///
    /// Containers also get a read-write `/container-cache` dir that the guest can't see. It lives as long as this
    /// plugin, so is shared by every call, letting the tooling in the containers keep its caches (eg: downloads)
    /// between runs. The host doesn't know or care what's in it.
    pub fn applyUpdates(self: *EcosystemPlugin, arena: Allocator, workspace_dir: []const u8, dependency: wit.Dependency, to: []const u8, diag: ?*Diagnostics) Error!void {
        const context = self.pool.context;
        const cache_dir = try self.containerCacheDir(diag);
        const init_dir = TmpDir.create(context.gpa, context.io, context.env, "doup-container-init-", false) catch |err|
            return errors.wrap(diag, err, error.TempDir, .{ .plugin = self.pool.plugin });
        defer init_dir.deinit(context.gpa, context.io);

        var policy = self.pool.defaultPolicy();
        policy.http = self.pool.network.http;
        policy.containers = .{ .allowed = .{
            .plugin = self.name,
            .network = self.pool.network.containers,
            .mounts = .{ .workspace = workspace_dir, .workspace_read_only = false, .init = init_dir.path, .cache = cache_dir },
        } };
        const preopens = [_]Preopen{
            .{ .host_path = workspace_dir, .guest_path = container_runner.workspace_dir, .writable = true },
            .{ .host_path = init_dir.path, .guest_path = container_runner.init_dir, .writable = true },
        };
        policy.preopens = &preopens;
        return self.pool.call(arena, void, "apply-updates", .{ dependency, to }, policy, diag);
    }

    /// The host path of the `/container-cache` dir, made on first use.
    fn containerCacheDir(self: *EcosystemPlugin, diag: ?*Diagnostics) Error![]const u8 {
        const context = self.pool.context;
        self.mutex.lockUncancelable(context.io);
        defer self.mutex.unlock(context.io);
        if (self.container_cache == null) {
            self.container_cache = TmpDir.create(context.gpa, context.io, context.env, "doup-container-cache-", false) catch |err|
                return errors.wrap(diag, err, error.TempDir, .{ .plugin = self.pool.plugin });
        }
        return self.container_cache.?.path;
    }
};
