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
  <a href="docs/roadmap.md">Roadmap</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

> [!NOTE]
> The CLI supports `--help`, `--version`, [`status`](#finding-the-workspace),
> and [`validate`](#project-configuration). The other commands below describe
> the proposed interface.

## Build and test

Ryoiki targets Apple silicon Macs running macOS 26 or later. Local builds
and tests use the active Swift toolchain. Install full Xcode with Swift 6.2
or later and the macOS 26 SDK or later. Open Xcode to complete setup, then
select that installation under **Settings → Locations → Command Line Tools**.

Use Swift 6.3 or later to run the full test suite. Swift 6.2 omits the
[cross-process concurrency tests](Tests/RyoikiTests/EnvironmentConcurrencyTests.swift)
because its Swift Testing exit tests cannot capture the temporary registry path.

[`.xcode-version`](.xcode-version) records the reference release for CI.
To match it locally, use [Xcode 27.3](https://developer.apple.com/download/all/?q=Xcode%2027.3)
on [macOS 26.6 or later](https://developer.apple.com/xcode/system-requirements).

Install [mise](https://mise.jdx.dev/getting-started.html) 2026.12.21 or
later (`brew install mise` with Homebrew). Review [`mise.toml`](mise.toml)
and run these commands from the repository root.

```sh
mise trust
mise install
mise run check
```

`mise install` downloads [Arbitre](https://github.com/jdx/arbitre),
[Lean](https://github.com/leanprover/lean4), and
[ShellCheck](https://github.com/koalaman/shellcheck). The first install also
builds [swift-format](https://github.com/swiftlang/swift-format) from source,
which can take a few minutes.

`mise run check` lints Swift and GitHub Actions workflows and verifies the
[registry proofs and decision fixtures](docs/decisions/workspace-identity.md#reproducing-the-checks)
before building and running the tests. It exits nonzero
on failure, leaves source files unchanged, and runs without a VM or container
service. The first build needs network access to fetch the dependencies
pinned in [`Package.resolved`](Package.resolved).

Once the checks pass, try the debug build.

```sh
.build/debug/ryoiki --help
.build/debug/ryoiki --version
.build/debug/ryoiki status --help
.build/debug/ryoiki validate --help
```

The CLI writes help and version information to stdout. Invalid commands
print a diagnostic to stderr and exit with a nonzero status. To rebuild
the CLI after an edit, run `mise run build`.

### Continuous integration

[GitHub Actions](.github/workflows/ci.yml) checks every pull request and
push to `main` on macOS. It runs the linters and `mise run proofs`, builds
the CLI, runs the tests, and smoke-tests the executable with `--help` and
`--version`.

The [contribution guide](CONTRIBUTING.md) explains how to run individual
checks, [reproduce CI locally](CONTRIBUTING.md#running-ci-locally), and
prepare a change for review.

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

A **workspace** is a directory with a `ryoiki.toml`. For a minimal project,
put a `Containerfile` in that directory and save these two lines in
`ryoiki.toml`.

```toml
[environment]
containerfile = "Containerfile"
```

Run `ryoiki validate` from the workspace root or any subdirectory. It
prints the root on success. It checks the configuration and file path
without interpreting the Containerfile, running project code, registering
the workspace, or creating files or containers.

| Key in `[environment]` | Value |
| --- | --- |
| `containerfile` | Required string. Path to a readable regular file relative to the workspace root, such as `"dev/Containerfile"`. |
| `cpus` | Optional integer. Number of virtual CPUs, for example `cpus = 2`. |
| `memory` | Optional string. Memory as a positive integer with a binary unit (`M`, `Mi`, `MiB`, `G`, `Gi`, `GiB`, `T`, `Ti`, or `TiB`, case-insensitive), for example `memory = "2GiB"` or `memory = "1024M"`. |

Absolute paths and `..` components are invalid. Symlinks must resolve to
a file inside the workspace. Each limit may be omitted independently.
When present, `cpus` must be between 1 and 4,294,967,295 inclusive, and
`memory` must resolve to between `1MiB` and `4294967295MiB` inclusive
(bare integers and decimal units like `MB` or `GB` are rejected).
Validation doesn't check the capacity of the current Mac.

Unknown keys or tables, missing settings, wrong types, and file errors
cause `validate` to exit nonzero. The diagnostic on stderr names the
configuration file and the relevant key. For malformed TOML, it includes
the line number. Ryoiki escapes control characters in diagnostics and
limits nesting to 64 levels across arrays, inline tables, and dotted
keys. An invalid child configuration always stops validation, even if its
parent is valid.

### Proposed services and hooks

The following Phoenix example shows settings planned for a future release.
The current validator rejects `services` and `hooks`. The `Containerfile`
provides Elixir and PostgreSQL, and the database startup script stores its
files under `/data`.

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

Run `ryoiki status` in a project or any subdirectory. It prints the absolute
path of the nearest directory containing `ryoiki.toml`. Ryoiki resolves
directory symlinks before walking up, so entering a project through a
symlink gives the same result as entering it directly. Both `status` and
`validate` escape control characters so each printed path stays on one line.

If the registry verifies an existing owner for automatic reuse, a second
line shows `Environment` followed by its UUID. If a move or other change
requires confirmation, `status` exits nonzero and reports the UUID and
both physical paths on stderr. Conflicting or uncertain evidence also
stops the command.

The first `ryoiki.toml` entry must be a readable regular file. A directory,
symlink, or unreadable file stops the search, even inside a configured
parent. If discovery fails or finds no workspace, `status` prints a
diagnostic to stderr and exits nonzero.

Discovery is read-only. It skips TOML validation and creates no files or
environments. If a registered child loses its configuration, both
`status` and `validate` stop there, even when the parent has a valid
configuration. Without a registry, discovery can run on any filesystem.
With a registry present, ownership checks require local APFS. If a check
cannot establish ownership, discovery stops before selecting a parent.

## What happens to my data?

Use `ryoiki stop` to pause work and keep your data. When you’re finished
with an experiment, `ryoiki destroy` removes the environment **including
its persistent data** and leaves the source directory alone.

The physical directory owns the environment. The private SQLite registry at
`~/Library/Application Support/Ryoiki/registry.sqlite3` pairs each environment
UUID with the directory’s filesystem volume UUID, file ID, and last verified
physical path. Only explicit provisioning through
[`RyoikiCore`](Sources/RyoikiCore/EnvironmentRegistry.swift) creates a record.
The CLI currently reads the registry and has no provisioning command.

The [workspace identity policy](docs/decisions/workspace-identity.md)
limits automatic reuse to the Mac’s APFS startup Data volume. A copy of a
whole disk image can reproduce all three identifiers. On other supported
local APFS volumes, reusing data requires confirmation.

An active path claim blocks a replacement until the previous owner is
explicitly detached or its move is confirmed. The replacement then gets
its own UUID on provisioning. This also applies to alternate spellings
of the same name on case-insensitive APFS. A case-only rename of the
original directory requires confirmation. If a directory’s identifiers
reappear after a recorded deletion, Ryoiki refuses attachment even with
confirmation.
An absent path alone does not establish deletion.

The planned lifecycle commands will apply these rules as follows.

| Change | Effect on the environment |
| --- | --- |
| Edit `ryoiki.toml`, switch branches, or replace all files in place | The same directory keeps its environment. |
| Move the directory on the same volume | Ryoiki recognizes the move. With your confirmation, it recreates the container with the new source mount and keeps the data. |
| Copy the directory, move it across volumes, or create a new directory at an old path | The next `up` starts fresh once conflicting claims and live mounts have been resolved. |
| Delete the workspace directory | Use `ryoiki list` to find the original environment by ID for recovery or cleanup. |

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
