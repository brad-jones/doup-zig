//! The entries of an allow or deny list, & of the `hosts` of a secret.
//!
//! A rule is one of:
//!
//! - `example.com`: exactly that host.
//! - `*.example.com`: any subdomain of example.com, but not example.com itself.
//! - `1.2.3.4`, `::1`: exactly that IP address.
//! - `10.0.0.0/8`, `fd00::/8`: any IP address in that range.
//!
//! A host or a single IP address may also be limited to one port, eg: `example.com:8443`, `1.2.3.4:80` or
//! `[::1]:8080`.

const std = @import("std");
const net = std.Io.net;

/// An IP address, IPv4 or IPv6, as a big endian integer.
pub const Ip = union(enum) {
    v4: u32,
    v6: u128,

    /// Parses an IPv4 or IPv6 address (without a port or scope), `null` if it is neither.
    pub fn parse(text: []const u8) ?Ip {
        if (net.Ip4Address.parse(text, 0)) |ip4| {
            return .{ .v4 = std.mem.readInt(u32, &ip4.bytes, .big) };
        } else |_| {}
        if (net.Ip6Address.parse(text, 0)) |ip6| {
            return .{ .v6 = std.mem.readInt(u128, &ip6.bytes, .big) };
        } else |_| {}
        return null;
    }

    /// Unwraps an IPv4-mapped IPv6 address, eg: `::ffff:10.0.0.1` to `10.0.0.1`.
    pub fn normalize(ip: Ip) Ip {
        return switch (ip) {
            .v4 => ip,
            .v6 => |bits| if (bits >> 32 == 0xffff) .{ .v4 = @truncate(bits) } else ip,
        };
    }

    fn maxLen(ip: Ip) u8 {
        return switch (ip) {
            .v4 => 32,
            .v6 => 128,
        };
    }

    /// `ip` with every bit after the first `len` cleared.
    fn mask(ip: Ip, len: u8) Ip {
        return switch (ip) {
            .v4 => |bits| .{ .v4 = if (len == 0) 0 else bits & (~@as(u32, 0) << @intCast(32 - @as(u32, len))) },
            .v6 => |bits| .{ .v6 = if (len == 0) 0 else bits & (~@as(u128, 0) << @intCast(128 - @as(u32, len))) },
        };
    }

    pub fn eql(a: Ip, b: Ip) bool {
        return std.meta.eql(a, b);
    }

    /// The address of a socket, eg: what a host was resolved to.
    pub fn fromAddress(address: net.IpAddress) Ip {
        return switch (address) {
            .ip4 => |ip4| .{ .v4 = std.mem.readInt(u32, &ip4.bytes, .big) },
            .ip6 => |ip6| .{ .v6 = std.mem.readInt(u128, &ip6.bytes, .big) },
        };
    }

    /// The socket address of `port` at `ip`, eg: to connect to.
    pub fn toAddress(ip: Ip, port: u16) net.IpAddress {
        return switch (ip) {
            .v4 => |bits| blk: {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, bits, .big);
                break :blk .{ .ip4 = .{ .bytes = bytes, .port = port } };
            },
            .v6 => |bits| blk: {
                var bytes: [16]u8 = undefined;
                std.mem.writeInt(u128, &bytes, bits, .big);
                break :blk .{ .ip6 = .{ .bytes = bytes, .port = port } };
            },
        };
    }

    /// eg: `10.0.0.1` or `fd00::1` (RFC 5952, without brackets).
    pub fn format(ip: Ip, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (ip) {
            .v4 => |bits| try writer.print("{d}.{d}.{d}.{d}", .{ bits >> 24, (bits >> 16) & 0xff, (bits >> 8) & 0xff, bits & 0xff }),
            .v6 => |bits| {
                const unresolved: net.Ip6Address.Unresolved = .{ .bytes = std.mem.toBytes(std.mem.nativeToBig(u128, bits)), .interface_name = null };
                try unresolved.format(writer);
            },
        }
    }
};

