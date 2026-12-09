//! The Git operations doup needs, carried out by shelling out to the `git` executable. The rest of doup depends on
//! this module and never on git itself.
//!
//! ```zig
//! const git: doup_git.Git = .{ .gpa = init.gpa, .io = init.io, .env = init.environ_map };
//! var repo = try git.clone(.{ .url = "https://github.com/a/b.git", .destination = "b" }, null);
//! defer repo.deinit();
//! const branches = try repo.listRemoteBranches(gpa, null);
//! defer doup_git.freeStrings(gpa, branches);
//! ```
//!
//! See the README for how to use it.

pub const errors = @import("errors.zig");
pub const remote_url = @import("remote_url.zig");
pub const ref_name = @import("ref_name.zig");

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;

pub const Git = @import("git.zig").Git;
pub const CloneOptions = @import("clone_options.zig").CloneOptions;
pub const Auth = @import("auth.zig").Auth;
pub const Identity = @import("identity.zig").Identity;
pub const ClonedRepo = @import("cloned_repo.zig").ClonedRepo;
pub const BranchStatus = @import("cloned_repo.zig").BranchStatus;
pub const freeStrings = @import("cloned_repo.zig").freeStrings;
pub const Worktree = @import("worktree.zig").Worktree;
pub const LocalRepo = @import("local_repo.zig").LocalRepo;
pub const RemoteHeads = @import("remote_heads.zig").RemoteHeads;
pub const RemoteTips = @import("remote_heads.zig").RemoteTips;
pub const GitCommit = @import("commit.zig").GitCommit;
pub const freeCommits = @import("commit.zig").freeCommits;
pub const UpdateBranch = @import("update_branch.zig").UpdateBranch;
pub const branch_prefix = @import("update_branch.zig").branch_prefix;

pub const RemoteLocation = remote_url.RemoteLocation;
pub const remoteLocation = remote_url.remoteLocation;
pub const sameRepo = remote_url.sameRepo;
pub const redactUrl = remote_url.redact;
