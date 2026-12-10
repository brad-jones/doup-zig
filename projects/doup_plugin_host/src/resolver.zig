//! Finds the wasm module of a plugin, see `ModuleResolver`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_config = @import("doup_config");
const doup_wkg = @import("doup_wkg");
const DoupRepoPlugin = doup_config.repo.DoupRepoPlugin;
const DoupLockFile = doup_config.lock.DoupLockFile;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;

/// A plugin's wasm module, as found by `ModuleResolver.resolve`.
pub const ResolvedModule = struct {
    /// Where the module is on disk.
    path: []const u8,
    /// The digest of the module's content, eg: `sha256:<hex>`. Identifies exactly what runs, whether the module came
    /// from a package (its locked digest) or a path (the hash of the file).
    digest: []const u8,
};

/// Finds the wasm module a `DoupRepoPlugin` refers to:
///
/// - A module path is used as is when absolute, a relative one is looked for in the current dir & then each of the
///   search dirs, in order.
/// - A package reference is looked up in the lock file & the exact release it pins is downloaded (or taken from the
///   cache) by the `doup_wkg.PackageClient`. A package missing from the lock file is an error, so what runs is always
///   what was locked.
///
/// Everything it's given is borrowed. Safe to use from many threads at once, as long as its `packages` client is.
pub const ModuleResolver = struct {
    io: Io,
    packages: *doup_wkg.PackageClient,
    search_dirs: []const []const u8 = &.{},
    /// `null` when there's no lock file, so every package plugin is `NotLocked`.
    lock: ?*const DoupLockFile = null,
    /// Where `lock` was loaded from, for messages.
    lock_file: []const u8 = doup_config.lock.lock_file_name,

    /// The path & digest of `plugin`'s wasm module, allocated with `arena`.
    pub fn resolve(self: ModuleResolver, arena: Allocator, plugin: DoupRepoPlugin, diag: ?*Diagnostics) Error!ResolvedModule {
        const reference = plugin.reference(arena, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return errors.fail(diag, error.InvalidReference, .{ .plugin = plugin.use }),
        };
        switch (reference) {
            .module => |module| {
                const path = try self.findModule(arena, plugin.use, module, diag);
                return .{ .path = path, .digest = try fileDigest(arena, self.io, path, plugin.use, diag) };
            },
            .package => |spec| {
                const lock = self.lock orelse return errors.fail(diag, error.NotLocked, .{ .plugin = plugin.use, .path = self.lock_file });
                const locked = try lock.find(spec) orelse return errors.fail(diag, error.NotLocked, .{ .plugin = plugin.use, .path = self.lock_file });
                var wkg_diag: doup_wkg.Diagnostics = .init(arena);
                // The download is verified against the locked digest, so there's no need to hash it again.
                const path = self.packages.fetch(arena, spec, locked, &wkg_diag) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    else => return errors.fail(diag, error.Package, .{ .plugin = plugin.use, .message = try std.fmt.allocPrint(arena, "{f}", .{wkg_diag}), .cause = err }),
                };
                return .{ .path = path, .digest = try arena.dupe(u8, locked.digest) };
            },
        }
    }

    fn findModule(self: ModuleResolver, arena: Allocator, plugin: []const u8, path: []const u8, diag: ?*Diagnostics) Error![]const u8 {
        if (std.fs.path.isAbsolute(path)) {
            if (isFile(self.io, path)) return arena.dupe(u8, path);
            return errors.fail(diag, error.NotFound, .{ .plugin = plugin, .searched = &.{path} });
        }
        var searched: std.ArrayList([]const u8) = .empty;
        const cwd = Io.Dir.cwd().realPathFileAlloc(self.io, ".", arena) catch |err|
            return errors.wrap(diag, err, error.NotFound, .{ .plugin = plugin, .message = "the current dir can't be found" });
        try searched.append(arena, try std.fs.path.join(arena, &.{ cwd, path }));
        for (self.search_dirs) |dir| {
            const candidate = try std.fs.path.join(arena, &.{ dir, path });
            for (searched.items) |seen| {
                if (std.mem.eql(u8, seen, candidate)) break;
            } else try searched.append(arena, candidate);
        }
        for (searched.items) |candidate| if (isFile(self.io, candidate)) return candidate;
        return errors.fail(diag, error.NotFound, .{ .plugin = plugin, .searched = searched.items });
    }
};

