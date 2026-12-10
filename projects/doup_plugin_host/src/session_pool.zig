//! Hands out plugin sessions, see `SessionPool`.
//!
//! A session (a runtime instance, which holds the guest's memory, & its `HostState`) can only be used by one caller at
//! a time, so concurrent calls into a plugin need separate sessions. Every session is configured (the plugin's
//! `configure` export, with no I/O at all) before anything else, & only granted its policy once that has returned.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_config = @import("doup_config");
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const wit = @import("wit.zig");
const World = @import("world.zig").World;
const Runtime = @import("runtime.zig").Runtime;
const HostState = @import("host_state.zig").HostState;
const SessionPolicy = @import("policy.zig").SessionPolicy;
const PluginNetwork = @import("network.zig").PluginNetwork;
const container_runner = @import("container_runner.zig");

/// One instance of a plugin & its host state.
pub const Session = struct {
    instance: *Runtime.Instance,
    state: HostState,
};

/// Compiles a plugin once, then hands out configured sessions of it, creating more whenever none are idle. A session
/// that traps is destroyed rather than reused. Safe to use from many threads at once.
pub const SessionPool = struct {
    gpa: Allocator,
    runtime: Runtime,
    world: World,
    context: container_runner.Context,
    /// The plugin's `use`, eg: in errors.
    plugin: []const u8,
    /// The plugin's `with` as a JSON object, what `configure` is called with.
    config: []const u8,
    module_path: []const u8,
    /// Borrowed, must outlive the pool.
    network: *const PluginNetwork,

    mutex: Io.Mutex = .init,
    compiled: ?*Runtime.Compiled = null,
    idle: std.ArrayList(*Session) = .empty,

    /// `plugin` & `module_path` are copied.
    pub fn init(gpa: Allocator, runtime: Runtime, world: World, context: container_runner.Context, plugin: doup_config.repo.DoupRepoPlugin, module_path: []const u8, network: *const PluginNetwork) Allocator.Error!SessionPool {
        const use = try gpa.dupe(u8, plugin.use);
        errdefer gpa.free(use);
        const config = if (plugin.with) |with| try std.json.Stringify.valueAlloc(gpa, with, .{}) else try gpa.dupe(u8, "{}");
        errdefer gpa.free(config);
        return .{
            .gpa = gpa,
            .runtime = runtime,
            .world = world,
            .context = context,
            .plugin = use,
            .config = config,
            .module_path = try gpa.dupe(u8, module_path),
            .network = network,
        };
    }

    pub fn deinit(self: *SessionPool) void {
        for (self.idle.items) |session| self.destroySession(session);
        self.idle.deinit(self.gpa);
        if (self.compiled) |compiled| self.runtime.release(compiled);
        self.gpa.free(self.plugin);
        self.gpa.free(self.config);
        self.gpa.free(self.module_path);
    }

    /// The policy sessions of this world start from, see `World.defaultPolicy`.
    pub fn defaultPolicy(self: *const SessionPool) SessionPolicy {
        return self.world.defaultPolicy(self.network);
    }

    /// The compiled plugin, compiled on first use & shared by every session.
    fn compiledPlugin(self: *SessionPool, diag: ?*Diagnostics) Error!*Runtime.Compiled {
        self.mutex.lockUncancelable(self.context.io);
        defer self.mutex.unlock(self.context.io);
        if (self.compiled) |compiled| return compiled;
        self.compiled = try self.runtime.compile(self.plugin, self.module_path, self.world, diag);
        return self.compiled.?;
    }

    /// Creates a session granted `policy`, which is used exactly as given, so is usually built on `defaultPolicy`.
    /// It's configured first, with no I/O at all, failing with `Configure` if the plugin rejects its config. Destroy it
    /// with `destroySession`, or give it to `checkin` if `policy` is the default.
    pub fn createSession(self: *SessionPool, policy: SessionPolicy, diag: ?*Diagnostics) Error!*Session {
        const compiled = try self.compiledPlugin(diag);
        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        session.state = try .init(self.context, self.plugin, policy, diag);
        session.instance = try self.runtime.instantiate(compiled, &session.state, self.plugin, diag);
        errdefer self.runtime.destroy(session.instance);

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const config = try wit.toValue(arena.allocator(), @as([]const u8, self.config));
        const result = try self.runtime.call(session.instance, arena.allocator(), "configure", &.{config}, self.plugin, diag);
        switch (try self.decode(arena.allocator(), wit.Result(void, wit.GuestError), result, "configure", diag)) {
            .ok => {},
            .err => |guest| return errors.fail(diag, error.Configure, .{ .plugin = self.plugin, .guest = guest }),
        }
        // Only now that it's configured is it given the I/O its policy describes.
        session.state.grant();
        return session;
    }

    pub fn destroySession(self: *SessionPool, session: *Session) void {
        self.runtime.destroy(session.instance);
        self.gpa.destroy(session);
    }

    /// An idle session, else a new one with the default policy. Hand it back with `checkin` (or destroy it).
    pub fn checkout(self: *SessionPool, diag: ?*Diagnostics) Error!*Session {
        {
            self.mutex.lockUncancelable(self.context.io);
            defer self.mutex.unlock(self.context.io);
            if (self.idle.pop()) |session| return session;
        }
        return self.createSession(self.defaultPolicy(), diag);
    }

    /// Returns a healthy session to the pool. One whose call trapped must be destroyed instead.
    pub fn checkin(self: *SessionPool, session: *Session) void {
        self.mutex.lockUncancelable(self.context.io);
        defer self.mutex.unlock(self.context.io);
        self.idle.append(self.gpa, session) catch self.destroySession(session);
    }

    /// Calls the export `name` (its WIT name, returning `result<T, guest-error>`) with `args` (a tuple of Zig values,
    /// see `wit`) on a new session granted `policy`, destroyed afterwards. The result is allocated with `arena`.
    pub fn call(self: *SessionPool, arena: Allocator, comptime T: type, name: []const u8, args: anytype, policy: SessionPolicy, diag: ?*Diagnostics) Error!T {
        const session = try self.createSession(policy, diag);
        defer self.destroySession(session);
        return self.callOn(session, arena, T, name, args, diag);
    }

    /// Like `call`, but on a pooled session (with the default policy) that's returned to the pool afterwards, unless it
    /// trapped. A guest returning an error leaves the session healthy.
    pub fn callPooled(self: *SessionPool, arena: Allocator, comptime T: type, name: []const u8, args: anytype, diag: ?*Diagnostics) Error!T {
        const session = try self.checkout(diag);
        const result = self.callOn(session, arena, T, name, args, diag);
        if (result) |_| self.checkin(session) else |err| switch (err) {
            error.Guest => self.checkin(session),
            else => self.destroySession(session),
        }
        return result;
    }

    fn callOn(self: *SessionPool, session: *Session, arena: Allocator, comptime T: type, name: []const u8, args: anytype, diag: ?*Diagnostics) Error!T {
        const fields = @typeInfo(@TypeOf(args)).@"struct".field_names;
        var values: [fields.len]wit.Value = undefined;
        inline for (fields, 0..) |field, i| values[i] = try wit.toValue(arena, @field(args, field));
        const result = try self.runtime.call(session.instance, arena, name, &values, self.plugin, diag);
        return switch (try self.decode(arena, wit.Result(T, wit.GuestError), result, name, diag)) {
            .ok => |value| value,
            .err => |guest| errors.fail(diag, error.Guest, .{ .plugin = self.plugin, .@"export" = name, .guest = guest }),
        };
    }

    /// What `name` returned, as a `T`, failing with `Load` when it isn't one, as the plugin doesn't implement the WIT.
    fn decode(self: *SessionPool, arena: Allocator, comptime T: type, value: ?wit.Value, name: []const u8, diag: ?*Diagnostics) Error!T {
        const v = value orelse return errors.fail(diag, error.Load, .{ .plugin = self.plugin, .@"export" = name, .message = "it returned nothing" });
        return wit.fromValue(T, arena, v) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => errors.fail(diag, error.Load, .{ .plugin = self.plugin, .@"export" = name, .message = "it returned something other than what the WIT says" }),
        };
    }
};