/// A range of IP addresses, its address already masked to its prefix length.
const Cidr = struct {
    addr: Ip,
    len: u8,

    fn init(addr: Ip, len: u8) Cidr {
        // An IPv4-mapped range (`::ffff:a.b.c.d/96+`) is the IPv4 range it maps, as addresses are compared unwrapped.
        const normalized = addr.normalize();
        if (addr == .v6 and normalized == .v4 and len >= 96) {
            return .{ .addr = normalized.mask(len - 96), .len = len - 96 };
        }
        return .{ .addr = addr.mask(len), .len = len };
    }

    fn single(addr: Ip) Cidr {
        const normalized = addr.normalize();
        return .{ .addr = normalized, .len = normalized.maxLen() };
    }

    fn contains(self: Cidr, ip: Ip) bool {
        const normalized = ip.normalize();
        if (std.meta.activeTag(normalized) != std.meta.activeTag(self.addr)) return false;
        return std.meta.eql(normalized.mask(self.len), self.addr);
    }
};

/// Where a request is going: the host it was addressed to & once resolved, the IP address it is sent to.
pub const Destination = struct {
    host: []const u8,
    port: u16,
    ip: ?Ip = null,
};

/// Why a rule could not be parsed. The rule as written is never a secret, so may be shown alongside it.
pub const ParseError = error{InvalidRule};

