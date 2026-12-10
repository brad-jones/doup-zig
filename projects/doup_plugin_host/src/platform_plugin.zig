//! `PlatformPlugin`: a loaded `platform` plugin, which teaches doup about a hosting platform (eg: GitHub), managing
//! pull requests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_config = @import("doup_config");
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const wit = @import("wit.zig");
const Runtime = @import("runtime.zig").Runtime;
const SessionPool = @import("session_pool.zig").SessionPool;
const PluginNetwork = @import("network.zig").PluginNetwork;
const resolver = @import("resolver.zig");
const container_runner = @import("container_runner.zig");

/// A loaded platform plugin. Every call runs on a pooled session, which may make HTTP calls through the plugin's
/// network (talking to the platform's API is its job), but has no other I/O. Safe to use from many threads at once.
pub const PlatformPlugin = struct {
    pool: SessionPool,
    /// See `resolver.ResolvedModule.digest`.
    digest: []const u8,

    /// A handle for `plugin`, whose wasm module is `module` & who reaches the network with `network`, which must
    /// outlive it. `env` is what containers are found with.
    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, runtime: Runtime, plugin: doup_config.repo.DoupRepoPlugin, module: resolver.ResolvedModule, network: *const PluginNetwork) Allocator.Error!PlatformPlugin {
        const context: container_runner.Context = .{ .gpa = gpa, .io = io, .env = env };
        var pool: SessionPool = try .init(gpa, runtime, .platform, context, plugin, module.path, network);
        errdefer pool.deinit();
        return .{ .pool = pool, .digest = try gpa.dupe(u8, module.digest) };
    }

    /// Like `init`, but first finds the plugin's module with `module_resolver` (downloading a package if need be),
    /// then checks a session out & straight back in, so that loading, instantiating & configuring it fail here rather
    /// than during real work. The warmed session stays pooled.
    pub fn load(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, runtime: Runtime, plugin: doup_config.repo.DoupRepoPlugin, module_resolver: resolver.ModuleResolver, network: *const PluginNetwork, diag: ?*Diagnostics) Error!PlatformPlugin {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const module = try module_resolver.resolve(arena.allocator(), plugin, diag);
        var self = try init(gpa, io, env, runtime, plugin, module, network);
        errdefer self.deinit();
        self.pool.checkin(try self.pool.checkout(diag));
        return self;
    }

    pub fn deinit(self: *PlatformPlugin) void {
        const gpa = self.pool.gpa;
        self.pool.deinit();
        gpa.free(self.digest);
    }

    /// Opens a new pull request from `head_branch`, which must already have been pushed.
    pub fn createPr(self: *PlatformPlugin, arena: Allocator, head_branch: []const u8, content: wit.PullRequestContent, diag: ?*Diagnostics) Error!wit.PullRequest {
        return self.pool.callPooled(arena, wit.PullRequest, "create-pr", .{ head_branch, content }, diag);
    }

    /// Replaces the base branch, title, body, version & fingerprint of the open pull request `number`.
    pub fn updatePr(self: *PlatformPlugin, arena: Allocator, number: i64, content: wit.PullRequestContent, diag: ?*Diagnostics) Error!wit.PullRequest {
        return self.pool.callPooled(arena, wit.PullRequest, "update-pr", .{ number, content }, diag);
    }

    /// Closes the pull request `number` without merging it, first posting `comment` to it when given.
    pub fn closePr(self: *PlatformPlugin, arena: Allocator, number: i64, comment: ?[]const u8, diag: ?*Diagnostics) Error!wit.PullRequest {
        return self.pool.callPooled(arena, wit.PullRequest, "close-pr", .{ number, comment }, diag);
    }

    /// Every open pull request whose head branch starts with `head_branch_prefix`.
    pub fn listOpenPrs(self: *PlatformPlugin, arena: Allocator, head_branch_prefix: []const u8, diag: ?*Diagnostics) Error![]const wit.PullRequest {
        return self.pool.callPooled(arena, []const wit.PullRequest, "list-open-prs", .{head_branch_prefix}, diag);
    }

    /// Every closed pull request whose head branch is one of `head_branches`.
    pub fn listClosedPrs(self: *PlatformPlugin, arena: Allocator, head_branches: []const []const u8, diag: ?*Diagnostics) Error![]const wit.PullRequest {
        return self.pool.callPooled(arena, []const wit.PullRequest, "list-closed-prs", .{head_branches}, diag);
    }

    /// Every branch starting with `head_branch_prefix`, with its tip & how it differs from the default branch.
    ///
    /// Optional for plugins: one that doesn't implement it fails with `Guest`, for which `Diagnostics.isUnsupported`
    /// is true, & the caller should inspect the branches with git instead.
    pub fn inspectBranches(self: *PlatformPlugin, arena: Allocator, head_branch_prefix: []const u8, diag: ?*Diagnostics) Error!wit.RemoteBranches {
        return self.pool.callPooled(arena, wit.RemoteBranches, "inspect-branches", .{head_branch_prefix}, diag);
    }
};
