# doup_plugin_host

Loads & runs doup's WASM plugins: the host side of the `doup:plugin` [WIT contract](../doup_wit/README.md). A port of
the Rust `doup-plugin-host` crate, on [zwasm](https://github.com/zwasm/zwasm) rather than wasmtime, see
[differences from the Rust crate](#differences-from-the-rust-crate).

> [!WARNING]
> zwasm can't run doup's real plugins yet. Everything around the runtime (resolving, sandboxing, sessions, networking,
> containers) is ported & tested, & the runtime sits behind an interface (`Runtime`), but zwasm v2.12 lacks a few things
> doup's plugins need. Loading a plugin it can't run fails up front with `RuntimeUnsupported`, saying exactly why. See
> [Runtime status](#runtime-status-what-zwasm-is-missing) for what's missing & where to add it.

- `EcosystemPlugin` teaches doup about a package ecosystem (eg: cargo): it discovers & updates dependencies.
- `PlatformPlugin` teaches doup about a hosting platform (eg: GitHub): it manages pull requests.
- `ModuleResolver` finds a plugin's wasm module: a path, or a locked package downloaded with
  [doup_wkg](../doup_wkg/README.md).
- `PluginNetwork` puts a plugin behind [doup_proxy](../doup_proxy/README.md), in process for its own requests & as a
  sidecar for its containers.
- `container_runner` runs the containers plugins ask for (`host-api.run`), with [doup_docker](../doup_docker/README.md).
- `Runtime` is what runs the components, `ZwasmRuntime` the one doup ships.

## Usage

```zig
const std = @import("std");
const doup_config = @import("doup_config");
const doup_wkg = @import("doup_wkg");
const host = @import("doup_plugin_host");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;

    // Once per process: the runtime, what every plugin's proxy shares, packages & the lock file.
    const zwasm = try host.ZwasmRuntime.create(gpa, io);
    defer zwasm.destroy();
    const settings = try host.ProxySettings.create(gpa, io, env, .{}); // eg: .image from the bot config's `proxy.image`
    defer settings.destroy();
    var packages: doup_wkg.PackageClient = try .init(gpa, io, env, .{});
    defer packages.deinit();
    var lock = (try doup_config.lock.DoupLockFile.load(gpa, io, "doup.lock", null)) orelse .init(gpa);
    defer lock.deinit();
    const resolver: host.ModuleResolver = .{ .io = io, .packages = &packages, .lock = &lock };

    // Per plugin (per repo): its network from its resolved config, then the plugin itself.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const repo_plugin: doup_config.repo.DoupRepoPlugin = .{ .use = "doup:ecosystem-plugin-cargo@^0.1" };
    const resolved = try doup_config.resolvePlugin(arena.allocator(), io, repo_plugin, .{}, null);
    var network: host.PluginNetwork = try .init(gpa, io, "cargo", resolved, settings, null);
    defer network.deinit();

    var diag: host.Diagnostics = .init(gpa);
    defer diag.deinit();
    var cargo = host.EcosystemPlugin.load(gpa, io, env, zwasm.runtime(), resolved.plugin, resolver, &network, &diag) catch |err| {
        std.log.err("{f}", .{diag}); // eg: plugin 'doup:...': zwasm 2.12.2 can't run it yet: ...
        return err;
    };
    defer cargo.deinit();

    const deps = try cargo.discoverDeps(arena.allocator(), "/path/to/repo", &diag);
    for (deps) |dep| if (try cargo.lookupVersions(arena.allocator(), dep, &diag)) |versions| {
        try cargo.applyUpdates(arena.allocator(), "/path/to/repo", dep, versions.next, &diag);
    };
}
```

`load` finds the module, compiles it, & creates, instantiates & configures a first session, so that a missing, invalid,
unsupported or misconfigured plugin fails here rather than part way through real work. `init` does none of that, for a
module that's already been resolved (eg: in tests).

### The lifecycle

Every world shares one lifecycle, written once in `SessionPool` & parameterised by the `World` (its exports & its
default policy):

1. The module is found by `ModuleResolver` & compiled once (`Runtime.compile`), checking it's a component exporting
   every function of its world, each of the right kind (`configure` sync, the rest `async func`).
2. A **session** (an instance, holding the guest's memory, & its `HostState`) is created from it, & the plugin's
   `configure` export is called with its config (`with`, as a JSON object). A plugin that rejects its config fails with
   `Configure`, with its own `GuestError`.
3. Calls run on a session. A session can only be used by one caller at a time: idle pooled sessions are reused & a new
   one is made whenever none are free. A session that traps is destroyed rather than reused, one whose call returned a
   guest error is healthy.

Calls that need I/O beyond their world's default get a session of their own, made for that call & destroyed after it
(`SessionPool.call`), everything else uses a pooled session (`SessionPool.callPooled`):

| Call                                 | Files                                       | HTTP | Containers |
| ------------------------------------ | ------------------------------------------- | ---- | ---------- |
| `configure` (every session)          | -                                           | -    | -          |
| `EcosystemPlugin.discoverDeps`       | `/workspace` read-only                      | -    | -          |
| `EcosystemPlugin.lookupVersions`     | -                                           | yes  | -          |
| `EcosystemPlugin.fetchReleaseNotes`  | -                                           | yes  | -          |
| `EcosystemPlugin.applyUpdates`       | `/workspace` & `/container-init` read-write | yes  | yes        |
| every `PlatformPlugin` call (pooled) | -                                           | yes  | -          |

"yes" means through the plugin's network: a plugin with `network: false` never gets HTTP & its containers get no
network.

### Sandboxing

Guests only get what the host grants, described by a `SessionPolicy`: its WASI context (preopens, stdio, env) plus the
capabilities beyond WASI (`http: HttpPolicy`, `containers: ContainerPolicy`). The default grants nothing. Each world's
default policy (`World.defaultPolicy`) inherits stdout & stderr so plugin output is visible to the user, & platform
plugins get HTTP; call specific policies build on it.

`configure` is the exception: it always runs with no I/O at all, not even stdout or stderr, whatever the policy says.
`HostState` only `grant`s the policy once `configure` has returned, & a runtime must ask it for what's granted on every
use, never caching it. `configure`'s only job is to parse its config & keep it in the guest's memory.

### Networking

`ProxySettings` (one per run) holds what every plugin's proxy shares: the upstream connections, DNS cache, response
cache (opened on first use), the sidecar image & GitHub Actions OIDC. `PluginNetwork.init` turns a plugin's
`doup_config.ResolvedPlugin` into its view of the network:

| `ResolvedPlugin.network` | `PluginNetwork.http`                    | `PluginNetwork.containers`                    |
| ------------------------ | --------------------------------------- | --------------------------------------------- |
| `.none` (`network: off`) | `.denied`                               | `.none`: `--network none`                     |
| `.proxied`               | `.proxied`: an in process proxy session | `.proxied`: a sidecar proxy per container     |
| `.direct` (proxy off)    | `.direct`                               | `.direct`: Docker's default network, no rules |

The proxy session's id is `<plugin name>-<12 hex>` & every request it logs is attributed to the plugin. A `wasi:http`
request maps onto `http.send(policy, request)`, which gives back the response or the `wasi:http` `error-code` (eg:
`HTTP-request-denied` for a rule, `connection-refused`, `connection-timeout`), never a `502`. zwasm can't hand a guest's
requests to it yet, see [Runtime status](#runtime-status-what-zwasm-is-missing).

### Containers

`host-api.run` is `container_runner.run`, permitted only when the session's `ContainerPolicy` is `.allowed` (only
`applyUpdates`'s is), else every run gets `not-permitted`. Containers are found the way the docker CLI finds them
(`DOCKER_HOST`, the current context, the default socket, see doup_docker), & each one:

- mounts `/workspace` (the guest's own, with its permissions), `/container-init` (read-only, a fresh temp dir per call
  that the guest writes scripts into) & `/container-cache` (read-write, a temp dir per plugin, shared by its calls &
  invisible to the guest).
- runs as the workspace's owner, has 30 minutes (`run_timeout`, including the pull) & is always removed. A failed
  command returns `exited` with the last 4 KiB of its stderr.
- with `ContainerNetwork.proxied`, gets a sidecar proxy of its own (`sidecar.zig`), on a new internal network only the
  two of them are on, following [doup_proxy's sidecar steps](../doup_proxy/README.md#the-sidecar): Docker Engine 28 or
  newer (checked once), an internal `doup-<random>` network with isolated gateways, a hardened proxy container fed its
  config on stdin, its CA mounted at `/etc/doup/ca.pem` & `proxy_env` set. Everything is labelled
  `dev.doup.managed=true` & removed afterwards, whatever happened.

### Errors

Every function fails with an `Error` code, the details (the plugin, the export, a path, a message, the plugin's own
`GuestError`) in an optional `Diagnostics`, which `{f}` formats for the user. A plugin's errors are the WIT
`guest-error` record: `GuestError` has its `kind` (eg: `invalid_config`, `http`, `unsupported`), so the host can react
without parsing messages, & its `causes`, outermost first.

- `Diagnostics.isUnsupported()` is true when the guest returned an `unsupported` error, ie: it doesn't implement the
  (optional) export that was called. WIT has no optional exports, so that's not a failure of the plugin, as Rust's
  `PluginError::is_unsupported`.
- `RuntimeUnsupported` means the runtime (zwasm) can't run the plugin, or can't enforce its policy, yet.
- A trap is `Trap`, & destroys the session.

### Memory

Results are allocated with the `arena` each call takes (they're trees of slices, eg: `[]const wit.Dependency`), & freed
with it. Everything else is owned by its handle: `deinit` (or `destroy`, for the heap allocated `ZwasmRuntime` &
`ProxySettings`) in reverse order of creation. `PluginNetwork` & the runtime are borrowed by plugins, `ProxySettings` by
every `PluginNetwork`, & `PackageClient` & the lock file by `ModuleResolver`.

### Concurrency

`EcosystemPlugin`, `PlatformPlugin`, `ModuleResolver`, `ProxySettings` & the `Runtime` are safe to use from many threads
at once, & concurrent calls into a plugin get separate sessions. Container runs & their sidecars block only their
caller, on `Io`, & are cancelable.

zwasm, however, is single threaded per process (zwasm/zwasm#796), so `ZwasmRuntime` runs every call into it on one
thread of its own (`zwasm_runtime.Executor`, with the 64 MiB stack zwasm's interpreter needs, zwasm/zwasm#532). Calls
into plugins are therefore serialized, whatever the caller's concurrency. Make one `ZwasmRuntime` per process.

## Runtime status: what zwasm is missing

doup is pinned to zwasm v2.12.2 (`build.zig.zon`). It decodes, validates, instantiates & calls doup's components, runs
their sync exports with typed values (`configure`, including a guest's `result<_, guest-error>`), & classifies every
WASI 0.2 & 0.3 import doup's plugins use. What's missing, most important first, each with where it would go in zwasm
(paths are relative to zwasm's `src/`) so it can be added to a fork & contributed back:

1. **Blocking async: the `waitable-set.wait` canon builtin.** Every real doup plugin is Rust compiled with wit-bindgen,
   whose async runtime blocks on `waitable-set.wait` (eg: `doup:platform-plugin-github@0.2.0`, see the
   `DOUP_TEST_NETWORK` test). zwasm only implements the callback form of the component model's async ABI, & refuses the
   builtin: `api/component_wasi_p2.zig` (~L2156, `.wait => return error.UnsupportedWasiImport`). No zwasm issue yet.
   Needs: suspending the guest task until an event in the set is ready (a stackful task, or running the event loop from
   within the builtin), as wasmtime does.
2. **Calling `async func` exports with typed values.** Every export but `configure` is an `async func`.
   `Opened.invokeTyped` (`api/component.zig` L505) & `invokeTypedBuilt` (L289) only call sync lifts, & the async driver,
   `driveAsyncCall` (`api/component_wasi_p3.zig` L153), takes raw core arguments & only drives `wasi:cli/run` &
   `wasi:http` handlers, without lifting a typed `task.return`. Needs: an `invokeTyped` that lowers the arguments,
   drives the task to completion & lifts what `task.return` hands back.
3. **Embedder-defined component imports.** `doup:plugin/host-api` (`host-version` & `run`) is doup's own interface, &
   zwasm only links the WASI interfaces it implements itself: an import `adapter.classifyImport` doesn't know fails
   instantiation (`api/component_wasi_p2.zig` L2115, `orelse return error.UnsupportedWasiImport`), zwasm/zwasm#570 (the
   component API is also outside zwasm's SemVer promise). `api/component_wasi_p3_host.zig`'s `defineAsyncLoweredOp`
   (L666) only takes a built-in `adapter.P2Op`. Needs: a way to register a host function for an arbitrary
   `interface#func`, given typed `ComponentValue`s & returning one, plus an async-lowered form, as `run` is an `async
   func` that may take minutes & mustn't block zwasm's thread. `HostState.hostVersion` & `HostState.run` are ready to be
   called from it.
4. **A hook for outbound `wasi:http`.** A plugin's HTTP must go through doup's proxy (rules, secrets, the cache). zwasm
   sends `wasi:http` requests itself, with its own `std.http.Client` (`api/component_wasi_ctx.zig`'s `httpExchange`
   L897, & `http3ClientSend` in `api/component_wasi_p3_http.zig` L721), & `wasi/host.zig`'s `NetworkCheck` can only
   allow or refuse a destination. Bodies are buffered whole (zwasm/zwasm#761). Needs: an embedder callback taking the
   request (method, URL, headers, body) & returning a response or a `wasi:http` `error-code`, which `http.send` already
   is. Until then `HttpPolicy.direct` works (`Host.allow_network`), `.proxied` is refused.
5. **Read-only preopens.** `discoverDeps` gives the guest a read-only `/workspace`, but `Host.addPreopen`
   (`wasi/host.zig` L304) grants every right on a preopened dir. Needs: rights (or a read-only flag) per preopen. Until
   then a read-only preopen is refused, rather than granted read-write.
6. **Granting after instantiation, as an API.** The adapter grants a session's policy after `configure` by changing the
   `wasi.host.Host` it instantiated with (`stdout_buffer`, `stderr_buffer`, `allow_network`, `setEnvs`, `addPreopen`),
   which works because zwasm reads them on every use, but isn't a documented guarantee.

Also worth knowing, though none blocks doup: zwasm runs components on its interpreter only, not its JIT
(zwasm/zwasm#574); it's single threaded per process (zwasm/zwasm#796, zwasm/zwasm#695, & on musl a thread's stack check
always fails, zwasm/zwasm#533); & it supports macOS aarch64, Linux x86_64 & aarch64, & Windows x86_64 only, so those are
the only platforms doup will run plugins on.

`zwasm_runtime.analyze` mirrors zwasm's own checks (it decodes the component with zwasm's decoder & asks
`adapter.classifyImport` about every import), so it reports every blocker before anything's instantiated, & each item
above is checked by `zwasm_runtime_test.zig`'s "what zwasm can't do yet" tests. When zwasm gains one, delete its check
in `zwasm_runtime.zig` (`analyze`, `checkPolicy` or `call`), wire it up, & flip its test to a passing one.

The alternative is another runtime behind the `Runtime` interface, eg: wasmtime's C API, which has everything above but
is a large C dependency to cross-compile. `Runtime` is small (compile, instantiate, call, destroy) & `wit.Value` is
zwasm's `ComponentValue`, which any runtime's values convert to.

## Layout

| File                              | Is                                                                                          |
| --------------------------------- | ------------------------------------------------------------------------------------------- |
| `src/root.zig`                    | The public surface.                                                                         |
| `src/ecosystem_plugin.zig`        | `EcosystemPlugin`: the `ecosystem` world's exports & the policy of each.                    |
| `src/platform_plugin.zig`         | `PlatformPlugin`: the `platform` world's exports.                                           |
| `src/world.zig`                   | `World`: each world's exports & default policy.                                             |
| `src/session_pool.zig`            | `SessionPool`: compiling, configuring, pooling & calling. Its tests use a fake `Runtime`.   |
| `src/resolver.zig`                | `ModuleResolver`: a plugin's module, from a path or the lock file & `doup_wkg`.             |
| `src/runtime.zig`                 | `Runtime`, the interface to a component runtime.                                            |
| `src/zwasm_runtime.zig`           | `ZwasmRuntime`, `analyze` (what zwasm can't run) & `Executor` (zwasm's thread).             |
| `src/wit.zig`                     | The `doup:plugin` types in Zig, & `toValue` & `fromValue` to & from WIT values.             |
| `src/host_state.zig`              | `HostState`: a session's grant & its `host-api` functions.                                  |
| `src/policy.zig`                  | `SessionPolicy` & `Preopen`.                                                                |
| `src/http.zig`                    | `HttpPolicy` & `send`: a guest's `wasi:http` request through the proxy, direct, or refused. |
| `src/network.zig`                 | `ProxySettings` & `PluginNetwork`.                                                          |
| `src/container_runner.zig`        | `run`: `host-api.run`, & `ContainerPolicy`, `ContainerMounts`, `ContainerNetwork`.          |
| `src/sidecar.zig`                 | A container's sidecar proxy: its network, container, CA & events.                           |
| `src/tmp_dir.zig`                 | `TmpDir` & who owns a dir.                                                                  |
| `src/errors.zig`                  | `Error`, `Diagnostics`, `GuestError`.                                                       |
| `tests/zwasm_runtime_test.zig`    | Plugins end to end on zwasm, from the fixtures.                                             |
| `tests/container_runner_test.zig` | Containers & sidecars, against a real Docker.                                               |
| `tests/fixtures/*.wat`            | Hand written test plugins, built into (gitignored) `.wasm` components.                      |
| `scripts/build-fixtures.ts`       | Builds the fixtures, see [Testing](#testing).                                               |

## Adding an export

1. Add it to [plugin.wit](../doup_wit/plugin.wit) & its types to `src/wit.zig` (the table at the top of `wit.zig` says
   how WIT maps onto Zig).
2. Add it to its world's exports in `src/world.zig`, which `Runtime.compile` checks every plugin has.
3. Add a method calling it to `EcosystemPlugin` or `PlatformPlugin`, with `pool.callPooled` or, when it needs more than
   the world's default policy, `pool.call` with a policy granting exactly that.
4. Add the export to the fixtures of its world (the test tasks rebuild them).

## Testing

```sh
task test:unit                  # every src file: wit conversions, policies, the pool (on a fake runtime), the network...
task test:integration           # tests/: the fixtures on zwasm, & containers against Docker
task test:proxy:image           # builds doup_proxy's image, then runs a proxied container through a real sidecar
DOUP_TEST_NETWORK=1 task test:integration  # also downloads a real doup plugin & checks why zwasm can't run it
```

- The container tests need Docker (Engine 28 or newer for the sidecar), & skip when there's none. The sidecar test needs
  the proxy image, & runs when `DOUP_TEST_PROXY_IMAGE` names it, which `task test:proxy:image` does.
- The fixtures (`tests/fixtures/*.wat`) are hand written core modules: `platform*.wat` & `ecosystem*.wat` are lifted
  into components of that world, the rest are left as core modules. `task build:plugin-host:fixtures` builds them with
  [wasm-tools](https://github.com/bytecodealliance/wasm-tools) (from `pixi.toml`). The `.wasm` aren't committed: the
  test tasks depend on it, & it only re-runs when a `.wat`, the WIT or the script changes. Run it before a bare `zig
  build test` or `zig build test:integration`, which otherwise fail to find `fixtures/*.wasm`.
- `SessionPool`'s tests run on `FakeRuntime`, so the lifecycle (configure before grant, pooling, traps) is tested
  without zwasm.

## Dependencies

| Dependency                              | For                                                                              |
| --------------------------------------- | -------------------------------------------------------------------------------- |
| [zwasm](https://github.com/zwasm/zwasm) | Running components, see [Runtime status](#runtime-status-what-zwasm-is-missing). |
| doup_config                             | Plugins, their resolved config & network, the lock file.                         |
| [doup_wkg](../doup_wkg/README.md)       | Resolving & downloading package plugins.                                         |
| [doup_proxy](../doup_proxy/README.md)   | The in process proxy session & the sidecar's protocol.                           |
| [doup_docker](../doup_docker/README.md) | Running containers & sidecars.                                                   |

zwasm links libc, which `build.zig` keeps from leaking into modules that don't import it (eg: doup_proxy, which must
stay static): each module & test only gets the imports it actually uses.

## Differences from the Rust crate

- **zwasm, behind an interface, rather than wasmtime.** The Rust host was written against wasmtime directly. Here
  `Runtime` is the seam, so everything but `zwasm_runtime.zig` is runtime agnostic & tested without one, & zwasm's gaps
  are refused up front rather than run with less isolation than asked for.
- **WIT types are written by hand** (`wit.zig`), as Zig has no `bindgen!`. The conversions are derived at comptime.
- **Sub-modules split out**: the `wkg` module is [doup_wkg](../doup_wkg/README.md), & testcontainers is replaced by
  [doup_docker](../doup_docker/README.md).
- **Policies are data**: `SessionPolicy` has `preopens` & `env` rather than closures customising a `WasiCtxBuilder`.
- **One runtime per process, explicitly**: `ZwasmRuntime.create`, rather than a lazily made process wide `Engine` &
  `Linker`s. `ProxySettings` is heap allocated (`create`/`destroy`) as every `PluginNetwork` points at it.
- **Errors are an error set plus `Diagnostics`**, rather than `PluginError` variants with payloads.
- **Explicit memory & `Io`**: results go in the caller's arena, & everything takes the `Io` & env it uses, rather than
  tokio & the process's env.
- **Logs** are `std.log` (scope `doup_plugin_host`) rather than tracing.
