# doup_proxy

The proxy every doup plugin reaches the network through. Plugins never see a secret, only a placeholder that the proxy
swaps for the real value in the headers of requests to the secret's hosts. On top of that it enforces each plugin's
allow & deny rules, keeps a shared HTTP response cache & mints short lived credentials with OIDC. It is a port of the
Rust [`doup-proxy`](https://github.com/brad-jones/doup/tree/master/projects/proxy) crate, see
[differences from the Rust crate](#differences-from-the-rust-crate).

Inspired by [Dependabot's proxy](https://github.com/dependabot/proxy), itself built on
[goproxy](https://github.com/elazarl/goproxy).

## Two ways in, one pipeline

```mermaid
flowchart LR
    subgraph host["doup (the host)"]
        wasm["WASM plugin"] -- "wasi:http" --> send["Session.send"]
        run["host-api.run"]
    end

    cache[("$DOUP_CACHE_DIR/proxy<br/>response cache")]
    upstream(("upstream"))

    subgraph docker["docker: internal network doup-&lt;random&gt;, isolated gateway"]
        container["plugin's container<br/>(trusts /etc/doup/ca.pem)"] -- "HTTP(S)_PROXY" --> sidecar["doup_proxy sidecar<br/>(MITM with a throwaway CA)"]
    end

    send -- "at the IP the policy allowed" --> upstream
    send <--> cache
    run -- "config on stdin" --> sidecar
    run -. "runs" .-> container
    sidecar <-- "bind mount at /cache" --> cache
    sidecar -- "via the bridge network" --> upstream
```

- **In process**: the plugin host hands every `wasi:http` request of a WASM plugin to `Session.send` (see
  [doup_plugin_host](../doup_plugin_host/README.md)'s `http.send`, which zwasm can't call yet). The host already holds
  the request in plain text, so there's no MITM, no CA & no docker.
- **As a sidecar** (the `doup_proxy` executable, `src/main.zig`): every container a plugin runs with `host-api.run` gets
  a proxy of its own, on a new internal docker network that only the two of them are on. The proxy is the container's
  only route anywhere. It intercepts HTTPS with a throwaway CA, so the requests within are treated exactly like the in
  process ones.

Both get the same `spec.SessionSpec` for a plugin, so it sees the same placeholders, rules & cache either way. A bot
admin may turn the proxy off with `proxy.disabled: true` in the bot config, then neither exists: plugins reach the
network directly & get the real secrets (see [doup_config](../doup_config/README.md#disabling-the-proxy)).

`Session.send` (`src/session.zig`), a port of `forward()` in doup-bun's TypeScript proxy, handles every request:

1. Upgrades (eg: websockets) & requests with more than one `Host` are refused.
2. The host is resolved & the first address the policy allows is picked, see [rules](#rules). The request is sent to
   exactly that address, so a second DNS lookup can't send it elsewhere. What a host resolved to is remembered for 30
   seconds (`policy.CachingResolver`), as a lookup in a docker container can take ~50ms.
3. Placeholders are found in the request's headers, as is or within base64/base64url, eg: the credentials of
   `Authorization: Basic ...`. A request carrying a placeholder to anywhere but its secret's `hosts` is refused, as is
   one in plain HTTP to a public address, where anyone on the way could read it. Otherwise the placeholders are swapped
   for the real values (an OIDC secret is minted on first use).
4. A `GET` may be answered from the [cache](#cache), which only ever sees placeholders.
5. Hop-by-hop headers are dropped both ways, & real secret values in the response's headers (eg: an echoed token) are
   swapped back for their placeholders.
6. Every request is logged, see `spec.LogEntry` & `session.LogSink`. URLs never hold a secret.

Connections upstream are reused (`upstream.Upstream`), per host & address, for up to 30 seconds idle, as a new one costs
a TCP & a TLS handshake, often more than the request itself. Only HTTP/1.1 is spoken, see [HTTP/2](#http2).

A refused request gets a `403` (or `400`/`421`/`501`) from the proxy itself, with the reason in its `text/plain` body &
the `X-Doup-Reason` header (`session.errorResponse`). When the upstream can't be reached, a container gets a `502`.

## Usage

The module is `doup_proxy`, importable from every project in the workspace (see the root `build.zig`). In process, one
`Session` per plugin (per repo), sharing an `Upstream`, a resolver & the cache:

```zig
const std = @import("std");
const doup_proxy = @import("doup_proxy");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io; // must support concurrency, eg: std.Io.Threaded, see Concurrency

    // Shared by every session: connections, DNS & the response cache in `$DOUP_CACHE_DIR/proxy`.
    const upstream: *doup_proxy.Upstream = try .init(gpa, io, &.{});
    defer upstream.deinit();
    var system: doup_proxy.policy.SystemResolver = .{};
    var resolver: doup_proxy.policy.CachingResolver = .init(gpa, system.resolver(), doup_proxy.policy.dns_cache_ttl);
    defer resolver.deinit();
    const dir = (try doup_proxy.cache.defaultDir(gpa, io, init.environ_map)).?;
    defer gpa.free(dir);
    const cache: *doup_proxy.ResponseCache = try .open(gpa, io, std.Io.Dir.cwd(), dir, .{});
    defer cache.close();

    // One plugin's view of the network, see "Wiring it into the rest of doup" for where the spec comes from. `token` is
    // the secret's real value, eg: from the bot config.
    var diag: doup_proxy.session.Diagnostic = .{};
    const session = doup_proxy.Session.create(gpa, io, .{
        .id = "plugin@repo",
        .allow = &.{"*.github.com"},
        .cache = true,
        .secrets = &.{.{ .name = "token", .placeholder = "doup_<40 hex chars>", .hosts = &.{"api.github.com"}, .source = .{ .value = token } }},
    }, .{ .cache = cache, .resolver = resolver.resolver(), .upstream = upstream }, &diag) catch |err| {
        std.log.err("{s}", .{diag.message}); // eg: invalid network rule "a b": is not a host, IP address or CIDR range
        return err;
    };
    defer session.destroy();

    // Every request the plugin makes, everything in a per-request arena.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const target = (try doup_proxy.upstream.Target.fromUrl(a, "https://api.github.com/repos/o/r")).?;
    switch (try session.send(a, target, .{
        .method = .GET,
        .path = "/repos/o/r", // origin-form
        .headers = try .fromSlice(a, &.{.{ .name = "authorization", .value = "Bearer doup_<40 hex chars>" }}),
        .body = .none, // or `.bytes`, or a `*std.Io.Reader` with or without a length
    }, .{})) {
        .response => |value| {
            var response = value;
            defer response.deinit(); // puts the upstream connection back in the pool
            // response.status, response.headers (end to end), response.body (a *std.Io.Reader)
        },
        // What the plugin gets instead (`respond` being however the host answers it): a text/plain body &
        // `X-Doup-Reason`, a 502 when the upstream couldn't be reached (or a wasi:http error).
        .denied => |denied| try respond(try doup_proxy.session.errorResponse(a, denied.status, denied.reason)),
        .failed => |reason| try respond(try doup_proxy.session.errorResponse(a, .bad_gateway, reason)),
    }
}
```

The sidecar's whole `main` is the other example: `src/main.zig`'s `run` wires a `CertAuthority`, a `Session` & a
`Server` together.

### The sidecar's protocol

The sidecar reads one `spec.ProxyConfig` as a line of JSON from stdin. It holds the secrets, so they're never in the
env, the args, `docker inspect` or on disk:

```json
{"listen_address":"172.18.0.2","port":3128,"session":{"id":"...","allow":[],"deny":[],"bot_allow":[],"cache":true,"secrets":[...]},"cache":{"max_size":1073741824,"max_entry_size":104857600},"id_token":{"request_url":"...","request_token":"..."}}
```

`listen_address` is the proxy's address on the plugin's network, the only address it listens on. `cache` is `null` (or
missing) to turn the cache off, & `id_token` is `null` when there's nowhere to get OIDC ID tokens from. Then it writes
`spec.ProxyEvent`s to stdout, one line of JSON each:

- `{"ready":{"version":"0.1.0","ca_cert_pem":"-----BEGIN CERTIFICATE-----..."}}` once it's listening.
- `{"log":{...}}` for every request, a `spec.LogEntry`.
- `{"error":{"message":"..."}}` if it can't start, then it exits with 1.

It stops (exit 0) once stdin is closed, so it never outlives the host. Warnings (eg: the cache dir can't be used, so the
cache is off) go to stderr.

### Memory

- `Session`, `ResponseCache`, `Upstream`, `CertAuthority` & `policy.CachingResolver` own their memory & are freed with
  `destroy`, `close` or `deinit`. Everything they're given (`Session.create`'s options, `Server`'s session & CA) is
  borrowed & must outlive them. A `Session` copies its `SessionSpec`.
- Everything about one request (the `session.Response`, its headers, reasons, log entries) is allocated with the arena
  passed to `send`. Read & `deinit` the response before freeing the arena.
- `headers.Headers` never copies a name or value, the pipeline keeps them in the request's arena.
- Secrets are copied into the session's arena & the real values it resolved (to scrub from responses) into its `gpa`,
  zeroed when it's destroyed. Formatting a `spec.SecretSource`, `spec.GithubIdToken` or `oidc.AccessToken` (`{f}`) never
  shows a secret.

### Errors

- `Session.create` fails with a `session.CreateError` (an invalid rule, a secret without hosts or with an invalid
  placeholder); the `session.Diagnostic` says which.
- `Session.send` only fails with `OutOfMemory` or `Canceled`. A request it doesn't send on is a `denied` or `failed`
  `Outcome`, with the reason, which never holds a secret, eg: `secret token may not be sent to evil.com:443`, `failed to
  connect: ConnectionRefused` or `could not resolve secret jfrog: JFrog returned status 401: ...`.
- Lower down it's error sets plus details, in the spirit of `std.json.Diagnostics`: `upstream.SendError` &
  `upstream.Failure`, `oidc.Error` & `oidc.Diagnostic`, `rules.ParseError` & `rules.ParseDiagnostic`.
- The cache is best effort: a file it can't read, write or delete only means a response isn't served from or stored in
  it.

### Concurrency

Every type is safe to use from many threads at once: a `Session` serves all of a plugin's requests concurrently, & an
`Upstream`, resolver, `ResponseCache` & `CertAuthority` may be shared by any number of sessions. Calls block;
concurrency is the caller's, through `std.Io`.

The `Io` must support concurrency (`std.Io.Threaded` does) for:

- `Server.serve`, which serves each connection concurrently.
- Timeouts (`upstream.Timeouts`): without concurrency there are none, rather than failures. `std.Io.Threaded` can't
  connect with a timeout yet, so the connect races a sleep (`Io.Select`).

## Rules

`network.allow`, `network.deny` & a secret's `hosts` are lists of rules, see `rules.Rule`:

| Rule                     | Matches                                                  |
| ------------------------ | -------------------------------------------------------- |
| `example.com`            | exactly that host                                        |
| `*.example.com`          | any subdomain of example.com, but not example.com itself |
| `1.2.3.4`, `::1`         | exactly that IP address                                  |
| `10.0.0.0/8`, `fd00::/8` | any IP address in that range                             |
| `example.com:8443`       | a host or IP address, on that port only                  |
| `[::1]:8080`             | an IPv6 address, on that port only                       |

```zig
var reason: []const u8 = "";
const rule = doup_proxy.rules.Rule.parse(entry, &reason) catch |err| {
    std.log.err("{s}: {s}", .{ entry, reason }); // eg: "a b: is not a host, IP address or CIDR range"
    return err;
};
const allowed = rule.matches(.{ .host = "api.example.com", .port = 443 });
```

`deny` always wins. An empty `allow` allows every destination, a non-empty one only those it matches. The bot config's
`network.allow` (`bot_allow` in a `spec.SessionSpec`) works the same way but is a ceiling on top of a plugin's `allow`:
when it isn't empty a destination must match both, so a repo's config can't widen it. Addresses that are not on the
internet (loopback, private, link-local like cloud metadata, reserved, ..., see `rules.isNonPublicIp`) are refused even
when allowed, unless an IP/CIDR rule or a host rule without a wildcard (in either list) explicitly allows them. So a
plugin can't reach the docker host, other containers or `169.254.169.254`, including through DNS that it controls. The
`hosts` of a plugin's secrets (without a wildcard) count as explicitly allowing their own non-public addresses too, eg:
a GitHub Enterprise server on a private network, as only the bot config sets them. They never add to `allow`. See
`policy.Policy`.

A `Rule` borrows the text it was parsed from. Hosts are compared ignoring case & IPv4-mapped IPv6 addresses
(`::ffff:10.0.0.1`) as the IPv4 address they map.

## Secrets & OIDC

A secret is a value, or a `spec.OidcCredential` the proxy mints a short lived token from (`src/oidc.zig`), with the same
providers & exchanges as Dependabot's proxy: `azure` (Azure DevOps via Entra ID), `jfrog`, `aws` (CodeArtifact, via
`AssumeRoleWithWebIdentity` & SigV4), `cloudsmith` & `gcp` (workload identity federation, optionally impersonating a
service account). The ID token comes from GitHub Actions (`oidc.GithubActions`, from `ACTIONS_ID_TOKEN_REQUEST_URL` &
`_TOKEN`, which need the `id-token: write` permission, see `spec.GithubIdToken.fromEnv`). A token is reused until it's
within 5 minutes of expiring (4 for direct GCP tokens). The in process proxy mints one per plugin per repo & every
sidecar its own.

The proxy's own requests (OIDC exchanges, ID tokens) are not a plugin's, so no rules apply to them. They go through a
`fetch.Fetch`, by default a `fetch.DirectFetch` on the session's `Upstream` & resolver.

## Cache

`cache.ResponseCache` (`src/cache.zig`) is a shared HTTP cache (RFC 9111, via `src/cache_policy.zig`, a port of the
parts of [http-cache-semantics](https://github.com/kornelski/rusty-http-cache-semantics) it needs) of `GET` responses,
in `$DOUP_CACHE_DIR/proxy` (by default `~/.cache/doup/proxy` or the OS's equivalent, see `cache.defaultDir`). It's
shared by the host & every sidecar (bind mounted at `/cache`), & kept between runs of doup. `stats` & `clear` are for
`doup cache info` & `doup cache clear --proxy`.

- Only `200` responses that a shared cache may store are stored. Requests carrying a secret count as authorized, so
  their responses are only stored when explicitly cacheable (eg: `public`). A response that sets a cookie is only stored
  when explicitly cacheable & the cookie is never replayed.
- Stale responses are revalidated with `If-None-Match`/`If-Modified-Since`. When the answer can't be used to reuse the
  cached response, it's forgotten & the request is sent again as the plugin made it, so a plugin never gets a `304` it
  didn't ask for.
- Responses larger than `max_entry_size` (default 100 MiB) aren't stored, & the least recently used are evicted once it
  holds more than `max_size` (default 1 GiB).
- Several processes use it at once (incl. through Docker Desktop's file sharing), so there's no database: each entry is
  a JSON file (`entries/<sha256 of the URL>.json`, its mtime when it was last used) replaced atomically, & each body a
  file of its own (`bodies/<random>`), so replacing an entry never changes a body someone is reading. Orphaned bodies
  are swept after an hour.
- A body is written to the cache as it's streamed to the plugin, & the entry committed once the whole body has passed
  through, before the plugin has the last of it.

## HTTP/2

Only HTTP/1.1 is spoken, upstream & within the sidecar's tunnels (whose ALPN only offers `http/1.1`, so clients that
would speak HTTP/2, eg: cargo through curl, fall back). Requests made at once each get a connection of their own rather
than sharing one, up to 32 kept idle per destination. Zig's std has no HTTP/2, & the packages that do weren't fit for a
proxy (see [Dependencies](#dependencies)). The seams for adding it later:

- Upstream: `Upstream.send` & its pool (`upstream.Conn`): offer `h2` in ALPN & keep one shared connection per
  destination for servers that agree, as the Rust crate did.
- Tunnels: `Server.connect` (`src/server.zig`) offers ALPN & serves the tunnel with `std.http.Server`.

## The sidecar

How the host runs the proxy for each container ([doup_plugin_host](../doup_plugin_host/README.md#containers)'s
`sidecar.zig` & `container_runner.zig`):

1. Docker Engine 28 or newer is required, for isolated bridge gateways, which keep the host off the plugin's network.
2. Creates an internal network `doup-<random>` with isolated gateways, labelled `dev.doup.managed=true`.
3. Creates the proxy's container on it (`image_repository`:`version`), aliased `proxy_alias` (`doup-proxy`), & connects
   it to the default `bridge`, its route to the internet. It runs with every capability dropped, `no-new-privileges`, a
   read-only root fs, as the cache dir's owner, with the cache dir mounted at `cache_dir` (`/cache`).
4. Starts it attached & writes its `spec.ProxyConfig` to its stdin. It includes the proxy's address on the internal
   network, the only address it listens on (port `proxy_port`, 3128).
5. Reads `ready` from its stdout, with the CA to trust, then a `log` for every request, see
   [the protocol](#the-sidecars-protocol).
6. Runs the plugin's container on the internal network only, with the CA mounted read-only at `ca_cert_path`
   (`/etc/doup/ca.pem`) & `proxy_env`: `HTTP(S)_PROXY`, `http(s)_proxy`, an empty `NO_PROXY`, & `SSL_CERT_FILE`,
   `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE`, `GIT_SSL_CAINFO` & `REQUESTS_CA_BUNDLE` pointing at the CA. These win over
   the plugin's own env. Tools with settings of their own are up to the plugin, eg: `CARGO_HTTP_CAINFO`.
7. Afterwards, whatever happened, removes the container, closes the proxy's stdin (it exits on EOF), removes the proxy &
   the network. A run that's cancelled part way still removes them (cancel protected). A doup that's killed can leave
   them behind, find them with `docker network ls --filter label=dev.doup.managed=true`.

A plugin with `network: false` gets no proxy & its containers `--network none`.

The CA (`cert_authority.CertAuthority`, ECDSA P-256 certificates minted by `src/x509.zig`) lives only in the sidecar &
is valid for a year; only its certificate ever leaves the process. A leaf is minted per host on first use (valid for 7
days, reused until a day before it expires, up to 1000 kept) & presented with TLS 1.3. Within a tunnel, a request must
be in origin-form & its `Host` must be the tunnel's host (else `421`).

## The image

`ghcr.io/brad-jones/doup/proxy:<version>` (`image_repository` & `version`, the version in the root `build.zig.zon`), a
static (musl) `doup_proxy` binary `FROM scratch`, for `linux/amd64` & `linux/arm64`. Each doup runs the image of its own
version, pulled when missing. The bot config's `proxy.image` overrides it.

Zig cross-compiles both binaries on any host, so the [Dockerfile](./Dockerfile) has no build stage: its build context is
`zig-out`, & it packages the binary for the platform being built (`TARGETARCH`).

| Task                     | Does                                                                                     |
| ------------------------ | ---------------------------------------------------------------------------------------- |
| `task build:proxy`       | `zig build release:doup_proxy`: `zig-out/{x86_64,aarch64}-linux-musl/doup_proxy`.        |
| `task build:proxy:image` | Builds the image for the host's platform, tagged as the image this version of doup runs. |
| `task test:proxy:image`  | Builds the image, then smoke tests it (`tests/image_test.zig`).                          |

With the image present locally a freshly built doup runs it rather than a published one. To publish both platforms:
`docker buildx build --platform linux/amd64,linux/arm64 -f projects/doup_proxy/Dockerfile --target release -t ... --push
zig-out`. `build.zig` releases `doup_proxy` for linux musl only (`release_target_overrides`), as it only ever runs in a
container.

## Wiring it into the rest of doup

[doup_plugin_host](../doup_plugin_host/README.md) uses it (`network.zig`, `http.zig` & `sidecar.zig`), as does
`doup_config` for `rules` & `spec`. How the plugin host wires it up:

- A plugin's `SessionSpec` comes from `doup_config.resolvePlugin`: `ResolvedPlugin.secrets` are its `secrets`, &
  `NetworkAccess.proxied`'s `allow`, `deny`, `bot_allow` & `cache` its own. Its `id` identifies it in logs, eg: the
  plugin & repo. `NetworkAccess.direct` (the proxy is disabled) & `.none` need no proxy at all.
- The bot config's `proxy.cache` (`ProxyCache.options()`) gives the `CacheOptions` for `ResponseCache.open` & the
  sidecar's `ProxyConfig.cache`, & `proxy.image` overrides the image.
- Make one `Upstream`, `policy.CachingResolver`, `ResponseCache` & (when `spec.GithubIdToken.fromEnv` gives one)
  `oidc.GithubActions` for the whole run, & a `Session` per plugin per repo. Destroy them in reverse.
- Log with `session.trace(plugin, entry)` from a `LogSink` (in process), & for every `log` event a sidecar writes.
- `wasi:http` requests map onto `Session.send`: `Target.fromUrl` & the path & query, the headers as sent, the body as a
  `*std.Io.Reader`. A `failed` outcome maps to a `wasi:http` error code rather than a `502`.
- The sidecar's lifecycle is [above](#the-sidecar), implemented by doup_plugin_host's `sidecar.zig`.

## Layout

| File                     | Is                                                                                                      |
| ------------------------ | ------------------------------------------------------------------------------------------------------- |
| `src/root.zig`           | The public surface, re-exporting the rest, & the constants (`version`, `proxy_port`, `proxy_env`, ...). |
| `src/main.zig`           | The `doup_proxy` executable, the sidecar: its protocol over stdin & stdout.                             |
| `src/spec.zig`           | The types shared with the host & `doup_config`: `SessionSpec`, `ProxyConfig`, `ProxyEvent`, ...         |
| `src/rules.zig`          | `Rule`: parsing & matching the entries of an allow or deny list, `Ip` & `isNonPublicIp`.                |
| `src/policy.zig`         | `Policy` (where a request may go), `Resolver`, `SystemResolver` & `CachingResolver`.                    |
| `src/secrets.zig`        | Finding, injecting & scrubbing secrets in headers.                                                      |
| `src/session.zig`        | `Session`: the request pipeline. `LogSink`, `trace` & `errorResponse`.                                  |
| `src/upstream.zig`       | `Upstream`: HTTP/1.1 over TCP & TLS to an exact address, with a connection pool & timeouts. `Target`.   |
| `src/fetch.zig`          | `Fetch` & `DirectFetch`: the proxy's own requests, eg: OIDC exchanges.                                  |
| `src/oidc.zig`           | Minting OIDC credentials: every provider's exchange, AWS SigV4, `GithubActions` & `OidcToken`.          |
| `src/cache.zig`          | `ResponseCache` & `CacheWriter`: the on disk cache.                                                     |
| `src/cache_policy.zig`   | `CachePolicy`: RFC 9111 for a shared cache.                                                             |
| `src/headers.zig`        | `Headers`: a list of headers compared ignoring case, & hop-by-hop headers.                              |
| `src/dates.zig`          | HTTP-dates & RFC 3339, in unix milliseconds.                                                            |
| `src/x509.zig`           | Minting X.509 certificates (DER & PEM), ECDSA P-256.                                                    |
| `src/cert_authority.zig` | `CertAuthority`: the sidecar's throwaway CA & the leaves it mints.                                      |
| `src/server.zig`         | `Server`: the sidecar's proxy server, `HTTP_PROXY` & intercepted `CONNECT` tunnels.                     |
| `tests/server_test.zig`  | The server end to end, against local HTTP & HTTPS upstreams.                                            |
| `tests/image_test.zig`   | Smoke tests the image, see [Testing](#testing).                                                         |
| `tests/bench_test.zig`   | Benchmarks against crates.io, see [Benchmarks](#benchmarks).                                            |
| `tests/support/http.zig` | The tests' echo upstream & a client that talks through the proxy.                                       |
| `Dockerfile`             | The image, see [The image](#the-image).                                                                 |

## Testing

```sh
task test:unit         # the tests in src/, one binary per file
task test:integration  # tests/: the server end to end, against local upstreams
task test:proxy:image  # builds the image & smoke tests it, needs docker
```

The server tests drive the proxy as a container would, through `HTTP_PROXY` & `CONNECT`, against local upstreams that
echo what they got (HTTP, & HTTPS with a certificate from a CA the proxy is told to trust), & check secrets are injected
& scrubbed, rules & the bot's ceiling apply, HTTPS is intercepted, connections are reused, responses are cached &
revalidated, & OIDC secrets are minted once. None of the tests need the network.

`tests/image_test.zig` is skipped unless `DOUP_TEST_PROXY_IMAGE` names an image (`task test:proxy:image` sets it): it
runs the image as the host would, config on stdin, & checks it gets `ready`, refuses & logs a destination outside its
allow list, intercepts HTTPS with the CA it gave, & exits once stdin closes.

### Benchmarks

`tests/bench_test.zig` measures the in process proxy (as WASM plugins use it) against the real crates.io sparse index,
with & without the cache, fetching the index file of every crate in `tests/support/bench_crates.txt` (those of the Rust
doup's `Cargo.lock`, so results compare with its benchmark). It needs the network, so it's skipped unless
`DOUP_BENCH=1`:

```sh
task bench:proxy  # DOUP_BENCH_CONCURRENCY (default 8) sets how many requests are in flight at once
```

It's built with `-Doptimize=ReleaseFast`. The index is behind a CDN, so expect a fair bit of variance between runs.

## Dependencies

| Dependency                                                          | For                                                                                 |
| ------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| [tls.zig](https://github.com/ianic/tls.zig)                         | TLS: a 1.3 server (the sidecar's MITM, with ALPN) & a 1.2/1.3 client (upstream).    |
| [zeit](https://github.com/rockorager/zeit)                          | Dates: HTTP-dates (RFC 1123), RFC 3339 & calendar breakdowns.                       |
| [known-folders](https://github.com/ziglibs/known-folders)           | The OS's cache dir, for `cache.defaultDir`.                                         |
| [certifi](https://github.com/certifi/python-certifi)'s `cacert.pem` | Mozilla's CA certificates, embedded (`@import("mozilla_roots").contents`), MPL-2.0. |

certifi is only a file, so the root `build.zig` imports it as a module whose `contents` is the file (`embedded_deps`).
Upgrade it with `zig fetch --save=mozilla_roots "git+https://github.com/certifi/python-certifi?ref=<tag>#<commit>"`. The
roots are embedded rather than read from the system, as the sidecar's image is `FROM scratch`, & so the in process &
sidecar proxies trust exactly the same roots (as the Rust crate did with webpki-roots).

Everything else is Zig's std: HTTP/1.1 parsing & serving (`std.http`), ECDSA P-256, SHA-1/SHA-2, HMAC, base64, JSON, DNS
(`std.Io.net`) & concurrency (`std.Io`). Neither X.509 minting (`src/x509.zig`) nor RFC 9111 (`src/cache_policy.zig`)
has a Zig package, so both are hand-written, & kept to what the proxy needs.

Considered & not used:

- [httpx.zig](https://github.com/muhammad-fiaz/httpx.zig) (HTTP/1, HTTP/2 & HTTP/3 client & server, with its own TLS):
  its HTTP/2 server calls the handler synchronously within each connection's read loop with whole request & response
  bodies in memory, as does its HTTP/2 client with responses, so a proxy on it couldn't multiplex or stream (eg:
  hundreds of MiB downloads, the cache's tee). It also brings a large tree of dependencies (zstd, brotli, tree-sitter,
  regex, ...).
- [http2.zig](https://github.com/hendriknielaender/http2.zig): an HTTP/2 server only, its TLS is BoringSSL's.
- BoringSSL/OpenSSL/mbedTLS (via [allyourcodebase](https://github.com/allyourcodebase)): a TLS 1.2 server too, at the
  cost of a large C build in every cross-compile.

## Differences from the Rust crate

- **HTTP/1.1 only**, see [HTTP/2](#http2): no HTTP/2 upstream or in tunnels, so concurrent requests don't share a
  connection.
- **The MITM is TLS 1.3 only**, as tls.zig's server is: a client that can't do TLS 1.3 can't use HTTPS through the
  sidecar (every maintained TLS stack can). Upstream, TLS 1.2 & 1.3 both work.
- **No features**: Zig only compiles what's used, so `doup_config` pays nothing for the rest of the module.
- **The executable & image entrypoint are `doup_proxy`** (the Rust binary was `doup-proxy`), & the image is built from
  binaries cross-compiled on the host rather than in docker (no `local` stage). Its tag is the workspace's version.
- **Interfaces are `ptr` & function pointer structs** (`policy.Resolver`, `fetch.Fetch`, `oidc.IdTokenSource`,
  `session.LogSink`) rather than traits & closures, & `session.Options` left `null` are made & owned by the session,
  rather than by `Default`.
- **`Session.send` returns an `Outcome`** (`response`, `denied` or `failed`) rather than a `Result<Response,
  SendError>`, & the server writes responses itself rather than through hyper.
- **Errors are error sets plus diagnostics**, rather than enums with payloads & a source chain, & logging is `std.log`
  (scope `doup_proxy`) rather than `tracing` (target `doup::proxy`).
- **The cache's entries aren't the Rust crate's**: the `policy` in an entry is this module's `CachePolicy`, so entries
  written by the Rust doup are dropped (& refetched) when read. The layout is the same.
- **Interim responses (`1xx`, eg: `103 Early Hints`) are dropped** rather than passed on.
- **Certificates are minted by `src/x509.zig`**, not rcgen: the same profile (P-256, a CA constrained to leaves, leaves
  with a SAN, `serverAuth`, & key identifiers).
- **On Windows the default cache dir is under `%LOCALAPPDATA%\Temp`** (known-folders' cache dir) rather than
  `%LOCALAPPDATA%` (etcetera's).
