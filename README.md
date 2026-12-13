<h1 align="center">
  <a href="#behind-the-name" title="Behind the name">
    <img src="docs/ryoiki.svg" alt="Ryoiki" width="100%">
  </a>
  <br>
  A domain for every&nbsp;workspace
</h1>

<p align="center">
  <strong>Ryoiki</strong> is a macOS CLI that gives each Jujutsu workspace or Git worktree
  its own Linux&nbsp;container.<br>
  Two agents can run the same app on <code>localhost:4000</code> with separate test databases.
</p>

<p align="center">
  <a href="#developing-ryoiki">Build from source</a> ·
  <a href="#start-and-stop-a-workspace-container">Start a container</a> ·
  <a href="#project-configuration">Configuration</a> ·
  <a href="docs/architecture.md">Architecture</a> ·
  <a href="#behind-the-name">Behind the name</a>
</p>

> [!NOTE]
> Ryoiki is in early development. Use `ryoiki status` to identify the working
> copy, `ryoiki up` and `ryoiki stop` to manage its container, and `ryoiki exec --`
> to run commands inside it. Named tasks, hooks, service startup and
> readiness checks are still planned.

## Identify the current workspace

Run `ryoiki status` anywhere in a [Jujutsu (`jj`) workspace][jj] or
[Git worktree][git]. It finds the nearest checkout and prints its absolute
path. If jj and Git manage the same checkout, Ryoiki uses jj and includes
the workspace name.

```console
$ ryoiki status
Root: /work/fix-login
Provider: jj
Workspace: fix-login
```

A Git worktree has its own root, even when it shares a commit with another
worktree or has a detached HEAD.

```console
$ ryoiki status
Root: /work/add-index
Provider: git
```

The command uses the selected provider's CLI on your `PATH`. It leaves your
working copy unchanged and needs no `ryoiki.toml` or container service.
Outside a working copy it prints an error to stderr and exits with code 1.
If the selected provider fails, Ryoiki reports the failure and exits with
code 1 without switching to another checkout or provider.

## One repository, two agents

Imagine one agent testing a database migration while another fixes a login bug.
Separate working copies keep their source files apart. But if both agents start
the app on port `4000`, the second server fails to start. If they share a test
database, a reset by one agent can break the other’s tests.

Ryoiki pairs each working copy with its own environment so both agents can
use the project’s default configuration.

| Inside each environment | Migration agent  | Login agent      |
| ----------------------- | ---------------- | ---------------- |
| Working copy            | `add-index`      | `fix-login`      |
| App server              | `localhost:4000` | `localhost:4000` |
| PostgreSQL              | `localhost:5432` | `localhost:5432` |

Each container has its own `localhost` and persistent storage. Once the
agents run their own databases there, resetting one leaves the other intact.

## Running locally

Ryoiki uses [Apple’s `container`][container] to run one Linux container
per workspace, each in a lightweight virtual machine on your Mac. The target
platform is [macOS 26 or later on Apple silicon][requirements].

Your editor, coding agent, and version control tools stay on macOS. Ryoiki
mounts the working directory into the container so both sides see the same
source files. The agent retains its usual permissions on the Mac.

See the [architecture overview](docs/architecture.md) for the design decisions
behind workspace isolation, service startup, and recovery.

## Start and stop a workspace container

