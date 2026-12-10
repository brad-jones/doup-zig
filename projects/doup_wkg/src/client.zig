//! `PackageClient`: resolves & downloads wasm packages, caching what it downloads. See the module docs (`root.zig`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const semver = @import("semver");
const doup_config = @import("doup_config");
const PackageSpec = doup_config.repo.PackageSpec;
const LockedVersion = doup_config.lock.LockedVersion;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const registry = @import("registry.zig");
const cache_mod = @import("cache.zig");
const Digest = cache_mod.Digest;
const PluginCache = cache_mod.PluginCache;

const log = std.log.scoped(.doup_wkg);

/// How often a download in progress is logged.
const log_every_ns = std.time.ns_per_s;

pub const Options = struct {
    /// The config for packages without a `registry` of their own, which the client takes ownership of. `null` to load
    /// the default (see `config.loadDefault`) on first use.
    config: ?Config = null,
    /// Where packages are cached (copied), `null` for `PluginCache.defaultRoot`.
    cache_dir: ?[]const u8 = null,
    /// Downloads are shown as children of this node, eg: a progress bar for each.
    progress: std.Progress.Node = .none,
    /// Fetches a registry's metadata, `null` for `registry.fetchMetadata`.
    metadata_fetcher: ?registry.MetadataFetcher = null,
};

