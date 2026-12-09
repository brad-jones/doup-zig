//! Helpers shared by the tests of this module. Only usable from tests.

const std = @import("std");
const testing = std.testing;
const file = @import("file.zig");

/// A temp dir with its absolute path, for APIs that take paths.
pub const TmpDir = struct {
    tmp: testing.TmpDir,
    /// Absolute.
    path: []const u8,
    buffer: [std.fs.max_path_bytes]u8,

    pub fn init() !*TmpDir {
        const self = try testing.allocator.create(TmpDir);
        // SAFETY: `realPath` fills the start of `buffer`, which is all `path` covers.
        self.* = .{ .tmp = testing.tmpDir(.{}), .path = "", .buffer = undefined };
        const len = try self.tmp.dir.realPath(testing.io, &self.buffer);
        self.path = self.buffer[0..len];
        return self;
    }

    pub fn deinit(self: *TmpDir) void {
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    /// The absolute path of `sub_path`, allocated with `arena`.
    pub fn join(self: *TmpDir, arena: std.mem.Allocator, sub_path: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.path, sub_path });
    }

    /// Writes `data` to `sub_path`, creating its parent dirs.
    pub fn write(self: *TmpDir, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    pub fn mkdir(self: *TmpDir, sub_path: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, sub_path);
    }

    pub fn read(self: *TmpDir, arena: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, sub_path, arena, .unlimited);
    }

    pub fn delete(self: *TmpDir, sub_path: []const u8) !void {
        try self.tmp.dir.deleteFile(testing.io, sub_path);
    }

    pub fn exists(self: *TmpDir, sub_path: []const u8) bool {
        self.tmp.dir.access(testing.io, sub_path, .{}) catch return false;
        return true;
    }
};

/// An env map & a `file.Context` using it, with an arena for the test's own allocations.
pub const Env = struct {
    map: std.process.Environ.Map,
    arena_state: std.heap.ArenaAllocator,
    diagnostics: @import("errors.zig").Diagnostics,

    pub fn init(vars: []const [2][]const u8) !*Env {
        const self = try testing.allocator.create(Env);
        self.* = .{
            .map = .init(testing.allocator),
            .arena_state = .init(testing.allocator),
            .diagnostics = .init(testing.allocator),
        };
        for (vars) |pair| try self.map.put(pair[0], pair[1]);
        return self;
    }

    pub fn deinit(self: *Env) void {
        self.map.deinit();
        self.arena_state.deinit();
        self.diagnostics.deinit();
        testing.allocator.destroy(self);
    }

    pub fn arena(self: *Env) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn ctx(self: *Env) file.Context {
        return .{ .gpa = testing.allocator, .io = testing.io, .env = &self.map, .diagnostics = &self.diagnostics };
    }
};
