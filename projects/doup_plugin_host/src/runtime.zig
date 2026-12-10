//! The seam between the plugin host & whatever runs WASM components, see `Runtime`.
//!
//! The Rust host was written against wasmtime directly. Here the runtime is an interface, so the rest of the host
//! (resolving, sandboxing, networking, containers, sessions) doesn't depend on any one runtime's API, & so it can be
//! tested without one (see `session_pool`'s tests). `zwasm_runtime.ZwasmRuntime` is the implementation doup ships.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const World = @import("world.zig").World;
const HostState = @import("host_state.zig").HostState;
const wit = @import("wit.zig");

/// A component runtime. Every function may be called from many threads at once, it's up to the implementation to
/// serialize what it must.
pub const Runtime = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    /// A compiled plugin, cheap to instantiate many times.
    pub const Compiled = opaque {};
    /// One instance of a compiled plugin, which holds the guest's memory. Only ever used by one caller at a time.
    pub const Instance = opaque {};

    pub const VTable = struct {
        /// Compiles the module at `path`, checking it's a component implementing `world`. Fails with `ReadModule`,
        /// `Load`, or `RuntimeUnsupported` when the runtime can tell up front it can't run it.
        compile: *const fn (ptr: *anyopaque, plugin: []const u8, path: []const u8, world: World, diag: ?*Diagnostics) Error!*Compiled,
        release: *const fn (ptr: *anyopaque, compiled: *Compiled) void,
        /// Instantiates `compiled`, its host imports served by `state`, which must outlive the instance & which it
        /// must ask for what's granted on every use (it's granted once `configure` has returned).
        instantiate: *const fn (ptr: *anyopaque, compiled: *Compiled, state: *HostState, plugin: []const u8, diag: ?*Diagnostics) Error!*Instance,
        /// Calls the export named `name` (its WIT name), returning its result, allocated with `arena`. A trap fails
        /// with `Trap`, after which the instance must be destroyed.
        call: *const fn (ptr: *anyopaque, instance: *Instance, arena: Allocator, name: []const u8, args: []const wit.Value, plugin: []const u8, diag: ?*Diagnostics) Error!?wit.Value,
        destroy: *const fn (ptr: *anyopaque, instance: *Instance) void,
    };

    pub fn compile(self: Runtime, plugin: []const u8, path: []const u8, world: World, diag: ?*Diagnostics) Error!*Compiled {
        return self.vtable.compile(self.ptr, plugin, path, world, diag);
    }

    pub fn release(self: Runtime, compiled: *Compiled) void {
        self.vtable.release(self.ptr, compiled);
    }

    pub fn instantiate(self: Runtime, compiled: *Compiled, state: *HostState, plugin: []const u8, diag: ?*Diagnostics) Error!*Instance {
        return self.vtable.instantiate(self.ptr, compiled, state, plugin, diag);
    }

    pub fn call(self: Runtime, instance: *Instance, arena: Allocator, name: []const u8, args: []const wit.Value, plugin: []const u8, diag: ?*Diagnostics) Error!?wit.Value {
        return self.vtable.call(self.ptr, instance, arena, name, args, plugin, diag);
    }

    pub fn destroy(self: Runtime, instance: *Instance) void {
        self.vtable.destroy(self.ptr, instance);
    }
};
