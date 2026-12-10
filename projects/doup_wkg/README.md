# doup_wkg

Resolves & downloads plugins published as wasm packages, eg: `doup:ecosystem-plugin-cargo@0.1.0`, for `doup lock` &
[doup_plugin_host](../doup_plugin_host/README.md). A port of the Rust doup-plugin-host's `wkg` module, see
[differences from the Rust crate](#differences-from-the-rust-crate).

Packages are found the way [wkg](https://github.com/bytecodealliance/wasm-pkg-tools) finds them, so any registry wkg can
pull from works, as long as it's an OCI registry (eg: `ghcr.io`) or a local dir. Downloads are cached by their content
digest, & a locked package that's already cached is used without touching the network at all.

## Usage

```zig
const std = @import("std");
const doup_config = @import("doup_config");
const doup_wkg = @import("doup_wkg");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    // The config is loaded on first use (see "Which registry"), the cache is `$DOUP_CACHE_DIR/plugins`. Pass a
    // `std.Progress.Node` as `.progress` for a progress bar per download.
    var client: doup_wkg.PackageClient = try .init(gpa, init.io, init.environ_map, .{});
    defer client.deinit();

    var diag: doup_wkg.Diagnostics = .init(gpa);
    defer diag.deinit();
    const spec: doup_config.repo.PackageSpec = .{ .name = "doup:ecosystem-plugin-cargo", .requirement = "^0.1" };

    // `doup lock`: the highest version matching the requirement, downloaded so it's cached & its size known.
    const locked = client.lock(arena.allocator(), spec, &diag) catch |err| {
        std.log.err("{f}", .{diag}); // eg: no published version of 'doup:x@^2' matches, found: 0.1.0, 0.2.0
        return err;
    };
    // locked.version "0.1.7", locked.digest "sha256:...", locked.size 1416040: what `DoupLockFile.insert` takes.

    // `doup update`: exactly what was locked, from the cache, else downloaded & verified against the digest & size.
    const path = try client.fetch(arena.allocator(), spec, locked, &diag);
    _ = path;
}
```

- `lock` picks the highest version matching the requirement (npm semantics, so a pre-release only when the requirement
  names one). Versions are an OCI registry's tags that are semver, others (eg: signature tags) are ignored.
- `fetch` never resolves a version. Content that doesn't match the locked digest, or is larger than the locked size,
  fails with `Download` & is never cached.
- A `PackageClient` is safe to use from many threads at once, & concurrent fetches of the same content share one
  download, so a plugin used by many repos at once is only downloaded once.
- Downloads are shown as children of `Options.progress` (a `std.Progress.Node`), & logged (scope `doup_wkg`).

## Which registry

A package's namespace (`doup` of `doup:ecosystem-plugin-cargo`) maps to a registry:

1. Its plugin's `registry` (see `DoupRepoPlugin.registry`), when it has one, & nothing else (see `Config.explicit`):
   - `host/prefix` is an OCI registry, eg: `ghcr.io/acme` → `ghcr.io/acme/<namespace>/<name>:<version>`.
   - a bare `host` is a registry whose metadata is fetched from it, see below. Only the settings of that host (eg: its
     credentials) are kept from the config below.
2. Otherwise the config (`config.loadDefault`), each merged over the last:
   - wasm-pkg's defaults: `wasi` → `wasi.dev`, `ba` → `bytecodealliance.org`.
   - doup's own (`config.builtin_toml`): `doup` → `ghcr.io/brad-jones/doup/<name>`, so official plugins need no config.
   - The user's global wkg config, `<the OS's config dir>/wasm-pkg/config.toml`, eg: `~/.config/wasm-pkg/config.toml`.
   - The file named by `WKG_CONFIG_FILE`, eg: the repo's [wasm-pkg.toml](../../wasm-pkg.toml).

```toml
default_registry = "ghcr.io" # for every namespace without a mapping of its own

[namespace_registries]
acme = "acme.dev" # metadata fetched from https://acme.dev/.well-known/wasm-pkg/registry.json
mine = { registry = "mine", metadata = { preferredProtocol = "oci", oci = { registry = "ghcr.io", namespacePrefix = "me/" } } }

[registry."ghcr.io".oci]
auth = { username = "me", password = "ghp_..." } # or a base64 "user:pass" string
protocol = "http" # for a registry without TLS, https by default

[registry."local.test"]
default = "local"
[registry."local.test".local]
root = "/path/to/registry" # packages at <root>/<namespace>/<name>/<version>.wasm
```

A registry's metadata (`/.well-known/wasm-pkg/registry.json`, over plain HTTP for `localhost` & `127.0.0.1`) says which
OCI registry & prefix its packages are at. When it has none (or can't be fetched, which is logged) its packages are at
the OCI registry of the same name, with no prefix, as wkg does. A registry preferring any other protocol (eg: warg)
fails with `UnsupportedProtocol`. Only the user's own config may name a `local` registry.

### Credentials

Like wasm-pkg-client, first match winning:

1. `WKG_REGISTRY_<REGISTRY>_AUTH_BEARER`, eg: `WKG_REGISTRY_GHCR_IO_AUTH_BEARER`, a bearer token.
2. The registry's `auth` in the config, found by the mapping's registry name (eg: `doup`, not `ghcr.io`).
3. Docker's config: the registry's `credHelpers` entry, its `auths` entry, then the `credsStore`, by the OCI registry &
   then `https://<registry>`. Helpers are run as `docker-credential-<name> get`.
4. Anonymous, which oci.zig turns into an anonymous bearer token when the registry asks for one (as ghcr.io does).

## The cache

`PluginCache` (`src/cache.zig`) keeps packages at `$DOUP_CACHE_DIR/plugins/sha256/<hex>.wasm` (by default `<the OS's
cache dir>/doup/plugins`, as doup_proxy's cache). It's shared by every doup process on the machine:

- Every entry is re-hashed when it's used, a corrupt one is deleted (& so downloaded again).
- Content is written to a temp file & renamed into place only once its digest has been checked, so a concurrent reader
  never sees half a file.
- wasm-pkg-client's own cache isn't used: it writes in place, never re-checks what it has, & names files `sha256:<hex>`,
  which isn't a valid Windows file name.

## Layout

| File                            | Is                                                                         |
| ------------------------------- | -------------------------------------------------------------------------- |
| `src/root.zig`                  | The public surface.                                                        |
| `src/client.zig`                | `PackageClient`: `lock` & `fetch`, shared downloads, `selectVersion`.      |
| `src/config.zig`                | `Config`: the wkg config, `Metadata`, `loadDefault`, `Config.explicit`.    |
| `src/registry.zig`              | `resolve` (a package to its `Source`) & the OCI & local backends.          |
| `src/credentials.zig`           | Registry credentials: env, config, docker's config & credential helpers.   |
| `src/cache.zig`                 | `PluginCache`, `Digest`.                                                   |
| `src/errors.zig`                | `Error`, `Diagnostics`.                                                    |
| `tests/package_client_test.zig` | Locking & fetching end to end, see [Testing](#testing).                    |
| `tests/support/registry.zig`    | Local registries & `FakeOci`, a fake OCI registry with a bearer challenge. |

## Testing

```sh
task test:unit         # config, metadata, credentials, the cache, version selection
task test:integration  # tests/package_client_test.zig: local registries & a fake OCI registry, no network needed
DOUP_TEST_NETWORK=1 zig build test:integration -Dtest-filter=package_client_test.  # also a real plugin from ghcr.io
```

`FakeOci` serves tags, manifests & blobs over plain HTTP the way wkg publishes a package (one `application/wasm` layer),
behind a `401` bearer challenge, & its `.well-known` metadata, so the OCI backend is tested end to end without the
network.

## Dependencies

| Dependency                                                   | For                                                                             |
| ------------------------------------------------------------ | ------------------------------------------------------------------------------- |
| [oci.zig](https://github.com/vmvarela/oci.zig)               | The OCI distribution protocol: tags, manifests, blobs & the bearer token dance. |
| [zig-toml](https://github.com/sam701/zig-toml)               | Reading wkg configs.                                                            |
| [zig-semver](https://github.com/thelastbackspace/zig-semver) | Version requirements, as `doup_config` reads them.                              |
| [known-folders](https://github.com/ziglibs/known-folders)    | The OS's cache dir.                                                             |

oci.zig is a port of [rust-oci-client](https://github.com/oras-project/rust-oci-client), the OCI client wasm-pkg-client
itself uses. It's pinned to a commit after v0.7.1, the first to build with Zig 0.17. Its blob download has two attempts,
& both a `401` (to get a token) & a redirect (ghcr.io's blobs are on a CDN) use one up, so `registry.download` gets the
token first, leaving the second for the redirect.

## Differences from the Rust crate

- **Only the OCI & local backends**, as wasm-pkg-client has today. A registry whose metadata only offers warg fails with
  `UnsupportedProtocol`.
- **`package_registry_overrides`** in a wkg config are ignored, doup has `DoupRepoPlugin.registry` for that.
- **No `accept_invalid_certificates` & no `extra_root_certificates`** in a registry's `oci` config: oci.zig uses the
  system's roots.
- **Docker identity tokens** aren't supported, as in wasm-pkg-client.
- **Progress** is a `std.Progress.Node` & throttled `std.log` events, rather than tracing-indicatif spans.
- **Errors are an error set plus `Diagnostics`**, rather than `PluginError` variants. The plugin host turns them into
  its `Package` error, with this module's message.
