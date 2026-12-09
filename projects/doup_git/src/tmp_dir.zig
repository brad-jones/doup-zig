//! Owner-only temp dirs, for worktrees, throwaway repos & the ssh-agent's socket.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

/// A uniquely named dir, readable by its owner only, deleted (with everything in it) by `deinit`.
pub const TmpDir = struct {
    /// Absolute & canonical (symlinks resolved, eg: macOS' `/var` → `/private/var`), so it is what git reports too.
    path: []u8,

    /// Creates `<tmp>/<prefix><random>`, where `<tmp>` is the env's `TMPDIR` (`TEMP` or `TMP` on Windows), falling
    /// back to the platform's default.
    pub fn create(gpa: Allocator, io: Io, env: *const Environ.Map, prefix: []const u8) !TmpDir {
        const base = baseDir(env);
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            var random: [8]u8 = undefined;
            io.random(&random);
            const name = try std.mem.concat(gpa, u8, &.{ prefix, &std.fmt.bytesToHex(random, .lower) });
            defer gpa.free(name);
            const path = try std.fs.path.join(gpa, &.{ base, name });
            defer gpa.free(path);
            Io.Dir.cwd().createDir(io, path, owner_only) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempts < 8) continue else return err,
                else => return err,
            };
            errdefer if (Io.Dir.cwd().deleteTree(io, path)) |_| {} else |_| {};
            const real = try Io.Dir.cwd().realPathFileAlloc(io, path, gpa);
            defer gpa.free(real);
            return .{ .path = try gpa.dupe(u8, real) };
        }
    }

    /// `path` joined with `sub_path`. Caller owns the result.
    pub fn join(self: TmpDir, allocator: Allocator, sub_path: []const u8) Allocator.Error![]u8 {
        return std.fs.path.join(allocator, &.{ self.path, sub_path });
    }

    /// Deletes the dir & everything in it, on a best-effort basis.
    pub fn deinit(self: TmpDir, gpa: Allocator, io: Io) void {
        if (Io.Dir.cwd().deleteTree(io, self.path)) |_| {} else |_| {}
        gpa.free(self.path);
    }
};

const owner_only: Io.File.Permissions = if (builtin.os.tag == .windows or builtin.os.tag == .wasi)
    .default_dir
else
    .fromMode(0o700);

/// Where temp dirs go, per the env.
pub fn baseDir(env: *const Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "TEMP", "TMP" }) |name| if (env.get(name)) |dir| if (dir.len > 0) return dir;
        return "C:\\Windows\\Temp";
    }
    if (env.get("TMPDIR")) |dir| if (dir.len > 0) return dir;
    return "/tmp";
}

const testing = std.testing;

test "creates an owner only dir and deletes it" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const dir = try TmpDir.create(testing.allocator, testing.io, &env, "doup-test-");
    var deleted = false;
    defer if (!deleted) dir.deinit(testing.allocator, testing.io);

    try testing.expect(std.fs.path.isAbsolute(dir.path));
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(dir.path), "doup-test-"));
    const file = try dir.join(testing.allocator, "file");
    defer testing.allocator.free(file);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file, .data = "x" });
    if (builtin.os.tag != .windows) {
        const stat = try Io.Dir.cwd().statFile(testing.io, dir.path, .{});
        try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
    }

    const path = try testing.allocator.dupe(u8, dir.path);
    defer testing.allocator.free(path);
    dir.deinit(testing.allocator, testing.io);
    deleted = true;
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
}

test "names are unique" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const a = try TmpDir.create(testing.allocator, testing.io, &env, "doup-test-");
    defer a.deinit(testing.allocator, testing.io);
    const b = try TmpDir.create(testing.allocator, testing.io, &env, "doup-test-");
    defer b.deinit(testing.allocator, testing.io);
    try testing.expect(!std.mem.eql(u8, a.path, b.path));
}

test "baseDir honours TMPDIR" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqualStrings("/tmp", baseDir(&env));
    try env.put("TMPDIR", "/var/tmp");
    try testing.expectEqualStrings("/var/tmp", baseDir(&env));
}
