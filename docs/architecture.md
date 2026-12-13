# Ryoiki architecture

Ryoiki gives each working copy its own local development environment. Two
agents can work on the same repository, run the same commands, and use the
same service ports without sharing a database.

> [!NOTE]
> The [CLI](../Sources/RyoikiCLI/Status.swift) uses
> [RyoikiCore](../Sources/RyoikiCore/Workspace.swift) to discover the current
> workspace for `ryoiki status`. The command is read-only and skips
> configuration. The [configuration loader](../Sources/RyoikiCore/ConfigurationLoader.swift)
> accepts a discovered workspace and validates its root `ryoiki.toml` without
> running commands. The [registry](../Sources/RyoikiCore/WorkspaceRegistry.swift)
> verifies workspace identity. [`up` and `stop`](../Sources/RyoikiCLI/Lifecycle.swift)
> use the [environment manager](../Sources/RyoikiCore/EnvironmentManager.swift)
> to control the workspace container. [`exec`](#command-execution) runs a
> command inside it. Service management is planned.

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
it asks for the worktree's top-level directory. Discovery needs no
bookmark or branch.

The workspace owns the environment across revisions. A developer can run
`jj new`, rebase a change, or work without a bookmark and keep the same
database. Switching Git branches or detaching HEAD also preserves the
environment. Two workspaces at the same revision get separate databases.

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
  name. Before selecting resources, the environment manager verifies
  [workspace identity](#workspace-identity).
- **Local state** pairs workspaces with IDs in a per-user SQLite registry.
  Resource records identify the image, source and persistent data. The
  runtime supplies the current container state, so a stop outside Ryoiki
  is visible on the next lookup. Setup tracking is planned.
- The [**container runtime**](../Sources/RyoikiCore/ContainerRuntime.swift)
  exposes inspection, creation, start, command execution and stop. The
  [Apple adapter](../Sources/RyoikiCore/AppleContainerRuntime.swift) uses
  the host’s `container` CLI. Apple’s service manages the VMs, so Ryoiki
  needs no background daemon. The protocol allows a future Swift API client
  to replace the CLI without changing lifecycle logic.

The adapter reads the [JSON container list][inspection], including stopped
containers. Apple’s CLI excludes machine and cluster plugin containers.
Only a successful, valid listing without the exact ID means an ordinary
container is missing. An ambiguous ID, an indeterminate state or a failed
lookup raises an error. Inspection never creates or starts a container.

Commands receive an argument array and separate standard streams. The adapter
returns the CLI process’s exit code or terminating signal. The caller decides
how to handle a nonzero exit. A CLI error and a guest command can produce the
same exit code, so callers must preserve stderr.

## Workspace identity

Suppose you move a worktree from `blue` to `green`. Once Ryoiki verifies
the move, your database should follow you to `green`. If you then create
a new worktree at `blue`, it should start with its own data, even if both
worktrees point to the same commit.

An environment command checks three sources of evidence before it
selects any data. The [examples](#reproducing-the-identity-checks) show
why each check matters.

1. **A marker in the working copy's metadata.** On first registration,
   Ryoiki writes a versioned `ryoiki-id` file containing a random UUID. For jj
   it goes under the local `.jj`. For Git it goes in the directory returned
   by `git rev-parse --absolute-git-dir`. A linked worktree has its own Git
   directory. Using the common directory for every marker would give
   siblings the same identity.
2. **An independent record on the Mac.** The record pairs the UUID and
   provider with the volume UUID and file IDs of the root, local metadata
   directory and repository directory (the resolved `.jj/repo` or Git
   common directory). For jj, include the `.jj/working_copy` directory
   too. Its `checkout` file ID can change even during a bookmark rename.
   Keep the last verified path and workspace name to detect conflicts.
3. **Current provider records.** For Git, verify the registered root. For a
   linked worktree, also check that the Git directory points back to this
   worktree's `.git` file. For jj, verify both the physical root and the
   workspace name, including the shared commit check below.

Writing a marker lets Ryoiki detect a replaced ID even if the root
directory survives. Copying a checkout can duplicate its marker. The
directory IDs distinguish the copy even if the original has disappeared.

### When two jj workspaces edit the same commit

Two workspaces can have distinct working-copy commits on the same parent.
When they edit the **same working-copy commit**, jj can report both
as current. After a directory swap, stale root records can then make
`ryoiki status` report the other workspace's name. Restoring the wrong
`checkout` file in place can even change which workspace jj operates on
while leaving the marker and directory IDs intact.

When exactly one workspace matches the current commit and its registered
root and name agree with discovery, save the full jj operation ID in the
host record. If a later lookup finds several candidates, use the existing
pairing to query jj from this directory at that saved operation. Require
exactly one name matching both the host record and current discovery.
Stop if the current operation or the local `checkout` contents change during
verification. Compare those bytes only within one verification.

This checks which name jj associates with the local working copy. The UUID
and directory IDs still have to match. On first use with a shared target,
or if the saved operation is unavailable or inconclusive, stop. Never use
a command that changes a working copy to determine ownership.

### Choosing an environment

| Decision | Required evidence | Effect |
| --- | --- | --- |
| Reuse | One active record matches the marker, provider and directory IDs. All checks agree. | Keep the UUID and data across revisions, an unambiguous rename or a move on the same volume. |
| Start fresh | The provider verifies a new checkout. It has no marker or conflicting claims. Neither the root nor the private metadata directory matches a known owner. | Allocate a new UUID. Keep any former owner's record and data separate. |
| Stop | Neither decision is safe, or a provider check fails. | Select no data. Report the conflicting paths, names and IDs without making repairs. |

Stop if a known root loses its marker or changes provider, if a marker is
copied, invalid or duplicated, or if host state is unavailable. An occupied
old path during a move or an unexplained change of both path and name also
requires confirmation. Stop on a cross-volume move because the directory
IDs can no longer establish continuity.

### Recovering ownership

Preserve both working copies and their edits. Verify which directory
belongs to each owner before changing anything.

- **Stale jj roots.** Undo a directory swap or restore the moved directory
  to its registered location. Check both workspaces again. Renaming a
  workspace alone can leave the registered path stale.
- **Stale Git link.** For a verified move, run
  `git worktree repair <new-path>` from the main worktree, then check the
  registration and backlink again.
- **Copy or lost metadata.** Register a copy independently. If ownership
  remains uncertain, require an explicit choice to start with separate
  data or reclaim a specific inactive environment after independently
  verifying its owner. Never transfer data from a competing live owner.

### Registration and locking

[WorkspaceRegistry](../Sources/RyoikiCore/WorkspaceRegistry.swift) defaults
to looking up an existing owner. Only `up` requests registration.
The caller must discover the workspace and validate its configuration first.
Discovery records the physical root ID when available. The registry requires
that ID to match the current root before it selects an owner.
`ryoiki status` does neither registration nor lookup.

The registry keeps `registry.sqlite3` and its lock files in the user's
private `~/Library/Application Support/Ryoiki` directory. The owners table
reserves each UUID, root, private metadata directory and jj working-copy
directory for one owner. Several owners can share a repository. The last
verified path and name can change. Opening a version 1 registry upgrades it
to version 2 in a transaction. This adds the resources table and preserves
active and pending owners.

Keep the registry and lock files in place while Ryoiki is running. Before
restoring from a backup, stop all callers. Replacing a held lock file breaks
coordination because the lock stays with the original file.

The first process installs the registration lock while holding it, so
others wait for database initialization. Registration then proceeds under
that lock.

1. Verify the checkout and commit a pending claim to SQLite.
2. Install the marker atomically through a verified metadata directory
   handle without overwriting an existing file.
   The file contains `ryoiki-v1`, a space, the uppercase UUID and a newline.
3. Create the per-owner lock file and verify the pairing again before
   activating the claim. Never recreate a missing lock for an active owner.

If the process exits between steps, the pending claim blocks attachment
even if the marker exists. Preserve the registry and metadata for inspection.
Ryoiki cannot repair interrupted registrations automatically.

After selecting an ID, release the registration lock before waiting for
that ID's exclusive lock. Under the ID lock, briefly reacquire the registry
lock to verify the owner again and refresh the saved evidence. The caller
then runs with just the ID lock held. A slow startup in one working copy
leaves other workspaces free to proceed. Recovery commands are still planned.

## Container preparation

[Container preparation](../Sources/RyoikiCore/ContainerPreparation.swift)
runs under the workspace lock. Lookup reports the verified container ID
and its observed state. Only a caller supplying the validated environment
can request creation. An existing container stays running or stopped.

On first use, resolve the configured Containerfile to a regular file inside
the verified workspace. Build with the workspace root as context, even for
`dev/Containerfile`. **Build only trusted projects.** Build instructions can
access uncommitted files in the context. Keep secrets out of that context.
The local image tag belongs to the workspace. Source edits and changes to
the Containerfile do not trigger automatic rebuilds.

Create a stopped container with the configured CPU and memory limits.
Bind the working copy read/write at `/workspace` and use it as the working
directory. Refuse a source tree that overlaps the private registry. Mount
one named ext4 volume per workspace at `/data`. Stopping the container
preserves that data. The image must provide `/bin/sh` and `sleep`. Ryoiki
overrides the image entrypoint and command with an idle loop under
`--init`, which handles signal forwarding and reaps child processes.
Starting services and running hooks remain separate lifecycle steps.

### Checking resources on retry

1. Check that the runtime can express both mounts. Reserve a random
   ownership label, the original source and resolved Containerfile paths
   before building. Derive the container name, image tag and volume name from
   the workspace UUID. A matching name alone cannot establish ownership.
2. Inspect the image after building and record its digest. Explicitly
   create and inspect the labeled volume. Check that its backing file
   exists and record the path, file identity and volume creation time
   before mounting it. Each write commits independently.
   Runtime calls run outside the registration lock and database transactions.
3. After creation and on reuse, compare the labels, image digest, process,
   configured limits and both writable mounts with the expected resources.
   Recheck the workspace after slow operations. A verified move can update
   the owner path while the old mount still names a different directory.
   Refuse that mount and preserve the data.
4. After interruption, inspect again before continuing. Recheck the
   resolved Containerfile path before adopting a pending image. If the
   workspace or build path failed validation after a build, record that
   failure and refuse the image on retry, even if the original checkout
   has been restored. A valid inventory can establish
   that a container is missing. A missing recorded image or data volume,
   ambiguous ownership or a runtime error halts preparation. No automatic
   deletion or repair runs.

## Startup and recovery

`up` and `stop` discover the nearest working copy and require its valid root
configuration. They use the workspace lock through the final inspection.
The registry lock and database transactions never span container commands.

- `up` [prepares the container](#container-preparation) and starts it once
  if stopped. A verified running container already satisfies the request.
  A later invocation can resume a container stopped outside Ryoiki or
  recreate a missing one from its verified image and data.
- `stop` looks up an existing owner. It succeeds without allocating resources
  on a fresh checkout, on confirmed absence or when already stopped. It
  verifies the owner, process, image and mounts before stopping a running
  container. A valid change to the configured limits does not block shutdown.
  Missing ownership evidence for a registered workspace remains an error.

After a successful start or stop, inspect the same resources again without
creating anything. Verify both ownership and the requested state. Report
command errors, conflicting evidence, disappearance or unexpected state.
The next invocation checks live state before deciding what to do. These
checks serialize Ryoiki commands for one owner. An external tool can still
change the container between inspection and action.

## Command execution

[`ryoiki exec --`](../Sources/RyoikiCLI/Exec.swift) captures the arguments
after the first separator. The environment manager discovers the workspace,
validates the root configuration and looks up an existing owner. Under the
owner lock it verifies the running container and its recorded resources,
then checks the configuration again. Like `stop`, it accepts valid edits to
requested resource limits. It never provisions or starts a container.

The [Apple adapter](../Sources/RyoikiCore/AppleContainerRuntime.swift) builds
one argument array for both attached execution and process replacement.
It ends host option parsing with `container exec --interactive --` before
passing the verified container ID and literal command arguments. This
keeps stdin open and uses the guest working directory `/workspace`. No
implicit shell, TTY or host path translation is involved.

For the public command, `execv` replaces Ryoiki with the resolved Apple CLI.
The caller keeps the same PID and standard descriptors. A successful
handoff closes the owner lock via `O_CLOEXEC`. A failed launch unwinds
normally and releases the lock. Concurrent commands can proceed while
the guest process runs. Shutdown can race attachment or interrupt a command.
Ryoiki never retries because the command might have already taken effect.

Apple’s [non-TTY signal handling](https://github.com/apple/container/blob/1.7.1/Sources/Services/ContainerAPIService/Client/ProcessIO.swift#L158-L214)
targets the attached guest process. The live test sends `SIGINT` and
`SIGTERM` to the host PID after the guest signals readiness. It verifies
the guest trap's marker and chosen exit code separately. The CLI's own
exit status or signal alone cannot prove delivery to a guest process.

## Planned service lifecycle

Today `up` confirms only that the container is running. The
[Phoenix configuration in the README][example] illustrates the planned
sequence once hooks and services are supported.

1. Resolve the workspace and load its configuration. Serialize registration
   and startup so simultaneous calls cannot initialize the workspace twice.
   Verify ownership. If the selected environment is already healthy,
   return immediately.
2. Prepare the image and mounts if needed. Start or resume the container with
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

Hooks and tasks will execute inside the container. Hooks will run
automatically at lifecycle transitions. Users will invoke named tasks with
`ryoiki run`. Projects can delegate tasks to tools such as `mise` inside
the container without requiring every project to use the same tool manager.

## Reproducing the identity checks

These examples show the provider and filesystem evidence on macOS.
Run each example in a **new, empty disposable directory** with `jj`, `git`
and the built `ryoiki` on your `PATH`. The numbers printed by `stat` are
file IDs. The examples use one APFS volume and create no environments.

### Shared jj commit and swapped directories

```sh
jj git init --colocate project
(cd project && jj workspace add --name blue ../blue)
(cd project && jj workspace add --name red ../red)
saved=$(cd blue && jj --ignore-working-copy --at-op=@ op log -n 1 -G -T 'self.id()')
(cd red && jj edit blue@)

inspect_jj() (
    cd "$1" || exit 1
    stat -f '%i %N' . .jj
    ryoiki status
    names='if(self.target().current_working_copy(), json(self.name()) ++ "\n")'
    echo 'Current candidates'
    jj --ignore-working-copy --at-op=@ workspace list -T "$names"
    echo 'Name at the saved operation'
    jj --ignore-working-copy --at-op="$saved" workspace list -T "$names"
)

inspect_jj blue
inspect_jj red
mv blue spare && mv red blue && mv spare red
inspect_jj blue
inspect_jj red
```

With jj 0.43.0, the current query lists both names. The saved query lists
one. After the swap, the directory now at `blue` has red's file IDs.
The saved query returns `red`, but `status` reports `blue`. Stop for both
workspaces.

Repeat from scratch with just `mv blue spare` in place of the swap and
inspect `spare` and `red`. Discovery fails in both. Omit `jj edit blue@`
in fresh runs to compare distinct commits with the same parent. A swap
then fails discovery in both directories, while a single move leaves
the unchanged sibling usable.

### Reusing a jj workspace name and path

```sh
jj git init --colocate project
(cd project && jj workspace add --name blue ../blue)
stat -f '%i %N' blue blue/.jj
(cd project && jj workspace forget blue)
mv blue retired
(cd project && jj workspace add --name blue ../blue)
stat -f '%i %N' blue blue/.jj
```

Forgetting blue leaves its directory on disk. The replacement reuses
the name and path, but its root and `.jj` have new file IDs. An unmarked
replacement with no conflicting claims gets a fresh identity.

### Moving and replacing a linked Git worktree

```sh
git init -b main project
git -C project -c user.name=Example -c user.email=dev@example.invalid \
    commit --allow-empty -m base
git -C project worktree add --detach ../blue HEAD

inspect_git() (
    cd "$1" || exit 1
    git rev-parse --path-format=absolute --git-common-dir HEAD
    stat -f '%i %N' . "$(git rev-parse --absolute-git-dir)"
)

inspect_git project
inspect_git blue
git -C project worktree move ../blue ../green
inspect_git green
git -C project worktree remove ../green
git -C project worktree add --detach ../blue HEAD
inspect_git blue
```

The primary and linked worktrees share a commit and common directory.
The linked root and Git directory keep their file IDs through the move.
After removal, Git can reuse `.git/worktrees/blue` for the replacement.
Both file IDs change. The replacement starts fresh and cannot select
the previous data.

## Open decisions

- How should the container supervise services and report a failure after
  startup completes?
- How should a host browser reach two apps listening on the same internal
  port, and which services should be reachable across workspaces?
- Which changes to the configuration or image should trigger a rebuild?

[apple]: https://github.com/apple/container/blob/1.7.1/docs/technical-overview.md
[inspection]: https://github.com/apple/container/blob/1.7.1/docs/container-inspection.md
[example]: ../README.md#project-configuration
