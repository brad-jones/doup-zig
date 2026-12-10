//! The WIT worlds a plugin can target, & what differs between them: their exports & the policy every session of
//! theirs starts from. Everything else about a plugin's lifecycle is the same, see `session_pool`.

const std = @import("std");
const SessionPolicy = @import("policy.zig").SessionPolicy;
const PluginNetwork = @import("network.zig").PluginNetwork;

pub const World = enum {
    /// Teaches doup about a package ecosystem, see `EcosystemPlugin`.
    ecosystem,
    /// Teaches doup about a hosting platform, see `PlatformPlugin`.
    platform,

    /// Its exports, by their WIT names.
    pub fn exports(self: World) []const Export {
        return switch (self) {
            .ecosystem => &ecosystem_exports,
            .platform => &platform_exports,
        };
    }

    /// The policy every session of this world starts from. Pooled sessions use it as is, while call specific sessions
    /// build on it.
    pub fn defaultPolicy(self: World, network: *const PluginNetwork) SessionPolicy {
        return switch (self) {
            // Only what the user should see. Calls that need more ask for it.
            .ecosystem => .{ .inherit_stdout = true, .inherit_stderr = true },
            // Every export talks to the platform's API, so every session may make HTTP calls, & no other I/O.
            .platform => .{ .http = network.http, .inherit_stdout = true, .inherit_stderr = true },
        };
    }
};

pub const Export = struct {
    /// Its WIT name, eg: `discover-deps`.
    name: []const u8,
    /// An `async func`, which every export but `configure` is.
    is_async: bool = true,
};

/// Called once, before any other export, with the plugin's config as a JSON object.
pub const configure: Export = .{ .name = "configure", .is_async = false };

const ecosystem_exports = [_]Export{
    configure,
    .{ .name = "discover-deps" },
    .{ .name = "lookup-versions" },
    .{ .name = "fetch-release-notes" },
    .{ .name = "apply-updates" },
};

const platform_exports = [_]Export{
    configure,
    .{ .name = "create-pr" },
    .{ .name = "update-pr" },
    .{ .name = "close-pr" },
    .{ .name = "list-open-prs" },
    .{ .name = "list-closed-prs" },
    .{ .name = "inspect-branches" },
};

const testing = std.testing;

test "every world exports configure, synchronously, first" {
    for ([_]World{ .ecosystem, .platform }) |world| {
        try testing.expectEqualStrings("configure", world.exports()[0].name);
        try testing.expect(!world.exports()[0].is_async);
        for (world.exports()[1..]) |e| try testing.expect(e.is_async);
    }
    const network: PluginNetwork = .{ .http = .direct };
    try testing.expect(World.platform.defaultPolicy(&network).http == .direct);
    try testing.expect(World.ecosystem.defaultPolicy(&network).http == .denied);
}
