//! Remote URLs: classifying them by the transport git would use, comparing them, and redacting their passwords.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The transport git would use to reach a remote URL.
pub const Kind = enum {
    /// `http://` or `https://`.
    http,
    /// `ssh://`, `git+ssh://`, `ssh+git://` or scp-like `[user@]host:path`.
    ssh,
    /// Anything else git accepts: `git://`, `file://` or a local path.
    other,
};

/// Classifies `url` the same way git does: `scheme://`, then scp-like `host:path`, then a path.
pub fn classify(url: []const u8) error{InvalidUrl}!Kind {
    if (std.mem.trim(u8, url, &std.ascii.whitespace).len == 0) return error.InvalidUrl;
    if (std.mem.find(u8, url, "://")) |end| {
        const scheme = url[0..end];
        if (eqlAny(scheme, &.{ "http", "https" })) {
            const uri = std.Uri.parse(url) catch return error.InvalidUrl;
            if (componentText(uri.host orelse return error.InvalidUrl).len == 0) return error.InvalidUrl;
            return .http;
        }
        if (eqlAny(scheme, &.{ "ssh", "git+ssh", "ssh+git" })) return .ssh;
        if (eqlAny(scheme, &.{ "git", "file" })) return .other;
        return error.InvalidUrl;
    }
    if (isScpLike(url)) return .ssh;
    return .other;
}

fn eqlAny(scheme: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| if (std.ascii.eqlIgnoreCase(scheme, candidate)) return true;
    return false;
}

/// git treats `host:path` as ssh when the colon comes before any slash (and isn't a drive letter).
fn isScpLike(url: []const u8) bool {
    const colon = std.mem.findScalar(u8, url, ':') orelse return false;
    const is_drive_letter = colon == 1 and std.ascii.isAlphabetic(url[0]);
    return !is_drive_letter and std.mem.findScalar(u8, url[0..colon], '/') == null;
}

fn componentText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        inline else => |text| text,
    };
}

/// The config key git reads an extra HTTP header from for this HTTP(S) remote's origin, eg:
/// `http.https://github.com/.extraheader`. `null` for any other remote. Caller owns the result.
pub fn extraHeaderKey(allocator: Allocator, url: []const u8) (Allocator.Error || error{InvalidUrl})!?[]u8 {
    if (try classify(url) != .http) return null;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const scheme = try std.ascii.allocLowerString(allocator, uri.scheme);
    defer allocator.free(scheme);
    const host = try std.ascii.allocLowerString(allocator, componentText(uri.host.?));
    defer allocator.free(host);
    const default_port: u16 = if (std.mem.eql(u8, scheme, "https")) 443 else 80;
    if (uri.port) |port| if (port != default_port) {
        return try std.fmt.allocPrint(allocator, "http.{s}://{s}:{d}/.extraheader", .{ scheme, host, port });
    };
    return try std.fmt.allocPrint(allocator, "http.{s}://{s}/.extraheader", .{ scheme, host });
}

/// Where an HTTP(S) or SSH remote URL points, whatever the transport, see `remoteLocation`.
pub const RemoteLocation = struct {
    /// The lowercased host, without any user or port, eg: `github.com`.
    host: []const u8,
    /// The repo's path on the host, without a leading or trailing `/` or a trailing `.git`, eg: `brad-jones/doup`.
    path: []const u8,

    pub fn deinit(self: RemoteLocation, allocator: Allocator) void {
        allocator.free(self.host);
        allocator.free(self.path);
    }
};

/// The host & path of an HTTP(S) or SSH remote URL (scp-like included), so `git@github.com:a/b.git`,
/// `ssh://git@github.com/a/b` & `https://github.com/a/b.git` all give `github.com` & `a/b`.
/// `null` for any other URL, eg: a local path. Caller owns the result.
pub fn remoteLocation(allocator: Allocator, url: []const u8) Allocator.Error!?RemoteLocation {
    const parts = hostAndPath(url) orelse return null;
    const host = try std.ascii.allocLowerString(allocator, parts.host);
    errdefer allocator.free(host);
    return .{ .host = host, .path = try allocator.dupe(u8, parts.path) };
}

