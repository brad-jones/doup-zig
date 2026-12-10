//! Every way talking to Docker can fail: an `Error` code, plus the details, in an optional `Diagnostics` (in the spirit
//! of `std.json.Diagnostics`, as the other doup modules do).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// `DOCKER_HOST` (or the current context's host) is not a `unix://`, `tcp://` or `npipe://` address.
    InvalidHost,
    /// The daemon must be reached over TLS (`DOCKER_TLS_VERIFY` or a context with TLS material), which isn't supported.
    TlsUnsupported,
    /// The docker config or the current context's metadata could not be read or parsed.
    InvalidConfig,
    /// The daemon could not be connected to, eg: it isn't running or the socket isn't accessible.
    DaemonUnreachable,
    /// The connection to the daemon failed part way, or it answered with something that isn't HTTP/1.1 or the JSON
    /// that was expected.
    Protocol,
    /// The daemon answered `404`: the image, container or network does not exist.
    NotFound,
    /// The daemon answered `409`, eg: a name is already in use.
    Conflict,
    /// The daemon answered any other unsuccessful status, see `Detail.status` & `Detail.message`.
    Api,
    /// Pulling an image failed part way, see `Detail.message`.
    PullFailed,
    Canceled,
    OutOfMemory,
};

/// The details of the most recent failure, owned by the `Diagnostics`. Which are set depends on the error.
pub const Detail = struct {
    /// What was being done, eg: `create network`.
    action: ?[]const u8 = null,
    /// The daemon's address, eg: `unix:///var/run/docker.sock`.
    host: ?[]const u8 = null,
    /// The file involved, eg: the docker config.
    path: ?[]const u8 = null,
    /// The HTTP status the daemon answered with.
    status: ?u16 = null,
    /// What the daemon said went wrong, or why its answer couldn't be understood.
    message: ?[]const u8 = null,
    /// The underlying error, eg: of a failed connect.
    cause: ?anyerror = null,
};

/// Pass one to any function taking `?*Diagnostics` to learn why it failed. Render it with `{f}`.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,

    /// The error the details are about.
    err: ?anyerror = null,

    detail: Detail = .{},

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Forgets the details of any previous failure.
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
    const host = d.host orelse "?";
    if (d.action) |action| try w.print("failed to {s}: ", .{action});
    switch (err) {
        error.InvalidHost => try w.print("'{s}' is not a unix://, tcp:// or npipe:// docker host", .{host}),
        error.TlsUnsupported => try w.print("docker host '{s}' needs TLS, which is not supported", .{host}),
        error.InvalidConfig => try w.print("the docker config '{s}' could not be read", .{d.path orelse "?"}),
        error.DaemonUnreachable => try w.print("the docker daemon at '{s}' is unreachable", .{host}),
        error.Protocol => try w.writeAll("the docker daemon's answer could not be understood"),
        error.NotFound, error.Conflict, error.Api => {
            if (d.status) |status| try w.print("docker answered {d}", .{status}) else try w.writeAll("docker failed");
        },
        error.PullFailed => try w.writeAll("pulling the image failed"),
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
    inline for (.{ "action", "host", "path", "message" }) |field| {
        if (@field(detail, field)) |value| @field(copy, field) = a.dupe(u8, value) catch null;
    }
    d.detail = copy;
    return err;
}

/// The error for an unsuccessful `status`.
pub fn fromStatus(status: u16) Error {
    return switch (status) {
        404 => error.NotFound,
        409 => error.Conflict,
        else => error.Api,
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

    var message = "No such image: busybox".*;
    try testing.expectEqual(error.NotFound, fail(&diag, error.NotFound, .{ .action = "inspect image", .status = 404, .message = &message }));
    message[0] = 'X';
    try expectMessage("failed to inspect image: docker answered 404: No such image: busybox", diag);

    try testing.expectEqual(error.DaemonUnreachable, fail(&diag, error.DaemonUnreachable, .{ .host = "unix:///x.sock", .cause = error.FileNotFound }));
    try expectMessage("the docker daemon at 'unix:///x.sock' is unreachable (FileNotFound)", diag);
}

test "no diagnostics is fine" {
    try testing.expectEqual(error.Conflict, fail(null, error.Conflict, .{}));
    try testing.expectEqual(error.Api, fromStatus(500));
}