/// Resolves & downloads wasm packages, caching what it downloads.
///
/// Safe to use from many threads at once: the same content needed by many at once is only downloaded once.
pub const PackageClient = struct {
    gpa: Allocator,
    io: Io,
    /// Borrowed, must outlive the client.
    env: *const std.process.Environ.Map,
    progress: std.Progress.Node,
    metadata_fetcher: ?registry.MetadataFetcher,

    mutex: Io.Mutex = .init,
    /// Long lived allocations: the cache root, the loaded config, every registry's metadata.
    arena: std.heap.ArenaAllocator,
    config: ?Config,
    cache_root: ?[]const u8,
    metadata: std.array_hash_map.String(?config_mod.Metadata) = .empty,
    /// In flight & finished downloads, by digest, so concurrent fetches of the same content share one.
    downloads: std.array_hash_map.String(*Download) = .empty,

    const Download = struct {
        done: Io.Event = .unset,
        /// Allocated with the client's arena, once done.
        result: Error![]const u8 = error.Canceled,
        size: u64 = 0,
    };

    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options) Allocator.Error!PackageClient {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .progress = options.progress,
            .metadata_fetcher = options.metadata_fetcher,
            .config = options.config,
            .cache_root = if (options.cache_dir) |dir| try arena.allocator().dupe(u8, dir) else null,
            .arena = arena,
        };
    }

    pub fn deinit(self: *PackageClient) void {
        if (self.config) |*config| config.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Resolves `spec` to the highest published version matching its requirement & downloads it, so it's cached & its
    /// size is known. This is what `doup lock` records. Allocated with `arena`.
    pub fn lock(self: *PackageClient, arena: Allocator, spec: PackageSpec, diag: ?*Diagnostics) Error!LockedVersion {
        const display = try std.fmt.allocPrint(arena, "{f}", .{spec});
        const package = registry.PackageName.parse(spec.name) catch return errors.fail(diag, error.InvalidReference, .{ .package = display });
        const source = try self.resolveSource(arena, spec, package, display, diag);
        var cause: anyerror = error.Unexpected;

        const versions = registry.listVersions(arena, self.io, source, package, &cause) catch |err|
            return self.failure(diag, err, cause, display, source);
        const version = (try selectVersion(arena, versions, spec.requirement)) orelse
            return errors.fail(diag, error.NoMatchingVersion, .{ .package = display, .available = try available(arena, versions) });
        log.debug("resolved {s} to {s}", .{ display, version });
        const digest = registry.releaseDigest(arena, self.io, source, package, version, &cause) catch |err|
            return self.failure(diag, err, cause, display, source);
        const cached = try self.cachedOrDownload(source, package, version, digest, null, display, diag);
        return .{
            .requirement = try arena.dupe(u8, spec.requirement),
            .version = try arena.dupe(u8, version),
            .digest = try std.fmt.allocPrint(arena, "{f}", .{digest}),
            .size = cached.size,
        };
    }

    /// The path of the package that `locked` pins `spec` to, downloading it (verified against the locked digest &
    /// size) unless it's already cached, in which case the network isn't touched at all. Allocated with `arena`.
    pub fn fetch(self: *PackageClient, arena: Allocator, spec: PackageSpec, locked: LockedVersion, diag: ?*Diagnostics) Error![]const u8 {
        const display = try std.fmt.allocPrint(arena, "{f}", .{spec});
        const package = registry.PackageName.parse(spec.name) catch return errors.fail(diag, error.InvalidReference, .{ .package = display });
        const digest = Digest.parse(locked.digest) catch return errors.fail(diag, error.InvalidDigest, .{ .package = display });

        // The cache first, so a locked package that's cached never needs its registry resolved.
        if (try self.cachedPath(arena, digest, display, diag)) |path| return path;
        const source = try self.resolveSource(arena, spec, package, display, diag);
        const cached = try self.cachedOrDownload(source, package, locked.version, digest, locked.size, display, diag);
        return arena.dupe(u8, cached.path);
    }

    /// The cache, see `Options.cache_dir`.
    fn cache(self: *PackageClient, display: []const u8, diag: ?*Diagnostics) Error!PluginCache {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cache_root == null) {
            const root = PluginCache.defaultRoot(self.arena.allocator(), self.io, self.env) catch |err|
                return errors.wrap(diag, err, error.NoCacheDir, .{ .package = display });
            self.cache_root = root orelse return errors.fail(diag, error.NoCacheDir, .{ .package = display });
        }
        return .{ .root = self.cache_root.? };
    }

    fn cachedPath(self: *PackageClient, arena: Allocator, digest: Digest, display: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
        const plugin_cache = try self.cache(display, diag);
        const cached = plugin_cache.get(arena, self.io, digest) catch |err|
            return errors.wrap(diag, err, error.Cache, .{ .package = display, .path = plugin_cache.root });
        return if (cached) |c| c.path else null;
    }

    const Cached = struct { path: []const u8, size: u64 };

    /// The content with `digest` from the cache, else downloaded into it. Concurrent calls for the same content share
    /// one download.
    fn cachedOrDownload(
        self: *PackageClient,
        source: registry.Source,
        package: registry.PackageName,
        version: []const u8,
        digest: Digest,
        max_size: ?u64,
        display: []const u8,
        diag: ?*Diagnostics,
    ) Error!Cached {
        self.mutex.lockUncancelable(self.io);
        if (self.downloads.get(&digest.hex)) |pending| {
            self.mutex.unlock(self.io);
            try pending.done.wait(self.io);
            const path = pending.result catch |err| return errors.fail(diag, err, .{ .package = display, .message = "another download of it failed" });
            return .{ .path = path, .size = pending.size };
        }
        const pending = blk: {
            defer self.mutex.unlock(self.io);
            const a = self.arena.allocator();
            const pending = try a.create(Download);
            pending.* = .{};
            try self.downloads.put(a, try a.dupe(u8, &digest.hex), pending);
            break :blk pending;
        };

        const result = self.cachedOrDownloadUncached(source, package, version, digest, max_size, display, diag);
        self.mutex.lockUncancelable(self.io);
        if (result) |cached| {
            defer self.gpa.free(cached.path);
            pending.result = self.arena.allocator().dupe(u8, cached.path) catch error.OutOfMemory;
            pending.size = cached.size;
        } else |err| pending.result = err;
        // A failure is forgotten, so a later fetch tries again.
        if (std.meta.isError(pending.result)) _ = self.downloads.swapRemove(&digest.hex);
        self.mutex.unlock(self.io);
        pending.done.set(self.io);
        const path = try pending.result;
        return .{ .path = path, .size = pending.size };
    }

    /// Like `cachedOrDownload`, but the path is allocated with `gpa`.
    fn cachedOrDownloadUncached(
        self: *PackageClient,
        source: registry.Source,
        package: registry.PackageName,
        version: []const u8,
        digest: Digest,
        max_size: ?u64,
        display: []const u8,
        diag: ?*Diagnostics,
    ) Error!Cached {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const plugin_cache = try self.cache(display, diag);
        if (plugin_cache.get(arena, self.io, digest) catch |err| return errors.wrap(diag, err, error.Cache, .{ .package = display, .path = plugin_cache.root })) |cached| {
            log.debug("using the cached {s} at '{s}'", .{ display, cached.path });
            return .{ .path = try self.gpa.dupe(u8, cached.path), .size = cached.size };
        }

        const writer = plugin_cache.writer(self.gpa, self.io, digest) catch |err|
            return errors.wrap(diag, err, error.Cache, .{ .package = display, .path = plugin_cache.root });
        const started: Io.Timestamp = .now(self.io, .awake);
        var sink: Sink = .{ .writer = writer, .io = self.io, .display = display, .total = max_size, .last_log = started };
        sink.node = self.progress.start(display, if (max_size) |size| @intCast(@min(size, std.math.maxInt(usize))) else 0);
        defer sink.node.end();
        log.info("downloading {s} {s}", .{ display, version });

        var cause: anyerror = error.Unexpected;
        registry.download(arena, self.io, source, package, version, digest, max_size, &sink, &cause) catch |err| {
            writer.abort();
            return self.failure(diag, err, cause, display, source);
        };
        const cached = writer.finish() catch |err| {
            if (err == error.DigestMismatch) return errors.fail(diag, error.Download, .{ .package = display, .message = "its content doesn't match its digest" });
            return errors.wrap(diag, err, error.Cache, .{ .package = display, .path = plugin_cache.root });
        };
        const elapsed = started.durationTo(.now(self.io, .awake));
        log.info("downloaded {s} ({d} bytes in {d}ms)", .{ display, cached.size, elapsed.toMilliseconds() });
        return .{ .path = cached.path, .size = cached.size };
    }

    /// Writes what's downloaded into the cache, reporting progress.
    const Sink = struct {
        writer: *cache_mod.CacheWriter,
        io: Io,
        display: []const u8,
        total: ?u64,
        node: std.Progress.Node = .none,
        last_log: Io.Timestamp,
        done: u64 = 0,

        pub fn write(self: *Sink, bytes: []const u8) !void {
            try self.writer.write(bytes);
            self.done += bytes.len;
            self.node.setCompletedItems(@intCast(@min(self.done, std.math.maxInt(usize))));
            const now: Io.Timestamp = .now(self.io, .awake);
            if (self.last_log.durationTo(now).toNanoseconds() >= log_every_ns) {
                self.last_log = now;
                if (self.total) |total| {
                    log.debug("downloading {s}: {d}/{d} bytes ({d}%)", .{ self.display, self.done, total, self.done * 100 / @max(total, 1) });
                } else {
                    log.debug("downloading {s}: {d} bytes", .{ self.display, self.done });
                }
            }
        }
    };

    /// Where `spec`'s releases come from: its own `registry`, else the default config.
    fn resolveSource(self: *PackageClient, arena: Allocator, spec: PackageSpec, package: registry.PackageName, display: []const u8, diag: ?*Diagnostics) Error!registry.Source {
        var explicit: ?Config = null;
        defer if (explicit) |*c| c.deinit();
        const config: *const Config = if (spec.registry) |reg| blk: {
            const base = try self.baseConfig(diag);
            explicit = Config.explicit(self.gpa, base, package.namespace, reg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidReference => return errors.fail(diag, error.InvalidReference, .{ .package = display, .registry = reg }),
            };
            break :blk &explicit.?;
        } else try self.baseConfig(diag);

        var reason: []const u8 = "";
        const fetcher = self.metadata_fetcher orelse registry.MetadataFetcher{ .context = self, .fetch = fetchMetadataCached };
        const resolved = registry.resolve(arena, self.io, self.env, config, package, fetcher, &reason) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.NoRegistry => return errors.fail(diag, error.NoRegistry, .{ .package = display }),
            error.UnsupportedProtocol => return errors.fail(diag, error.UnsupportedProtocol, .{ .package = display, .registry = config.resolve(package.namespace).?.registry, .message = reason }),
            error.InvalidConfig => return errors.fail(diag, error.InvalidConfig, .{ .package = display, .message = reason }),
        };
        // Copied out of the explicit config, which is about to be freed.
        return switch (resolved) {
            .local => |root| .{ .local = try arena.dupe(u8, root) },
            .oci => |o| .{ .oci = .{ .registry = try arena.dupe(u8, o.registry), .prefix = try arena.dupe(u8, o.prefix), .auth = o.auth, .protocol = o.protocol } },
        };
    }

    fn baseConfig(self: *PackageClient, diag: ?*Diagnostics) Error!*const Config {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.config == null) self.config = try config_mod.loadDefault(self.gpa, self.io, self.env, diag);
        return &self.config.?;
    }

    fn fetchMetadataCached(context: ?*anyopaque, arena: Allocator, name: []const u8) ?config_mod.Metadata {
        const self: *PackageClient = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(self.io);
        if (self.metadata.get(name)) |meta| {
            self.mutex.unlock(self.io);
            return meta;
        }
        self.mutex.unlock(self.io);
        _ = arena;
        // Fetched without the lock held, at worst twice.
        var fetched_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer fetched_arena.deinit();
        const fetched = registry.fetchMetadata(self.gpa, self.io, fetched_arena.allocator(), name);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const a = self.arena.allocator();
        const copy: ?config_mod.Metadata = if (fetched) |meta| dupeMetadata(a, meta) catch return fetched else null;
        // Only a cache, so failing to keep it isn't an error.
        self.metadata.put(a, a.dupe(u8, name) catch return copy, copy) catch return copy;
        return copy;
    }

    fn failure(self: *PackageClient, diag: ?*Diagnostics, err: registry.Failure, cause: anyerror, display: []const u8, src: registry.Source) Error {
        _ = self;
        return switch (err) {
            error.OutOfMemory, error.Canceled => |e| e,
            error.PackageNotFound => errors.fail(diag, error.PackageNotFound, .{ .package = display, .registry = src.name() }),
            error.Registry => errors.fail(diag, error.Registry, .{ .package = display, .registry = src.name(), .cause = cause }),
            error.Download => errors.fail(diag, error.Download, .{ .package = display, .registry = src.name(), .cause = cause, .message = if (cause == error.LargerThanLocked) "its content is larger than the size it was locked with" else null }),
        };
    }
};