/// Whether two remote URLs name the same repo, whatever the transport.
///
/// HTTP(S) & SSH URLs (scp-like included) are compared by host (ignoring case) & path, so the user, port & scheme
/// never matter: `git@github.com:a/b.git`, `ssh://git@github.com/a/b` & `https://github.com/a/b.git` are the same
/// repo. Any other URL (eg: a local path) is compared as is. Either way a trailing `/` or `.git` is ignored.
pub fn sameRepo(a: []const u8, b: []const u8) bool {
    const a_parts = hostAndPath(a);
    const b_parts = hostAndPath(b);
    if (a_parts != null and b_parts != null) {
        return std.ascii.eqlIgnoreCase(a_parts.?.host, b_parts.?.host) and std.mem.eql(u8, a_parts.?.path, b_parts.?.path);
    }
    if (a_parts == null and b_parts == null) return std.mem.eql(u8, trimRepoPath(a), trimRepoPath(b));
    return false;
}

const HostAndPath = struct { host: []const u8, path: []const u8 };

/// The host (not yet lowercased) & trimmed path of an HTTP(S) or SSH remote URL.
fn hostAndPath(url: []const u8) ?HostAndPath {
    const kind = classify(url) catch return null;
    if (kind == .other) return null;
    const parts: HostAndPath = if (std.mem.find(u8, url, "://") != null) blk: {
        const uri = std.Uri.parse(url) catch return null;
        const host = componentText(uri.host orelse return null);
        if (host.len == 0) return null;
        break :blk .{ .host = host, .path = componentText(uri.path) };
    } else blk: {
        const user_host, const path = std.mem.cutScalar(u8, url, ':').?;
        const host = if (std.mem.findScalarLast(u8, user_host, '@')) |at| user_host[at + 1 ..] else user_host;
        break :blk .{ .host = host, .path = path };
    };
    return .{ .host = parts.host, .path = trimRepoPath(std.mem.trimStart(u8, parts.path, "/")) };
}

fn trimRepoPath(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (std.mem.endsWith(u8, trimmed, ".git")) trimmed[0 .. trimmed.len - ".git".len] else trimmed;
}

/// Formats `url` without any password, so it is safe to display, eg: `std.log.info("{f}", .{redact(url)})`.
pub fn redact(url: []const u8) std.fmt.Alt([]const u8, formatRedacted) {
    return .{ .data = url };
}

/// `redact`, allocated. Caller owns the result.
pub fn redactAlloc(allocator: Allocator, url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{f}", .{redact(url)});
}

fn formatRedacted(url: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // Only a `scheme://user:pass@host` URL can hold a password, scp-like `user@host:path` can't.
    const scheme_end = std.mem.find(u8, url, "://") orelse return w.writeAll(url);
    const authority_start = scheme_end + "://".len;
    const authority_end = std.mem.findAnyPos(u8, url, authority_start, "/?#") orelse url.len;
    const at = std.mem.findScalarLast(u8, url[authority_start..authority_end], '@') orelse return w.writeAll(url);
    const userinfo = url[authority_start..][0..at];
    const colon = std.mem.findScalar(u8, userinfo, ':') orelse return w.writeAll(url);
    try w.writeAll(url[0 .. authority_start + colon]);
    try w.writeAll(url[authority_start + at ..]);
}

const testing = std.testing;

test "classifies http urls" {
    for ([_][]const u8{ "https://github.com/a/b.git", "http://example.com:8080/a/b", "HTTPS://github.com/a/b" }) |url| {
        try testing.expectEqual(Kind.http, try classify(url));
    }
}

test "classifies ssh urls" {
    for ([_][]const u8{
        "ssh://git@github.com/a/b.git",
        "git+ssh://git@github.com/a/b.git",
        "git@github.com:a/b.git",
        "github.com:a/b.git",
    }) |url| {
        try testing.expectEqual(Kind.ssh, try classify(url));
    }
}

test "classifies other urls" {
    for ([_][]const u8{
        "file:///srv/repo.git",
        "git://example.com/repo.git",
        "/srv/repo.git",
        "./repo",
        "C:\\repos\\repo",
        "C:/repos/repo",
    }) |url| {
        try testing.expectEqual(Kind.other, try classify(url));
    }
}

