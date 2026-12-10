//! doup_plugin_host: loads & runs doup's WASM plugins. A port of the Rust `doup-plugin-host` crate, see the README.
//!
//! doup is extended through WebAssembly components rather than native code. Each plugin is a component targeting one
//! of the worlds of the `doup:plugin` WIT package (`projects/doup_wit`), & this module is the host side of that
//! contract: it finds the component, compiles it, instantiates it in a sandbox & calls its exports.
//!
//! - `EcosystemPlugin` teaches doup about a package ecosystem, `PlatformPlugin` about a hosting platform.
//! - `ModuleResolver` finds a plugin's module: a path, or a locked package downloaded with `doup_wkg`.
//! - `network` puts a plugin behind doup's proxy, `container_runner` runs the containers it asks for (`host-api.run`).
//! - `Runtime` is what runs the components, `ZwasmRuntime` the one doup ships.

const std = @import("std");

pub const errors = @import("errors.zig");
pub const wit = @import("wit.zig");
pub const world = @import("world.zig");
pub const policy = @import("policy.zig");
pub const http = @import("http.zig");
pub const network = @import("network.zig");
pub const container_runner = @import("container_runner.zig");
pub const sidecar = @import("sidecar.zig");
pub const host_state = @import("host_state.zig");
pub const runtime = @import("runtime.zig");
pub const zwasm_runtime = @import("zwasm_runtime.zig");
pub const session_pool = @import("session_pool.zig");
pub const resolver = @import("resolver.zig");
pub const tmp_dir = @import("tmp_dir.zig");

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;
pub const GuestError = errors.GuestError;
pub const GuestErrorKind = errors.GuestErrorKind;
pub const World = world.World;
pub const SessionPolicy = policy.SessionPolicy;
pub const HttpPolicy = http.HttpPolicy;
pub const ProxySettings = network.ProxySettings;
pub const PluginNetwork = network.PluginNetwork;
pub const ContainerPolicy = container_runner.ContainerPolicy;
pub const HostState = host_state.HostState;
pub const Runtime = runtime.Runtime;
pub const ZwasmRuntime = zwasm_runtime.ZwasmRuntime;
pub const SessionPool = session_pool.SessionPool;
pub const ModuleResolver = resolver.ModuleResolver;
pub const ResolvedModule = resolver.ResolvedModule;
pub const EcosystemPlugin = @import("ecosystem_plugin.zig").EcosystemPlugin;
pub const PlatformPlugin = @import("platform_plugin.zig").PlatformPlugin;

test {
    std.testing.refAllDecls(@This());
}
