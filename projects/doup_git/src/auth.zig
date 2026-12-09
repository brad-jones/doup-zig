//! Credentials used to reach a remote; mirrors the shape of doup's bot config (`DoupBotRepoAuth`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Auth = union(enum) {
    https: Https,
    ssh: Ssh,

    pub const Https = struct {
        /// The username to use with a HTTPS origin.
        user: []const u8,
        /// The password (usually a token) to use with a HTTPS origin.
        pass: []const u8,
    };

    pub const Ssh = struct {
        /// An OpenSSH private key, not protected by a passphrase.
        key: []const u8,
    };

    /// `https` or `ssh`.
    pub fn kind(self: Auth) []const u8 {
        return @tagName(self);
    }

    /// A deep copy, freed with `deinit`.
    pub fn dupe(self: Auth, allocator: Allocator) Allocator.Error!Auth {
        return switch (self) {
            .https => |https| {
                const user = try allocator.dupe(u8, https.user);
                errdefer allocator.free(user);
                return .{ .https = .{ .user = user, .pass = try allocator.dupe(u8, https.pass) } };
            },
            .ssh => |ssh| .{ .ssh = .{ .key = try allocator.dupe(u8, ssh.key) } },
        };
    }

    /// Frees a copy made by `dupe`, zeroing the secrets first.
    pub fn deinit(self: Auth, allocator: Allocator) void {
        switch (self) {
            .https => |https| {
                allocator.free(https.user);
                freeSecret(allocator, https.pass);
            },
            .ssh => |ssh| freeSecret(allocator, ssh.key),
        }
    }

    /// Never prints a secret.
    pub fn format(self: Auth, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .https => |https| try w.print("Https{{ .user = \"{s}\", .pass = <redacted> }}", .{https.user}),
            .ssh => try w.writeAll("Ssh{ .key = <redacted> }"),
        }
    }
};

/// Zeroes `secret` before freeing it.
pub fn freeSecret(allocator: Allocator, secret: []const u8) void {
    std.crypto.secureZero(u8, @constCast(secret));
    allocator.free(secret);
}

/// The `Authorization` header value git sends for HTTPS basic auth. Caller owns (& should `freeSecret`) the result.
pub fn basicAuthHeader(allocator: Allocator, user: []const u8, pass: []const u8) Allocator.Error![]u8 {
    const credentials = try std.mem.concat(allocator, u8, &.{ user, ":", pass });
    defer freeSecret(allocator, credentials);
    const encoder = std.base64.standard.Encoder;
    const prefix = "Authorization: Basic ";
    const header = try allocator.alloc(u8, prefix.len + encoder.calcSize(credentials.len));
    @memcpy(header[0..prefix.len], prefix);
    _ = encoder.encode(header[prefix.len..], credentials);
    return header;
}

const testing = std.testing;

test "format redacts secrets" {
    var buf: [256]u8 = undefined;
    const https: Auth = .{ .https = .{ .user = "me", .pass = "hunter2" } };
    const ssh: Auth = .{ .ssh = .{ .key = "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----" } };
    const out = try std.fmt.bufPrint(&buf, "{f} {f}", .{ https, ssh });
    try testing.expect(std.mem.find(u8, out, "hunter2") == null);
    try testing.expect(std.mem.find(u8, out, "OPENSSH") == null);
    try testing.expect(std.mem.find(u8, out, "me") != null);
}

test "basicAuthHeader is base64 of user colon pass" {
    const header = try basicAuthHeader(testing.allocator, "user", "pass");
    defer testing.allocator.free(header);
    try testing.expectEqualStrings("Authorization: Basic dXNlcjpwYXNz", header);
}

test "dupe and deinit round trip" {
    const copy = try (Auth{ .https = .{ .user = "u", .pass = "p" } }).dupe(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expectEqualStrings("p", copy.https.pass);
}
