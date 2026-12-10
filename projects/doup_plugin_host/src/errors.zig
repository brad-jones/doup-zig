//! Every way loading or calling a plugin can fail: an `Error` code, plus the details, in an optional `Diagnostics` (in
//! the spirit of `std.json.Diagnostics`, as the other doup modules do).
//!
//! A plugin's own errors are the WIT `guest-error` record (`doup:plugin/types`), see `GuestError`: its `kind` lets the
//! host react to a failure without parsing messages, & its `causes` are the chain of what went wrong underneath.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// A module plugin was not found, see `Detail.searched`.
    NotFound,
    /// The plugin's `use` (or its `registry`) is not a valid package reference.
    InvalidReference,
    /// A package plugin has no entry in the lock file, or one for a different requirement or registry.
    NotLocked,
    /// A package plugin could not be resolved or downloaded, see `Detail.message` (from `doup_wkg`).
    Package,
    /// A module plugin was found but could not be read.
    ReadModule,
    /// The module is not a valid component, or doesn't implement the plugin's world, see `Detail.message`.
    Load,
    /// The plugin's sandbox could not be made, eg: a dir to preopen doesn't exist.
    Sandbox,
    /// The component could not be instantiated.
    Instantiate,
    /// The plugin rejected its config, see `Detail.guest`.
    Configure,
    /// The plugin trapped (eg: panicked), or the call failed within the runtime.
    Trap,
    /// The plugin returned an error from an export, see `Detail.guest`.
    Guest,
    /// The WASM runtime can't (yet) do what the plugin needs, see `Detail.message` & the README's "Runtime status".
    RuntimeUnsupported,
    /// A temp dir could not be made.
    TempDir,
    /// The plugin's network (see `network`) could not be set up, eg: a rule is invalid.
    Network,
    Canceled,
    OutOfMemory,
};

/// The broad category of a `GuestError`, the WIT `error-kind`.
pub const GuestErrorKind = enum {
    invalid_config,
    invalid_input,
    invalid_workspace,
    not_found,
    http,
    invalid_response,
    io,
    container,
    unsupported,
    other,
};

/// An error a plugin returned from one of its exports, the WIT `guest-error`. WIT has no recursive types, so the
/// chain of causes is flattened, outermost first.
pub const GuestError = struct {
    kind: GuestErrorKind,
    /// Only this error's own context, eg: `failed to read Cargo.toml`.
    message: []const u8,
    /// The underlying causes, outermost first, eg: `No such file or directory (os error 2)`.
    causes: []const []const u8 = &.{},

    /// The message & every cause, separated by `: `, like an error chain.
    pub fn format(self: GuestError, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.message);
        for (self.causes) |cause| try writer.print(": {s}", .{cause});
    }

    pub fn dupe(self: GuestError, a: Allocator) Allocator.Error!GuestError {
        const causes = try a.alloc([]const u8, self.causes.len);
        for (self.causes, causes) |cause, *c| c.* = try a.dupe(u8, cause);
        return .{ .kind = self.kind, .message = try a.dupe(u8, self.message), .causes = causes };
    }
};

/// The details of the most recent failure, owned by the `Diagnostics`. Which are set depends on the error.
pub const Detail = struct {
    /// The plugin's `use`, eg: `doup:ecosystem-plugin-cargo@^0.1` or `./plugins/npm.wasm`.
    plugin: ?[]const u8 = null,
    /// The export being called, its WIT name, eg: `discover-deps`.
    @"export": ?[]const u8 = null,
    /// The file or dir involved.
    path: ?[]const u8 = null,
    /// Everywhere a module was looked for, in order (`NotFound`).
    searched: ?[]const []const u8 = null,
    /// What the plugin itself returned (`Configure`, `Guest`).
    guest: ?GuestError = null,
    message: ?[]const u8 = null,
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

    /// Whether the plugin doesn't implement the optional export that was called, see `GuestErrorKind.unsupported`.
    pub fn isUnsupported(self: Diagnostics) bool {
        const err = self.err orelse return false;
        const guest = self.detail.guest orelse return false;
        return err == error.Guest and guest.kind == .unsupported;
    }

    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const err = self.err orelse return writer.writeAll("no error");
        try writeMessage(writer, err, self.detail);
    }
};

