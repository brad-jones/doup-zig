//! Mints short lived credentials from OIDC ID tokens, the same exchanges as Dependabot's proxy.
//!
//! Failures are `error.OidcFailed`, with why in a `Diagnostic`. Neither ever holds a token.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const spec = @import("spec.zig");
const OidcCredential = spec.OidcCredential;
const fetch_mod = @import("fetch.zig");
const Fetch = fetch_mod.Fetch;
const dates = @import("dates.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const minute_ms: i64 = 60 * 1000;

pub const Error = error{ OidcFailed, OutOfMemory, Canceled };

/// Why minting failed, see `Error.OidcFailed`.
pub const Diagnostic = struct {
    message: []const u8 = "",
};

/// Fetches an OIDC ID token for an audience, from wherever the host gets them, eg: GitHub Actions.
pub const IdTokenSource = struct {
    ptr: *anyopaque,
    idTokenFn: *const fn (ptr: *anyopaque, io: Io, arena: Allocator, audience: []const u8, diag: *Diagnostic) Error![]const u8,

    /// The token is allocated with `arena`.
    pub fn idToken(self: IdTokenSource, io: Io, arena: Allocator, audience: []const u8, diag: *Diagnostic) Error![]const u8 {
        return self.idTokenFn(self.ptr, io, arena, audience, diag);
    }
};

/// ID tokens from GitHub Actions, see <https://docs.github.com/en/actions/reference/security/oidc>.
pub const GithubActions = struct {
    config: spec.GithubIdToken,
    fetch: Fetch,

    pub fn source(self: *GithubActions) IdTokenSource {
        return .{ .ptr = self, .idTokenFn = idToken };
    }

    fn idToken(ptr: *anyopaque, io: Io, arena: Allocator, audience: []const u8, diag: *Diagnostic) Error![]const u8 {
        const self: *GithubActions = @ptrCast(@alignCast(ptr));
        const what = "GitHub Actions' ID token endpoint";
        var url: std.ArrayList(u8) = .empty;
        try url.appendSlice(arena, self.config.request_url);
        if (audience.len > 0) {
            try url.appendSlice(arena, if (std.mem.indexOfScalar(u8, self.config.request_url, '?') == null) "?audience=" else "&audience=");
            try formEncode(arena, &url, audience);
        }
        const response = try send(io, arena, self.fetch, what, .{
            .url = url.items,
            .headers = &.{
                .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.config.request_token}) },
                .{ .name = "accept", .value = "application/json; api-version=2.0" },
            },
        }, diag);
        const body = try parseJson(struct { value: ?[]const u8 = null }, arena, what, response, diag);
        return required(arena, what, body.value, "value", diag);
    }
};

/// The audience of the ID token each provider expects, matching Dependabot's defaults.
pub fn audienceFor(allocator: Allocator, credential: OidcCredential) Allocator.Error![]const u8 {
    return switch (credential) {
        .azure => "api://AzureADTokenExchange",
        .jfrog => |jfrog| jfrog.audience orelse "",
        .aws => |aws| aws.audience orelse "sts.amazonaws.com",
        .cloudsmith => |cloudsmith| cloudsmith.audience,
        .gcp => |gcp| gcp.audience orelse try std.fmt.allocPrint(allocator, "//iam.googleapis.com/{s}", .{gcp.workload_identity_provider}),
    };
}

/// A minted credential. Formatting it (eg: `{f}`) never shows the token.
pub const AccessToken = struct {
    token: []const u8,
    /// Unix milliseconds.
    expires_at: i64,

    pub fn format(self: AccessToken, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("AccessToken{{ .expires_at = {d}, .. }}", .{self.expires_at});
    }
};

const OAuthToken = struct {
    access_token: ?[]const u8 = null,
    expires_in: ?i64 = null,
};