fn dupeMetadata(a: Allocator, meta: config_mod.Metadata) Allocator.Error!config_mod.Metadata {
    var copy = meta;
    inline for (.{ "preferred_protocol", "oci_registry", "oci_namespace_prefix" }) |field| {
        if (@field(meta, field)) |v| @field(copy, field) = try a.dupe(u8, v);
    }
    const protocols = try a.alloc([]const u8, meta.protocols.len);
    for (meta.protocols, protocols) |p, *c| c.* = try a.dupe(u8, p);
    copy.protocols = protocols;
    return copy;
}

/// The highest version that isn't yanked & matches `requirement` (npm semantics, so pre-releases only when it asks).
pub fn selectVersion(arena: Allocator, versions: []const registry.VersionInfo, requirement: []const u8) Allocator.Error!?[]const u8 {
    var range = semver.Range.parse(arena, requirement, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer range.deinit();
    var best: ?semver.Version = null;
    var best_text: ?[]const u8 = null;
    for (versions) |info| {
        if (info.yanked) continue;
        const version = semver.Version.parse(info.version, .{}) catch continue;
        if (!satisfies(&range, version)) continue;
        if (best == null or version.compare(best.?) == .gt) {
            best = version;
            best_text = info.version;
        }
    }
    return best_text;
}

/// npm's `satisfies`: a pre-release only matches a set with a comparator on a pre-release of the same version, so `*`
/// or `^1` never picks one.
fn satisfies(range: *const semver.Range, version: semver.Version) bool {
    for (range.toComparators()) |set| {
        var all = true;
        for (set) |comparator| all = all and comparator.matches(version);
        if (!all) continue;
        if (version.prerelease.len == 0) return true;
        for (set) |comparator| {
            const bound = comparator.semver orelse continue;
            if (bound.prerelease.len > 0 and bound.major == version.major and bound.minor == version.minor and bound.patch == version.patch) return true;
        }
    }
    return false;
}

/// Every version that isn't yanked, in ascending order.
pub fn available(arena: Allocator, versions: []const registry.VersionInfo) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (versions) |info| {
        if (info.yanked) continue;
        _ = semver.Version.parse(info.version, .{}) catch continue;
        try list.append(arena, info.version);
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            const va = semver.Version.parse(a, .{}) catch @panic("only semver versions are listed");
            const vb = semver.Version.parse(b, .{}) catch @panic("only semver versions are listed");
            return va.compare(vb) == .lt;
        }
    }.lessThan);
    return list.items;
}

const testing = std.testing;

test "selects the highest matching version that is not yanked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const versions = [_]registry.VersionInfo{
        .{ .version = "0.1.0" },
        .{ .version = "0.1.2", .yanked = true },
        .{ .version = "0.1.1" },
        .{ .version = "0.2.0" },
        .{ .version = "0.3.0-rc.1" },
    };
    try testing.expectEqualStrings("0.1.1", (try selectVersion(a, &versions, "^0.1.0")).?);
    try testing.expectEqualStrings("0.2.0", (try selectVersion(a, &versions, "*")).?);
    try testing.expectEqual(null, try selectVersion(a, &versions, "=0.1.2"));
    try testing.expectEqual(null, try selectVersion(a, &versions, "1"));
    try testing.expectEqualStrings("0.3.0-rc.1", (try selectVersion(a, &versions, "^0.3.0-rc.0")).?);

    const all = try available(a, &versions);
    try testing.expectEqual(@as(usize, 4), all.len);
    try testing.expectEqualStrings("0.1.0", all[0]);
    try testing.expectEqualStrings("0.3.0-rc.1", all[3]);
}
