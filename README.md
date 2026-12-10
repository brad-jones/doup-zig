# doup (built with zig)

> [!IMPORTANT]
> **This port has been abandoned.** It's kept as a record of what was tried & why it stopped. The real doup is, & stays,
> [brad-jones/doup](https://github.com/brad-jones/doup), in Rust.

This repo was an attempt to port [doup](https://github.com/brad-jones/doup) from Rust to [Zig](https://ziglang.org/).
About 22,000 lines in, I've stopped. Not because Zig is bad (I like it a lot) but because, for a project like doup, Zig
isn't yet ready to be relied upon day to day. There's still too much missing, too many wheels to build, & the language
is still moving under your feet.

Thanks, but no thanks. At least, not yet.

## Why port it at all?

Money & time. doup's Rust CI builds are slow, & slow builds on GitHub Actions cost real money in runner minutes. Zig
compiles fast, cross-compiles to every target from any host out of the box, & has a lot else going for it.

## What got ported

| Module                                                  | Status                                                                                            |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| [doup_config](projects/doup_config/README.md)           | Done: the bot, repo & lock files, validation, secrets & network resolution.                       |
| [doup_git](projects/doup_git/README.md)                 | Done, on the git CLI (see below).                                                                 |
| [doup_proxy](projects/doup_proxy/README.md)             | Done: the in process proxy & the sidecar image, with its own HTTPS interception CA & HTTP cache.  |
| [doup_wit](projects/doup_wit/README.md)                 | Done: the WIT contract between doup & its plugins.                                                |
| [doup_docker](projects/doup_docker/README.md)           | Done: a hand-written Docker Engine API client.                                                    |
| [doup_wkg](projects/doup_wkg/README.md)                 | Done: resolving & downloading plugins from OCI registries, as wkg does.                           |
| [doup_plugin_host](projects/doup_plugin_host/README.md) | Everything but the one thing that matters: it can't run doup's plugins. This is where it stopped. |
| doup_core, doup_cli                                     | Never started (stubs).                                                                            |

Each module's README is a faithful account of how it works & how it differs from the Rust crate, should anyone pick this
up again.

## What Zig gets right

**It compiles fast.** With Zig's package cache warm, a release build of all 8 targets (Linux, macOS & Windows, x86_64 &
aarch64, glibc & musl) from an empty build cache takes about 36 seconds on my machine. A one line edit, then rebuilding
& running every unit test binary in the repo, about 13 seconds. That's the box this port was meant to tick, & it ticks
it.

**`build.zig` is a blank slate.** The build is just a Zig program, so you can make it whatever your project needs. This
repo's [build.zig](build.zig) is a whole monorepo workspace in a few hundred lines: every `projects/*` dir is
discovered, every file in `src/` gets its unit tests run exactly once, every file in `tests/` becomes its own
integration test binary, each module only links what it actually `@import`s (so a dependency needing libc can't leak
into the proxy, which must be a static musl binary for a `FROM scratch` image), & release builds cross-compile per
executable target. No plugins, no build tool on top of the build tool, nothing it can't be made to do.

**Manual memory management is power, not a burden.** Explicit allocators & `std.Io` are passed everywhere, so you always
know what allocates, what blocks & what owns what. Yes, Zig has more footguns than Rust. But in Zig I reserve the right
to shoot my own foot, & I find out quickly, then iterate. Rust's way is to compile for ages (relatively speaking) only
to be told no, you can't do that. It may well be safe, but it takes the joy out of programming, & makes the flow state
hard to reach. Zig's feedback loop is fast enough to stay in it.

Beyond those: the standard library is genuinely good (HTTP/1.1 client & server, TLS client, ECDSA, SHA-2, HMAC, JSON,
async I/O through `std.Io`), the tooling is one small binary, & cross-compilation simply works.

## Why it stopped

### The deal breaker: no WASM component runtime can run doup's plugins

doup is extended through WebAssembly components: its ecosystem & platform plugins are Rust, compiled with wit-bindgen to
WASI 0.3 components with `async` exports. The host needs a runtime that can run those. In Rust that's wasmtime. The best
Zig has is [zwasm](https://github.com/zwasm/zwasm) (v2.12.2), which is impressive work, but can't yet run a single real
doup plugin. [doup_plugin_host's README](projects/doup_plugin_host/README.md#runtime-status-what-zwasm-is-missing)
details what's missing & where in zwasm it would go:

1. The `waitable-set.wait` builtin, which wit-bindgen's Rust async runtime (so every real plugin) uses.
2. Calling `async func` exports with typed values.
3. Imports defined by the embedder (doup's own `host-api`), zwasm/zwasm#570.
4. A hook to send a plugin's HTTP through doup's proxy.
5. Read-only preopened dirs.
6. A supported way to grant a session its I/O after the plugin's `configure` has run.

Plus a single threaded runtime per process (zwasm/zwasm#796), & components run on its interpreter only
(zwasm/zwasm#574). Closing those gaps means building most of the async half of the component model, in a fork of someone
else's runtime, before doup itself can move another inch.

For contrast, I pointed [wazy](https://github.com/samyfodil/wazy), a pure Go runtime, at the same published plugins. Out
of the box it ran them unmodified: typed `async` exports, WIT bindings generated from doup's own `plugin.wit`, doup's
`host-api` implemented in Go (with `run` completing later, on another goroutine), every outbound request through a
pluggable `http.Client`, & read-only mounts. That was 5 minutes _(for an agent)_ of work, not a whole arse WASI
runtime's worth of time & tokens.

### Too many wheels still to build

Every module needed something the Zig ecosystem doesn't have yet, which was either written by hand or worked around:

- **A Docker client.** [docker-zig](https://github.com/braycarlson/docker-zig) can't be fetched (it depends on sibling
  dirs by path), & the others target older Zigs. So [doup_docker](projects/doup_docker/README.md) is hand-written.
- **Git.** libgit2 can't do the shallow & partial clones doup is built on, & the only native Zig git is GPL & two Zig
  versions behind. So [doup_git](projects/doup_git/README.md) shells out to the git CLI.
- **X.509 certificate minting & HTTP caching (RFC 9111)** for the proxy: no packages, both hand-written.
- **HTTP/2.** Zig's std has none, & the packages that do either buffer whole bodies or bring BoringSSL along, so the
  proxy only speaks HTTP/1.1, a step back from the Rust crate.
- **WIT bindings.** There's no `wit-bindgen` for Zig, so the plugin contract's types & their conversions are written by
  hand.
- **The rest of the plugin host's runtime**, as above.

Each is fine on its own. Together, they mean the port spends most of its time building infrastructure Rust (or Go) would
simply import, & every hand-rolled wheel is one more thing to maintain, harden & keep up with the language.

### The ecosystem trails the language

The libraries that do exist often need patching to build with the latest Zig, & then still have bugs no one else has hit
yet:

- [yayl](https://github.com/npmonster/yayl) (YAML) is pinned to my own fork with the changes for Zig 0.17, until
  npmonster/yayl#21 is released.
- [zig-toml](https://github.com/sam701/zig-toml) is pinned to its `zig-0.17` branch, & rejects an empty inline table.
- [oci.zig](https://github.com/vmvarela/oci.zig) is pinned to an unreleased commit, as its latest release doesn't build
  on 0.17. It also fails to download from ghcr.io (its retries are shared between the auth challenge & the CDN
  redirect), which [doup_wkg](projects/doup_wkg/README.md) works around.
- [zig-semver](https://github.com/thelastbackspace/zig-semver) lacks npm's pre-release rule, re-implemented in doup_wkg.
- testcontainers-zig & the native git targeted Zig 0.15, from before `std.Io`, so were unusable.

### The language is still moving

Zig is pre 1.0, & it shows. 0.16 & 0.17 rewrote I/O around `std.Io`, which is a big improvement, but it left much of the
ecosystem behind (see above), & smaller changes keep landing: `**` is gone, `@typeInfo` changed shape, std functions are
renamed & moved. Code written today should expect to be rewritten, as should every dependency it relies upon. Some of
the footguns are subtle too: a module here wrote into the constant `std.Io.Reader.ending`, which passed every test on
Linux & only crashed on Windows.

## Thanks, but no thanks, at least not yet

None of this is a criticism of Zig's direction. Most of it is the cost of being early. But doup needs a component model
runtime today, & I'd rather spend my time on doup than on the infrastructure under it. When Zig reaches 1.0, zwasm (or
something like it) runs real wit-bindgen components, & the libraries keep up with the language, this is well worth
another look, & the modules here are a head start.

## Working in this repo

Everything is managed by [pixi](https://pixi.prefix.dev/) (`pixi.toml`) & run through [Task](https://taskfile.dev/)
(`Taskfile.yaml`):

```sh
pixi run -- task test:unit         # every module's unit tests
pixi run -- task test:integration  # integration tests, some need Docker
pixi run -- task test              # everything, including building & smoke testing the proxy's image
pixi run -- zig build release      # cross-compiles every executable to zig-out/<target>/
```