/// Exchanges `id_token` for a short lived access token, allocated with `arena`.
pub fn exchange(io: Io, arena: Allocator, credential: OidcCredential, id_token: []const u8, fetch: Fetch, diag: *Diagnostic) Error!AccessToken {
    const now = dates.nowMs(io);
    switch (credential) {
        .azure => |azure| {
            const what = "Azure AD";
            const body = try form(arena, &.{
                .{ "client_id", azure.client_id },
                .{ "scope", "499b84ac-1321-427f-aa17-267ca6975798/.default" },
                .{ "client_assertion_type", "urn:ietf:params:oauth:client-assertion-type:jwt-bearer" },
                .{ "client_assertion", id_token },
                .{ "grant_type", "client_credentials" },
            });
            const url = try std.fmt.allocPrint(arena, "https://login.microsoftonline.com/{s}/oauth2/v2.0/token", .{azure.tenant_id});
            const response = try send(io, arena, fetch, what, .{ .method = .POST, .url = url, .headers = &form_headers, .body = body }, diag);
            const token = try parseJson(OAuthToken, arena, what, response, diag);
            return .{
                .token = try required(arena, what, token.access_token, "access_token", diag),
                .expires_at = now + (token.expires_in orelse 0) * 1000,
            };
        },
        .jfrog => |jfrog| {
            const what = "JFrog";
            const body = try std.json.Stringify.valueAlloc(arena, .{
                .grant_type = "urn:ietf:params:oauth:grant-type:token-exchange",
                .subject_token_type = "urn:ietf:params:oauth:token-type:id_token",
                .subject_token = id_token,
                .provider_name = jfrog.provider_name,
                .provider_type = "GitHub",
                .audience = nonEmpty(jfrog.audience),
                .identity_mapping_name = nonEmpty(jfrog.identity_mapping_name),
            }, .{ .emit_null_optional_fields = false });
            const url = try std.fmt.allocPrint(arena, "{s}/access/api/v1/oidc/token", .{std.mem.trimEnd(u8, jfrog.url, "/")});
            const response = try send(io, arena, fetch, what, .{ .method = .POST, .url = url, .headers = &json_headers[0..1].*, .body = body }, diag);
            const token = try parseJson(OAuthToken, arena, what, response, diag);
            return .{
                .token = try required(arena, what, token.access_token, "access_token", diag),
                .expires_at = now + (token.expires_in orelse 24 * 60 * 60) * 1000,
            };
        },
        .aws => |aws| {
            const role_arn = try std.fmt.allocPrint(arena, "arn:aws:iam::{s}:role/{s}", .{ aws.account_id, aws.role_name });
            const sts_body = try form(arena, &.{
                .{ "Action", "AssumeRoleWithWebIdentity" },
                .{ "Version", "2011-06-15" },
                .{ "RoleArn", role_arn },
                .{ "RoleSessionName", "doup" },
                .{ "WebIdentityToken", id_token },
            });
            const sts = try send(io, arena, fetch, "AWS STS", .{ .method = .POST, .url = "https://sts.amazonaws.com/", .headers = &form_headers, .body = sts_body }, diag);
            const xml = try successBody(arena, "AWS STS", sts, diag);
            const credentials: AwsCredentials = .{
                .access_key_id = try xmlTag(arena, "AWS STS", xml, "AccessKeyId", diag),
                .secret_access_key = try xmlTag(arena, "AWS STS", xml, "SecretAccessKey", diag),
                .session_token = try xmlTag(arena, "AWS STS", xml, "SessionToken", diag),
            };

            const what = "AWS CodeArtifact";
            var url: std.ArrayList(u8) = .empty;
            try url.print(arena, "https://codeartifact.{s}.amazonaws.com/v1/authorization-token?domain=", .{aws.region});
            try formEncode(arena, &url, aws.domain);
            try url.appendSlice(arena, "&domain-owner=");
            try formEncode(arena, &url, aws.domain_owner);
            const signed = signV4(arena, .{ .method = "POST", .url = url.items, .region = aws.region, .service = "codeartifact" }, credentials, now) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidUrl => return fail(arena, diag, "the aws config is invalid: {s} is not a valid URL", .{url.items}),
            };
            const response = try send(io, arena, fetch, what, .{ .method = .POST, .url = url.items, .headers = signed }, diag);
            const token = try parseJson(struct { authorizationToken: ?[]const u8 = null, expiration: ?f64 = null }, arena, what, response, diag);
            const expiration = try required(arena, what, token.expiration, "expiration", diag);
            return .{
                .token = try required(arena, what, token.authorizationToken, "authorizationToken", diag),
                .expires_at = @intFromFloat(@max(0, expiration) * 1000),
            };
        },
        .cloudsmith => |cloudsmith| {
            const what = "Cloudsmith";
            const url = try std.fmt.allocPrint(arena, "https://{s}/openid/{s}/", .{ cloudsmith.api_host orelse "api.cloudsmith.io", cloudsmith.namespace });
            const body = try std.json.Stringify.valueAlloc(arena, .{ .oidc_token = id_token, .service_slug = cloudsmith.service_slug }, .{});
            const response = try send(io, arena, fetch, what, .{ .method = .POST, .url = url, .headers = &json_headers, .body = body }, diag);
            const token = try parseJson(struct { token: ?[]const u8 = null }, arena, what, response, diag);
            // Cloudsmith tokens are valid for 2 hours according to their documentation.
            return .{ .token = try required(arena, what, token.token, "token", diag), .expires_at = now + 120 * minute_ms };
        },
        .gcp => |gcp| {
            const scope = "https://www.googleapis.com/auth/cloud-platform";
            const sts_body = try std.json.Stringify.valueAlloc(arena, .{
                .audience = try audienceFor(arena, credential),
                .grantType = "urn:ietf:params:oauth:grant-type:token-exchange",
                .requestedTokenType = "urn:ietf:params:oauth:token-type:access_token",
                .subjectTokenType = "urn:ietf:params:oauth:token-type:jwt",
                .subjectToken = id_token,
                .scope = scope,
            }, .{});
            const sts = try send(io, arena, fetch, "Google STS", .{ .method = .POST, .url = "https://sts.googleapis.com/v1/token", .headers = &json_headers, .body = sts_body }, diag);
            const federated = try parseJson(OAuthToken, arena, "Google STS", sts, diag);
            const token = try required(arena, "Google STS", federated.access_token, "access_token", diag);
            const service_account = gcp.service_account orelse return .{ .token = token, .expires_at = now + (federated.expires_in orelse 0) * 1000 };

            const what = "Google IAM";
            const url = try std.fmt.allocPrint(arena, "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/{s}:generateAccessToken", .{service_account});
            const headers = [_]Header{ json_headers[0], json_headers[1], .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) } };
            const body = try std.json.Stringify.valueAlloc(arena, .{ .scope = [_][]const u8{scope} }, .{});
            const response = try send(io, arena, fetch, what, .{ .method = .POST, .url = url, .headers = &headers, .body = body }, diag);
            const impersonated = try parseJson(struct { accessToken: ?[]const u8 = null, expireTime: ?[]const u8 = null }, arena, what, response, diag);
            const expire_time = try required(arena, what, impersonated.expireTime, "expireTime", diag);
            const expires_at = dates.parseRfc3339(expire_time) catch
                return fail(arena, diag, "{s} returned an invalid response: expireTime: {s} is not RFC 3339", .{ what, expire_time });
            return .{ .token = try required(arena, what, impersonated.accessToken, "accessToken", diag), .expires_at = expires_at };
        },
    }
}

