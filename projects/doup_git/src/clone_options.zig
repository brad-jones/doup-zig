//! What to clone, where to put it, and how to authenticate.

const Auth = @import("auth.zig").Auth;
const Identity = @import("identity.zig").Identity;

/// Every string is borrowed, `Git.clone` copies what the `ClonedRepo` needs.
pub const CloneOptions = struct {
    /// The remote to clone, which becomes the clone's `origin`.
    url: []const u8,

    /// Where to clone to. Must not exist, or be an empty dir.
    destination: []const u8,

    /// Check out this branch instead of the remote's default branch.
    branch: ?[]const u8 = null,

    /// Make a shallow clone holding only this many commits of history. Must be at least 1.
    depth: ?u32 = null,

    /// Authenticate against the remote; without this the user's existing Git & SSH setup is used.
    auth: ?Auth = null,

    /// Who commits made in the clone's worktrees are attributed to.
    identity: Identity = .default,
};