/// One entry of an allow/deny list, see the module docs.
///
/// Borrows the text it was parsed from, which must outlive it.
pub const Rule = struct {
    /// The rule as written.
    source: []const u8,
    kind: Kind,
    port: ?u16,

    const Kind = union(enum) {
        /// Not lower cased, so compared ignoring case.
        host: struct { host: []const u8, wildcard: bool },
        cidr: Cidr,
    };

    /// Parses an entry of an allow/deny list. On failure `reason`, when given, is set to why.
    pub fn parse(entry: []const u8, reason: ?*[]const u8) ParseError!Rule {
        return parseInner(entry) catch |err| {
            if (reason) |r| r.* = reasonOf(err);
            return error.InvalidRule;
        };
    }

    const Problem = error{
        Empty,
        UnclosedBracket,
        NotIpv6,
        InvalidPort,
        CidrNotIp,
        CidrLength,
        Ipv6PortNeedsBrackets,
        NotAHost,
    };

    fn reasonOf(problem: Problem) []const u8 {
        return switch (problem) {
            error.Empty => "must not be empty",
            error.UnclosedBracket => "is missing its closing `]`",
            error.NotIpv6 => "is not an IPv6 address",
            error.InvalidPort => "does not have a valid port",
            error.CidrNotIp => "is not a CIDR range, the address is not an IP address",
            error.CidrLength => "is not a CIDR range, the prefix length is invalid",
            error.Ipv6PortNeedsBrackets => "an IPv6 address with a port must be written as `[address]:port`",
            error.NotAHost => "is not a host, IP address or CIDR range",
        };
    }

    fn parseInner(entry: []const u8) Problem!Rule {
        const text = std.mem.trim(u8, entry, &std.ascii.whitespace);
        if (text.len == 0) return error.Empty;

        if (text[0] == '[') {
            const close = std.mem.indexOfScalar(u8, text, ']') orelse return error.UnclosedBracket;
            const ip = Ip.parse(text[1..close]) orelse return error.NotIpv6;
            if (ip != .v6) return error.NotIpv6;
            const after = text[close + 1 ..];
            var port: ?u16 = null;
            if (after.len > 0) {
                if (after[0] != ':') return error.InvalidPort;
                port = parsePort(after[1..]) orelse return error.InvalidPort;
            }
            return .{ .source = entry, .kind = .{ .cidr = .single(ip) }, .port = port };
        }

        if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
            const ip = Ip.parse(text[0..slash]) orelse return error.CidrNotIp;
            const len_text = text[slash + 1 ..];
            if (len_text.len == 0 or !allDigits(len_text)) return error.CidrLength;
            const len = std.fmt.parseInt(u8, len_text, 10) catch return error.CidrLength;
            if (len > ip.maxLen()) return error.CidrLength;
            return .{ .source = entry, .kind = .{ .cidr = .init(ip, len) }, .port = null };
        }

        if (Ip.parse(text)) |ip| return .{ .source = entry, .kind = .{ .cidr = .single(ip) }, .port = null };

        var host = text;
        var port: ?u16 = null;
        if (std.mem.lastIndexOfScalar(u8, text, ':')) |colon| {
            host = text[0..colon];
            port = parsePort(text[colon + 1 ..]) orelse return error.InvalidPort;
        }
        if (Ip.parse(host)) |ip| {
            if (ip == .v6) return error.Ipv6PortNeedsBrackets;
            return .{ .source = entry, .kind = .{ .cidr = .single(ip) }, .port = port };
        }
        var wildcard = false;
        if (std.mem.startsWith(u8, host, "*.")) {
            host = host[2..];
            wildcard = true;
        } else if (std.mem.endsWith(u8, host, ".")) {
            host = host[0 .. host.len - 1];
        }
        if (!isHost(host)) return error.NotAHost;
        return .{ .source = entry, .kind = .{ .host = .{ .host = host, .wildcard = wildcard } }, .port = port };
    }

    /// Whether it is a host rule with a wildcard, eg: `*.example.com`.
    pub fn isWildcard(self: Rule) bool {
        return self.kind == .host and self.kind.host.wildcard;
    }

    /// Whether it is a host rule, rather than an IP address or CIDR range.
    pub fn isHostRule(self: Rule) bool {
        return self.kind == .host;
    }

    /// Whether the rule matches `dest`. A host rule matches the host the request was addressed to, a CIDR rule matches
    /// the IP address it is sent to (or the host when it was addressed to an IP address).
    pub fn matches(self: Rule, dest: Destination) bool {
        if (self.port) |port| if (port != dest.port) return false;
        const host = normalizeHost(dest.host);
        switch (self.kind) {
            .host => |rule| {
                if (!rule.wildcard) return std.ascii.eqlIgnoreCase(host, rule.host);
                if (host.len < rule.host.len + 2) return false;
                const prefix = host[0 .. host.len - rule.host.len];
                return prefix[prefix.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[prefix.len..], rule.host);
            },
            .cidr => |cidr| {
                if (Ip.parse(host)) |ip| if (cidr.contains(ip)) return true;
                if (dest.ip) |ip| return cidr.contains(ip);
                return false;
            },
        }
    }

    pub fn format(self: Rule, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.source);
    }
};

/// Which entry of a list failed to parse, & why, see `parseAll`.
pub const ParseDiagnostic = struct {
    entry: []const u8 = "",
    reason: []const u8 = "",
};

/// Parses every entry of a list, the rules borrow the entries. On failure `diag`, when given, says which & why.
pub fn parseAll(allocator: std.mem.Allocator, entries: []const []const u8, diag: ?*ParseDiagnostic) (ParseError || std.mem.Allocator.Error)![]Rule {
    const rules = try allocator.alloc(Rule, entries.len);
    errdefer allocator.free(rules);
    for (entries, rules) |entry, *rule| {
        var reason: []const u8 = "";
        rule.* = Rule.parse(entry, &reason) catch |err| {
            if (diag) |d| d.* = .{ .entry = entry, .reason = reason };
            return err;
        };
    }
    return rules;
}

/// `normalizeHost`, lower cased, eg: `[::1]` to `::1` or `Example.COM.` to `example.com`.
pub fn normalizeHostAlloc(allocator: std.mem.Allocator, host: []const u8) std.mem.Allocator.Error![]u8 {
    return std.ascii.allocLowerString(allocator, normalizeHost(host));
}

