//! doup's network proxy, through which every plugin reaches the network.
//!
//! So far only what `doup_config` needs is here: network `rules` & the `spec` types, see the README.

pub const rules = @import("rules.zig");
pub const spec = @import("spec.zig");

/// Every placeholder a plugin sees instead of a secret starts with this, followed by 40 hex chars.
pub const placeholder_prefix = "doup_";