const form_headers = [_]Header{.{ .name = "content-type", .value = "application/x-www-form-urlencoded" }};
const json_headers = [_]Header{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "accept", .value = "application/json" } };

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn fail(arena: Allocator, diag: *Diagnostic, comptime fmt: []const u8, args: anytype) Error {
    diag.message = try std.fmt.allocPrint(arena, fmt, args);
    return error.OidcFailed;
}

fn send(io: Io, arena: Allocator, fetch: Fetch, what: []const u8, request: fetch_mod.Request, diag: *Diagnostic) Error!fetch_mod.Response {
    return fetch.fetch(io, arena, request) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| e,
        else => fail(arena, diag, "the request to {s} failed: {t}", .{ what, err }),
    };
}

/// The body of a successful response.
fn successBody(arena: Allocator, what: []const u8, response: fetch_mod.Response, diag: *Diagnostic) Error![]const u8 {
    if (response.status >= 200 and response.status < 300) return response.body;
    const body = response.body[0..@min(response.body.len, 500)];
    return fail(arena, diag, "{s} returned status {d}: {s}", .{ what, response.status, body });
}

fn parseJson(comptime T: type, arena: Allocator, what: []const u8, response: fetch_mod.Response, diag: *Diagnostic) Error!T {
    const body = try successBody(arena, what, response, diag);
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(arena, diag, "{s} returned an invalid response: {t}", .{ what, err }),
    };
}