fn allDigits(text: []const u8) bool {
    for (text) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

fn parsePort(text: []const u8) ?u16 {
    if (text.len == 0 or !allDigits(text)) return null;
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port == 0) null else port;
}

/// Whether `host` is a dot separated list of labels of `[a-z0-9_-]` (any case), none starting or ending with `-`.
fn isHost(host: []const u8) bool {
    if (host.len == 0) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |b| {
            if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return false;
        }
    }
    return true;
}

/// Drops IPv6 brackets & a trailing dot. Hosts are compared ignoring case, so it is not lower cased.
pub fn normalizeHost(host: []const u8) []const u8 {
    const unbracketed = std.mem.trimEnd(u8, std.mem.trimStart(u8, host, "["), "]");
    return if (std.mem.endsWith(u8, unbracketed, ".")) unbracketed[0 .. unbracketed.len - 1] else unbracketed;
}

/// Ranges that are not on the internet: loopback, private, link-local (eg: cloud metadata), reserved, ...
const non_public = [_][]const u8{
    "0.0.0.0/8",
    "10.0.0.0/8",
    "100.64.0.0/10",
    "127.0.0.0/8",
    "169.254.0.0/16",
    "172.16.0.0/12",
    "192.0.0.0/24",
    "192.0.2.0/24",
    "192.168.0.0/16",
    "198.18.0.0/15",
    "198.51.100.0/24",
    "203.0.113.0/24",
    "224.0.0.0/4",
    "240.0.0.0/4",
    "::/128",
    "::1/128",
    "64:ff9b::/96",
    "64:ff9b:1::/48",
    "100::/64",
    "2001:db8::/32",
    "fc00::/7",
    "fe80::/10",
    "ff00::/8",
};

/// Whether `ip` is loopback, private, link-local (eg: cloud metadata), reserved or otherwise not on the internet.
pub fn isNonPublicIp(ip: Ip) bool {
    for (non_public) |entry| {
        const rule = Rule.parse(entry, null) catch @panic("the built-in non-public ranges are valid rules");
        if (rule.kind.cidr.contains(ip)) return true;
    }
    return false;
}

const testing = std.testing;

fn testMatches(rule: []const u8, host: []const u8, port: u16, ip: ?[]const u8) !bool {
    const parsed = try Rule.parse(rule, null);
    return parsed.matches(.{ .host = host, .port = port, .ip = if (ip) |text| Ip.parse(text).? else null });
}

test "hosts match exactly" {
    try testing.expect(try testMatches("example.com", "example.com", 443, null));
    try testing.expect(try testMatches("Example.COM.", "example.com.", 443, null));
    try testing.expect(!try testMatches("example.com", "api.example.com", 443, null));
    try testing.expect(!try testMatches("example.com", "badexample.com", 443, null));
}

test "wildcards match subdomains only" {
    try testing.expect(try testMatches("*.example.com", "api.example.com", 443, null));
    try testing.expect(try testMatches("*.example.com", "a.b.example.com", 443, null));
    try testing.expect(!try testMatches("*.example.com", "example.com", 443, null));
    try testing.expect(!try testMatches("*.example.com", "badexample.com", 443, null));
}

test "ports limit a rule" {
    try testing.expect(try testMatches("example.com:8443", "example.com", 8443, null));
    try testing.expect(!try testMatches("example.com:8443", "example.com", 443, null));
    try testing.expect(try testMatches("1.2.3.4:80", "1.2.3.4", 80, null));
    try testing.expect(!try testMatches("1.2.3.4:80", "1.2.3.4", 81, null));
    try testing.expect(try testMatches("[::1]:8080", "::1", 8080, null));
    try testing.expect(try testMatches("[::1]:8080", "[::1]", 8080, null));
    try testing.expect(!try testMatches("[::1]:8080", "::1", 80, null));
}

