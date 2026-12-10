//! Temp dirs (a call's `/container-init`, a plugin's `/container-cache`, a sidecar's CA) & who owns a dir.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

/// A uniquely named dir, deleted (with everything in it) by `deinit`.
pub const TmpDir = struct {
    /// Absolute.
    path: []u8,

    /// Creates `<tmp>/<prefix><random>`, `<tmp>` being `TMPDIR` (`TEMP` or `TMP` on Windows), else the platform's
    /// default. `shared` makes it readable by everyone, eg: for a container running as someone else.
    pub fn create(gpa: Allocator, io: Io, env: *const Environ.Map, prefix: []const u8, shared: bool) !TmpDir {
        const base = baseDir(env);
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            var random: [8]u8 = undefined;
            io.random(&random);
            const name = try std.mem.concat(gpa, u8, &.{ prefix, &std.fmt.bytesToHex(random, .lower) });
            defer gpa.free(name);
            const path = try std.fs.path.join(gpa, &.{ base, name });
            errdefer gpa.free(path);
            Io.Dir.cwd().createDir(io, path, if (shared) readable_by_all_dir else owner_only) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempts < 8) {
                    gpa.free(path);
                    continue;
                } else return err,
                else => return err,
            };
            return .{ .path = path };
        }
    }

    /// `path` joined with `sub_path`. Caller owns the result.
    pub fn join(self: TmpDir, allocator: Allocator, sub_path: []const u8) Allocator.Error![]u8 {
        return std.fs.path.join(allocator, &.{ self.path, sub_path });
    }

    /// Deletes the dir & everything in it, on a best-effort basis.
    /// Deletes it even when the task has been canceled.
    pub fn deinit(self: TmpDir, gpa: Allocator, io: Io) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (Io.Dir.cwd().deleteTree(io, self.path)) |_| {} else |_| {}
        gpa.free(self.path);
    }
};

const owner_only: Io.File.Permissions = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) .default_dir else .fromMode(0o700);
const readable_by_all_dir: Io.File.Permissions = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) .default_dir else .fromMode(0o755);

/// For a file that's read by a container running as whoever, eg: the proxy's CA certificate.
pub const readable_by_all_file: Io.File.Permissions = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) .default_file else .fromMode(0o644);

/// Where temp dirs go, per the env.
pub fn baseDir(env: *const Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "TEMP", "TMP" }) |name| if (env.get(name)) |dir| if (dir.len > 0) return dir;
        return "C:\\Windows\\Temp";
    }
    if (env.get("TMPDIR")) |dir| if (dir.len > 0) return dir;
    return "/tmp";
}

/// The `uid:gid` owning `path`, eg: so the files a container writes to a workspace aren't owned by root. `null` where
/// there's no such thing (Windows, where Docker Desktop maps ownership itself) or it can't be found.
pub fn owner(allocator: Allocator, path: []const u8) Allocator.Error!?[]u8 {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const path_z: [*:0]const u8 = buf[0..path.len :0];
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            // SAFETY: filled in by `statx`, & only read when it succeeded.
            var stat: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path_z, 0, .{ .UID = true, .GID = true }, &stat);
            if (@as(isize, @bitCast(rc)) < 0) return null;
            return try std.fmt.allocPrint(allocator, "{d}:{d}", .{ stat.uid, stat.gid });
        },
        .macos, .freebsd, .netbsd, .openbsd => {
            // SAFETY: filled in by `stat`, & only read when it succeeded.
            var stat: std.c.Stat = undefined;
            if (std.c.stat(path_z, &stat) != 0) return null;
            return try std.fmt.allocPrint(allocator, "{d}:{d}", .{ stat.uid, stat.gid });
        },
        else => return null,
    }
}

const testing = std.testing;

test "temp dirs are made & deleted, & their owner found" {
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const dir = try TmpDir.create(testing.allocator, testing.io, &env, "doup-host-test-", false);
    const path = try testing.allocator.dupe(u8, dir.path);
    defer testing.allocator.free(path);
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(dir.path), "doup-host-test-"));
    if (builtin.os.tag == .linux) {
        const who = (try owner(testing.allocator, dir.path)).?;
        defer testing.allocator.free(who);
        try testing.expect(std.mem.findScalar(u8, who, ':') != null);
        try testing.expectEqual(null, try owner(testing.allocator, "/does/not/exist"));
    }
    dir.deinit(testing.allocator, testing.io);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
}
