//! The proxy every doup plugin reaches the network through. Plugins never see a secret, only a placeholder that the
//! proxy swaps for the real value in the headers of requests to the secret's hosts. On top of that it enforces a
//! plugin's allow & deny rules, keeps a shared HTTP response cache & mints short lived credentials with OIDC.
//!
//! It's used in two ways:
//!
//! - **In process**, by the plugin host for the requests of WASM plugins, which it hands to `Session.send`.
//! - **As a sidecar**, the `doup_proxy` executable, run in a container beside every container a plugin runs. It's given
//!   its `spec.ProxyConfig` over stdin & intercepts HTTPS with a throwaway CA (`server`), so the requests within can be
//!   treated exactly as the in process ones.
//!
//! Both share the same request pipeline & the same on disk response cache, see the README.

const std = @import("std");

pub const rules = @import("rules.zig");
pub const spec = @import("spec.zig");
pub const headers = @import("headers.zig");
pub const policy = @import("policy.zig");
pub const secrets = @import("secrets.zig");
pub const cache_policy = @import("cache_policy.zig");
pub const cache = @import("cache.zig");
pub const upstream = @import("upstream.zig");
pub const fetch = @import("fetch.zig");
pub const oidc = @import("oidc.zig");
pub const session = @import("session.zig");
pub const x509 = @import("x509.zig");
pub const cert_authority = @import("cert_authority.zig");
pub const server = @import("server.zig");

pub const Session = session.Session;
pub const ResponseCache = cache.ResponseCache;
pub const Upstream = upstream.Upstream;
pub const CertAuthority = cert_authority.CertAuthority;
pub const Server = server.Server;

/// The version of doup, which is also the tag of the proxy's image.
pub const version: []const u8 = @import("build_options").version;

/// Where the proxy's image is published, its tag is `version`.
pub const image_repository = "ghcr.io/brad-jones/doup/proxy";

/// The port the proxy listens on.
pub const proxy_port = spec.proxy_port;

/// The name a plugin container reaches its proxy by.
pub const proxy_alias = "doup-proxy";

/// Where the sidecar proxy keeps its response cache, the host's cache dir is mounted here.
pub const cache_dir = "/cache";

/// Where the proxy's CA certificate is put in the containers behind it.
pub const ca_cert_path = "/etc/doup/ca.pem";

/// Every placeholder a plugin sees instead of a secret starts with this, followed by 40 hex chars.
pub const placeholder_prefix = "doup_";

/// Points a container behind the proxy at it & its CA. Only the generic variables are set (curl & git being near
/// universal), a plugin passes on whatever else the tools it runs need, eg: `CARGO_HTTP_CAINFO`.
pub const proxy_env = blk: {
    const url = std.fmt.comptimePrint("http://{s}:{d}", .{ proxy_alias, proxy_port });
    break :blk [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "HTTP_PROXY", .value = url },
        .{ .name = "HTTPS_PROXY", .value = url },
        .{ .name = "http_proxy", .value = url },
        .{ .name = "https_proxy", .value = url },
        .{ .name = "NO_PROXY", .value = "" },
        .{ .name = "no_proxy", .value = "" },
        .{ .name = "SSL_CERT_FILE", .value = ca_cert_path },
        .{ .name = "NODE_EXTRA_CA_CERTS", .value = ca_cert_path },
        .{ .name = "CURL_CA_BUNDLE", .value = ca_cert_path },
        .{ .name = "GIT_SSL_CAINFO", .value = ca_cert_path },
        .{ .name = "REQUESTS_CA_BUNDLE", .value = ca_cert_path },
    };
};
