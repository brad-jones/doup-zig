# doup_docker

Just enough of the [Docker Engine API](https://docs.docker.com/reference/api/engine/) for doup to run a plugin's
containers & the sidecar proxy beside each of them (see [doup_plugin_host](../doup_plugin_host/README.md)). The Rust
doup used [testcontainers](https://crates.io/crates/testcontainers) & [bollard](https://crates.io/crates/bollard) for
this, see [why it's hand-written](#why-its-hand-written).

## Usage

```zig
const std = @import("std");
const doup_docker = @import("doup_docker");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var diag: doup_docker.Diagnostics = .init(gpa);
    defer diag.deinit();

    // Found like the docker CLI finds it: DOCKER_HOST, the current context, the default socket. Pings it & negotiates
    // the API version.
    var docker = doup_docker.Docker.connect(gpa, init.io, init.environ_map, &diag) catch |err| {
        std.log.err("{f}", .{diag}); // eg: the docker daemon at 'unix:///var/run/docker.sock' is unreachable (FileNotFound)
        return err;
    };
    defer docker.deinit();

    const image = "docker.io/library/busybox:stable";
    if (!try docker.imageExists(image, &diag)) try docker.pullImage(image, &diag);

    const id = try docker.createContainer(.{
        .image = image,
        .command = &.{ "sh", "-c", "cat; echo bye >&2" },
        .env = &.{.{ .name = "A", .value = "b" }},
        .mounts = &.{.{ .source = "/tmp/work", .target = "/workspace", .read_only = true }},
        .network = "none",
        .open_stdin = true,
    }, &diag);
    defer gpa.free(id);
    defer docker.removeContainer(id, null) catch {};

    // Attach before starting, so nothing it writes is missed.
    const attach = try docker.attach(id, true, &diag);
    defer attach.close();
    try docker.startContainer(id, &diag);
    try attach.stdin().writeAll("hello\n");
    attach.closeStdin(); // `cat` exits once stdin closes

    var output: doup_docker.frames.Output = .{};
    defer output.deinit(gpa);
    try doup_docker.frames.collect(attach.output(), gpa, &output, null);
    const code = try docker.waitContainer(id, &diag); // 0, output.stdout is "hello\n", output.stderr "bye\n"
    _ = code;
}
```

| `Docker.`          | Endpoint                                           |
| ------------------ | -------------------------------------------------- |
| `connect`          | `GET /_ping`, finding the daemon & the API version |
| `version`          | `GET /version`                                     |
| `imageExists`      | `GET /images/{name}/json`                          |
| `pullImage`        | `POST /images/create`, its progress stream drained |
| `createNetwork`    | `POST /networks/create`                            |
| `connectNetwork`   | `POST /networks/{id}/connect`                      |
| `removeNetwork`    | `DELETE /networks/{id}`                            |
| `listNetworks`     | `GET /networks?filters=` by label                  |
| `createContainer`  | `POST /containers/create`, see `ContainerSpec`     |
| `startContainer`   | `POST /containers/{id}/start`                      |
| `attach`           | `POST /containers/{id}/attach`, hijacked, `Attach` |
| `waitContainer`    | `POST /containers/{id}/wait`                       |
| `containerLogs`    | `GET /containers/{id}/logs`                        |
| `containerAddress` | `GET /containers/{id}/json`, its IP on a network   |
| `removeContainer`  | `DELETE /containers/{id}?force=1&v=1`              |

`ContainerSpec` & `NetworkSpec` are what doup needs to say, in Zig's terms (eg: `hardened` drops every capability,
forbids gaining privileges & mounts the root fs read-only), written as Docker's JSON by their `jsonStringify`.

### Finding the daemon

`host.resolve` does what the docker CLI does:

1. `DOCKER_HOST`: `unix:///path`, `tcp://host[:port]` (default port 2375) or `npipe:////./pipe/name`.
2. Else the current context: `DOCKER_CONTEXT`, else `currentContext` in `$DOCKER_CONFIG/config.json` (default
   `~/.docker`), whose host is in `contexts/meta/<sha256 of its name>/meta.json`, eg: Docker Desktop's `desktop-linux`.
3. Else the platform's default: `/var/run/docker.sock`, or `\\.\pipe\docker_engine` on Windows.

TLS isn't supported: a `tcp://` host with `DOCKER_TLS_VERIFY` set, or a context with TLS material, fails with
`TlsUnsupported` rather than talking to it in plain text. `ssh://` hosts fail with `InvalidHost`.

### The API version

`connect` uses the lower of `max_api_version` (1.47) & the daemon's own (the `Api-Version` header of `/_ping`), as every
newer daemon still speaks older versions. Docker Engine 29 dropped versions below 1.44, so doup works with Engine 25 to
whatever drops 1.47. The sidecar proxy needs Engine 28 anyway, see
[doup_plugin_host](../doup_plugin_host/README.md#containers).

### Memory, errors & concurrency

- A `Docker` owns its endpoint & API version, free it with `deinit`. Ids it returns are allocated with its `gpa` & owned
  by the caller, everything else with the arena given to the call.
- Errors are an `Error` code, with the details in an optional `Diagnostics`, as the other doup modules do: the action
  (eg: `create network`), the daemon's address, the HTTP status & the daemon's own `message`, eg: `failed to inspect
  image: docker answered 404: No such image: busybox`.
- Every call opens a connection of its own (with `Connection: close`), so a `Docker` may be used from many threads at
  once. A unix socket costs next to nothing to connect to.

## Layout

| File                    | Is                                                                                   |
| ----------------------- | ------------------------------------------------------------------------------------ |
| `src/root.zig`          | The public surface.                                                                  |
| `src/docker.zig`        | `Docker`, `Attach`, `ContainerSpec`, `NetworkSpec`, `splitImage`.                    |
| `src/host.zig`          | `Endpoint` & `resolve`: where the daemon is.                                         |
| `src/connection.zig`    | `Connection`: a unix socket, TCP or named pipe as a `std.Io.Reader` & `Writer`.      |
| `src/http.zig`          | Requests, & responses read with `std.http.Reader` (Content-Length, chunked, hijack). |
| `src/frames.zig`        | Docker's multiplexed stdout & stderr stream, `collect` & `LineSink`.                 |
| `src/errors.zig`        | `Error`, `Diagnostics`.                                                              |
| `tests/docker_test.zig` | Against a real daemon, see [Testing](#testing).                                      |

## Testing

```sh
task test:unit         # parsing hosts, contexts, HTTP framing, frames & the JSON of specs, no daemon needed
task test:integration  # tests/docker_test.zig against the local daemon
```

The integration tests are skipped when no daemon is reachable, or `busybox:stable` can't be pulled. They create
containers & networks labelled `dev.doup.test=doup_docker`, & remove them.

## Why it's hand-written

There's no Zig package for it that fits:

- [docker-zig](https://github.com/braycarlson/docker-zig) is the most complete (generated from Docker's OpenAPI spec,
  with the hijacked attach stream), but its `build.zig.zon` uses local path dependencies (`../json-zig`, `../yaml-zig`,
  `../bounded-zig`), so it can't be fetched without forking all four.
- [testcontainers-zig](https://github.com/dragosv/testcontainers-zig) targets Zig 0.15 (before `std.Io`), only speaks
  over a unix socket & can't attach to stdin.
- [zig-docker](https://github.com/nektro/zig-docker) is for an older Zig, & the rest are tools rather than libraries.

doup only needs about 15 endpoints, & `std.http.Reader` already does the HTTP parsing, so this is small. Should
docker-zig become fetchable it'd be worth revisiting: `Docker` is the only thing the plugin host uses.

## Differences from the Rust crate

- **No testcontainers or bollard**: `Docker` is called directly, the container's lifecycle (attach, start, collect,
  wait, remove) is the plugin host's.
- **No TLS & no `ssh://`** hosts, bollard spoke both.
- **A named pipe can't be half closed**, so on Windows `Attach.closeStdin` only flushes. The sidecar proxy is removed
  (killed) when it's done with anyway.