fn required(arena: Allocator, what: []const u8, value: anytype, field: []const u8, diag: *Diagnostic) Error!@typeInfo(@TypeOf(value)).optional.child {
    return value orelse fail(arena, diag, "{s} returned an invalid response: {s} is missing", .{ what, field });
}

/// The text of the first `<name>` element in `xml`.
fn xmlTag(arena: Allocator, what: []const u8, xml: []const u8, name: []const u8, diag: *Diagnostic) Error![]const u8 {
    const open = try std.fmt.allocPrint(arena, "<{s}>", .{name});
    const value: ?[]const u8 = blk: {
        const start = (std.mem.indexOf(u8, xml, open) orelse break :blk null) + open.len;
        const end = std.mem.indexOfScalarPos(u8, xml, start, '<') orelse break :blk null;
        break :blk if (end > start) xml[start..end] else null;
    };
    return required(arena, what, value, name, diag);
}

/// `pairs` as `application/x-www-form-urlencoded`.
fn form(arena: Allocator, pairs: []const struct { []const u8, []const u8 }) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (pairs, 0..) |pair, i| {
        if (i > 0) try out.append(arena, '&');
        try formEncode(arena, &out, pair[0]);
        try out.append(arena, '=');
        try formEncode(arena, &out, pair[1]);
    }
    return out.items;
}

fn formEncode(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '*' or b == '-' or b == '.' or b == '_') {
            try out.append(arena, b);
        } else if (b == ' ') {
            try out.append(arena, '+');
        } else {
            try out.print(arena, "%{X:0>2}", .{b});
        }
    }
}

/// How long before it expires a token is replaced. GitHub ID tokens, & so direct GCP WIF tokens, only last 5 minutes.
fn refreshBuffer(credential: OidcCredential) i64 {
    return switch (credential) {
        .gcp => |gcp| if (gcp.service_account == null) 4 * minute_ms else 5 * minute_ms,
        else => 5 * minute_ms,
    };
}

const no_id_token = "no OIDC ID token is available, run in GitHub Actions with the `id-token: write` permission to use OIDC secrets";

/// Mints an access token on first use & reuses it until it's about to expire. Safe to use from many threads at once.
pub const OidcToken = struct {
    gpa: Allocator,
    credential: OidcCredential,
    /// `null` when there's nowhere to get an ID token from, so minting always fails.
    id_tokens: ?IdTokenSource,
    fetch: Fetch,
    mutex: Io.Mutex = .init,
    /// Owned by `gpa`.
    current: ?AccessToken = null,

    pub fn init(gpa: Allocator, credential: OidcCredential, id_tokens: ?IdTokenSource, fetch: Fetch) OidcToken {
        return .{ .gpa = gpa, .credential = credential, .id_tokens = id_tokens, .fetch = fetch };
    }

    pub fn deinit(self: *OidcToken) void {
        if (self.current) |token| {
            std.crypto.secureZero(u8, @constCast(token.token));
            self.gpa.free(token.token);
        }
    }

    /// The current token (allocated with `arena`), minting a new one when there's none or it's about to expire.
    pub fn get(self: *OidcToken, io: Io, arena: Allocator, diag: *Diagnostic) Error![]const u8 {
        const buffer = refreshBuffer(self.credential);
        // Held while minting, so concurrent requests wait for the one token rather than each minting their own.
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.current) |token| {
            if (token.expires_at > dates.nowMs(io) + buffer) return arena.dupe(u8, token.token);
        }
        const id_tokens = self.id_tokens orelse return fail(arena, diag, no_id_token, .{});
        const id_token = try id_tokens.idToken(io, arena, try audienceFor(arena, self.credential), diag);
        const minted = try exchange(io, arena, self.credential, id_token, self.fetch, diag);
        if (minted.expires_at <= dates.nowMs(io) + buffer) {
            return fail(arena, diag, "the {s} token expires too soon to be used", .{self.credential.provider()});
        }
        const owned = try self.gpa.dupe(u8, minted.token);
        if (self.current) |old| self.gpa.free(old.token);
        self.current = .{ .token = owned, .expires_at = minted.expires_at };
        return minted.token;
    }
};