/// A scriptable runtime, for tests.
const FakeRuntime = struct {
    compiles: u32 = 0,
    instances: u32 = 0,
    live: u32 = 0,
    /// Whether each call (after `configure`) was made on a granted session, eg: `configure=false;echo=true;`.
    calls: std.ArrayList(u8) = .empty,

    const Instance = struct { state: *HostState };

    pub fn runtime(self: *FakeRuntime) Runtime {
        return .{ .ptr = self, .vtable = &.{ .compile = compile, .release = release, .instantiate = instantiate, .call = call, .destroy = destroy } };
    }

    pub fn deinit(self: *FakeRuntime) void {
        self.calls.deinit(testing.allocator);
    }

    fn compile(ptr: *anyopaque, plugin: []const u8, path: []const u8, world: World, diag: ?*Diagnostics) Error!*Runtime.Compiled {
        const self: *FakeRuntime = @ptrCast(@alignCast(ptr));
        _ = world;
        if (std.mem.eql(u8, path, "missing")) return errors.fail(diag, error.ReadModule, .{ .plugin = plugin, .path = path });
        self.compiles += 1;
        return @ptrCast(self);
    }

    fn release(_: *anyopaque, _: *Runtime.Compiled) void {}

    fn instantiate(ptr: *anyopaque, _: *Runtime.Compiled, state: *HostState, _: []const u8, _: ?*Diagnostics) Error!*Runtime.Instance {
        const self: *FakeRuntime = @ptrCast(@alignCast(ptr));
        const instance = try testing.allocator.create(Instance);
        instance.* = .{ .state = state };
        self.instances += 1;
        self.live += 1;
        return @ptrCast(instance);
    }

    /// `configure` rejects `{"bad":true}`, `echo` returns its argument, `fail` returns a guest error, `trap` traps.
    fn call(ptr: *anyopaque, handle: *Runtime.Instance, arena: Allocator, name: []const u8, args: []const wit.Value, plugin: []const u8, diag: ?*Diagnostics) Error!?wit.Value {
        const self: *FakeRuntime = @ptrCast(@alignCast(ptr));
        const instance: *Instance = @ptrCast(@alignCast(handle));
        self.calls.print(testing.allocator, "{s}={};", .{ name, instance.state.granted }) catch return error.OutOfMemory;
        if (std.mem.eql(u8, name, "configure")) {
            if (std.mem.eql(u8, args[0].string, "{\"bad\":true}")) {
                return try wit.toValue(arena, wit.Result(void, wit.GuestError){ .err = .{ .kind = .invalid_config, .message = "bad config", .causes = &.{"bad is true"} } });
            }
            return try wit.toValue(arena, wit.Result(void, wit.GuestError){ .ok = {} });
        }
        if (std.mem.eql(u8, name, "echo")) return try wit.toValue(arena, wit.Result([]const u8, wit.GuestError){ .ok = args[0].string });
        if (std.mem.eql(u8, name, "fail")) return try wit.toValue(arena, wit.Result(void, wit.GuestError){ .err = .{ .kind = .unsupported, .message = "not implemented" } });
        if (std.mem.eql(u8, name, "wrong")) return .{ .u32 = 1 };
        return errors.fail(diag, error.Trap, .{ .plugin = plugin, .@"export" = name });
    }

    fn destroy(ptr: *anyopaque, handle: *Runtime.Instance) void {
        const self: *FakeRuntime = @ptrCast(@alignCast(ptr));
        self.live -= 1;
        testing.allocator.destroy(@as(*Instance, @ptrCast(@alignCast(handle))));
    }
};