fn writeMessage(w: *std.Io.Writer, err: anyerror, d: Detail) std.Io.Writer.Error!void {
    const plugin = d.plugin orelse "?";
    const export_name = d.@"export" orelse "?";
    switch (err) {
        error.NotFound => {
            try w.print("plugin '{s}' not found, looked for ", .{plugin});
            for (d.searched orelse &.{}, 0..) |path, i| try w.print("{s}'{s}'", .{ if (i > 0) ", " else "", path });
        },
        error.InvalidReference => try w.print("plugin '{s}' is not a valid package reference", .{plugin}),
        error.NotLocked => try w.print("plugin '{s}' is not locked in '{s}', run `doup lock` & commit the result", .{ plugin, d.path orelse "doup.lock" }),
        error.Package => try w.print("failed to get plugin '{s}'", .{plugin}),
        error.ReadModule => try w.print("failed to read plugin '{s}'", .{d.path orelse plugin}),
        error.Load => try w.print("failed to load plugin '{s}'", .{d.path orelse plugin}),
        error.Sandbox => try w.print("failed to create the sandbox for plugin '{s}'", .{plugin}),
        error.Instantiate => try w.print("failed to instantiate plugin '{s}'", .{plugin}),
        error.Configure => try w.print("plugin '{s}' rejected its config", .{plugin}),
        error.Trap => try w.print("plugin '{s}' trapped in '{s}'", .{ plugin, export_name }),
        error.Guest => try w.print("plugin '{s}' failed in '{s}'", .{ plugin, export_name }),
        error.RuntimeUnsupported => try w.print("plugin '{s}' can't be run yet", .{plugin}),
        error.TempDir => try w.writeAll("failed to create a temporary directory"),
        error.Network => try w.print("failed to set up the network of plugin '{s}'", .{plugin}),
        else => try w.writeAll(@errorName(err)),
    }
    if (d.guest) |guest| try w.print(": {f}", .{guest});
    if (d.message) |message| try w.print(": {s}", .{message});
    if (d.cause) |cause| try w.print(" ({s})", .{@errorName(cause)});
}

/// Records `detail` in `diag`, if given, & returns `err` for the caller to return. Everything in `detail` is copied.
pub fn fail(diag: ?*Diagnostics, err: anytype, detail: Detail) @TypeOf(err) {
    const d = diag orelse return err;
    d.reset();
    d.err = err;
    const a = d.arena.allocator();
    var copy = detail;
    inline for (.{ "plugin", "export", "path", "message" }) |field| {
        if (@field(detail, field)) |value| @field(copy, field) = a.dupe(u8, value) catch null;
    }
    if (detail.searched) |searched| copy.searched = dupeAll(a, searched) catch null;
    if (detail.guest) |guest| copy.guest = guest.dupe(a) catch null;
    d.detail = copy;
    return err;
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

fn dupeAll(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try a.alloc([]const u8, items.len);
    for (items, copy) |item, *c| c.* = try a.dupe(u8, item);
    return copy;
}

const testing = std.testing;

fn expectMessage(expected: []const u8, diag: Diagnostics) !void {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "guest errors render their whole chain" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var causes = [_][]const u8{ "permission denied", "os error 13" };
    const guest: GuestError = .{ .kind = .io, .message = "failed to read Cargo.toml", .causes = &causes };
    try testing.expectEqual(error.Guest, fail(&diag, error.Guest, .{ .plugin = "./cargo.wasm", .@"export" = "discover-deps", .guest = guest }));
    causes[0] = "changed";
    try expectMessage("plugin './cargo.wasm' failed in 'discover-deps': failed to read Cargo.toml: permission denied: os error 13", diag);
    try testing.expectEqual(GuestErrorKind.io, diag.detail.guest.?.kind);
}

test "only an unsupported guest error is unsupported" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expect(!diag.isUnsupported());
    try testing.expectEqual(error.Guest, fail(&diag, error.Guest, .{ .guest = .{ .kind = .unsupported, .message = "m" } }));
    try testing.expect(diag.isUnsupported());
    try testing.expectEqual(error.Guest, fail(&diag, error.Guest, .{ .guest = .{ .kind = .http, .message = "m" } }));
    try testing.expect(!diag.isUnsupported());
    try testing.expectEqual(error.Configure, fail(&diag, error.Configure, .{ .guest = .{ .kind = .unsupported, .message = "m" } }));
    try testing.expect(!diag.isUnsupported());
}

test "missing modules list everywhere searched" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectEqual(error.NotFound, fail(&diag, error.NotFound, .{ .plugin = "a.wasm", .searched = &.{ "/cwd/a.wasm", "/plugins/a.wasm" } }));
    try expectMessage("plugin 'a.wasm' not found, looked for '/cwd/a.wasm', '/plugins/a.wasm'", diag);
}