test "cidrs match the resolved ip or an ip host" {
    try testing.expect(try testMatches("10.0.0.0/8", "internal.example", 443, "10.1.2.3"));
    try testing.expect(try testMatches("10.0.0.0/8", "10.9.9.9", 443, null));
    try testing.expect(!try testMatches("10.0.0.0/8", "internal.example", 443, "11.0.0.1"));
    try testing.expect(!try testMatches("10.0.0.0/8", "internal.example", 443, null));
    try testing.expect(try testMatches("fd00::/8", "x", 443, "fd12::1"));
    try testing.expect(try testMatches("1.2.3.4", "x", 443, "1.2.3.4"));
    try testing.expect(try testMatches("0.0.0.0/0", "x", 443, "8.8.8.8"));
    try testing.expect(!try testMatches("0.0.0.0/0", "x", 443, "::1"));
}

test "ipv4 mapped addresses are unwrapped" {
    try testing.expect(try testMatches("10.0.0.0/8", "x", 443, "::ffff:10.0.0.1"));
    try testing.expect(try testMatches("::ffff:10.0.0.0/104", "x", 443, "10.0.0.1"));
    try testing.expect(isNonPublicIp(Ip.parse("::ffff:127.0.0.1").?));
}

test "invalid rules are rejected" {
    for ([_][]const u8{
        "",
        "  ",
        "-bad.com",
        "bad-.com",
        "a..b",
        "exa mple.com",
        "example.com:0",
        "example.com:70000",
        "example.com:x",
        "10.0.0.0/33",
        "10.0.0.0/x",
        "nope/8",
        "[1.2.3.4]",
        "[::1",
        "::1:80:",
        "*.",
        "http://example.com",
    }) |rule| {
        testing.expectError(error.InvalidRule, Rule.parse(rule, null)) catch |err| {
            std.debug.print("'{s}' should be invalid\n", .{rule});
            return err;
        };
    }
}

test "errors give a reason" {
    var reason: []const u8 = "";
    try testing.expectError(error.InvalidRule, Rule.parse("10.0.0.0/33", &reason));
    try testing.expectEqualStrings("is not a CIDR range, the prefix length is invalid", reason);
}

test "ips are formatted as written canonically" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "10.0.0.1", "::1", "fd00::1", "2606:4700::1111", "::ffff:10.0.0.1" }) |text| {
        try testing.expectEqualStrings(text, try std.fmt.bufPrint(&buf, "{f}", .{Ip.parse(text).?}));
    }
    const address = Ip.parse("fd00::1").?.toAddress(443);
    try testing.expect(Ip.fromAddress(address).eql(Ip.parse("fd00::1").?));
    try testing.expectEqual(@as(u16, 443), address.getPort());
}

test "lists say which entry is invalid" {
    var diag: ParseDiagnostic = .{};
    try testing.expectError(error.InvalidRule, parseAll(testing.allocator, &.{ "a.com", "a b" }, &diag));
    try testing.expectEqualStrings("a b", diag.entry);
    try testing.expectEqualStrings("is not a host, IP address or CIDR range", diag.reason);
    const rules = try parseAll(testing.allocator, &.{ "a.com", "10.0.0.0/8" }, null);
    defer testing.allocator.free(rules);
    try testing.expectEqual(@as(usize, 2), rules.len);
}

test "non public ips are recognised" {
    for ([_][]const u8{ "127.0.0.1", "10.0.0.1", "169.254.169.254", "192.168.1.1", "172.16.0.1", "::1", "fe80::1", "fd00::1" }) |ip| {
        try testing.expect(isNonPublicIp(Ip.parse(ip).?));
    }
    for ([_][]const u8{ "8.8.8.8", "1.1.1.1", "2606:4700::1111" }) |ip| {
        try testing.expect(!isNonPublicIp(Ip.parse(ip).?));
    }
}
