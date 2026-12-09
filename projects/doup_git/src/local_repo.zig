//! A repository already checked out on this machine, found by `Git.discoverLocal`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const remote_url = @import("remote_url.zig");

/// Only its location & `origin` are read; doup never changes it.
pub const LocalRepo = struct {
    /// The top of the working tree, like `git rev-parse --show-toplevel`.
    root: []const u8,
    /// The URL of the `origin` remote, as configured (`insteadOf` rewrites are not applied). A relative local path is
    /// made absolute against `root`, as that is what git resolves it against, so the URL still works from anywhere.
    origin: []const u8,

    /// Copies `root` & `origin`, see `origin`.
    pub fn init(allocator: Allocator, root: []const u8, origin: []const u8) Allocator.Error!LocalRepo {
        const relative_path = if (remote_url.classify(origin)) |kind|
            kind == .other and std.mem.find(u8, origin, "://") == null and !std.fs.path.isAbsolute(origin)
        else |_|
            false;
        const owned_root = try allocator.dupe(u8, root);
        errdefer allocator.free(owned_root);
        const owned_origin = if (relative_path) try std.fs.path.join(allocator, &.{ root, origin }) else try allocator.dupe(u8, origin);
        return .{ .root = owned_root, .origin = owned_origin };
    }

    pub fn deinit(self: LocalRepo, allocator: Allocator) void {
        allocator.free(self.root);
        allocator.free(self.origin);
    }

    /// Never prints a password in `origin`.
    pub fn format(self: LocalRepo, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("LocalRepo{{ .root = \"{s}\", .origin = \"{f}\" }}", .{ self.root, remote_url.redact(self.origin) });
    }
};

const testing = std.testing;

test "relative local origins are resolved against the root" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const relative = try LocalRepo.init(testing.allocator, "/work/repo", "../origin.git");
    defer relative.deinit(testing.allocator);
    try testing.expectEqualStrings("/work/repo/../origin.git", relative.origin);
    for ([_][]const u8{ "/srv/origin.git", "file:///srv/origin.git", "git@github.com:a/b.git", "https://github.com/a/b.git" }) |url| {
        const repo = try LocalRepo.init(testing.allocator, "/work/repo", url);
        defer repo.deinit(testing.allocator);
        try testing.expectEqualStrings(url, repo.origin);
    }
}

test "format redacts secrets" {
    const repo = try LocalRepo.init(testing.allocator, "/r", "https://u:secret@github.com/a/b.git");
    defer repo.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf, "{f}", .{repo});
    try testing.expect(std.mem.find(u8, out, "secret") == null);
}
