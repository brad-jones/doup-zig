//! doup_wkg: downloads plugins published as wasm packages, eg: `doup:ecosystem-plugin-cargo@0.1.0`, see
//! `PackageClient`. A port of the Rust doup-plugin-host's `wkg` module.
//!
//! Packages are found like `wkg` (wasm-pkg-tools) finds them, so any registry `wkg` can pull from works, as long as
//! it's an OCI registry (eg: `ghcr.io`) or a local dir. Which registry a namespace maps to comes from a plugin's
//! `registry`, else doup's built-in `doup` namespace, the user's wkg config & `WKG_CONFIG_FILE`, see `config`.
//! Registry credentials are found the same way too, see `credentials`.
//!
//! Downloads are cached by their content digest in `$DOUP_CACHE_DIR/plugins` (default `<the OS's cache
//! dir>/doup/plugins`), see `cache`, & a locked package that's already cached is used without touching the network.

const std = @import("std");

pub const errors = @import("errors.zig");
pub const config = @import("config.zig");
pub const credentials = @import("credentials.zig");
pub const cache = @import("cache.zig");
pub const registry = @import("registry.zig");
const client = @import("client.zig");

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;
pub const Config = config.Config;
pub const PackageClient = client.PackageClient;
pub const Options = client.Options;
pub const PluginCache = cache.PluginCache;
pub const Digest = cache.Digest;
pub const selectVersion = client.selectVersion;
pub const config_file_env = config.config_file_env;
pub const cache_dir_env = cache.cache_dir_env;

test {
    std.testing.refAllDecls(@This());
}