/// Temporary AWS credentials.
const AwsCredentials = struct {
    access_key_id: []const u8,
    secret_access_key: []const u8,
    session_token: ?[]const u8 = null,
};

/// A request to sign with AWS Signature Version 4.
const SigV4 = struct {
    method: []const u8,
    /// Absolute, its query `application/x-www-form-urlencoded`.
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = "",
    region: []const u8,
    service: []const u8,
};

/// Signs `request` with AWS Signature Version 4 at `now`, returning every header to send it with (`host` included),
/// see <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html>.
fn signV4(arena: Allocator, request: SigV4, credentials: AwsCredentials, now: i64) (Allocator.Error || error{InvalidUrl})![]const Header {
    const time = dates.toTime(now);
    const amz_date = try std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        @as(u32, @intCast(time.year)), @backingInt(time.month), time.day, time.hour, time.minute, time.second,
    });
    const date = amz_date[0..8];

    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;
    const host_component = uri.host orelse return error.InvalidUrl;
    const host_name = host_component.toRawMaybeAlloc(arena) catch return error.OutOfMemory;
    const host = if (uri.port) |port| try std.fmt.allocPrint(arena, "{s}:{d}", .{ host_name, port }) else host_name;

    var headers: std.ArrayList(Header) = .empty;
    for (request.headers) |header| {
        try headers.append(arena, .{ .name = try std.ascii.allocLowerString(arena, header.name), .value = std.mem.trim(u8, header.value, " \t") });
    }
    try headers.append(arena, .{ .name = "host", .value = host });
    try headers.append(arena, .{ .name = "x-amz-date", .value = amz_date });
    if (credentials.session_token) |token| try headers.append(arena, .{ .name = "x-amz-security-token", .value = token });
    std.mem.sort(Header, headers.items, {}, struct {
        fn lessThan(_: void, a: Header, b: Header) bool {
            return switch (std.mem.order(u8, a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.value, b.value),
            };
        }
    }.lessThan);

    // The query's pairs, each decoded then encoded as AWS wants, sorted.
    var query: std.ArrayList([]const u8) = .empty;
    if (uri.query) |component| {
        const raw = component.toRawMaybeAlloc(arena) catch return error.OutOfMemory;
        var pairs = std.mem.splitScalar(u8, if (component == .percent_encoded) component.percent_encoded else raw, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            const key = try uriEncode(arena, try formDecode(arena, pair[0..eq]));
            const value = try uriEncode(arena, try formDecode(arena, if (eq < pair.len) pair[eq + 1 ..] else ""));
            try query.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, value }));
        }
    }
    std.mem.sort([]const u8, query.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const canonical_query = try std.mem.join(arena, "&", query.items);

    const path = switch (uri.path) {
        .raw => |raw| raw,
        .percent_encoded => |encoded| encoded,
    };
    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| try segments.append(arena, try uriEncode(arena, try uriEncode(arena, segment)));
    const joined_path = try std.mem.join(arena, "/", segments.items);
    const canonical_path = if (joined_path.len == 0) "/" else joined_path;

    var canonical_headers: std.ArrayList(u8) = .empty;
    var signed_names: std.ArrayList([]const u8) = .empty;
    for (headers.items) |header| {
        try canonical_headers.print(arena, "{s}:{s}\n", .{ header.name, header.value });
        try signed_names.append(arena, header.name);
    }
    const signed_headers = try std.mem.join(arena, ";", signed_names.items);
    const canonical_request = try std.fmt.allocPrint(arena, "{s}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        request.method, canonical_path, canonical_query, canonical_headers.items, signed_headers, &sha256Hex(request.body),
    });

    const scope = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/aws4_request", .{ date, request.region, request.service });
    const string_to_sign = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ amz_date, scope, &sha256Hex(canonical_request) });
    var key = hmac(try std.fmt.allocPrint(arena, "AWS4{s}", .{credentials.secret_access_key}), date);
    for ([_][]const u8{ request.region, request.service, "aws4_request" }) |part| key = hmac(&key, part);
    const signature = std.fmt.bytesToHex(hmac(&key, string_to_sign), .lower);

    try headers.append(arena, .{
        .name = "authorization",
        .value = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{
            credentials.access_key_id, scope, signed_headers, &signature,
        }),
    });
    return headers.items;
}

fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hmac(key: []const u8, data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    HmacSha256.create(&out, data, key);
    return out;
}

