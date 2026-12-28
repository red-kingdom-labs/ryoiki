<h1 align="center">
  <a href="#behind-the-name" title="Behind the name">
    <img src="docs/ryoiki.svg" alt="Ryoiki" width="100%">
  </a>
  <br>
  A domain for every&nbsp;workspace
</h1>

<p align="center">
  <strong>Ryoiki</strong> is a macOS CLI for running a separate Linux development
  environment in each project directory or worktree. Two agents can run the same app,
  using the same ports and resources, without stepping on each other’s toes.
</p>

<p align="center">
  <a href="#build-and-test">Build and test</a> ·
  <a href="#one-project-two-workspaces">Workflow</a> ·
  <a href="#project-configuration">Configuration</a> ·
  <a href="#what-happens-to-my-data">Data and cleanup</a> ·
  <a href="docs/roadmap.md">Roadmap</a>
</p>

> [!NOTE]
> The CLI currently supports help and version reporting. The workspace
> commands and configuration below describe the proposed interface.

## Build and test

Ryoiki targets Apple silicon Macs running macOS 26 or later. Local builds
and tests use the active Swift toolchain. Install full Xcode with Swift 6.2
or later and the macOS 26 SDK or later. Open Xcode to complete setup, then
select that installation under **Settings → Locations → Command Line Tools**.

