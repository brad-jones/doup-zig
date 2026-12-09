//! Every way a Git operation can fail: an `Error` code, plus the details, in an optional `Diagnostics` (in the spirit
//! of `std.json.Diagnostics`).
//!
//! Neither ever holds a secret: a remote URL is always redacted (see `remote_url.redact`) before it is recorded, and
//! no detail ever holds a password, a token or a key.

const std = @import("std");
const Allocator = std.mem.Allocator;
const remote_url = @import("remote_url.zig");

pub const Error = error{
    /// A remote URL is empty, has an unsupported scheme, or is not a valid URL.
    InvalidUrl,
    /// `Auth.https` was given for a non HTTP(S) remote, or `Auth.ssh` for a non SSH remote.
    AuthMismatch,
    /// A path that must be passed to ssh can't be quoted for a shell, eg: it holds a NUL byte.
    InvalidSshPath,
    /// An SSH key is not a valid OpenSSH private key.
    InvalidSshKey,
    /// An SSH key is protected by a passphrase.
    EncryptedSshKey,
    /// An SSH key is of a type that can't be served, eg: ECDSA P-521 or DSA.
    UnsupportedSshKey,
    /// Windows' own OpenSSH client (`%SystemRoot%\System32\OpenSSH\ssh.exe`) was not found.
    SshNotFound,
    /// The in-memory ssh-agent could not be started.
    SshAgent,
    /// A branch name is blank.
    EmptyBranch,
    /// A branch name is not one git accepts, see `ref_name.isValidBranch`.
    InvalidBranch,
    /// A commit identity's name or email is blank or holds `<`, `>` or a control character.
    InvalidIdentity,
    /// `CloneOptions.depth` is 0.
    InvalidDepth,
    /// A commit message is blank.
    EmptyCommitMessage,
    /// A worktree has no changes to commit.
    NothingToCommit,
    /// `origin` refused a push, eg: it's not a fast-forward or the branch is protected.
    PushRejected,
    /// A remote branch changed since it was last seen, so it was not overwritten or deleted.
    StaleLease,
    /// A dir is not inside a git repository's working tree.
    NotARepo,
    /// A repository has no `origin` remote.
    NoOrigin,
    /// A clone's destination exists and is not an empty dir.
    DestinationNotEmpty,
    /// `origin` refused the credentials.
    AuthenticationFailed,
    /// `origin` does not exist.
    RepositoryNotFound,
    /// A remote branch does not exist.
    BranchNotFound,
    /// `origin`'s `HEAD` does not point at a branch with a commit.
    NoDefaultBranch,
    /// Refused to delete `origin`'s default branch.
    DeleteDefaultBranch,
    /// A remote branch has no commits that are not already on the default branch.
    NoUniqueCommits,
    /// A commit object could not be parsed.
    InvalidCommit,
    /// `origin` could not be reached.
    RemoteUnreachable,
    /// The `git` executable was not found on `PATH`.
    GitNotInstalled,
    /// git failed for a reason not covered by any other error, see `Detail.stderr`.
    CommandFailed,
    /// A local file or dir could not be read, written or created, see `Detail.cause`.
    FileSystem,
    Canceled,
    OutOfMemory,
};

/// The details of the most recent failure, owned by the `Diagnostics`. Which are set depends on the error.
pub const Detail = struct {
    /// The remote involved, always redacted.
    url: ?[]const u8 = null,
    /// The kind of `Auth` involved (`AuthMismatch`), `https` or `ssh`.
    auth: ?[]const u8 = null,
    /// The local file or dir involved.
    path: ?[]const u8 = null,
    /// The branch involved.
    branch: ?[]const u8 = null,
    /// `InvalidIdentity`.
    name: ?[]const u8 = null,
    email: ?[]const u8 = null,
    /// The commit involved (`InvalidCommit`).
    id: ?[]const u8 = null,
    /// Why, eg: the reason `origin` rejected a push, or why a key is invalid.
    reason: ?[]const u8 = null,
    /// What git printed to stderr (`CommandFailed`), trimmed.
    stderr: ?[]const u8 = null,
    /// How git exited (`CommandFailed`).
    term: ?std.process.Child.Term = null,
    /// The underlying error, eg: of a failed file system operation.
    cause: ?anyerror = null,
};

/// Pass one to any function taking `?*Diagnostics` to learn why it failed. Render it with `{f}`.
///
/// ```zig
/// var diag: Diagnostics = .init(gpa);
/// defer diag.deinit();
/// var repo = git.clone(options, &diag) catch |err| {
///     std.log.err("{f}", .{diag});
///     return err;
/// };
/// ```
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,

    /// The error the details are about.
    err: ?anyerror = null,

    detail: Detail = .{},

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Forgets the details of any previous failure.
    pub fn reset(self: *Diagnostics) void {
        _ = self.arena.reset(.retain_capacity);
        self.err = null;
        self.detail = .{};
    }

    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const err = self.err orelse return writer.writeAll("no error");
        try writeMessage(writer, err, self.detail);
    }
};

