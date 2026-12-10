# doup_git

The Git operations doup needs, behind one module. The rest of doup depends on this module and never on Git itself. It is
a port of the Rust [`doup-git`](https://github.com/brad-jones/doup/tree/master/projects/git) crate's `GitCli` backend:
every operation shells out to the `git` executable. See [why](#why-the-git-cli) and
[differences from the Rust crate](#differences-from-the-rust-crate).

## Usage

The module is `doup_git`, importable from every project in the workspace (see the root `build.zig`). Build a `Git` from
the outside world, then clone. That gives back a `ClonedRepo` with operations on the new clone:

```zig
const std = @import("std");
const doup_git = @import("doup_git");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // Everything git needs from the outside world. `io` must support concurrency (eg: `std.Io.Threaded`) for SSH auth.
    const git: doup_git.Git = .{ .gpa = gpa, .io = init.io, .env = init.environ_map };

    // Set to learn why something failed, render it with `{f}`.
    var diag: doup_git.Diagnostics = .init(gpa);
    defer diag.deinit();

    var repo = git.clone(.{
        .url = "https://github.com/owner/repo.git",
        .destination = "repo",
        .branch = "main",
        .depth = 1,
        .auth = .{ .https = .{ .user = "x-access-token", .pass = token } },
    }, &diag) catch |err| {
        std.log.err("{f}", .{diag});
        return err;
    };
    defer repo.deinit();

    const branches = try repo.listRemoteBranches(gpa, &diag); // like `git ls-remote --heads origin`
    defer doup_git.freeStrings(gpa, branches);
    const default = try repo.defaultBranch(gpa, &diag); // the branch origin's HEAD points at, eg: "main"
    defer gpa.free(default);
    const commits = try repo.branchCommits(gpa, "doup/foo", &diag); // like `git log origin/HEAD..origin/doup/foo`
    defer doup_git.freeCommits(gpa, commits);
    const authors = try repo.branchAuthors(gpa, "doup/foo", &diag); // their `%ae`, sorted and deduplicated
    defer doup_git.freeStrings(gpa, authors);
    const behind = try repo.branchIsBehind("doup/foo", &diag); // true when it lacks the default branch's tip
    const status = try repo.branchStatus(gpa, "doup/foo", &diag); // authors & behind together, fetching only once
    defer status.deinit(gpa);
    const heads = try repo.remoteHeads(gpa, &diag); // the default branch & every branch's tip, in one `ls-remote`
    defer heads.deinit(gpa);
    const at = try repo.branchStatusAt(gpa, "doup/foo", heads, &diag); // as above, reusing the tips in `heads`
    defer at.deinit(gpa);
    const iso = try repo.branchStatusIsolated(gpa, "doup/foo", heads, &diag); // in a throwaway repo, concurrently
    defer iso.deinit(gpa);
    try repo.deleteRemoteBranch("doup/old", &diag); // like `git push --force-with-lease origin :doup/old`
    try repo.deleteRemoteBranchAt("doup/old", vetted_tip, &diag); // as above, with the lease given

    var worktree = try repo.worktreeAdd("doup/foo", &diag); // like `git worktree add -B doup/foo <tmp> HEAD`
    // or: repo.worktreeAddAt("doup/foo", vetted_tip, &diag), with the lease given
    defer worktree.deinit();
    // ...write files under `worktree.path`...
    const id = try worktree.commit(gpa, "chore(doup): update foo", &diag); // `git add --all && git commit`
    defer gpa.free(id);
    try worktree.push(&diag); // or `pushForce`, a `--force-with-lease`
    try worktree.remove(&diag); // or just `deinit` it
    _ = behind;
}
```

`git.discoverLocal(allocator, dir, &diag)` finds a repo that's already checked out instead, like `git -C <dir> rev-parse
--show-toplevel`, returning a `LocalRepo` with its working tree's `root` and the URL of its `origin` remote. It changes
nothing. It works from a subdir or a linked worktree, fails with `NotARepo` outside a working tree (bare repos included)
and with `NoOrigin` when there's no `origin` remote. A relative local-path origin (eg: `../origin.git`) is made absolute
against the root, so it can be cloned from anywhere.

`ClonedRepo` keeps the clone's `Auth` in memory (never on disk, zeroed on `deinit`, and redacted when formatted), so
later operations reach `origin` with the same credentials.

### Memory

- `Git` is a plain value (an allocator, an `Io` & a pointer to the env), copied into everything made with it. Its `env`
  must outlive all of them.
- `ClonedRepo`, `Worktree` & `LocalRepo` own their memory, free them with `deinit`. `ClonedRepo` & `Worktree` use
  `git.gpa`; `LocalRepo` uses the allocator passed to `discoverLocal`.
- Every function that returns data takes the `allocator` to put it in, & says how to free it: `freeStrings`,
  `freeCommits`, `BranchStatus.deinit`, `RemoteHeads.deinit`, or a plain `free`. An arena works too.
- A `Worktree` holds its own copy of the clone's handle, so it may outlive the `ClonedRepo` it was made from.
- `CloneOptions`, `Identity` & `Auth` only borrow their strings; `clone` copies what it keeps.

### Errors

Everything fails with a `doup_git.Error` (`src/errors.zig`). Pass a `Diagnostics` to learn the details: `err` & a
`detail` with whichever of `url`, `branch`, `path`, `reason`, `stderr`, `term` & `cause` apply. Render it with `{f}`,
eg:

```txt
push to remote branch 'doup/foo' was rejected: fetch first
```

A URL is always redacted before it's recorded, and no detail ever holds a password, token or key. git's stderr is read
to tell failures apart (git exits 128 for nearly everything), which is why git always runs with `LC_ALL=C`. Anything
unrecognised is `CommandFailed`, with git's stderr & exit status.

### Concurrency

Every function is synchronous: it blocks until git is done. Concurrency is the caller's, through `std.Io` (`io.async`,
`std.Io.Group`, ...).

- Operations on one clone must not run concurrently (git locks its refs & index), other than `branchStatusIsolated`.
- `branchStatusIsolated` never touches the clone, so may run alongside anything, including other calls to it, eg: to vet
  many branches at once.
- Different worktrees of one clone may push concurrently, and branches may be deleted concurrently with
  `deleteRemoteBranchAt` (see the `pushes and deletes branches concurrently` test).
- SSH auth serves an ssh-agent while git runs, so needs an `Io` that supports concurrency (`std.Io.Threaded` does).
  Otherwise it fails with `SshAgent`.

### A branch's own commits

`branchFetch`, `branchCommits`, `branchAuthors`, `branchIsBehind` and `branchStatus` deal with the commits a branch has
on top of `origin`'s default branch, and work whatever state the clone is in (shallow, single-branch, branch created or
force-pushed since cloning):

- `branchFetch` fetches only those commits, without file contents: `git fetch --filter=blob:none
  --shallow-exclude=refs/heads/<default> origin +refs/heads/<branch>:refs/remotes/origin/<branch>`. This makes the clone
  a partial clone (`remote.origin.promisor`).
- `branchCommits` lists them newest first as `GitCommit`s (`id`, author name and email, `message`, `parents`,
  `isMerge()`), read from the raw commit objects (`git cat-file --batch`). `git log` would hide the parents of a commit
  on a shallow boundary, getting `parents` and `isMerge` wrong.
- A branch whose tip is the default branch's tip (including the default branch itself) has no commits: nothing is
  fetched and `branchCommits` is empty.
- A branch strictly behind the default branch (eg: merged) fails with `NoUniqueCommits`: the server refuses a
  shallow-exclude fetch that would send nothing, and over smart HTTP (eg: GitHub) the refusal is too vague to tell apart
  from other failures, so it is not turned into an empty list.
- **Merges stop the walk.** Shallow boundaries are per commit, so a merge of the default branch into the branch is a
  boundary and the commits behind it are not fetched or listed. The merge itself is listed with `isMerge()` set, so a
  caller can treat any merge as "the list may be incomplete".
- `branchIsBehind` is `false` when the branch's tip is the default branch's tip, or when one of its own commits has the
  default branch's tip as a parent (built on top of it, or merged it in). Otherwise it is `true`, including for a branch
  strictly behind the default branch, rather than failing with `NoUniqueCommits`.
- `branchStatus` returns a `BranchStatus` with both `authors` and `behind`, from a single fetch. Like `branchIsBehind`
  it never fails with `NoUniqueCommits`: such a branch has no authors and is behind.
- Each of these asks `origin` for the branch's tip before fetching. To inspect many branches, list every tip once with
  `remoteHeads` and pass it to `branchStatusAt`, which only fetches, halving the round trips to `origin`.
- `branchStatusIsolated` is `branchStatusAt`, but fetches into a throwaway repository (created with the clone's object
  format, URL and credentials, then deleted) instead of the clone. It doesn't leave a tracking ref behind to lease a
  later deletion, so pass the listed tip to `deleteRemoteBranchAt`.

### Worktrees

`worktreeAdd(branch)` checks `branch` out in a linked worktree in its own temp dir, so the clone's working tree is never
touched and each update starts clean. The branch is created, or reset if the clone already has it, at the clone's `HEAD`
(the default branch for a plain clone). It works from a shallow clone.

- `commit(allocator, message)` stages every change (`git add --all`) and commits it, returning the new commit's id. It
  fails with `NothingToCommit` when nothing changed.
- `push()` pushes the branch to the same name on `origin`, creating it if needed. It never overwrites: a
  non-fast-forward fails with `PushRejected`.
- `pushForce()` overwrites the branch with `--force-with-lease`. The lease is `origin`'s tip of the branch when the
  worktree was added (or that it did not exist then), then whatever this worktree last pushed. So a branch someone else
  pushed to or created in the meantime is never overwritten: that fails with `StaleLease`. `worktreeAddAt(branch,
  lease)` takes the lease instead of asking `origin`, eg: the tip the branch was vetted at, so a branch someone pushed
  to since it was vetted is never overwritten either.
- `remove()` is `git worktree remove --force`. Calling `deinit` without it does the same on disk: it deletes the
  worktree's `.git/worktrees/<id>` admin dir and then the worktree, so the branch can be checked out again.

Commits are made as the clone's `Identity` (`CloneOptions.identity`, default `doup[bot]
<doup[bot]@users.noreply.github.com>`) for both author and committer, are never signed, and no hooks run at any step:
`core.hooksPath` points at an empty dir, so neither the user's (eg: a global hooks path) nor the clone's run.

### Deleting branches

`deleteRemoteBranch(branch)` deletes `branch` on `origin` with a lease, so a branch someone pushed to since doup last
looked at it is never deleted:

- The lease is the tip last fetched into `refs/remotes/origin/<branch>`, eg: by `branchAuthors` when vetting the branch.
  A branch that was never fetched is leased at the tip `origin` has just before deleting it.
- A branch that moved since fails with `StaleLease` and is left alone.
- A branch that does not exist on `origin`, or that someone else deletes meanwhile, is not an error.
- `origin`'s default branch is never deleted: that fails with `DeleteDefaultBranch`.
- The clone's `refs/remotes/origin/<branch>` is deleted too, if it has one, as push only prunes it when the fetch
  refspec covers it, which a `depth` (so single-branch) clone's does not. Without one, the clone is not written to.
- `pre-push` hooks never run.

`deleteRemoteBranchAt(branch, lease)` takes the lease instead, eg: the tip the branch was vetted at, so only reaches
`origin` to push the deletion. It doesn't look up `origin`'s default branch to refuse it (most remotes refuse to delete
it themselves), but is otherwise the same.

### Update branch names

`UpdateBranch` names the branch a dependency update is pushed to, always a valid branch name of the form
`doup/<plugin>/<next|latest>/<dependency>-<hash>` (all starting with `branch_prefix`):

- `<hash>` is a short SHA-256 of the dependency's identity: the plugin's name (`doup_config.DoupRepoPlugin.name()`, a
  wasm module's file stem, or a package without its version), the dependency's name and its registry. It alone keeps
  distinct dependencies on distinct branches.
- `<plugin>` and `<dependency>` are just for humans, sanitised with git's own rules (`ref_name.sanitizePartial`, a
  byte-for-byte port of gitoxide's) and with `/` replaced, so every branch sits at the same depth and one can never be
  the "directory" of another, which git refuses.

Names are identical to the Rust crate's, so branches made by either are found by both.

```zig
const branch: doup_git.UpdateBranch = .{ .plugin = try plugin.name(arena), .dependency = "serde", .latest = true };
const name = try branch.allocName(arena); // "doup/cargo/latest/serde-4ef397e7"
```

### Remote URLs

`doup_git.remote_url` (`src/remote_url.zig`) classifies URLs the way git does (`classify`: http, ssh or other), and
helps compare them:

- `sameRepo(a, b)`: whether two URLs name the same repo whatever the transport, eg: `git@github.com:a/b.git` &
  `https://github.com/a/b`.
- `remoteLocation(allocator, url)`: the lowercased host & trimmed path (`github.com`, `a/b`) of an HTTP(S) or SSH URL.
- `redactUrl(url)`: formats a URL without its password, `std.log.info("{f}", .{doup_git.redactUrl(url)})`.

## Authentication

`Auth` mirrors the bot config's `DoupBotRepoAuth`:

- `Auth.https{ .user, .pass }`: sent as a basic auth `http.<origin>/.extraheader` through `GIT_CONFIG_*` env vars (never
  in args), so only for the remote's own origin, and never written to the clone's config. The user's credential helpers
  are cleared (`credential.helper=`, & `GCM_INTERACTIVE=never`): otherwise, when the token is refused, git would fetch
  the user's own stored credentials, fail again (the header wins), & then erase them as rejected.
- `Auth.ssh{ .key }`: the key is held by an ssh-agent served from doup's own process (`src/ssh_agent.zig`), so it never
  touches disk. Only the public key, a small `ssh_config` and the agent's socket live in an owner-only temp dir, so a
  SIGKILL leaves nothing secret behind. git runs `GIT_SSH_COMMAND="ssh -F <ssh_config> -o IdentitiesOnly=yes -i
  <key>.pub -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=no -o ControlPath=none"`, with
  `SSH_AUTH_SOCK` pointing at the agent. `-F` means neither the user's nor the system's ssh config is read, so only this
  key is ever offered (a configured `IdentityFile` would otherwise be tried too) and the user's ssh connections are
  never shared (`ControlMaster`). The flip side: ssh config such as a `Host` alias, `ProxyCommand` or `Port` doesn't
  apply, so the clone URL must be reachable as is.
  - On Windows the agent is a randomly named pipe and the command runs Windows' own OpenSSH
    (`%SystemRoot%\System32\OpenSSH\ssh.exe`), because the MSYS ssh bundled with Git for Windows cannot reach named
    pipes. The pipe is named in a small `ssh_config` beside the public key and passed with `-F`, as the MSYS shell that
    runs `GIT_SSH_COMMAND` mangles a `\\.\pipe\...` path given via the environment or arguments.
  - Ed25519, ECDSA P-256 & P-384 and RSA up to 4096 bits (`rsa-sha2-256`/`rsa-sha2-512`, never SHA-1) keys are
    supported. ECDSA P-521, DSA & security keys fail with `UnsupportedSshKey`, encrypted keys with `EncryptedSshKey`.

`Auth` must match the URL: `https` for an `http(s)://` URL and `ssh` for an SSH one, or `clone` fails with
`AuthMismatch`. Without `Auth`, the user's existing Git and SSH setup is used. git never prompts
(`GIT_TERMINAL_PROMPT=0`), so missing credentials fail with `AuthenticationFailed`.

## Requirements

At runtime: `git` on `PATH` (otherwise `GitNotInstalled`), plus `ssh` for SSH remotes (Windows' own OpenSSH on Windows).
It relies on `fetch --filter` & `--shallow-exclude`, `git worktree` and `rev-parse --show-object-format`, so needs a
modern git; it is tested with git 2.56.

## Wiring it into the rest of doup

Nothing uses this module yet. Notes for whoever wires it into `doup_core` / `doup_cli`:

- Build the `Git` from `std.process.Init` (`gpa`, `io`, `environ_map`), like `doup_config.Context`.
- `doup_config`'s `DoupBotRepoAuth` maps directly onto `Auth`: `.https => |h| .{ .https = .{ .user = h.user, .pass =
  h.pass } }`, `.ssh => |s| .{ .ssh = .{ .key = s.key.? } }` (`key` is always set once loaded, even from a `key_path`).
- There is only the git CLI, so the bot config has no `git_backend` setting (the Rust crate's `git_cli` / `grit`).
- `UpdateBranch.plugin` is `DoupRepoPlugin.name(allocator)`; this module doesn't depend on `doup_config`, so
  `doup_config` may later depend on it (eg: to share `ssh_key.zig`, which duplicates part of `doup_config`'s own key
  validation).
- `discoverLocal` is for local mode (`doup update --local`): it finds the repo the user is in & its `origin`.
- To vet many branches concurrently: `remoteHeads` once, then `branchStatusIsolated` per branch in an `std.Io.Group`,
  then `worktreeAddAt` / `deleteRemoteBranchAt` with the vetted tip as the lease.

## Why the git CLI

The Rust crate has two backends behind a strategy pattern: `GitCli` (the `git` executable) and `Grit` (an in-process Git
implementation). Zig has no in-process equivalent that does what doup needs:

- [libgit2](https://libgit2.org/) (eg: via [allyourcodebase/libgit2](https://github.com/allyourcodebase/libgit2)) has no
  `--shallow-exclude` or partial clone (`--filter=blob:none`, libgit2/libgit2#7364), even in 2.0.0-rc.1, which the
  branch inspection above is built on. Its local transport refuses shallow fetches, and its libssh2 backends that
  cross-compile (mbedTLS/WinCNG) can't do Ed25519 keys.
- [ziggit](https://github.com/hdresearch/ziggit) is GPL-2.0 (doup is MIT), targets Zig 0.15 and has no
  `--force-with-lease`.

So there is one implementation, and no strategy pattern. If an in-process backend becomes viable, the seam is
`src/git_cli.zig`: everything else builds invocations through it.

## Layout

| File                    | Is                                                                                           |
| ----------------------- | -------------------------------------------------------------------------------------------- |
| `src/root.zig`          | The public surface, re-exporting the rest.                                                   |
| `src/git.zig`           | `Git`: `clone` (& the checks done before it) and `discoverLocal`.                            |
| `src/cloned_repo.zig`   | `ClonedRepo`, `BranchStatus`, `freeStrings`: every operation on a clone.                     |
| `src/worktree.zig`      | `Worktree`: commit, push, remove.                                                            |
| `src/local_repo.zig`    | `LocalRepo`, from `discoverLocal`.                                                           |
| `src/git_cli.zig`       | Running git, building each invocation, parsing its output & classifying its failures.        |
| `src/remote_heads.zig`  | `RemoteHeads` & `RemoteTips`, parsed from `git ls-remote --symref`.                          |
| `src/commit.zig`        | `GitCommit`, parsed from a raw commit object.                                                |
| `src/clone_options.zig` | `CloneOptions`.                                                                              |
| `src/auth.zig`          | `Auth` & the basic auth header.                                                              |
| `src/identity.zig`      | `Identity`.                                                                                  |
| `src/update_branch.zig` | `UpdateBranch` & `branch_prefix`.                                                            |
| `src/ref_name.zig`      | git's branch name rules (`isValidBranch`) & gitoxide's sanitiser (`sanitizePartial`).        |
| `src/remote_url.zig`    | Classifying, comparing & redacting remote URLs.                                              |
| `src/ssh_agent.zig`     | The in-memory ssh-agent: the agent protocol over a unix socket or Windows named pipe.        |
| `src/ssh_key.zig`       | Reading OpenSSH private keys & signing with them.                                            |
| `src/tmp_dir.zig`       | Owner-only temp dirs, for worktrees, throwaway repos & the agent.                            |
| `src/errors.zig`        | `Error`, `Diagnostics`.                                                                      |
| `tests/support/`        | The `Fixture`: a bare repo served over `file://`, & helpers to inspect clones with real git. |
| `tests/*_test.zig`      | The contract tests (ported from the Rust crate's `backend_contract_tests!`), by area.        |
| `tests/github_test.zig` | Clones from GitHub over HTTPS & SSH.                                                         |

## Adding an operation

Only add operations doup actually needs:

1. Add a builder for its invocation to `src/git_cli.zig` (pure, so unit-testable), & a `Classifier` if its failures need
   telling apart.
2. Add the public function: on `Git` for operations without a repo, on `ClonedRepo` or `Worktree` otherwise. It
   validates input, starts the ssh-agent if it reaches `origin`, runs git through `git_cli.run`/`exec`, & normalises the
   result (eg: sorting). Take an `allocator` for what it returns & a `?*Diagnostics`.
3. Add contract tests to `tests/`, using the `Fixture`.

## Testing

```sh
task test:unit        # the tests in src/, one binary per file
task test:integration # tests/, against fixture repos on disk, & GitHub over the network
```

Both need `git` on `PATH`; the ssh tests also need `ssh-keygen`. Every git command the tests run is isolated from your
own git config (`GIT_CONFIG_GLOBAL` is the fixture's, `GIT_CONFIG_NOSYSTEM=1`), and fixtures live in the system's temp
dir, outside any other repo.

The SSH integration test needs a repo and a read-only deploy key for it. It is skipped locally unless both are set (eg:
in `.env`, which `task` loads), and fails in CI (`CI` set) if they are missing:

```sh
DOUP_TEST_SSH_URL=git@github.com:owner/repo.git
DOUP_TEST_SSH_KEY="-----BEGIN OPENSSH PRIVATE KEY-----..."
```

`zig build test -Dtarget=<triple>` compiles every test for another target, running those the host can (eg: Windows
binaries under WSL). The whole suite, the named pipe agent included, passes as Windows binaries run from WSL, with
pixi's (Windows) `git` & Windows' own OpenSSH.

## Dependencies

| Dependency                                   | For                                                                  |
| -------------------------------------------- | -------------------------------------------------------------------- |
| [zig-rsa](https://github.com/deatil/zig-rsa) | RSA PKCS#1 v1.5 signatures for the ssh-agent (constant time modexp). |

Everything else (Ed25519, ECDSA, SHA-2, base64, unix sockets, processes) is in Zig's std. zig-rsa's `build.zig` has no
`optimize` option, so the root `build.zig` doesn't pass it one (`deps_without_optimize`).

## Differences from the Rust crate

- **Only the git CLI**, see [why](#why-the-git-cli): no `Git` enum, `GitBackend` trait or `Grit` backend. The contract
  tests are plain tests against the one implementation.
- **Synchronous, with `std.Io`**: functions block rather than being `async` on tokio. Concurrency is the caller's,
  through `std.Io`, and `Git` carries the `Io` & env, as Zig has neither a global runtime nor a global environment.
- **Errors are an error set plus `Diagnostics`**, rather than a `GitError` enum with payloads. `GitError::Io` &
  `GitError::Join` are `FileSystem` & gone; `NonZeroU32` depth is a `u32`, so 0 is refused with `InvalidDepth`.
- **Explicit memory**: results are allocated with the allocator passed in & freed by the caller; handles have `deinit`.
  `Worktree.deinit` is Rust's `Drop`, and a `Worktree` copies the clone's handle as Rust's clones it.
- **Builders are struct literals**: `CloneOptions` is a struct with defaults rather than `with_*` builders, & `Identity`
  is a struct with `init` (which validates) & `default`.
- **Commit text is kept as stored**, not converted lossily to UTF-8.
- **`UpdateBranch` takes the plugin's name** rather than a `DoupRepoPlugin` & `Dependency`, so this module doesn't
  depend on `doup_config` or [doup_plugin_host](../doup_plugin_host/README.md). Its names are byte-for-byte the same.
- **git runs with `LC_ALL=C`**, so failures are classified the same whatever the user's locale.
- **On unix, `SSH_AUTH_SOCK` is set in git's env** rather than inlined in `GIT_SSH_COMMAND` (which grit needed), so
  `GIT_SSH_VARIANT` isn't needed either.
- **SSH & HTTPS auth are stricter**: ssh reads only doup's own `ssh_config` (`-F`) on every platform & never shares a
  connection, and HTTPS auth clears the user's credential helpers, so the user's own keys & credentials are never used
  (or, for credential helpers, erased) when `Auth` is given.
- **ECDSA P-521 keys are refused**, as Zig's std has no P-521.
