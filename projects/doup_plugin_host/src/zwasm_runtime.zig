//! `ZwasmRuntime`: the `runtime.Runtime` doup ships, on [zwasm](https://github.com/zwasm/zwasm).
//!
//! zwasm (v2.12) runs components & WASI 0.3, but not yet everything doup's plugins need (see the README's "Runtime
//! status"). So before it instantiates anything this adapter checks the component with zwasm's own decoder, &
//! fails with `RuntimeUnsupported` saying exactly what zwasm can't do yet, rather than an opaque zwasm error:
//!
//! - `analyze` finds every import zwasm has no host function for (eg: `doup:plugin/host-api`), & every canon builtin
//!   it declines (eg: `waitable-set.wait`, which wit-bindgen's Rust async runtime uses).
//! - A session whose `wasi:http` requests must go through doup's proxy can't run, zwasm has no hook for them.
//! - A read-only preopen can't be made, zwasm grants a preopened dir every right.
//! - `async func` exports can't be called, zwasm's typed invoke doesn't drive them.
//!
//! zwasm is single threaded, per process (zwasm/zwasm#796), so every call into it runs on one thread of its own, see
//! `Executor`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zwasm = @import("zwasm");
const cm = zwasm.feature.component;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const runtime_mod = @import("runtime.zig");
const Runtime = runtime_mod.Runtime;
const World = @import("world.zig").World;
const HostState = @import("host_state.zig").HostState;
const wit = @import("wit.zig");

/// The zwasm this was built with.
pub const zwasm_version = zwasm.version;

/// What `analyze` found.
pub const Analysis = struct {
    exports: []const ExportInfo,
    /// Why zwasm can't run it, empty when it can. Each is a sentence fragment, eg: "it imports `x#y`, which ...".
    blockers: []const []const u8,

    pub const ExportInfo = struct { name: []const u8, is_async: bool };

    pub fn findExport(self: Analysis, name: []const u8) ?ExportInfo {
        for (self.exports) |e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }
};

pub const AnalyzeError = Allocator.Error || error{ NotAComponent, InvalidComponent };

/// What `bytes` exports & whether zwasm can run it, allocated with `arena`. Mirrors what zwasm checks as it
/// instantiates a component (`component_wasi_p2.synthDef` & `defineSynth`).
pub fn analyze(arena: Allocator, bytes: []const u8) AnalyzeError!Analysis {
    const kind = cm.decode.classify(bytes) catch return error.InvalidComponent;
    if (kind != .component) return error.NotAComponent;
    var decoded = cm.decode.decode(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidComponent,
    };
    var info = cm.types.decodeTypeInfo(arena, &decoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidComponent,
    };
    cm.validate.validate(&info) catch return error.InvalidComponent;

    var blockers: std.ArrayList([]const u8) = .empty;
    for (info.core_funcs.items) |core_func| switch (core_func) {
        .lower => |lower| {
            const ref = info.resolveComponentImport(lower.func) orelse continue;
            if (zwasm.wasi.adapter.classifyImport(ref.interface, ref.func, ref.gen) == null) {
                try appendUnique(arena, &blockers, try std.fmt.allocPrint(arena, "it imports `{s}#{s}`, which zwasm has no host function for, & an embedder can't provide (zwasm/zwasm#570)", .{ ref.interface, ref.func }));
            }
        },
        .waitable_set => |ws| if (ws.op == .wait) {
            try appendUnique(arena, &blockers, "it uses the `waitable-set.wait` builtin (blocking on async I/O, as wit-bindgen's Rust async runtime does), zwasm only implements the callback form of async");
        },
        .context_get, .context_set => |slot| if (slot.slot >= 2) {
            try appendUnique(arena, &blockers, "it uses a context slot zwasm doesn't implement");
        },
        else => {},
    };

    var exports: std.ArrayList(Analysis.ExportInfo) = .empty;
    const funcs = try info.exportedFuncs(arena);
    for (funcs) |func| {
        const lift = info.resolveLiftedFunc(func.name);
        try exports.append(arena, .{ .name = func.name, .is_async = if (lift) |l| l.is_async else false });
    }
    return .{ .exports = exports.items, .blockers = blockers.items };
}

fn appendUnique(arena: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, item)) return;
    try list.append(arena, item);
}