const testing = std.testing;

const TestPool = struct {
    fake: FakeRuntime = .{},
    env: std.process.Environ.Map,
    network: PluginNetwork = .none,
    // SAFETY: set by `init`, before anything reads it.
    pool: SessionPool = undefined,

    fn init(self: *TestPool, with: ?[]const u8, module: []const u8) !void {
        self.* = .{ .env = .init(testing.allocator) };
        var plugin: doup_config.repo.DoupRepoPlugin = .{ .use = "./test.wasm" };
        var parsed: ?std.json.Parsed(doup_config.repo.With) = null;
        defer if (parsed) |p| p.deinit();
        if (with) |json| {
            parsed = try std.json.parseFromSlice(doup_config.repo.With, testing.allocator, json, .{});
            plugin.with = parsed.?.value;
        }
        self.pool = try .init(testing.allocator, self.fake.runtime(), .platform, .{ .gpa = testing.allocator, .io = testing.io, .env = &self.env }, plugin, module, &self.network);
    }

    fn deinit(self: *TestPool) void {
        self.pool.deinit();
        self.fake.deinit();
        self.env.deinit();
    }
};

test "configure runs with no I/O, every later call once granted" {
    var t: TestPool = undefined;
    try t.init("{\"token\":\"x\"}", "plugin.wasm");
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"token\":\"x\"}", t.pool.config);
    try testing.expectEqualStrings("hi", try t.pool.call(arena.allocator(), []const u8, "echo", .{@as([]const u8, "hi")}, .{ .http = .direct }, null));
    try testing.expectEqualStrings("configure=false;echo=true;", t.fake.calls.items);
    try testing.expectEqual(@as(u32, 0), t.fake.live);
}

