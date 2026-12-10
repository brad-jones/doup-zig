//! Every way resolving or downloading a package can fail: an `Error` code, plus the details, in an optional
//! `Diagnostics` (in the spirit of `std.json.Diagnostics`, as the other doup modules do).
//!
//! Neither ever holds a credential.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// A package name isn't `namespace:name`, or a registry isn't `host[:port][/prefix]`.
    InvalidReference,
    /// A wkg config file (or a registry's metadata) is invalid, see `Detail.path` & `Detail.message`.
    InvalidConfig,
    /// The package's namespace maps to no registry.
    NoRegistry,
    /// The registry is only reachable with a protocol other than OCI or local, eg: warg.
    UnsupportedProtocol,
    /// The registry has no such package, or no such release of it.
    PackageNotFound,
    /// No release that isn't yanked matches the requirement, see `Detail.available`.
    NoMatchingVersion,
    /// The registry failed or answered something unexpected, eg: while listing versions or fetching a manifest.
    Registry,
    /// The package's content could not be downloaded, or doesn't match its locked digest or size.
    Download,
    /// A locked digest isn't `sha256:<64 hex chars>`.
    InvalidDigest,
    /// The plugin cache could not be read or written, see `Detail.path`.
    Cache,
    /// There's nowhere to cache plugins, set `DOUP_CACHE_DIR`.
    NoCacheDir,
    Canceled,
    OutOfMemory,
};

/// The details of the most recent failure, owned by the `Diagnostics`. Which are set depends on the error.
pub const Detail = struct {
    /// The package involved, eg: `doup:ecosystem-plugin-cargo@^0.1 (from ghcr.io/acme)`.
    package: ?[]const u8 = null,
    /// The registry involved, eg: `ghcr.io`.
    registry: ?[]const u8 = null,
    /// The file or dir involved.
    path: ?[]const u8 = null,
    /// Every published version that isn't yanked, in ascending order (`NoMatchingVersion`).
    available: ?[]const []const u8 = null,
    /// What went wrong, in words.
    message: ?[]const u8 = null,
    /// The underlying error.
    cause: ?anyerror = null,
};

/// Pass one to any function taking `?*Diagnostics` to learn why it failed. Render it with `{f}`.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    err: ?anyerror = null,
    detail: Detail = .{},

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn reset(self: *Diagnostics) void {
        _ = self.arena.reset(.retain_capacity);
        self.err = null;
        self.detail = .{};
    }

    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const err = self.err orelse return writer.writeAll("no error");
        try writeMessage(writer, err, self.detail);
    }
};

fn writeMessage(w: *std.Io.Writer, err: anyerror, d: Detail) std.Io.Writer.Error!void {
    const package = d.package orelse "?";
    switch (err) {
        error.InvalidReference => try w.print("'{s}' is not a valid package reference", .{package}),
        error.InvalidConfig => try w.print("the wkg config '{s}' is invalid", .{d.path orelse "?"}),
        error.NoRegistry => try w.print("no registry is configured for package '{s}'", .{package}),
        error.UnsupportedProtocol => try w.print("registry '{s}' can't be used, only OCI & local registries are supported", .{d.registry orelse "?"}),
        error.PackageNotFound => try w.print("package '{s}' was not found", .{package}),
        error.NoMatchingVersion => {
            try w.print("no published version of '{s}' matches, found: ", .{package});
            for (d.available orelse &.{}, 0..) |version, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", version });
        },
        error.Registry => try w.print("failed to resolve '{s}' from registry '{s}'", .{ package, d.registry orelse "?" }),
        error.Download => try w.print("failed to download '{s}'", .{package}),
        error.InvalidDigest => try w.print("'{s}' has an invalid digest in the lock file", .{package}),
        error.Cache => try w.print("failed to use the plugin cache at '{s}'", .{d.path orelse "?"}),
        error.NoCacheDir => try w.writeAll("failed to determine where to cache plugins, set DOUP_CACHE_DIR"),
        else => try w.writeAll(@errorName(err)),
    }
    if (d.message) |message| try w.print(": {s}", .{message});
    if (d.cause) |cause| try w.print(" ({s})", .{@errorName(cause)});
}

/// Records `detail` in `diag`, if given, & returns `err` for the caller to return. Every string in `detail` is copied.
pub fn fail(diag: ?*Diagnostics, err: anytype, detail: Detail) @TypeOf(err) {
    const d = diag orelse return err;
    d.reset();
    d.err = err;
    const a = d.arena.allocator();
    var copy = detail;
    inline for (.{ "package", "registry", "path", "message" }) |field| {
        if (@field(detail, field)) |value| @field(copy, field) = a.dupe(u8, value) catch null;
    }
    if (detail.available) |available| copy.available = dupeAll(a, available) catch null;
    d.detail = copy;
    return err;
}

fn dupeAll(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try a.alloc([]const u8, items.len);
    for (items, copy) |item, *c| c.* = try a.dupe(u8, item);
    return copy;
}

/// Passes `OutOfMemory` & `Canceled` through, else records `err` with `detail` & `cause`.
pub fn wrap(diag: ?*Diagnostics, cause: anyerror, err: Error, detail: Detail) Error {
    return switch (cause) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => blk: {
            var with_cause = detail;
            with_cause.cause = cause;
            break :blk fail(diag, err, with_cause);
        },
    };
}

const testing = std.testing;

fn expectMessage(expected: []const u8, diag: Diagnostics) !void {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "details are copied & rendered" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectEqual(error.NoMatchingVersion, fail(&diag, error.NoMatchingVersion, .{ .package = "test:plugin@1", .available = &.{ "0.1.0", "0.2.0" } }));
    try expectMessage("no published version of 'test:plugin@1' matches, found: 0.1.0, 0.2.0", diag);

    try testing.expectEqual(error.Registry, wrap(&diag, error.ConnectionRefused, error.Registry, .{ .package = "a:b@*", .registry = "ghcr.io" }));
    try expectMessage("failed to resolve 'a:b@*' from registry 'ghcr.io' (ConnectionRefused)", diag);
    try testing.expectEqual(error.OutOfMemory, wrap(&diag, error.OutOfMemory, error.Registry, .{}));
}