/// Percent encodes everything but the unreserved characters, as AWS wants.
fn uriEncode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~') {
            try out.append(arena, b);
        } else {
            try out.print(arena, "%{X:0>2}", .{b});
        }
    }
    return out.items;
}

/// Decodes `application/x-www-form-urlencoded` text: `+` is a space & `%XX` a byte.
fn formDecode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, out, '+', ' ');
    return std.Uri.percentDecodeInPlace(out);
}

const testing = std.testing;

/// Answers every request with the next canned response, recording the requests.
const Fake = struct {
    arena: std.heap.ArenaAllocator,
    responses: []const fetch_mod.Response,
    requests: std.ArrayList(fetch_mod.Request) = .empty,

    fn init(responses: []const fetch_mod.Response) Fake {
        return .{ .arena = .init(testing.allocator), .responses = responses };
    }

    fn deinit(self: *Fake) void {
        self.arena.deinit();
    }

    fn fetcher(self: *Fake) Fetch {
        return .{ .ptr = self, .fetchFn = fetch };
    }

    fn fetch(ptr: *anyopaque, _: Io, arena: Allocator, request: fetch_mod.Request) fetch_mod.Error!fetch_mod.Response {
        const self: *Fake = @ptrCast(@alignCast(ptr));
        const a = self.arena.allocator();
        const headers = try a.alloc(Header, request.headers.len);
        for (request.headers, headers) |original, *copy| copy.* = .{ .name = try a.dupe(u8, original.name), .value = try a.dupe(u8, original.value) };
        try self.requests.append(a, .{ .method = request.method, .url = try a.dupe(u8, request.url), .headers = headers, .body = try a.dupe(u8, request.body) });
        const index = self.requests.items.len - 1;
        if (index >= self.responses.len) @panic("an unexpected request");
        return .{ .status = self.responses[index].status, .body = try arena.dupe(u8, self.responses[index].body) };
    }

    fn header(self: *Fake, index: usize, name: []const u8) ?[]const u8 {
        for (self.requests.items[index].headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

/// Always answers `id-token`, recording the audiences asked for.
const FixedIdToken = struct {
    audiences: std.ArrayList([]const u8) = .empty,

    fn source(self: *FixedIdToken) IdTokenSource {
        return .{ .ptr = self, .idTokenFn = idToken };
    }

    fn idToken(ptr: *anyopaque, _: Io, _: Allocator, audience: []const u8, _: *Diagnostic) Error![]const u8 {
        const self: *FixedIdToken = @ptrCast(@alignCast(ptr));
        try self.audiences.append(testing.allocator, audience);
        return "id-token";
    }
};

fn testExchange(arena: Allocator, fake: *Fake, credential: OidcCredential) !AccessToken {
    var diag: Diagnostic = .{};
    return exchange(testing.io, arena, credential, "id", fake.fetcher(), &diag);
}

test "azure" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .init(&.{.{ .status = 200, .body = "{\"access_token\":\"az\",\"expires_in\":3600}" }});
    defer fake.deinit();
    const credential: OidcCredential = .{ .azure = .{ .tenant_id = "t", .client_id = "c" } };
    try testing.expectEqualStrings("az", (try testExchange(arena.allocator(), &fake, credential)).token);
    const request = fake.requests.items[0];
    try testing.expectEqual(std.http.Method.POST, request.method);
    try testing.expectEqualStrings("https://login.microsoftonline.com/t/oauth2/v2.0/token", request.url);
    try testing.expect(std.mem.indexOf(u8, request.body, "client_assertion=id") != null and std.mem.indexOf(u8, request.body, "client_id=c") != null);
    try testing.expectEqualStrings("api://AzureADTokenExchange", try audienceFor(arena.allocator(), credential));
}

test "jfrog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .init(&.{.{ .status = 200, .body = "{\"access_token\":\"jf\"}" }});
    defer fake.deinit();
    const token = try testExchange(arena.allocator(), &fake, .{ .jfrog = .{ .url = "https://acme.jfrog.io/", .provider_name = "gh", .audience = "aud" } });
    try testing.expectEqualStrings("jf", token.token);
    try testing.expect(token.expires_at > dates.nowMs(testing.io) + 23 * 60 * minute_ms);
    try testing.expectEqualStrings("https://acme.jfrog.io/access/api/v1/oidc/token", fake.requests.items[0].url);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), fake.requests.items[0].body, .{});
    try testing.expectEqualStrings("gh", body.object.get("provider_name").?.string);
    try testing.expectEqualStrings("aud", body.object.get("audience").?.string);
    try testing.expect(body.object.get("identity_mapping_name") == null);
}

