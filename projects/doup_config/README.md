# doup_config

Loads, validates and saves doup's config files. The rest of doup reads config through this module and never parses the
files itself. It is a port of the Rust [`doup-config`](https://github.com/brad-jones/doup/tree/master/projects/config)
crate, see [differences from the Rust crate](#differences-from-the-rust-crate).

| Type                 | File           | File names                                    | Env prefix  | Schema                                               |
| -------------------- | -------------- | --------------------------------------------- | ----------- | ---------------------------------------------------- |
| `DoupBotConfigFile`  | `src/bot.zig`  | `doupbot.json`, `doupbot.yaml`, `doupbot.yml` | `DOUP_BOT`  | [`bot.schema.json`](./src/schemas/bot.schema.json)   |
| `DoupRepoConfigFile` | `src/repo.zig` | `doup.json`, `doup.yaml`, `doup.yml`          | `DOUP_REPO` | [`repo.schema.json`](./src/schemas/repo.schema.json) |

- The **bot config** sets up the bot itself: which repos to update, how to authenticate to each and how much work to do
  at once.
- The **repo config** sits at the root of each repo being updated: which platform plugin to open pull requests with, and
  which ecosystem plugins to update dependencies with.
- The **lock file** (`doup.lock`, `src/lock.zig`) sits next to the repo config & pins every package plugin to an exact
  version & content digest, see [below](#the-lock-file).

## Usage

The module is `doup_config`, importable from every project in the workspace (see the root `build.zig`).

```zig
const std = @import("std");
const doup_config = @import("doup_config");
const DoupBotConfigFile = doup_config.DoupBotConfigFile;
const DoupRepoConfigFile = doup_config.DoupRepoConfigFile;

pub fn main(init: std.process.Init) !void {
    // Set to learn why something failed, render it with `{f}`.
    var diag: doup_config.Diagnostics = .init(init.gpa);
    defer diag.deinit();

    // Everything takes the outside world as a `Context`, the env included, so tests can use a map of their own.
    const ctx: doup_config.Context = .{ .gpa = init.gpa, .io = init.io, .env = init.environ_map, .diagnostics = &diag };

    // Find doupbot.{json,yaml,yml} in the current dir or a parent, then apply DOUP_BOT_* env vars over it.
    const loaded_bot = DoupBotConfigFile.load(ctx, .{}) catch |err| {
        std.log.err("{f}", .{diag});
        return err;
    };
    defer loaded_bot.deinit();
    const bot = loaded_bot.merged.value;

    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (bot.repos, 0..) |repo, index| {
        const dir = try clone(repo.origin, repo.auth); // ...clone the repo somewhere...

        // Find doup.{json,yaml,yml} in `dir` or a parent up to the repo root, then apply DOUP_REPO_* & DOUP_REPO_<index>_*
        // env vars over it. Its `${env:...}` references may only name the vars the bot config's `repo_env` allows.
        const loaded = try DoupRepoConfigFile.load(ctx, .{
            .start_dir = dir,
            .env_scope = try DoupRepoConfigFile.repoEnvScope(arena, index),
            .env_policy = bot.repo_env.policy(),
        });
        defer loaded.deinit();

        var plugins = loaded.merged.value.plugins();
        while (plugins.next()) |plugin| {
            // What's needed to run the plugin behind doup's proxy, see "Secrets & the network".
            const resolved = try doup_config.resolvePlugin(arena, init.io, plugin.*, .fromBot(bot), &diag);
            // ...
        }
    }
}
```

`load` returns a `Loaded(T)` with two copies, or views, of the config:

- `merged`: the resolved view (`View.resolved`). The file with env overrides applied,
  [env var references](#env-var-references) resolved and config wide defaults applied (the repo config's top-level
  `with`, the bot config's top-level `auth`). Use this to read config. It has no `source`, so `save()` fails with
  `error.NoSource`, and env overrides & resolved references (which may hold secrets) never end up in the file.
- `file`: the literal view (`View.literal`). Exactly what is in the file, `${env:...}` references and all, or `null`
  when no file was found. Use this to change and `save()` the config, back to the path it was loaded from.

With no file, `merged` is built from the env alone. Either way it is validated against the schema as a whole.

`DoupBotConfigFile.loadOrDefault` is the same, except that a missing file with no `DOUP_BOT_REPOS__*` env vars gives a
config with no repos rather than a schema error. Local mode (`doup update --local`) uses it, as it needs no repos but
still honours the rest of the bot config, eg: `DOUP_BOT_CONCURRENCY__REPOS`.

### Memory

Every config is an `Owned(T)`: the value & the arena that owns all of its memory, much like `std.json.Parsed`. Free it
with `deinit()` (`Loaded(T).deinit()` frees both views). Strings in a config point into its arena, so copy anything that
must outlive it. Functions that return something the caller frees (`locateFile`, `toJson`, `toYaml`, ...) take an
allocator, or use `ctx.gpa`, & say so.

### The rest of the API

Both config types get every function of `ConfigFile(T)` (`src/file.zig`), which does each step on its own:

| Function                              | Does                                                                                         |
| ------------------------------------- | -------------------------------------------------------------------------------------------- |
| `locateFile(ctx, start_dir)`          | Walks up from `start_dir` (default: current dir) to the first of `default_names`, see below. |
| `fromFile(ctx, path)` / `toFile(...)` | Reads or writes JSON or YAML, chosen by the extension (`.json`, `.yaml`, `.yml`).            |
| `fromJson` / `fromYaml`               | Parses, validates and hydrates a string, giving the literal view.                            |
| `toJson` / `toYaml`                   | Serializes back to a string.                                                                 |
| `fromEnv(ctx, env_scope)`             | Builds a config from env vars alone, giving the resolved view.                               |
| `owned.save(ctx)`                     | Writes back to where `fromFile` read it from, keeping a YAML file's comments, see below.     |
| `loadWithEnv` / `resolved`            | Building blocks for loaders of their own, eg: `loadOrDefault`.                               |

Every config round trips: `$schema` is kept if the file has one, values with their defaults are left out, and an SSH key
given as a `key_path` is written back as the path, not the key.

`save()` edits a YAML file in place with [yayl](https://github.com/npmonster/yayl) (`src/yaml.zig`, `patch`): only the
values that changed are rewritten, so comments, blank lines, quoting & key order survive. The edited file must read back
exactly as `toYaml` would have it, otherwise (or for a JSON file) it's rewritten whole, like `toFile`.

### Finding the file

`locateFile` looks in `start_dir`, then each parent in turn, and returns the first file it finds. The nearest dir wins,
and within a dir `.json` beats `.yaml`, which beats `.yml`. The repo config (`stop_at_git_root`) searches no higher than
the first dir containing `.git`, so a repo without a config never picks one up from outside it, eg: from `/tmp` above a
clone. The bot config searches all the way up.

### Validation

Every way of building a config goes through the same steps:

1. For the resolved view only, `${env:...}` references are resolved, see [below](#env-var-references). The literal view
   only checks they are well formed.
2. The raw `std.json.Value` is validated against the type's JSON schema with
   [zig-jsonschema](https://github.com/whiskeytuesday/zig-jsonschema) (`src/schema.zig`). The schemas are embedded with
   `@embedFile`, so `src/schemas/` is not needed at runtime.
3. It is deserialized with `std.json` (`parseFromValueLeaky`), types customising it with `jsonParseFromValue`.
4. `hydrate(file.Hydrate)` runs, for checks the schema can't express. `base_dir` is the config file's dir, if there is
   one, for resolving relative paths. For the bot config this reads every `key_path` into `key` and checks each SSH key
   is an OpenSSH private key (`src/ssh_key.zig`) that is not passphrase protected, & checks every network rule. In the
   literal view a key, `key_path` or rule that uses `${env:...}` is skipped, as it is only known once resolved.
5. For the resolved view only, `applyDefaults()` fills values in from config wide defaults: the repo config's top-level
   `with` and the bot config's top-level `auth`.

## The bot config

```yaml
$schema: https://raw.githubusercontent.com/brad-jones/doup-zig/refs/heads/master/projects/doup_config/src/schemas/bot.schema.json
concurrency: # optional, as is every limit in it
  repos: 4 # repos updated at once
  plugin_calls: 8 # plugin calls (version lookups, release notes, pull request changes) in flight at once, per repo
  apply_updates: 2 # dependency updates applied at once across every repo, these may run containers
  git_operations: 4 # git operations reaching a repo's remote at once (fetches, pushes, branch deletions), per repo
auth: # optional, used by every repo without an `auth` of its own
  https: # for repos with an https:// or http:// origin
    user: x-access-token
    pass: ${env:GITHUB_TOKEN}
  ssh: # for every other repo
    key_path: /path/to/id_ed25519
repo_env: [SOME_VAR] # env vars each repo's doup.yaml may reference; optional, defaults to none, or `allow_any`
secrets: # optional, secrets plugins may use as `${secret:NAME}` but never see
  github_token:
    value: ${env:GITHUB_TOKEN}
    hosts: [api.github.com, github.com, "*.githubusercontent.com"] # the only places it's ever sent
  jfrog: # minted by the proxy from a GitHub Actions OIDC ID token, needs `id-token: write`
    oidc: { provider: jfrog, url: https://acme.jfrog.io, provider_name: github }
    hosts: [acme.jfrog.io]
network: # optional
  allow: [
    api.github.com,
    "*.githubusercontent.com",
  ] # no plugin may reach anything else, on top of its own `network.allow`
  deny: [169.254.169.254] # no plugin may ever reach these, added to every plugin's `network.deny`
proxy: # optional
  disabled: false # `true` turns the proxy off: plugins get the real secrets & no network rule is enforced
  cache: { max_size: 1073741824, max_entry_size: 104857600 } # the defaults, or `false` to turn it off
  image: ghcr.io/brad-jones/doup/proxy:1.2.3 # defaults to the proxy image of this doup's version
repos:
  # No auth: uses the top-level `auth.https` if given, otherwise the existing Git and SSH setup.
  - origin: https://github.com/owner/repo.git

  # An https:// or http:// origin takes a username and password (eg: a token).
  - origin: https://github.com/owner/repo.git
    auth:
      user: x-access-token
      pass: ghp_...

  # Any other origin (ssh:// or user@host:path) takes a private key, inline or as a path.
  - origin: git@github.com:owner/repo.git
    auth:
      key: |
        -----BEGIN OPENSSH PRIVATE KEY-----
        ...
        -----END OPENSSH PRIVATE KEY-----
  - origin: ssh://git@github.com/owner/repo.git
    auth:
      key_path: /path/to/id_ed25519
```

- `repos` must have at least one repo.
- `auth` must match the origin: `user` + `pass` for HTTP(S), and exactly one of `key` or `key_path` otherwise. As JSON
  it is untagged, so `DoupBotRepoAuth` is `.https` when it has a `user` or `pass` & `.ssh` otherwise.
- The top-level `auth` is shared: in the resolved view, every repo without an `auth` of its own gets a copy of
  `auth.https` if its origin is `http(s)://`, otherwise of `auth.ssh` (when given), see `DoupBotAuth.forOrigin`. A
  repo's own `auth` always replaces it whole, the two are never merged. `doup update --local` also uses it for the local
  repo's origin when that is none of `repos`.
- `repo_env` lists the env vars that the doup config of each repo may [reference](#env-var-references), as anyone who
  can commit to a repo can write its config, while the bot's env may hold every repo's secrets. It defaults to none.
  `allow_any` allows every var, accepting that risk. Set it from the env with eg: `DOUP_BOT_REPO_ENV__0=GITHUB_TOKEN` or
  `DOUP_BOT_REPO_ENV=allow_any`. Pass `bot.repo_env.policy()` as a repo config's `env_policy` to enforce it. `doup
  update --local` ignores it, as the config is the user's own checkout.
- SSH keys must be OpenSSH private keys (`-----BEGIN OPENSSH PRIVATE KEY-----`) without a passphrase. Ed25519, RSA,
  ECDSA, DSA & security key (`sk-*`) keys are recognised.
- A relative `key_path` (from the file or the env) is looked for next to the config file first, then in the current dir.
  With no config file, or from `fromJson`/`fromYaml`/`fromEnv`, only the current dir is used. A key found in neither
  fails with `error.SshKeyNotFound`, the diagnostics listing where it looked.
- After loading, the `key` of an `SshAuth` is always set, with `key_path` also set, exactly as written, if that is where
  it came from.
- Every `concurrency` limit must be 1 or more. As env values are strings, a string of digits is also accepted, eg:
  `DOUP_BOT_CONCURRENCY__REPOS=1`.
- `secrets` are what plugins use instead of env vars, see [secrets & the network](#secrets--the-network). Names are
  snake_case, eg: `DOUP_BOT_SECRETS__GITHUB_TOKEN__VALUE='${env:GITHUB_TOKEN}'` &
  `DOUP_BOT_SECRETS__GITHUB_TOKEN__HOSTS__0=api.github.com`. Each is a `BotSecret`: a `value` or an `oidc` credential
  (`azure`, `jfrog`, `aws`, `cloudsmith` or `gcp`, see the schema), & at least one of `hosts`.
- `network.allow`, `network.deny`, & every secret's `hosts`, are [network rules](../doup_proxy/README.md#rules), checked
  when the config is loaded (a rule using `${env:...}` only in the resolved view), failing with
  `error.InvalidNetworkRule`.
- `proxy.cache` (a `ProxyCache`) is the response cache shared by every plugin & every run, in `$DOUP_CACHE_DIR/proxy`.
  It takes `true`/`false` (or `"true"`/`"false"` from the env) or its limits in bytes.
- `proxy.disabled` (default `false`, `DOUP_BOT_PROXY__DISABLED=true` from the env) turns the proxy off, see
  [disabling the proxy](#disabling-the-proxy). `proxy.cache` & `proxy.image` are then ignored.

## The repo config

```yaml
$schema: https://raw.githubusercontent.com/brad-jones/doup-zig/refs/heads/master/projects/doup_config/src/schemas/repo.schema.json
with: # optional, shared by every plugin
  github_token: ${secret:github_token} # the plugin only ever sees a placeholder
platform:
  use: doup:platform-plugin-github@^0.1.0
  with:
    any: plugin specific config
  network: # optional, every public destination by default
    allow: [api.github.com]
ecosystems:
  - use: doup:ecosystem-plugin-cargo@^0.1.0
  - use: acme:ecosystem-plugin-npm@^1
    registry: ghcr.io/acme
    network: { deny: [evil.example.com], cache: false }
  - use: ./plugins/npm.wasm
    with:
      any: plugin specific config
    network: false # no network at all
```

Exactly one `platform` and at least one ecosystem must be given. Each plugin is a `DoupRepoPlugin`:

- `use` is a wkg package reference (`namespace:package` with an optional `@version`), or a path to a `.wasm` module.
  Anything ending in `.wasm` is a path. `DoupRepoPlugin.reference()` parses it into a `PluginRef`: a `.module` path, or
  a `.package` `PackageSpec` whose `requirement` is a semver range with **npm semantics** (via
  [zig-semver](https://github.com/thelastbackspace/zig-semver)): `@0.1.0` means exactly `0.1.0`, `@^0.1.0` any
  compatible version, `@~0.1` any patch, no version any version at all (`*`). `PackageSpec.range()` parses it to test
  versions against.
- `registry` optionally overrides where a package is downloaded from, & is rejected alongside a `.wasm` path:
  `host/prefix` is an OCI registry (`ghcr.io/acme` → `ghcr.io/acme/<namespace>/<package>:<version>`), a bare `host` a
  wasm-pkg registry whose metadata is discovered. Without it, the `doup` namespace maps to `ghcr.io/brad-jones` & any
  other namespace to the user's wkg config.
- `with` is an optional, untyped object (`repo.With`, a `std.json.ArrayHashMap(std.json.Value)`) handed to the plugin as
  JSON. The plugin validates it itself. Its strings may reference the bot config's secrets as `${secret:NAME}`, see
  [secrets & the network](#secrets--the-network).
- `network` is where the plugin, & every container it runs, may reach (a `PluginNetwork`): `false` for nothing, or
  `allow` & `deny` lists of [network rules](../doup_proxy/README.md#rules) & whether it may use the response `cache`
  (default `true`). By default it may reach every public destination.
- The top-level `with` is shared by every plugin: in the resolved view it is merged into the `with` of the platform &
  every ecosystem. The merge is shallow, a plugin's own key replaces the shared one whole, even when both are objects.
  Plugins ignore keys they don't know, so a value needed by several plugins (eg: `github_token`) can be given once.
- `DoupRepoPlugin.name()` is a short, version independent name: the module's file stem (`./a/npm.wasm` → `npm`) or the
  package without its version (`doup:cargo@^1` → `doup-cargo`), official plugins losing their
  `doup-ecosystem-plugin-`/`doup-platform-plugin-` prefix (`doup:ecosystem-plugin-cargo` → `cargo`). It identifies the
  plugin's update branches, so switching a plugin from a path to a package (or back) makes doup treat it as a different
  plugin.
- `config.plugins()` iterates the platform then every ecosystem.

### Secrets & the network

Every request a plugin makes, & every container it runs, goes through doup's proxy, see
[doup_proxy](../doup_proxy/README.md). `resolvePlugin` (`src/resolve.zig`) turns a plugin of the resolved view into a
`ResolvedPlugin`, what's needed to run it behind the proxy, allocated with the arena it is given:

- Every `${secret:NAME}` in its `with` is replaced by a placeholder, `doup_` & 40 random hex chars, fresh for every call
  & shared by every reference to the same secret. The secrets referenced (`ResolvedPlugin.secrets`, `SessionSecret`s) go
  to the proxy, which swaps their placeholders for the real values only in the headers of requests to their `hosts`,
  refusing requests that carry them anywhere else. The plugin never sees a secret. `NAME` must match `[a-z][a-z0-9_]*` &
  `$${secret:` gives a literal `${secret:`.
- A secret the bot config doesn't have fails with `error.UnknownSecret`, & a plugin with `network: false` that
  references any with `error.SecretsNeedNetwork`.
- Its network (`NetworkAccess.proxied`) defaults to every public destination with the cache on. The bot config's
  `network.deny` is always added to its `deny`, & the bot config's `network.allow` (when not empty) is kept apart as
  `bot_allow`, a ceiling its own `allow` can't widen: a destination must match both.

`ResolveContext.fromBot(bot)` borrows what's needed from the (resolved) bot config.

#### Disabling the proxy

A bot admin who trusts every plugin can set `proxy.disabled: true`, which makes `ResolveContext.proxy_disabled` true &
`resolvePlugin` give a plugin `NetworkAccess.direct` rather than `NetworkAccess.proxied`:

- Each `${secret:NAME}` is replaced by the secret's real value, so the plugin sees it & the secret's `hosts` aren't
  enforced. There are no placeholders & `ResolvedPlugin.secrets` is empty.
- `network.allow`, `network.deny` & a plugin's own `network` rules are not enforced, nothing is cached & the containers
  a plugin runs reach the network directly.
- A secret minted with OIDC fails with `error.OidcNeedsProxy`, as only the proxy can mint it.
- A plugin's `network: false` still means no network at all.

doup should log a warning when it starts with the proxy disabled.

Secret references are never resolved by loading the config: both views keep them as written, so fingerprints, which hash
the literal view, never change when a secret is rotated. The value of an env var is escaped (`${secret:` becomes
`$${secret:`) as it's inserted into a repo config, so an env var can never smuggle in a secret reference. Only the repo
config takes them (`secret_refs`), anything looking like one in the bot config is just text.

## The lock file

`DoupLockFile` (`src/lock.zig`) is `doup.lock`, written by `doup lock` next to the repo config
(`DoupRepoConfigFile.lockPath(allocator, loaded.file.?.source)`) & meant to be committed. `doup update` only ever runs
the exact package versions it pins, failing a repo whose package plugin isn't in it. Its TOML mirrors wkg's `wkg.lock`
(v1), plus each package's `size`, which lets downloads show their progress:

```toml
# This file is automatically generated by `doup lock`.
# It is not intended for manual editing.
version = 1

[[packages]]
name = "doup:platform-plugin-github"

[[packages.versions]]
requirement = "^0.1.0"
version = "0.1.0"
digest = "sha256:91ab6f3239a5b525b7d3ddca670f4cdabc0863ad1258041845774ee1b35c7425"
size = 1416040
```

```zig
var lock = (try DoupLockFile.load(gpa, io, lock_path, &diag)) orelse DoupLockFile.init(gpa);
defer lock.deinit();
const spec = (try plugin.reference(gpa, &diag)).package;
if (try lock.find(spec)) |locked| {
    // ...download locked.version, checking locked.digest...
}
try lock.insert(spec, .{ .requirement = spec.requirement, .version = "0.1.0", .digest = "sha256:...", .size = 1416040 });
try lock.write(io, lock_path, &diag);
```

- An entry matches a plugin by its package name, its `registry` (as written) & its version requirement, compared by
  canonical form (`^1` & `^1.0.0` are the same), so editing either in the config makes the entry stale.
- Packages are kept sorted, so an unchanged lock serializes identically, & it's written atomically.
- `load` returns `null` for a missing file & a `version` other than `1` fails with `error.UnsupportedLockVersion`.
- It is parsed with [zig-toml](https://github.com/sam701/zig-toml) but written by hand (`toToml`), as zig-toml can't
  write arrays of tables from slices & sorts keys.

## Environment variables

Any value can be set or overridden with an env var named `<ENV_PREFIX>_<PATH>`. `<PATH>` is the value's path in the
config, upper-cased, with `__` between its segments and array indexes as numbers, the same as .NET's configuration (see
`src/env.zig`):

```sh
DOUP_BOT_AUTH__HTTPS__PASS=ghp_...                           # auth.https.pass, shared by every https repo
DOUP_BOT_REPOS__0__ORIGIN=https://github.com/owner/repo.git  # repos[0].origin
DOUP_BOT_REPOS__0__AUTH__PASS=ghp_...                        # repos[0].auth.pass
DOUP_BOT_REPOS__0__AUTH__KEY_PATH=./id_ed25519               # repos[0].auth.key_path
DOUP_REPO_PLATFORM__USE=doup:github@^1                       # platform.use
DOUP_REPO_WITH__GITHUB_TOKEN=ghp_...                         # with.github_token, shared by every plugin
DOUP_REPO_ECOSYSTEMS__0__WITH__GITHUB_TOKEN=ghp_...          # ecosystems[0].with.github_token
```

- A single `_` is always part of a key, at any depth. Only `__` goes a level deeper.
- Env values are merged over the file: objects by key and arrays by index, so a var can override one field of an
  existing item or add a new item.
- A segment that is empty, or starts or ends with `_`, fails with `error.InvalidEnvVar`, eg: `DOUP_BOT__X`,
  `DOUP_BOT_X___Y` or `DOUP_BOT_X__`. The diagnostics name the var but never its value.
- Values are always strings and keys are always lowercased, so keys with capitals can't be set from the env. Numeric &
  boolean settings (eg: `concurrency.repos`, `proxy.disabled`) accept strings for this reason.
- The schemas reject keys they don't know (other than in `with` config), so a typo, or any other var that shares the
  prefix (eg: `DOUP_BOT_LOG`), fails validation rather than being ignored.

### Per-repo overrides

`load` and `fromEnv` take an optional `env_scope` that is layered over `env_prefix`. doup passes
`DoupRepoConfigFile.repoEnvScope(allocator, index)` (eg: `DOUP_REPO_0`) when loading the repo config of the bot's
`repos[index]`, so one repo can be configured differently from the rest:

```sh
DOUP_REPO_PLATFORM__USE=doup:gitlab@^2     # every repo
DOUP_REPO_0_PLATFORM__USE=doup:github@^1   # just repos[0], wins over the above
```

Like the prefix, the scope is followed by a single `_`. Vars that look like a scope (`DOUP_REPO_<n>_...`) are only ever
read as one, never as part of the `DOUP_REPO` layer, as no top-level key is a number.

## Env var references

String values may reference env vars, so a secret can come from the env without its own `DOUP_*` var (see
`src/interpolate.zig`):

```yaml
with:
  github_token: ${env:GITHUB_TOKEN} # GITHUB_TOKEN must be set
  api_url: ${env:GITHUB_API_URL:-https://api.github.com} # the default is used when unset or empty
  note: costs $${env:CASH} # a literal `${env:CASH}`
```

- `${env:NAME}` is replaced by the value of `NAME`, which must match `[A-Za-z_][A-Za-z0-9_]*`. An unset var fails with
  `error.UnsetEnvVar`, the diagnostics naming the var & the JSON pointer of the value, eg: `/with/github_token`.
- `${env:NAME:-default}` falls back to `default` when `NAME` is unset or empty, as in a POSIX shell. The default is
  taken literally & ends at the first `}`.
- `$${env:` gives a literal `${env:`. Anything else starting with `${` (eg: `${{ secrets.X }}`, `${FOO}`) is left as it
  is, while a malformed `${env:...}` fails with `error.InvalidInterpolation`, which never includes the value.
- References may appear anywhere in a string, any number of times, and in values set by env vars too, eg:
  `DOUP_BOT_AUTH__HTTPS__PASS='${env:GITHUB_TOKEN}'`. They are resolved in one pass, so a var's value is never itself
  scanned for references. Only values are resolved, never keys.
- They are only resolved in the resolved view (`merged`, `fromEnv`). The literal view (`file`, `fromFile`, `fromJson`,
  `fromYaml`) keeps them as written, so saving a config never writes a secret into it.
- Prefer [secrets](#secrets--the-network) for anything a plugin uses to authenticate: a value resolved from an env var
  is handed to the plugin as is.
- A repo's config in bot mode may only reference the vars its bot config's `repo_env` allows, via
  `LoadOptions.env_policy` (an `EnvPolicy`, eg: `bot.repo_env.policy()`). A var that is not allowed is never read: a
  reference to it uses its default if it has one, otherwise it fails with `error.EnvVarNotAllowed`. The bot config, & a
  repo config in local mode, may reference any var (`EnvPolicy.allow_any`, the default).
- Because the literal view must still match the schema, references only work where the schema allows them: any free form
  string (every `with` value, `user`, `pass`, `key_path`, the path of an `origin`) & an SSH `key`. A plugin's `use` &
  `registry` (pinned by `doup lock`), `concurrency` & the scheme of an `origin` (which picks the kind of auth) must be
  written literally; use their `DOUP_*` env vars to set them from the env instead.

## Errors

Everything fails with a `doup_config.Error` (`src/errors.zig`). Pass a `Diagnostics` (in `Context.diagnostics`, or as
the `diag` argument) to learn the details: `err`, `file` (the config or lock file being read, if any) & a `detail`
union, eg: the env var & JSON pointer of an `UnsetEnvVar`. Render it with `{f}`, eg:

```txt
invalid file '/repo/doup.yaml': env var 'GITHUB_TOKEN' is not set, it is referenced by the config at '/with/github_token' (use `${env:GITHUB_TOKEN:-default}` to make it optional)
```

A `SchemaViolation` names where the violation is, as a JSON pointer, but never the offending value, which may be a
secret. No detail ever holds a config value.

## Layout

| File                  | Is                                                                                             |
| --------------------- | ---------------------------------------------------------------------------------------------- |
| `src/root.zig`        | The public surface, re-exporting the rest.                                                     |
| `src/file.zig`        | `ConfigFile(T)`, `Owned`, `Loaded`, `Context`: finding, reading, merging, validating & saving. |
| `src/bot.zig`         | `DoupBotConfigFile` & its parts.                                                               |
| `src/repo.zig`        | `DoupRepoConfigFile`, `DoupRepoPlugin`, `PluginRef`, `PackageSpec`.                            |
| `src/lock.zig`        | `DoupLockFile`.                                                                                |
| `src/network.zig`     | `BotSecret`, `BotNetwork`, `ProxyConfig`, `ProxyCache`, `PluginNetwork`, `NetworkRules`.       |
| `src/resolve.zig`     | `resolvePlugin` & what it returns.                                                             |
| `src/env.zig`         | Env vars → a nested `std.json.Value`, & merging values.                                        |
| `src/interpolate.zig` | `${env:...}` & `${secret:...}` references, `EnvPolicy`.                                        |
| `src/schema.zig`      | JSON schema validation.                                                                        |
| `src/yaml.zig`        | YAML ⇄ `std.json.Value`, & `patch`, which keeps a YAML file's comments when saving.            |
| `src/ssh_key.zig`     | OpenSSH private key validation.                                                                |
| `src/errors.zig`      | `Error`, `Diagnostics`.                                                                        |
| `src/test_util.zig`   | Temp dirs & env maps for the unit tests.                                                       |
| `src/schemas/`        | The JSON schemas, the source of truth for editors & validation.                                |
| `tests/load_test.zig` | Integration test: the whole flow, as above, through the public module only.                    |

## Adding a field

1. Add it to the schema in [`src/schemas/`](./src/schemas/), which is the source of truth for editors and for
   validation. Patterns are run by [mvzr](https://github.com/mnemnion/mvzr), a small regex engine: no `\w` inside a
   character set, at most 64 operations per pattern & limited backtracking, so prefer `anyOf`/`allOf` of simple patterns
   over one complex one, & test that it accepts & rejects what it should.
2. Add the matching field to the Zig type, keeping its shape the same as the schema's. If its JSON isn't what `std.json`
   does by default (eg: it is untagged, or takes a string from the env), give its type `jsonParseFromValue` (&
   `jsonParse`, delegating to it) & `jsonStringify`. Leave out values that have their default in the parent's
   `jsonStringify`.
3. If it needs checks the schema can't express, or to load something it refers to, do that in `hydrate()`, leaving
   values that use `${env:...}` alone in the literal view. If it is a default for other values, apply it in
   `applyDefaults()`.
4. Add tests, including that it round trips.

## Testing

```sh
task test:unit        # the tests in src/, one binary per file
task test:integration # tests/
```

Tests use `src/test_util.zig` for temp dirs (with absolute paths) & env maps, so never depend on the real env.

## Dependencies

| Dependency                                                         | For                                                      |
| ------------------------------------------------------------------ | -------------------------------------------------------- |
| [zig-jsonschema](https://github.com/whiskeytuesday/zig-jsonschema) | JSON schema validation.                                  |
| [yayl](https://github.com/npmonster/yayl)                          | YAML, & editing a YAML file without losing its comments. |
| [zig-toml](https://github.com/sam701/zig-toml)                     | Reading the lock file.                                   |
| [zig-semver](https://github.com/thelastbackspace/zig-semver)       | Version requirements.                                    |
| [doup_proxy](../doup_proxy/README.md)                              | Network rules & the types shared with the proxy.         |

yayl is pinned to [brad-jones/yayl](https://github.com/brad-jones/yayl/tree/zig-0.17), a fork with the changes needed
for Zig 0.17.1, until [npmonster/yayl#21](https://github.com/npmonster/yayl/pull/21) is released.

## Differences from the Rust crate

- **There is no `git_backend`**: [doup_git](../doup_git/README.md) only uses the git CLI (no `grit`), so the setting (&
  `DOUP_BOT_GIT_BACKEND`) is gone. A bot config that still sets it fails its schema, like any unknown key.
- **Version requirements have npm semantics**, not cargo's: `doup:cargo@0.1.0` means exactly `0.1.0`, write `@^0.1.0`
  for any compatible version. `PackageSpec.requirement` is the range as written.
- **The env is passed in** (`Context.env`), as Zig has no global environment, rather than read from the process. So
  there is no `load_with_env`/`Vars` split for tests, which just pass a map of their own. `load_allowing` is `load` with
  `LoadOptions.env_policy`.
- **Errors are an error set plus `Diagnostics`**, rather than a `ConfigError` enum with payloads & a source chain.
  `ConfigError::File` is `Diagnostics.file`.
- **Memory is owned by arenas**: `Owned(T)` & `Loaded(T)`, freed with `deinit`. A config's `source` is on its `Owned(T)`
  rather than a hidden field of the config, so `lockPath` takes it as an argument.
- **The `ConfigFile` trait is a comptime generic**, `ConfigFile(T)`, whose functions each config type re-exports.
- `repo_env_prefix` is `repoEnvScope`, `secrets` keep the order they are written in (not sorted), & `Concurrency` limits
  are `usize`s that the schema keeps at 1 or more (not `NonZeroUsize`).