fn writeMessage(w: *std.Io.Writer, err: anyerror, d: Detail) std.Io.Writer.Error!void {
    const url = d.url orelse "?";
    const branch = d.branch orelse "?";
    const path = d.path orelse "?";
    switch (err) {
        error.InvalidUrl => try w.print("invalid remote url '{s}'", .{url}),
        error.AuthMismatch => try w.print("{s} authentication cannot be used with remote url '{s}'", .{ d.auth orelse "?", url }),
        error.InvalidSshPath => try w.print("ssh path '{s}' cannot be passed to ssh", .{path}),
        error.InvalidSshKey => try w.writeAll("ssh key is not a valid OpenSSH private key"),
        error.EncryptedSshKey => try w.writeAll("ssh key must not be protected by a passphrase"),
        error.UnsupportedSshKey => try w.print("ssh key type '{s}' is not supported", .{d.reason orelse "?"}),
        error.SshNotFound => try w.print("Windows' OpenSSH client was not found at '{s}'", .{path}),
        error.SshAgent => try w.writeAll("failed to start the in-memory ssh agent"),
        error.EmptyBranch => try w.writeAll("branch name must not be empty"),
        error.InvalidBranch => try w.print("'{s}' is not a valid branch name", .{branch}),
        error.InvalidIdentity => try w.print("'{s} <{s}>' is not a valid commit identity", .{ d.name orelse "", d.email orelse "" }),
        error.InvalidDepth => try w.writeAll("clone depth must be at least 1"),
        error.EmptyCommitMessage => try w.writeAll("commit message must not be empty"),
        error.NothingToCommit => try w.writeAll("there are no changes to commit"),
        error.PushRejected => try w.print("push to remote branch '{s}' was rejected: {s}", .{ branch, d.reason orelse "?" }),
        error.StaleLease => try w.print("remote branch '{s}' changed since it was last seen, so it was not overwritten", .{branch}),
        error.NotARepo => try w.print("'{s}' is not inside a git repository's working tree", .{path}),
        error.NoOrigin => try w.print("the git repository at '{s}' has no 'origin' remote", .{path}),
        error.DestinationNotEmpty => try w.print("destination '{s}' already exists and is not an empty directory", .{path}),
        error.AuthenticationFailed => try w.print("authentication failed for '{s}'", .{url}),
        error.RepositoryNotFound => try w.print("repository '{s}' not found", .{url}),
        error.BranchNotFound => try w.print("remote branch '{s}' not found", .{branch}),
        error.NoDefaultBranch => try w.print("remote '{s}' has no default branch", .{url}),
        error.DeleteDefaultBranch => try w.print("refusing to delete '{s}', the remote's default branch", .{branch}),
        error.NoUniqueCommits => try w.print("remote branch '{s}' has no commits that are not already on the default branch", .{branch}),
        error.InvalidCommit => try w.print("commit '{s}' could not be parsed", .{d.id orelse "?"}),
        error.RemoteUnreachable => try w.print("remote '{s}' is unreachable: {s}", .{ url, d.reason orelse "?" }),
        error.GitNotInstalled => try w.writeAll("the git executable was not found on PATH"),
        error.CommandFailed => {
            try w.writeAll("git failed");
            if (d.term) |term| try w.print(" ({f})", .{term});
            if (d.stderr) |stderr| try w.print(": {s}", .{stderr});
            return;
        },
        error.FileSystem => try w.print("file system operation on '{s}' failed", .{path}),
        else => try w.writeAll(@errorName(err)),
    }
    if (d.cause) |cause| try w.print(": {s}", .{@errorName(cause)});
}

/// Records `detail` in `diag`, if given, & returns `err` for the caller to return.
/// Every string in `detail` is copied, so it may point at memory about to be freed. `detail.url` is redacted.
pub fn fail(diag: ?*Diagnostics, err: anytype, detail: Detail) @TypeOf(err) {
    const d = diag orelse return err;
    d.reset();
    d.err = err;
    const a = d.arena.allocator();
    var copy = detail;
    inline for (.{ "auth", "path", "branch", "name", "email", "id", "reason", "stderr" }) |field| {
        if (@field(detail, field)) |value| @field(copy, field) = a.dupe(u8, value) catch null;
    }
    if (detail.url) |url| copy.url = remote_url.redactAlloc(a, url) catch null;
    d.detail = copy;
    return err;
}

/// Records a failed file system operation on `path`.
pub fn fileSystem(diag: ?*Diagnostics, path: []const u8, cause: anyerror) Error {
    return switch (cause) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => fail(diag, error.FileSystem, .{ .path = path, .cause = cause }),
    };
}

const testing = std.testing;

fn expectMessage(expected: []const u8, diag: Diagnostics) !void {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "details are copied, redacted and rendered" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    var url = "https://user:secret@example.com/a.git".*;
    try testing.expectEqual(error.AuthenticationFailed, fail(&diag, error.AuthenticationFailed, .{ .url = &url }));
    url[0] = 'X';
    try expectMessage("authentication failed for 'https://user@example.com/a.git'", diag);

    try testing.expectEqual(error.PushRejected, fail(&diag, error.PushRejected, .{ .branch = "doup/x", .reason = "fetch first" }));
    try expectMessage("push to remote branch 'doup/x' was rejected: fetch first", diag);

    try testing.expectEqual(error.CommandFailed, fail(&diag, error.CommandFailed, .{ .term = .{ .exited = 128 }, .stderr = "fatal: boom" }));
    try expectMessage("git failed (exited with code 128): fatal: boom", diag);

    try testing.expectEqual(error.FileSystem, fileSystem(&diag, "/tmp/x", error.AccessDenied));
    try expectMessage("file system operation on '/tmp/x' failed: AccessDenied", diag);
}

test "no diagnostics is fine" {
    try testing.expectEqual(error.NothingToCommit, fail(null, error.NothingToCommit, .{}));
}