/// Runs functions on a thread of its own, one at a time, as zwasm needs every call made on the same thread.
pub const Executor = struct {
    io: Io,
    thread: std.Thread,
    thread_id: std.Thread.Id,
    queue: Io.Queue(*Job),
    buffer: [16]*Job,

    const Job = struct {
        run: *const fn (job: *Job) void,
        done: Io.Event = .unset,
    };

    /// zwasm's interpreter needs a deep native stack (zwasm/zwasm#532).
    const stack_size = 64 * 1024 * 1024;

    pub fn start(self: *Executor, io: Io) !void {
        // SAFETY: `queue` is set just below, `thread` by the spawn & `thread_id` by the thread, before `started` is set.
        // `buffer` is only used through `queue`.
        self.* = .{ .io = io, .thread = undefined, .thread_id = undefined, .queue = undefined, .buffer = undefined };
        self.queue = .init(&self.buffer);
        var started: Io.Event = .unset;
        self.thread = try std.Thread.spawn(.{ .stack_size = stack_size }, loop, .{ self, &started });
        started.waitUncancelable(io);
    }

    fn loop(self: *Executor, started: *Io.Event) void {
        self.thread_id = std.Thread.getCurrentId();
        started.set(self.io);
        while (self.queue.getOneUncancelable(self.io)) |job| {
            job.run(job);
            job.done.set(self.io);
        } else |_| {}
    }

    pub fn stop(self: *Executor) void {
        self.queue.close(self.io);
        self.thread.join();
    }

    /// Calls `func` with `args` on the executor's thread, returning what it returns. Can't be canceled, as a call into
    /// zwasm can't be.
    pub fn call(self: *Executor, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
        const R = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
        if (std.Thread.getCurrentId() == self.thread_id) return @call(.auto, func, args);
        const Closure = struct {
            job: Job,
            args: @TypeOf(args),
            // SAFETY: set by `run` before `done` is, & only read after.
            result: R = undefined,

            fn run(job: *Job) void {
                const closure: *@This() = @alignCast(@fieldParentPtr("job", job));
                closure.result = @call(.auto, func, closure.args);
            }
        };
        var closure: Closure = .{ .job = .{ .run = Closure.run }, .args = args };
        self.queue.putOneUncancelable(self.io, &closure.job) catch @panic("the executor was called after it stopped");
        closure.job.done.waitUncancelable(self.io);
        return closure.result;
    }
};