[`.xcode-version`](.xcode-version) records the reference release for CI.
To match it locally, use [Xcode 27.3](https://developer.apple.com/download/all/?q=Xcode%2027.3)
on [macOS 26.6 or later](https://developer.apple.com/xcode/system-requirements).

Install [mise](https://mise.jdx.dev/getting-started.html) 2026.10.18 or
later (`brew install mise` with Homebrew). Review [`mise.toml`](mise.toml)
and run these commands from the repository root.

```sh
mise trust
mise install
mise run check
```

`mise install` downloads [Arbitre](https://github.com/jdx/arbitre) and
[ShellCheck](https://github.com/koalaman/shellcheck). The first install also
builds [swift-format](https://github.com/swiftlang/swift-format) from source,
which can take a few minutes. Mise maintains [`mise.lock`](mise.lock)
automatically. When changing tool versions in [`mise.toml`](mise.toml), run
`mise lock` to refresh download URLs and checksums, then commit both files.
CI uses `mise install --locked`.

`mise run check` verifies Swift formatting, lint rules, and GitHub Actions
workflows before building and running the tests. It exits nonzero
on failure, leaves source files unchanged, and runs without a VM or container
service. The first build needs network access to fetch the dependencies
pinned in [`Package.resolved`](Package.resolved).

| Command | Action |
| --- | --- |
| `mise run build` | Build the debug CLI. |
| `mise run lint` | Check `Package.swift`, `Sources`, and `Tests` with `swift-format lint --strict`. |
| `mise run format` | Apply automatic fixes in place. Rerun `mise run check` to see any remaining violations. |
| `mise run test` | Build and run the tests. |
| `mise run ci:lint` | Lint GitHub Actions workflows with Arbitre and their shell scripts with ShellCheck. |
| `mise run ci:run` | Run the [CI workflow locally](#continuous-integration) on a trusted checkout. |

After building, try the executable directly.

```sh
.build/debug/ryoiki --help
.build/debug/ryoiki --version
```

The tests import `RyoikiCore` and run the built executable. The CLI writes
help and version information to stdout. Invalid commands print a diagnostic
to stderr and exit with a nonzero status.

### Continuous integration

[GitHub Actions](.github/workflows/ci.yml) checks every pull request and
push to `main` on macOS. It runs the linters, builds the CLI, runs the
tests, and smoke-tests the executable with `--help` and `--version`.

Use `mise run ci:run` to run the workflow locally with the Xcode release
in [`.xcode-version`](.xcode-version). Arbitre uses a copy of the working
tree, including uncommitted changes. To simulate a pull request, run
`mise run ci:run --event pull_request`.

> [!WARNING]
> Only run `ci:run` on code and actions you trust. The task disables
> Arbitre’s sandbox because macOS blocks SwiftPM from starting its own
> sandbox inside it. Workflow steps run with your user permissions.

Keep tests that start a VM or require a running container service in a
separate `RyoikiVirtualizationTests` target. The standard test task skips
that target so local checks and CI can run without either prerequisite.

To reproduce a CI failure in a clean checkout, remove the spaces around
`=` in [the version declaration](Sources/RyoikiCore/Ryoiki.swift).
`mise run lint` reports a `[Spacing]` error with the file and line number
and exits nonzero. Run `mise run format` to fix it, then `mise run check`
to confirm the checks pass.

## One project, two workspaces

One agent is testing a database migration while another fixes a login bug.
Give each agent a copy of the project with the same `ryoiki.toml`. You can
use Git worktrees, Jujutsu workspaces, or plain directories. Ryoiki needs
no version control tools.

Each agent runs the same commands from its own directory.

```sh
ryoiki up
ryoiki exec -- mix test
```

| Inside each environment | Migration agent | Login agent |
| --- | --- | --- |
| Source mounted at `/workspace` | `~/work/add-index` | `~/work/fix-login` |
| Phoenix | `localhost:4000` | `localhost:4000` |
| PostgreSQL | `localhost:5432` | `localhost:5432` |
| Storage mounted at `/data` | Migration volume | Login volume |

`ryoiki up` starts the environment. `ryoiki exec` runs the tests inside it.
Each container has its own `localhost` and database, so the migration agent
can drop a table while the login agent keeps testing the original schema.

The proposed runtime uses [Apple’s `container`](https://github.com/apple/container)
on Apple silicon. Your editor and coding agent stay on the Mac. The container
can read and write the project files, so edits are visible on both sides.
Commands the agent runs directly on the Mac retain its usual permissions.

## Project configuration

A **workspace** is a directory with a `ryoiki.toml`. The file describes the
environment and can travel with the project. In this Phoenix example, the
`Containerfile` provides Elixir and PostgreSQL, and the database startup
script stores its files under `/data`.

```toml
[environment]
containerfile = "Containerfile"

[services.postgres]
command = "./dev/start-postgres"
ready = { command = "pg_isready -h 127.0.0.1", timeout = "30s" }

[hooks]
prepare = ["mix deps.get"]
setup = ["mix ecto.create"]
start = ["mix ecto.migrate"]

[services.web]
phase = "app"
command = "mix phx.server"
ready = { tcp = 4000, timeout = "60s" }
```

On first startup, `ryoiki up` fetches dependencies and starts PostgreSQL.
Once PostgreSQL accepts connections, Ryoiki creates the database, applies
migrations, starts Phoenix, and waits for it to listen on port 4000.

**Setup completion belongs to the data.** Once `setup` succeeds, restarting
or rebuilding with the same volume skips database creation. The `start` hook
still runs on each startup to apply pending migrations.

### Finding the workspace

Run `ryoiki status` from any subdirectory to see which workspace a command
would use. Discovery is read-only. It walks up from the physical working
directory and stops at the nearest `ryoiki.toml` or registered workspace root.

Nested workspaces are independent. If a child’s configuration is broken
or a registered child loses its file, Ryoiki still stops at the child.
That keeps a command like `ryoiki destroy` from targeting the parent.

## What happens to my data?

Use `ryoiki stop` to pause work and keep your data. When you’re finished
with an experiment, `ryoiki destroy` removes the environment **including
its persistent data** and leaves the source directory alone.

The physical directory owns the environment. A private SQLite registry on
the Mac pairs each environment UUID with the directory’s filesystem volume
UUID and file ID. Reusing a path alone never gives a new workspace access
to the previous workspace’s database.

| Change | Effect on the environment |
| --- | --- |
| Edit `ryoiki.toml`, switch branches, or replace all files in place | The same directory keeps its environment. |
| Move the directory on the same volume | Ryoiki recognizes the move. With your confirmation, it recreates the container with the new source mount and keeps the data. |
| Copy the directory, move it across volumes, or create a new directory at an old path | The next `up` starts fresh once Ryoiki rules out conflicting live mounts. |
| Delete the workspace directory | The environment becomes detached. Use `ryoiki list` to find it by ID for cleanup or reattachment. |

Ryoiki verifies ownership, the data volume, and the mounts before attaching
existing data. If those checks are inconclusive, it leaves the resources
intact. You can still stop a verified environment by ID even if its
configuration is missing or invalid.

## After v1 — Restore

For projects where seeding a database takes longer than fixing a bug,
**Restore** will let a team prepare a baseline once and give each new
workspace an independent, writable copy.

Reattaching a detached environment transfers its existing identity and data.
Restoring from a baseline creates a new identity and preserves the original
for the next agent. See the [roadmap](docs/roadmap.md) for the acceptance
scenario and open design questions.

## Behind the name

領域 (*ryōiki*) means “domain” in Japanese. The name is a nod to Jujutsu
(`jj`) by way of *Jujutsu Kaisen*. The banner shows Gojo’s hand sign for
*Domain Expansion* (領域展開, *ryōiki tenkai*).

## License

Ryoiki is licensed under the [Apache License 2.0](LICENSE).

Created by [Duncan Hill](https://github.com/duncanhill).<br>
Copyright © 2026 Red Kingdom Labs LLC.
