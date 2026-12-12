# Ryoiki architecture

Ryoiki gives each working copy its own local development environment. Two
agents can work on the same repository, run the same commands, and use the
same service ports without sharing a database.

> [!NOTE]
> The [CLI](../Sources/RyoikiCLI/Status.swift) uses
> [RyoikiCore](../Sources/RyoikiCore/Workspace.swift) to discover the current
> workspace for `ryoiki status`. Durable identity and environment management
> are still in design.

## One environment per workspace

A **workspace** is a Jujutsu (`jj`) workspace or a Git worktree. An
**environment** is the container, services, and persistent data associated
with that workspace. The repository defines the environment in `ryoiki.toml`
and can supply a `Containerfile` to build a custom image.

Ryoiki walks up from the current directory to the nearest `.jj` or `.git`
entry. In a colocated checkout, `jj` takes precedence. The selected
[workspace provider](../Sources/RyoikiCore/WorkspaceProvider.swift) verifies
the root with its CLI. If verification fails, discovery stops there.

For jj, Ryoiki reads workspace metadata without snapshotting the working
copy and matches the physical root to a single workspace name. For Git,
it asks for the worktree's top-level directory. Neither lookup depends
on a bookmark, branch or commit.

The workspace will own the environment across revisions. A developer can run
`jj new`, rebase a change, or work without a bookmark and keep the same
database. Two workspaces at the same revision still get separate databases.

## What runs where

| macOS host | Linux container for one workspace |
| --- | --- |
| Editor, terminal, coding agent | Language runtimes and build tools |
| Ryoiki CLI, `jj`, Git, Apple’s `container` CLI | Hooks, tasks, tests, and application processes |
| Working directory | Mounted view of that directory |
| Local environment records | Workspace-specific service data |

Keeping agents on the host lets developers use their usual CLI or GUI. File
edits are visible on both sides of the mount. **The agent retains its macOS
permissions.** Ryoiki isolates the workloads it launches. Commands that an
agent runs directly on the Mac remain outside that boundary.

Ryoiki targets macOS 26 or later on Apple silicon. [Apple’s runtime][apple]
runs each Linux container in a lightweight VM. We put the application and
its services in one container so they share a single `localhost`. For
example, every workspace can use PostgreSQL at `localhost:5432`. The tradeoff
is that we need to supervise several processes inside the container. Access
from a browser on the Mac is a separate networking decision.

## How a command reaches the workspace

```text
Developer or agent
        |
    Ryoiki CLI
        |
    Environment manager
        |-- Workspace provider  --> jj or Git
        |-- Local state         --> workspace and resource records
        +-- Container runtime   --> Apple container CLI --> Linux VM
```

Swift gives us a native macOS executable and a path to Apple’s Swift APIs.
Swift Argument Parser handles the command line. The environment manager
uses Swift protocols so we can test lifecycle decisions without starting a
VM or changing a real repository.

- The **workspace provider** resolves the root and, for jj, the workspace
  name. The environment manager will need a durable identity to associate
  resources with that working copy.
- **Local state** tracks which resources belong to each workspace and whether
  setup succeeded for its current data. SQLite is the proposed store. The
  manager checks those records against the runtime on each invocation so it
  can detect a container stopped outside Ryoiki.
- The **container runtime** initially uses Apple’s `container` CLI and its
  [machine-readable output][inspection]. Apple’s service manages the VMs,
  so Ryoiki needs no background daemon. A Swift API client could replace the
  CLI integration later without changing lifecycle logic.

## Startup and recovery

Consider the [Phoenix configuration in the README][example]. The proposed
`ryoiki up` command follows this sequence.

1. Resolve the workspace and load its configuration. Serialize startup for
   that workspace so simultaneous calls cannot initialize it twice. Return
   immediately if the environment is already healthy.
2. Build or fetch the image if needed. Start or resume the container with
   the workspace and its data mounted. Run `prepare` to fetch dependencies.
3. Start infrastructure services and wait for their readiness checks.
   PostgreSQL must accept connections before database setup begins.
4. Run `setup` for fresh data, then `start` on every startup. In this
   example, that creates the database once and applies pending migrations.
5. Start application services, wait for readiness, then run `ready`.

A failed hook or readiness timeout halts startup. Preserve diagnostics and
record setup completion only after the hook succeeds. A retry may repeat
partially completed work, so setup commands should tolerate reruns. Rebuilding
the container while retaining its data preserves the setup record.

Run `before_stop` while services are available for graceful shutdown.
`before_destroy` runs before permanent removal. Stopping an environment
preserves its data.

Hooks and tasks execute inside the container. Hooks run automatically at
lifecycle transitions. Users invoke named tasks with `ryoiki run` and one-off
commands with `ryoiki exec --`. Ryoiki forwards arguments, standard streams,
signals, and exit status so agents and shell scripts can use the result
directly. Projects can delegate tasks to tools such as `mise` inside the
container without requiring every project to use the same tool manager.

## Open decisions

- How should workspace identity survive moves and renames while distinguishing
  a newly created workspace that reuses an old path?
- How should the container supervise services and report a failure after
  startup completes?
- How should a host browser reach two apps listening on the same internal
  port, and which services should be reachable across workspaces?
- Which changes to the configuration or image should trigger a rebuild?

[apple]: https://github.com/apple/container/blob/1.7.1/docs/technical-overview.md
[inspection]: https://github.com/apple/container/blob/1.7.1/docs/container-inspection.md
[example]: ../README.md#proposed-project-configuration