test "aws" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sts = "<AssumeRoleWithWebIdentityResponse><Credentials><AccessKeyId>AKID</AccessKeyId>" ++
        "<SecretAccessKey>SECRET</SecretAccessKey><SessionToken>SESSION</SessionToken>" ++
        "</Credentials></AssumeRoleWithWebIdentityResponse>";
    var fake: Fake = .init(&.{ .{ .status = 200, .body = sts }, .{ .status = 200, .body = "{\"authorizationToken\":\"ca\",\"expiration\":32503680000}" } });
    defer fake.deinit();
    const token = try testExchange(arena.allocator(), &fake, .{ .aws = .{
        .region = "us-east-1",
        .account_id = "123456789012",
        .role_name = "role",
        .domain = "dom",
        .domain_owner = "123456789012",
    } });
    try testing.expectEqualStrings("ca", token.token);
    try testing.expectEqual(@as(i64, 32503680000_000), token.expires_at);
    try testing.expectEqualStrings("https://sts.amazonaws.com/", fake.requests.items[0].url);
    try testing.expect(std.mem.indexOf(u8, fake.requests.items[0].body, "RoleArn=arn%3Aaws%3Aiam%3A%3A123456789012%3Arole%2Frole") != null);
    try testing.expectEqual(std.http.Method.POST, fake.requests.items[1].method);
    try testing.expectEqualStrings("https://codeartifact.us-east-1.amazonaws.com/v1/authorization-token?domain=dom&domain-owner=123456789012", fake.requests.items[1].url);
    const authorization = fake.header(1, "authorization").?;
    try testing.expect(std.mem.startsWith(u8, authorization, "AWS4-HMAC-SHA256 Credential=AKID/"));
    try testing.expect(std.mem.indexOf(u8, authorization, "/us-east-1/codeartifact/aws4_request") != null);
    try testing.expectEqualStrings("SESSION", fake.header(1, "x-amz-security-token").?);
}

test "cloudsmith" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .init(&.{.{ .status = 200, .body = "{\"token\":\"cs\"}" }});
    defer fake.deinit();
    const token = try testExchange(arena.allocator(), &fake, .{ .cloudsmith = .{ .namespace = "ns", .service_slug = "svc", .audience = "aud" } });
    try testing.expectEqualStrings("cs", token.token);
    try testing.expectEqualStrings("https://api.cloudsmith.io/openid/ns/", fake.requests.items[0].url);
}

test "gcp with and without impersonation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider = "projects/1/locations/global/workloadIdentityPools/p/providers/x";
    var direct: Fake = .init(&.{.{ .status = 200, .body = "{\"access_token\":\"fed\",\"expires_in\":3600}" }});
    defer direct.deinit();
    try testing.expectEqualStrings("fed", (try testExchange(a, &direct, .{ .gcp = .{ .workload_identity_provider = provider } })).token);
    const body = try std.json.parseFromSliceLeaky(std.json.Value, a, direct.requests.items[0].body, .{});
    try testing.expectEqualStrings("//iam.googleapis.com/" ++ provider, body.object.get("audience").?.string);

    var impersonated: Fake = .init(&.{
        .{ .status = 200, .body = "{\"access_token\":\"fed\"}" },
        .{ .status = 200, .body = "{\"accessToken\":\"sa\",\"expireTime\":\"2999-01-01T00:00:00Z\"}" },
    });
    defer impersonated.deinit();
    const token = try testExchange(a, &impersonated, .{ .gcp = .{ .workload_identity_provider = provider, .service_account = "sa@x" } });
    try testing.expectEqualStrings("sa", token.token);
    try testing.expectEqualStrings("Bearer fed", impersonated.header(1, "authorization").?);
    try testing.expect(std.mem.endsWith(u8, impersonated.requests.items[1].url, "/serviceAccounts/sa@x:generateAccessToken"));
}

