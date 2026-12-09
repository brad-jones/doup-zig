//! What the proxy is told: the types shared by doup's host process & its proxy.
//!
//! Only the subset that `doup_config` needs has been ported so far, the rest arrives with the proxy itself.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;

/// How the proxy mints a short lived credential from an OIDC ID token, the same providers as Dependabot's proxy.
///
/// As JSON it's an object tagged by `provider`, eg: `{ "provider": "azure", "tenant_id": "t", "client_id": "c" }`.
pub const OidcCredential = union(enum) {
    /// An Azure DevOps access token, via Entra ID workload identity federation.
    azure: struct { tenant_id: []const u8, client_id: []const u8 },

    /// A JFrog Platform access token.
    jfrog: struct {
        /// The JFrog Platform, eg: `https://acme.jfrog.io`.
        url: []const u8,
        provider_name: []const u8,
        audience: ?[]const u8 = null,
        identity_mapping_name: ?[]const u8 = null,
    },

    /// An AWS CodeArtifact authorization token, via `AssumeRoleWithWebIdentity`.
    aws: struct {
        region: []const u8,
        account_id: []const u8,
        role_name: []const u8,
        domain: []const u8,
        domain_owner: []const u8,
        /// Defaults to `sts.amazonaws.com`.
        audience: ?[]const u8 = null,
    },

    /// A Cloudsmith API token.
    cloudsmith: struct {
        namespace: []const u8,
        service_slug: []const u8,
        audience: []const u8,
        /// Defaults to `api.cloudsmith.io`.
        api_host: ?[]const u8 = null,
    },

    /// A Google Cloud access token, via workload identity federation.
    gcp: struct {
        /// eg: `projects/123/locations/global/workloadIdentityPools/my-pool/providers/my-provider`.
        workload_identity_provider: []const u8,
        /// The service account to impersonate, omit to use the federated token directly.
        service_account: ?[]const u8 = null,
        /// Defaults to `//iam.googleapis.com/<workload_identity_provider>`.
        audience: ?[]const u8 = null,
    },

    /// The provider's name, eg: `azure`.
    pub fn provider(self: OidcCredential) []const u8 {
        return @tagName(self);
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !OidcCredential {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !OidcCredential {
        if (source != .object) return error.UnexpectedToken;
        const tag = source.object.get("provider") orelse return error.MissingField;
        if (tag != .string) return error.UnexpectedToken;

        // The payload is every other field, so `provider` itself must not be seen as an unknown field.
        var fields: json.ObjectMap = .empty;
        var it = source.object.iterator();
        while (it.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "provider")) try fields.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
        inline for (@typeInfo(OidcCredential).@"union".field_names, @typeInfo(OidcCredential).@"union".field_types) |name, T| {
            if (std.mem.eql(u8, name, tag.string)) {
                return @unionInit(OidcCredential, name, try json.innerParseFromValue(T, allocator, .{ .object = fields }, options));
            }
        }
        return error.InvalidEnumTag;
    }

    pub fn jsonStringify(self: OidcCredential, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("provider");
        try jws.write(self.provider());
        switch (self) {
            inline else => |payload| try writeFields(payload, jws),
        }
        try jws.endObject();
    }
};

/// Writes every field of the struct `payload` into the object `jws` is in, leaving out `null`s.
fn writeFields(payload: anytype, jws: anytype) !void {
    inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
        const field = @field(payload, name);
        if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
            try jws.objectField(name);
            try jws.write(field);
        }
    }
}

