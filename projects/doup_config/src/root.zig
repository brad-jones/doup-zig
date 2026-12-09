//! Loads, validates & saves doup's config files: the bot config (`doupbot.yaml`), each repo's config (`doup.yaml`) &
//! its lock file (`doup.lock`). The rest of doup reads config through this module & never parses the files itself.
//!
//! See the README for how to use it.

pub const bot = @import("bot.zig");
pub const repo = @import("repo.zig");
pub const lock = @import("lock.zig");
pub const resolve = @import("resolve.zig");
pub const network = @import("network.zig");
pub const env = @import("env.zig");
pub const file = @import("file.zig");
pub const errors = @import("errors.zig");
pub const interpolate = @import("interpolate.zig");

pub const DoupBotConfigFile = bot.DoupBotConfigFile;
pub const DoupRepoConfigFile = repo.DoupRepoConfigFile;
pub const DoupRepoPlugin = repo.DoupRepoPlugin;
pub const DoupLockFile = lock.DoupLockFile;

pub const Context = file.Context;
pub const LoadOptions = file.LoadOptions;
pub const View = file.View;
pub const Owned = file.Owned;
pub const Loaded = file.Loaded;
pub const ConfigFile = file.ConfigFile;
pub const EnvPolicy = interpolate.EnvPolicy;

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;
pub const SchemaViolation = errors.SchemaViolation;

pub const ResolveContext = resolve.ResolveContext;
pub const resolvePlugin = resolve.resolvePlugin;