Install [Apple’s `container`][container] on your `PATH` and start its service
with `container system start`. Use a trusted checkout with a valid
[`ryoiki.toml`](#project-configuration) at the root. For a minimal project
using `containerfile = "Containerfile"`, a file containing `FROM alpine:3.23`
provides the required `/bin/sh` and `sleep`.

Run either command from the root or a subdirectory.

```console
$ ryoiki up
Container running for /work/fix-login
$ ryoiki up
Container already running for /work/fix-login
$ ryoiki stop
Container stopped for /work/fix-login
$ ryoiki stop
Container already stopped for /work/fix-login
```

- **First start** registers the working copy and builds its image. The build
  context is the workspace root, including uncommitted files. Keep secrets
  out of the context. Ryoiki mounts the working copy read/write at
  `/workspace` and a separate persistent volume at `/data`.
- **`up`** starts or resumes the container, including after an external stop.
  It verifies the running container. Ryoiki overrides the image entrypoint
  with an idle process. It does not run hooks, start services or check app
  readiness. Editing the Containerfile does not trigger a rebuild.
- **`stop`** keeps the container, image and data. A fresh workspace or a
  confirmed absent container also succeeds. Apple’s `container stop` can
  force termination after its grace period. Fix a missing or invalid
  `ryoiki.toml` before stopping. Valid changes to CPU or memory limits can
  prevent reuse with `up` and still allow `stop`.

Both commands print one outcome to stdout and exit 0 on success. Usage
errors exit 64. Operational failures exit 1 with a diagnostic on stderr.
If ownership, mounts or stored data cannot be verified, Ryoiki stops the
operation and preserves the resources. See [startup and recovery](docs/architecture.md#startup-and-recovery).

## Run a command in the container

Use `ryoiki exec -- <command> [<args> ...]` from the working copy or any
subdirectory. Commands start at `/workspace`, the mounted project root.
For example, with the Alpine image above, try these commands.

```sh
ryoiki up
ryoiki exec -- pwd
printf 'hello\n' | ryoiki exec -- cat
ryoiki exec -- printf '%s\n' 'two words' '$HOME' '--help'
ryoiki exec -- sh -c 'echo "$HOME"'
ryoiki stop
```

The first `--` is required. Ryoiki passes each following argument literally.
Quote values for your host shell. In the example, `printf` receives a literal
`$HOME` and `sh -c` expands it inside the guest. Standard input, output and
error stay separate. Ryoiki adds no output and allocates no terminal.

Both the root `ryoiki.toml` and a verified running container are required.
If the environment is missing or stopped, run `ryoiki up` first. Valid edits
to the requested CPU or memory limits still let you run a command in the
existing container. Multiple commands can run at once. A concurrent
`ryoiki stop` can interrupt a command or prevent it from starting.

Invalid usage exits 64. A failed lookup or launch exits 1 with a diagnostic
on stderr. After launch you get the exit status and diagnostics from
`container exec`, including nonzero command results. Apple’s CLI forwards
interrupt and termination signals to the attached guest process. See
[command execution](docs/architecture.md#command-execution) for details.

<a id="proposed-project-configuration"></a>

## Project configuration

Put `ryoiki.toml` at the root shown by `ryoiki status`. Even when you work in
a subdirectory with its own `ryoiki.toml`, the loader reads only the file at
the workspace root. The loader requires that file. `status` ignores it.

In this Phoenix example, the project’s `Containerfile` provides Elixir and
PostgreSQL.

```toml
[environment]
containerfile = "Containerfile"
cpus = 4
memory = "4GiB"

[hooks]
prepare = ["mix deps.get"]
setup = ["mix ecto.create"]
start = ["mix ecto.migrate"]

[services.postgres]
command = "./scripts/start-postgres"
ready = { command = "pg_isready -h 127.0.0.1", timeout = "30s" }

[services.web]
phase = "app"
command = "mix phx.server"
ready = { tcp = 4000, timeout = "60s" }

[tasks]
test = "mix test"
precommit = "mix precommit"
```

### Validation rules and defaults

Only `[environment]` and its `containerfile` field are required. This
minimal example uses a Containerfile in the `dev` directory.

```toml
[environment]
containerfile = "dev/Containerfile"
```

- `containerfile` must be a nonblank relative file path that stays inside
  the workspace after resolving `.` and `..` components. Validation checks
  the path spelling without opening the Containerfile or following symlinks.
- `cpus` takes a positive integer. `memory` takes a positive whole number
  followed immediately by `MiB` or `GiB`, such as `"512MiB"`. The byte
  count must fit in an unsigned 64-bit integer. Omit either limit to leave
  it unspecified.
- Omitted hooks, services and tasks are empty. Each hook takes an ordered
  array of commands. Each named task takes one command. All commands must
  be nonblank strings. Loading preserves arguments, quotes and whitespace
  in the decoded strings and never expands or executes them.
- Each service needs a `command` and a `ready` table. Its `phase` defaults
  to `"infrastructure"`. Use `"app"` for application services.
- `ready` requires exactly one of `command` or `tcp`. A TCP port must be an
  integer from 1 to 65535. Always supply a `timeout` in positive whole
  seconds, such as `"30s"`. The seconds must fit in a signed 64-bit integer.

Task names must be unique after Unicode normalization. The same rule applies
to service names. The loader rejects unknown fields and hook names.

Errors distinguish missing and unreadable files, malformed TOML and invalid
settings. They include the file path and the parser location when available
or the invalid field.

For example, this file is valid TOML but fails validation at
`services.web.ready.tcp`. Change `0` to the port the server listens on.

```toml
[environment]
containerfile = "Containerfile"

[services.web]
command = "mix phx.server"
ready = { tcp = 0, timeout = "60s" }
```

### Lifecycle hooks

Hooks will run automatically inside the container. In the Phoenix example,
Ryoiki will wait for PostgreSQL to accept connections before running database
setup and migrations, then start Phoenix.

| Hook | When it runs |
| --- | --- |
| `prepare` | On each startup, before infrastructure services start |
| `setup` | Once per fresh set of persistent data, after infrastructure is ready |
| `start` | On each startup, after setup and before application services start |
| `ready` | Once all application services pass their readiness checks |
| `before_stop` | Before a graceful shutdown, while services are still available |
| `before_destroy` | Before permanent deletion of the environment |

Running `ryoiki up` on a healthy environment will skip startup hooks. A failed
hook will halt startup. Ryoiki will record `setup` as complete only after it
succeeds and preserve that record when rebuilding with the same data.

### Tasks

Tasks will run on demand inside the current workspace’s container. In the
Phoenix example, `ryoiki run test` will run `mix test`. You can already
run `ryoiki exec -- mix test` in a running container with Mix installed.

## Developing Ryoiki

Use an Apple silicon Mac running macOS 26 or later with Xcode 26 or later
and [mise](https://mise.jdx.dev/). Xcode provides Swift and the macOS SDK.
Mise installs `jj`, SwiftFormat, and SwiftLint. You can build and test the
CLI without starting Apple’s `container` service.

From the repository root, install the pinned tools and try the CLI.

```sh
mise install --locked
mise run doctor
mise run build
mise run run -- --help
mise run run -- status
```

Run `mise run check` before submitting changes. It runs the same formatting,
lint, and unit test checks as CI.

| Command | Purpose |
| --- | --- |
| `mise run format` | Apply Swift formatting |
| `mise run test` | Run the Swift Testing suite |
| `mise run test:integration` | Check the built CLI in temporary jj and Git repositories |
| `mise run dogfood` | Run ShellCheck in this workspace’s Linux container |
| `mise run test:coverage` | Generate a coverage report and print its path |
| `mise run build:release` | Build the optimized executable |
| `mise run clean` | Remove SwiftPM build artifacts |

Use `mise tasks` to list all available tasks.

### Check local edits with Ryoiki

This optional task uses Ryoiki’s own `ryoiki.toml` and `dev/Containerfile`.
Use a trusted checkout. The workspace root is the build context and the
container can write to it. Keep secrets out of the checkout.

On the Mac, install [Apple’s `container`][container] on your `PATH`. Run
`container system status` and start the service with `container system start`
if needed. Allow kernel installation on first use. Check
`container builder status` and run `container builder start` if needed. See
[builder configuration](#smoke-test-container-preparation) if Rosetta is
unavailable. The first image build needs network access to pull Alpine 3.23
and install ShellCheck.

From the root of a fresh workspace, review `mise.toml` before trusting it.

```sh
mise trust
mise install --locked
mise run dogfood
```

Mise builds the CLI on macOS and uses that checkout’s executable for
`up` and `exec -- sh scripts/check-guest`. ShellCheck reads `scripts/doctor`
and `scripts/test-cli` from the live `/workspace` mount in Linux. Swift
builds, tests and version control stay on the Mac.

Edit either script on the Mac and rerun `mise run dogfood`. It reuses a
running container or resumes a stopped one. A failed check prints diagnostics
and exits nonzero. The container stays running after either result, so you
can fix the script and try again without interrupting other commands.
Source edits need no image rebuild. Changes to the Containerfile do not
trigger one automatically.

When you’re finished, stop this workspace with the same local binary.

```sh
mise exec -- "$(swift build --show-bin-path)/ryoiki" stop
```

Stopping keeps the workspace registration, container, image and `/data`
volume. The shared service, builder and build cache remain in place.

### Smoke test the container adapter

This optional test runs a real Linux container. Use an Apple silicon Mac on
macOS 26 or later with [Apple’s `container`][container] on your `PATH`. The
adapter has been tested with version 1.7.1. Check `container system status`
and run `container system start` if needed. Allow the kernel installation
on first use. Check `container image list` and, if Alpine 3.23 is missing,
run `container image pull alpine:3.23`.

From the repository root, run the test separately from `mise run check`.

```sh
RYOIKI_CONTAINER_SMOKE=1 swift test --filter 'apple container smoke'
```

Expect one passing test. It prints a unique `ryoiki-smoke-…` ID, checks
that the ID is unused, creates a stopped container and starts it. A guest
command reads a temporary mount and stdin, echoes literal arguments, writes
to stderr and exits with status 37. The test checks each result, then stops,
restarts and stops the container, checking its state at each step.

The test removes its temporary directory and deletes only the container it
successfully created. It verifies that the ID is missing again. If interrupted,
confirm the printed ID belongs to this run with `container inspect <id>`
before running `container delete --force <id>`. The test leaves the service
and cached images in place.

### Smoke test container preparation

With the same prerequisites and a working Apple container builder, run
the separate [preparation](docs/architecture.md#container-preparation) test.

```sh
RYOIKI_PREPARATION_SMOKE=1 swift test --filter 'apple container preparation smoke'
```

The test builds an Alpine image from a disposable Git checkout. It checks
the stopped container, starts it, verifies edits in both directions at
`/workspace` and reads a marker at `/data` after a restart. It prints the
workspace UUID and checks ownership before removing the test container,
named volume and local image tag. The builder and its cache can remain.

If builder startup reports that Rosetta is unavailable, Apple's
[builder configuration](https://github.com/apple/container/blob/1.7.1/docs/container-system-config.md)
supports native builds with `rosetta = false` under `[build]`. The service
reads its configuration at startup.

### Smoke test the lifecycle commands

With the same builder and service, run the built CLI in two disposable Git
worktrees at one commit. The test uses a private registry beside the binary.

```sh
mise run build
RYOIKI_LIFECYCLE_CLI="$(swift build --show-bin-path)/ryoiki" swift test --filter 'apple container lifecycle smoke'
```

The test uses `ryoiki exec --` to check independent source edits, data and
simultaneous listeners on guest port `8080`. It checks literal arguments,
binary streams, exit status and guest handling of `SIGINT` and `SIGTERM`.
It runs overlapping commands, stops one workspace during a command, resumes
after normal and external stops, and checks that the sibling listener stays
available. It verifies ownership before cleanup.

### Try the workspace networking prototype

Run `mise run test:network` to exercise two disposable, network-disabled
Apple containers and one temporary Mac helper. This opt-in experiment uses
local HTTPS origins and separate Unix sockets. It does not enable networking
features in the CLI or require a VPN account. See the
[networking experiment](docs/networking-prototype.md) for prerequisites,
expected results and limits.

## Behind the name

Ryoiki is a nod to Jujutsu (`jj`) by way of *Jujutsu Kaisen*. The banner
shows Gojo’s hand sign for *Domain Expansion* (領域展開, *ryōiki tenkai*).
The Japanese word [領域 (*ryōiki*)][domain] means “domain.” Here, each
working copy gets a domain of its own.

## License

Copyright © 2026 Duncan Hill

Ryoiki is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`).

[jj]: https://docs.jj-vcs.dev/latest/working-copy/#workspaces
[git]: https://git-scm.com/docs/git-worktree
[container]: https://github.com/apple/container
[requirements]: https://github.com/apple/container#requirements
[domain]: https://dictionary.cambridge.org/dictionary/japanese-english/%E9%A0%98%E5%9F%9F