fn isFile(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// The `sha256:<hex>` digest of the file at `path`.
fn fileDigest(arena: Allocator, io: Io, path: []const u8, plugin: []const u8, diag: ?*Diagnostics) Error![]const u8 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| return errors.wrap(diag, err, error.ReadModule, .{ .plugin = plugin, .path = path });
    defer file.close(io);
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return errors.wrap(diag, reader.err.?, error.ReadModule, .{ .plugin = plugin, .path = path }),
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    return std.fmt.allocPrint(arena, "sha256:{s}", .{&std.fmt.bytesToHex(hasher.finalResult(), .lower)});
}

const testing = std.testing;

fn testPlugin(use: []const u8) DoupRepoPlugin {
    return .{ .use = use };
}

test "missing modules report everywhere searched" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var packages: doup_wkg.PackageClient = try .init(testing.allocator, testing.io, &env, .{});
    defer packages.deinit();
    const resolver: ModuleResolver = .{ .io = testing.io, .packages = &packages, .search_dirs = &.{dir} };

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.NotFound, resolver.resolve(arena.allocator(), testPlugin("missing.wasm"), &diag));
    const searched = diag.detail.searched.?;
    try testing.expectEqual(@as(usize, 2), searched.len);
    try testing.expect(std.mem.endsWith(u8, searched[1], "missing.wasm") and std.mem.startsWith(u8, searched[1], dir));
    try testing.expectError(error.NotFound, resolver.resolve(arena.allocator(), testPlugin("/does/not/exist.wasm"), &diag));
}

test "modules are found in the search dirs & hashed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "found.wasm", .data = "hello" });
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var packages: doup_wkg.PackageClient = try .init(testing.allocator, testing.io, &env, .{});
    defer packages.deinit();
    const resolver: ModuleResolver = .{ .io = testing.io, .packages = &packages, .search_dirs = &.{dir} };

    const module = try resolver.resolve(arena.allocator(), testPlugin("found.wasm"), null);
    try testing.expect(std.mem.startsWith(u8, module.path, dir));
    // `sha256sum` of "hello".
    try testing.expectEqualStrings("sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", module.digest);

    const absolute = try std.fs.path.join(arena.allocator(), &.{ dir, "found.wasm" });
    try testing.expectEqualStrings(absolute, (try resolver.resolve(arena.allocator(), testPlugin(absolute), null)).path);
}

test "packages must be locked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var packages: doup_wkg.PackageClient = try .init(testing.allocator, testing.io, &env, .{});
    defer packages.deinit();
    var lock: DoupLockFile = .init(testing.allocator);
    defer lock.deinit();
    try lock.insert(.{ .name = "test:plugin", .requirement = "0.1.0" }, .{ .requirement = "0.1.0", .version = "0.1.0", .digest = "sha256:x", .size = 1 });

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const unlocked: ModuleResolver = .{ .io = testing.io, .packages = &packages };
    try testing.expectError(error.NotLocked, unlocked.resolve(arena.allocator(), testPlugin("test:plugin@0.1.0"), &diag));
    try testing.expectEqualStrings("doup.lock", diag.detail.path.?);

    // A different requirement is a different lock entry.
    const resolver: ModuleResolver = .{ .io = testing.io, .packages = &packages, .lock = &lock, .lock_file = "/repo/doup.lock" };
    try testing.expectError(error.NotLocked, resolver.resolve(arena.allocator(), testPlugin("test:plugin@0.2"), &diag));
    try testing.expectEqualStrings("/repo/doup.lock", diag.detail.path.?);
    try testing.expectError(error.InvalidReference, resolver.resolve(arena.allocator(), testPlugin("test:plugin@not-a-range!"), &diag));
}