test "failures say who failed without the token" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const credential: OidcCredential = .{ .azure = .{ .tenant_id = "t", .client_id = "c" } };
    var diag: Diagnostic = .{};
    var refused: Fake = .init(&.{.{ .status = 401, .body = "nope" }});
    defer refused.deinit();
    try testing.expectError(error.OidcFailed, exchange(testing.io, arena.allocator(), credential, "secret-id-token", refused.fetcher(), &diag));
    try testing.expectEqualStrings("Azure AD returned status 401: nope", diag.message);

    var empty: Fake = .init(&.{.{ .status = 200, .body = "{}" }});
    defer empty.deinit();
    try testing.expectError(error.OidcFailed, exchange(testing.io, arena.allocator(), credential, "id", empty.fetcher(), &diag));
    try testing.expectEqualStrings("Azure AD returned an invalid response: access_token is missing", diag.message);
}

test "tokens are reused until they are about to expire" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .init(&.{
        .{ .status = 200, .body = "{\"access_token\":\"one\",\"expires_in\":3600}" },
        .{ .status = 200, .body = "{\"access_token\":\"short\",\"expires_in\":60}" },
    });
    defer fake.deinit();
    var ids: FixedIdToken = .{};
    defer ids.audiences.deinit(testing.allocator);
    const credential: OidcCredential = .{ .azure = .{ .tenant_id = "t", .client_id = "c" } };
    var diag: Diagnostic = .{};

    var token: OidcToken = .init(testing.allocator, credential, ids.source(), fake.fetcher());
    defer token.deinit();
    try testing.expectEqualStrings("one", try token.get(testing.io, a, &diag));
    try testing.expectEqualStrings("one", try token.get(testing.io, a, &diag));
    try testing.expectEqual(@as(usize, 1), ids.audiences.items.len);
    try testing.expectEqualStrings("api://AzureADTokenExchange", ids.audiences.items[0]);

    var short: OidcToken = .init(testing.allocator, credential, ids.source(), fake.fetcher());
    defer short.deinit();
    try testing.expectError(error.OidcFailed, short.get(testing.io, a, &diag));
    try testing.expectEqualStrings("the azure token expires too soon to be used", diag.message);

    var without: OidcToken = .init(testing.allocator, credential, null, fake.fetcher());
    defer without.deinit();
    try testing.expectError(error.OidcFailed, without.get(testing.io, a, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message, "no OIDC ID token is available"));
}

test "github actions id tokens" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .init(&.{.{ .status = 200, .body = "{\"value\":\"jwt\"}" }});
    defer fake.deinit();
    var github: GithubActions = .{ .config = .{ .request_url = "https://gh.example/token?api=1", .request_token = "rt" }, .fetch = fake.fetcher() };
    var diag: Diagnostic = .{};
    try testing.expectEqualStrings("jwt", try github.source().idToken(testing.io, arena.allocator(), "aud ience", &diag));
    try testing.expectEqualStrings("https://gh.example/token?api=1&audience=aud+ience", fake.requests.items[0].url);
    try testing.expectEqualStrings("Bearer rt", fake.header(0, "authorization").?);
}

test "sigv4 matches the aws test suite" {
    // The `get-vanilla` & `get-vanilla-query-order-key-case` cases of AWS's SigV4 test suite.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const credentials: AwsCredentials = .{ .access_key_id = "AKIDEXAMPLE", .secret_access_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY" };
    const now: i64 = 1440938160_000; // 2015-08-30T12:36:00Z
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "https://example.amazonaws.com/", "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31" },
        .{ "https://example.amazonaws.com/?Param2=value2&Param1=value1", "b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500" },
    };
    for (cases) |case| {
        const headers = try signV4(arena.allocator(), .{ .method = "GET", .url = case[0], .region = "us-east-1", .service = "service" }, credentials, now);
        const expected = try std.fmt.allocPrint(arena.allocator(), "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, " ++
            "SignedHeaders=host;x-amz-date, Signature={s}", .{case[1]});
        try testing.expectEqualStrings(expected, headers[headers.len - 1].value);
    }
}

test "access tokens are never formatted" {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{AccessToken{ .token = "hunter2", .expires_at = 1 }});
    try testing.expect(std.mem.indexOf(u8, text, "hunter2") == null);
}