test "pooled sessions are reused, compiled once, & a trap drops one" {
    var t: TestPool = undefined;
    try t.init(null, "plugin.wasm");
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try t.pool.callPooled(a, []const u8, "echo", .{@as([]const u8, "1")}, null);
    _ = try t.pool.callPooled(a, []const u8, "echo", .{@as([]const u8, "2")}, null);
    try testing.expectEqual(@as(u32, 1), t.fake.instances);

    // A guest error leaves the session healthy, so it's still pooled.
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.Guest, t.pool.callPooled(a, void, "fail", .{}, &diag));
    try testing.expect(diag.isUnsupported());
    try testing.expectEqualStrings("fail", diag.detail.@"export".?);
    try testing.expectEqual(@as(u32, 1), t.fake.live);

    try testing.expectError(error.Trap, t.pool.callPooled(a, void, "trap", .{}, &diag));
    try testing.expectEqual(@as(u32, 0), t.fake.live);
    _ = try t.pool.callPooled(a, []const u8, "echo", .{@as([]const u8, "3")}, null);
    try testing.expectEqual(@as(u32, 2), t.fake.instances);
    try testing.expectEqual(@as(u32, 1), t.fake.compiles);

    try testing.expectError(error.Load, t.pool.callPooled(a, void, "wrong", .{}, &diag));
}

test "a rejected config fails the session" {
    var t: TestPool = undefined;
    try t.init("{\"bad\":true}", "plugin.wasm");
    defer t.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.Configure, t.pool.checkout(&diag));
    try testing.expectEqualStrings("bad config", diag.detail.guest.?.message);
    try testing.expectEqual(@as(u32, 0), t.fake.live);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("plugin './test.wasm' rejected its config: bad config: bad is true", try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "a module that can't be compiled fails every session" {
    var t: TestPool = undefined;
    try t.init(null, "missing");
    defer t.deinit();
    try testing.expectError(error.ReadModule, t.pool.checkout(null));
}
