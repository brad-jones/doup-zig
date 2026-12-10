//! doup_docker: just enough of the Docker Engine API for doup to run a plugin's containers & their sidecar proxies.
//!
//! - `Docker`: a client for one daemon, found like the docker CLI finds it (`DOCKER_HOST`, the current context, the
//!   default socket), over a unix socket, TCP or a Windows named pipe. See `host`.
//! - `ContainerSpec` & `NetworkSpec`: what to create, in Zig's terms, written as Docker's JSON.
//! - `Attach`: a container's stdin & its multiplexed output, see `frames`.
//!
//! Errors are an `Error` code, with the details in an optional `Diagnostics`.

const std = @import("std");

pub const errors = @import("errors.zig");
pub const host = @import("host.zig");
pub const http = @import("http.zig");
pub const frames = @import("frames.zig");
pub const connection = @import("connection.zig");
const docker = @import("docker.zig");

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;
pub const Endpoint = host.Endpoint;
pub const Docker = docker.Docker;
pub const Attach = docker.Attach;
pub const ContainerSpec = docker.ContainerSpec;
pub const NetworkSpec = docker.NetworkSpec;
pub const Label = docker.Label;
pub const Mount = docker.Mount;
pub const splitImage = docker.splitImage;
pub const max_api_version = docker.max_api_version;

test {
    std.testing.refAllDecls(@This());
}