/// Where the real value of a secret comes from.
///
/// As JSON it is a single `value` or `oidc` field, usually flattened into the object holding it, see `fromObject` &
/// `writeFields`. Formatting it (eg: `{f}`) never shows the value.
pub const SecretSource = union(enum) {
    /// The secret itself.
    value: []const u8,

    /// Minted by the proxy on first use, see `OidcCredential`.
    oidc: OidcCredential,

    /// Reads the `value` or `oidc` field of `object`, ignoring any others.
    pub fn fromObject(allocator: Allocator, object: json.ObjectMap, options: json.ParseOptions) !SecretSource {
        if (object.get("value")) |value| {
            if (value != .string) return error.UnexpectedToken;
            return .{ .value = value.string };
        }
        if (object.get("oidc")) |oidc| {
            return .{ .oidc = try json.innerParseFromValue(OidcCredential, allocator, oidc, options) };
        }
        return error.MissingField;
    }

    /// Writes its field into the object `jws` is in.
    pub fn writeFields(self: SecretSource, jws: anytype) !void {
        switch (self) {
            .value => |value| {
                try jws.objectField("value");
                try jws.write(value);
            },
            .oidc => |oidc| {
                try jws.objectField("oidc");
                try jws.write(oidc);
            },
        }
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !SecretSource {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !SecretSource {
        if (source != .object) return error.UnexpectedToken;
        return fromObject(allocator, source.object, options);
    }

    pub fn jsonStringify(self: SecretSource, jws: anytype) !void {
        try jws.beginObject();
        try self.writeFields(jws);
        try jws.endObject();
    }

    pub fn format(self: SecretSource, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .value => try writer.writeAll("value(<redacted>)"),
            .oidc => |oidc| try writer.print("oidc({s})", .{oidc.provider()}),
        }
    }
};

/// A secret a plugin may use but never see.
pub const SessionSecret = struct {
    /// The secret's name, as the config references it: `${secret:NAME}`.
    name: []const u8,

    /// What the plugin sees instead of the secret, replaced by the proxy in the headers of requests to `hosts`.
    placeholder: []const u8,

    /// The only destinations the secret is sent to, see `rules`. Requests carrying it anywhere else are blocked.
    hosts: []const []const u8,

    /// Flattened into the secret's JSON object.
    source: SecretSource,

    /// Whether the secret is minted with OIDC.
    pub fn isOidc(self: SessionSecret) bool {
        return self.source == .oidc;
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !SessionSecret {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !SessionSecret {
        if (source != .object) return error.UnexpectedToken;
        const object = source.object;
        return .{
            .name = try json.innerParseFromValue([]const u8, allocator, object.get("name") orelse return error.MissingField, options),
            .placeholder = try json.innerParseFromValue([]const u8, allocator, object.get("placeholder") orelse return error.MissingField, options),
            .hosts = try json.innerParseFromValue([]const []const u8, allocator, object.get("hosts") orelse return error.MissingField, options),
            .source = try SecretSource.fromObject(allocator, object, options),
        };
    }

    pub fn jsonStringify(self: SessionSecret, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("placeholder");
        try jws.write(self.placeholder);
        try jws.objectField("hosts");
        try jws.write(self.hosts);
        try self.source.writeFields(jws);
        try jws.endObject();
    }
};

/// Bounds the response cache.
pub const CacheOptions = struct {
    /// The most the cache may hold, in bytes.
    max_size: u64 = 1024 * 1024 * 1024,

    /// Responses larger than this are not cached, in bytes.
    max_entry_size: u64 = 100 * 1024 * 1024,
};

const testing = std.testing;

fn roundTrip(comptime T: type, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try json.parseFromSliceLeaky(T, arena.allocator(), text, .{});
    const out = try json.Stringify.valueAlloc(arena.allocator(), parsed, .{});
    try testing.expectEqualStrings(text, out);
}

test "oidc credentials are tagged by provider and round trip" {
    try roundTrip(OidcCredential, "{\"provider\":\"azure\",\"tenant_id\":\"t\",\"client_id\":\"c\"}");
    try roundTrip(OidcCredential, "{\"provider\":\"jfrog\",\"url\":\"https://acme.jfrog.io\",\"provider_name\":\"github\"}");
    try roundTrip(OidcCredential, "{\"provider\":\"gcp\",\"workload_identity_provider\":\"p\",\"audience\":\"a\"}");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidEnumTag, json.parseFromSliceLeaky(OidcCredential, arena.allocator(), "{\"provider\":\"nope\"}", .{}));
}

test "session secrets flatten their source" {
    try roundTrip(SessionSecret, "{\"name\":\"a\",\"placeholder\":\"doup_x\",\"hosts\":[\"a.com\"],\"value\":\"v\"}");
    try roundTrip(SessionSecret, "{\"name\":\"a\",\"placeholder\":\"doup_x\",\"hosts\":[],\"oidc\":{\"provider\":\"azure\",\"tenant_id\":\"t\",\"client_id\":\"c\"}}");
}

test "secret values are never formatted" {
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{SecretSource{ .value = "hunter2" }});
    try testing.expectEqualStrings("value(<redacted>)", text);
}