test "rejects invalid urls" {
    for ([_][]const u8{ "", "   ", "ftp://example.com/repo", "https://" }) |url| {
        try testing.expectError(error.InvalidUrl, classify(url));
    }
}

test "extraHeaderKey uses the origin" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "https://github.com/a/b.git", "http.https://github.com/.extraheader" },
        .{ "https://user@example.com:8443/a/b", "http.https://example.com:8443/.extraheader" },
        .{ "https://example.com:443/a", "http.https://example.com/.extraheader" },
        .{ "HTTP://Example.com:80/a", "http.http://example.com/.extraheader" },
        .{ "git@github.com:a/b.git", null },
    };
    for (cases) |case| {
        const key = try extraHeaderKey(testing.allocator, case[0]);
        defer if (key) |k| testing.allocator.free(k);
        if (case[1]) |expected| try testing.expectEqualStrings(expected, key.?) else try testing.expectEqual(null, key);
    }
}

test "sameRepo ignores the transport" {
    const forms = [_][]const u8{
        "https://github.com/a/b.git",
        "https://x-access-token:secret@GitHub.com:443/a/b/",
        "http://github.com/a/b",
        "git@github.com:a/b.git",
        "github.com:a/b",
        "ssh://git@github.com:22/a/b.git",
        "git+ssh://git@github.com/a/b",
    };
    for (forms) |a| for (forms) |b| {
        if (!sameRepo(a, b)) {
            std.debug.print("{s} vs {s}\n", .{ a, b });
            return error.TestUnexpectedResult;
        }
    };
}

test "sameRepo tells different repos apart" {
    const cases = [_][2][]const u8{
        .{ "https://github.com/a/b.git", "https://github.com/a/bc.git" },
        .{ "git@github.com:a/b.git", "https://gitlab.com/a/b.git" },
        .{ "git@github.com:a/b.git", "git@github.com:a/B.git" },
        .{ "git@github.com:a/b.git", "/srv/a/b.git" },
        .{ "file:///srv/a/b.git", "/srv/a/b.git" },
    };
    for (cases) |case| try testing.expect(!sameRepo(case[0], case[1]));
    try testing.expect(sameRepo("/srv/a/b.git", "/srv/a/b/"));
    try testing.expect(sameRepo("file:///srv/a/b.git", "file:///srv/a/b"));
}

test "remoteLocation gives the host and path of network urls only" {
    for ([_][]const u8{ "https://user:secret@GitHub.com:443/a/b.git/", "git@github.com:a/b.git", "ssh://git@github.com:22/a/b" }) |url| {
        const location = (try remoteLocation(testing.allocator, url)).?;
        defer location.deinit(testing.allocator);
        try testing.expectEqualStrings("github.com", location.host);
        try testing.expectEqualStrings("a/b", location.path);
    }
    const nested = (try remoteLocation(testing.allocator, "https://git.example.com/group/sub/repo")).?;
    defer nested.deinit(testing.allocator);
    try testing.expectEqualStrings("git.example.com", nested.host);
    try testing.expectEqualStrings("group/sub/repo", nested.path);
    for ([_][]const u8{ "/srv/a/b.git", "file:///srv/a/b.git", "not a url://" }) |url| {
        try testing.expectEqual(null, try remoteLocation(testing.allocator, url));
    }
}

test "redact removes passwords only" {
    const cases = [_][2][]const u8{
        .{ "https://user:secret@example.com/a.git", "https://user@example.com/a.git" },
        .{ "https://example.com/a.git", "https://example.com/a.git" },
        .{ "https://user@example.com/a.git", "https://user@example.com/a.git" },
        .{ "https://a:b@c@example.com", "https://a@example.com" },
        .{ "git@github.com:a/b.git", "git@github.com:a/b.git" },
        .{ "https://example.com/a@b:c", "https://example.com/a@b:c" },
    };
    for (cases) |case| {
        const redacted = try redactAlloc(testing.allocator, case[0]);
        defer testing.allocator.free(redacted);
        try testing.expectEqualStrings(case[1], redacted);
    }
}