/// The `Runtime` on zwasm. Create one for the whole process (zwasm is single threaded per process) & `destroy` it
/// after every plugin it compiled.
pub const ZwasmRuntime = struct {
    gpa: Allocator,
    io: Io,
    executor: Executor,
    engine: zwasm.Engine,

    pub fn create(gpa: Allocator, io: Io) !*ZwasmRuntime {
        const self = try gpa.create(ZwasmRuntime);
        errdefer gpa.destroy(self);
        // SAFETY: both are set just below, before anything reads them.
        self.* = .{ .gpa = gpa, .io = io, .executor = undefined, .engine = undefined };
        try self.executor.start(io);
        errdefer self.executor.stop();
        self.engine = try self.executor.call(zwasm.Engine.init, .{ gpa, .{} });
        return self;
    }

    pub fn destroy(self: *ZwasmRuntime) void {
        self.executor.call(deinitEngine, .{&self.engine});
        self.executor.stop();
        self.gpa.destroy(self);
    }

    fn deinitEngine(engine: *zwasm.Engine) void {
        engine.deinit();
    }

    pub fn runtime(self: *ZwasmRuntime) Runtime {
        return .{ .ptr = self, .vtable = &.{
            .compile = compile,
            .release = release,
            .instantiate = instantiate,
            .call = call,
            .destroy = destroyInstance,
        } };
    }

    const Compiled = struct {
        arena: std.heap.ArenaAllocator,
        bytes: []const u8,
        analysis: Analysis,
    };

    const Instance = struct {
        arena: std.heap.ArenaAllocator,
        compiled: *Compiled,
        state: *HostState,
        host: zwasm.wasi.host.Host,
        opened: cm.host.Opened,
        /// Captured until the session is granted its stdio, so `configure` can't write anywhere.
        stdout: std.ArrayList(u8) = .empty,
        stderr: std.ArrayList(u8) = .empty,
        /// Dirs preopened once granted, closed with the instance.
        preopened: std.ArrayList(Io.Dir) = .empty,
        granted: bool = false,
    };

    fn compile(ptr: *anyopaque, plugin: []const u8, path: []const u8, world: World, diag: ?*Diagnostics) Error!*Runtime.Compiled {
        const self: *ZwasmRuntime = @ptrCast(@alignCast(ptr));
        const compiled = try self.gpa.create(Compiled);
        errdefer self.gpa.destroy(compiled);
        compiled.arena = .init(self.gpa);
        errdefer compiled.arena.deinit();
        const a = compiled.arena.allocator();
        compiled.bytes = Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(512 * 1024 * 1024)) catch |err|
            return errors.wrap(diag, err, error.ReadModule, .{ .plugin = plugin, .path = path });
        compiled.analysis = analyze(a, compiled.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotAComponent => return errors.fail(diag, error.Load, .{ .plugin = plugin, .path = path, .message = "it is a core module, not a component" }),
            error.InvalidComponent => return errors.fail(diag, error.Load, .{ .plugin = plugin, .path = path, .message = "it is not a valid component" }),
        };
        // The world's exports must all be there, of the right kind.
        for (world.exports()) |expected| {
            const found = compiled.analysis.findExport(expected.name) orelse
                return errors.fail(diag, error.Load, .{ .plugin = plugin, .path = path, .message = try std.fmt.allocPrint(a, "it does not export `{s}`, so it doesn't implement the {t} world", .{ expected.name, world }) });
            if (found.is_async != expected.is_async)
                return errors.fail(diag, error.Load, .{ .plugin = plugin, .path = path, .message = try std.fmt.allocPrint(a, "its `{s}` export is {s} async, unlike the {t} world's", .{ expected.name, if (found.is_async) "" else "not", world }) });
        }
        return @ptrCast(compiled);
    }

    fn release(ptr: *anyopaque, handle: *Runtime.Compiled) void {
        const self: *ZwasmRuntime = @ptrCast(@alignCast(ptr));
        const compiled: *Compiled = @ptrCast(@alignCast(handle));
        compiled.arena.deinit();
        self.gpa.destroy(compiled);
    }

    fn instantiate(ptr: *anyopaque, handle: *Runtime.Compiled, state: *HostState, plugin: []const u8, diag: ?*Diagnostics) Error!*Runtime.Instance {
        const self: *ZwasmRuntime = @ptrCast(@alignCast(ptr));
        const compiled: *Compiled = @ptrCast(@alignCast(handle));
        if (compiled.analysis.blockers.len > 0) {
            var message: Io.Writer.Allocating = .init(self.gpa);
            defer message.deinit();
            message.writer.print("zwasm {s} can't run it yet: ", .{zwasm_version}) catch return error.OutOfMemory;
            for (compiled.analysis.blockers, 0..) |blocker, i| message.writer.print("{s}{s}", .{ if (i > 0) "; " else "", blocker }) catch return error.OutOfMemory;
            return errors.fail(diag, error.RuntimeUnsupported, .{ .plugin = plugin, .message = message.written() });
        }
        try checkPolicy(state, plugin, diag);
        const instance = try self.gpa.create(Instance);
        errdefer self.gpa.destroy(instance);
        // SAFETY: both are set by `openInstance`, before anything reads them.
        instance.* = .{ .arena = .init(self.gpa), .compiled = compiled, .state = state, .host = undefined, .opened = undefined };
        errdefer instance.arena.deinit();
        try self.executor.call(openInstance, .{ self, instance, plugin, diag });
        return @ptrCast(instance);
    }

    /// What zwasm can't enforce, refused rather than run with less isolation than asked for.
    fn checkPolicy(state: *const HostState, plugin: []const u8, diag: ?*Diagnostics) Error!void {
        const pending = state.pending;
        if (pending.http == .proxied) return errors.fail(diag, error.RuntimeUnsupported, .{
            .plugin = plugin,
            .message = "its HTTP requests must go through doup's proxy, & zwasm has no hook to send a guest's wasi:http requests through an embedder",
        });
        for (pending.preopens) |preopen| if (!preopen.writable) return errors.fail(diag, error.RuntimeUnsupported, .{
            .plugin = plugin,
            .message = "zwasm can't preopen a dir read-only, it grants every right on a preopened dir",
        });
    }

    fn openInstance(self: *ZwasmRuntime, instance: *Instance, plugin: []const u8, diag: ?*Diagnostics) Error!void {
        instance.host = zwasm.wasi.host.Host.init(self.gpa) catch return error.OutOfMemory;
        errdefer instance.host.deinit();
        instance.host.io = self.io;
        instance.host.capture_alloc = instance.arena.allocator();
        instance.host.stdout_buffer = &instance.stdout;
        instance.host.stderr_buffer = &instance.stderr;
        instance.opened = cm.host.open(&self.engine, self.gpa, instance.compiled.bytes, &instance.host, .{ .fuel = .unmetered }) catch |err|
            return errors.wrap(diag, err, error.Instantiate, .{ .plugin = plugin });
    }

    fn call(ptr: *anyopaque, handle: *Runtime.Instance, arena: Allocator, name: []const u8, args: []const wit.Value, plugin: []const u8, diag: ?*Diagnostics) Error!?wit.Value {
        const self: *ZwasmRuntime = @ptrCast(@alignCast(ptr));
        const instance: *Instance = @ptrCast(@alignCast(handle));
        const info = instance.compiled.analysis.findExport(name) orelse
            return errors.fail(diag, error.Load, .{ .plugin = plugin, .@"export" = name, .message = "no such export" });
        if (info.is_async) return errors.fail(diag, error.RuntimeUnsupported, .{
            .plugin = plugin,
            .@"export" = name,
            .message = "it's an `async func`, & zwasm's typed invoke can't call one (it can only drive an async export as a wasi:cli/run or wasi:http handler)",
        });
        return self.executor.call(callOnExecutor, .{ self, instance, arena, name, args, plugin, diag });
    }

    fn callOnExecutor(self: *ZwasmRuntime, instance: *Instance, arena: Allocator, name: []const u8, args: []const wit.Value, plugin: []const u8, diag: ?*Diagnostics) Error!?wit.Value {
        try self.applyGrant(instance, plugin, diag);
        const result = instance.opened.invokeTyped(name, args, arena) catch |err|
            return errors.wrap(diag, err, error.Trap, .{ .plugin = plugin, .@"export" = name });
        return result;
    }

    /// Gives the guest what its session was granted, once it has been: its stdio, network & preopens.
    fn applyGrant(_: *ZwasmRuntime, instance: *Instance, plugin: []const u8, diag: ?*Diagnostics) Error!void {
        if (instance.granted or !instance.state.granted) return;
        const policy = instance.state.policy();
        const host = &instance.host;
        if (policy.inherit_stdout) host.stdout_buffer = null;
        if (policy.inherit_stderr) host.stderr_buffer = null;
        host.allow_network = policy.http == .direct;
        if (policy.env.len > 0) {
            const a = instance.arena.allocator();
            const keys = try a.alloc([]const u8, policy.env.len);
            const values = try a.alloc([]const u8, policy.env.len);
            for (policy.env, keys, values) |pair, *key, *value| key.*, value.* = pair;
            host.setEnvs(keys, values) catch return error.OutOfMemory;
        }
        for (policy.preopens) |preopen| {
            const dir = Io.Dir.cwd().openDir(host.io.?, preopen.host_path, .{}) catch |err|
                return errors.wrap(diag, err, error.Sandbox, .{ .plugin = plugin, .path = preopen.host_path });
            instance.preopened.append(instance.arena.allocator(), dir) catch {
                dir.close(host.io.?);
                return error.OutOfMemory;
            };
            _ = host.addPreopen(dir.handle, preopen.guest_path) catch return error.OutOfMemory;
        }
        instance.granted = true;
    }

    fn destroyInstance(ptr: *anyopaque, handle: *Runtime.Instance) void {
        const self: *ZwasmRuntime = @ptrCast(@alignCast(ptr));
        const instance: *Instance = @ptrCast(@alignCast(handle));
        self.executor.call(closeInstance, .{instance});
        for (instance.preopened.items) |dir| dir.close(self.io);
        instance.arena.deinit();
        self.gpa.destroy(instance);
    }

    fn closeInstance(instance: *Instance) void {
        instance.opened.deinit();
        instance.host.deinit();
    }
};

const testing = std.testing;

test "the executor runs everything on one thread" {
    var executor: Executor = undefined;
    try executor.start(testing.io);
    defer executor.stop();
    const Probe = struct {
        fn id(add: u32) struct { std.Thread.Id, u32 } {
            return .{ std.Thread.getCurrentId(), add + 1 };
        }
    };
    const first = executor.call(Probe.id, .{1});
    const second = executor.call(Probe.id, .{41});
    try testing.expectEqual(first[0], second[0]);
    try testing.expect(first[0] != std.Thread.getCurrentId());
    try testing.expectEqual(@as(u32, 42), second[1]);
}
