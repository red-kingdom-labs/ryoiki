# Ryoiki

Ryoiki is a macOS-only CLI designed to give each [Jujutsu (`jj`) workspace][jj]
or [Git worktree][git] its own **isolated development environment**.
The goal is to let coding agents work in parallel on the same repository
without competing for ports or interfering with each other’s services and data.

> [!NOTE]
> Ryoiki is in the design stage. The commands and configuration below are
> proposals. There’s no CLI to install yet.

## One repository, two agents

Imagine one agent testing a database migration while another fixes a login bug.
Separate working copies keep their source files apart. But if both agents start
the app on port `4000`, the second server fails to start. If they share a test
database, a reset by one agent can break the other’s tests.

Ryoiki will pair each working copy with its own environment so both agents can
use the project’s default configuration.

| Inside each environment | Migration agent  | Login agent      |
| ----------------------- | ---------------- | ---------------- |
| Working copy            | `add-index`      | `fix-login`      |
| App server              | `localhost:4000` | `localhost:4000` |
| PostgreSQL              | `localhost:5432` | `localhost:5432` |

Each environment has its own `localhost` and its own database. The migration
agent can reset its database mid-test without affecting the login agent.

## Running locally

Ryoiki will use [Apple’s `container`][container] to run one Linux container
per workspace, each in a lightweight virtual machine on your Mac. The target
platform is [macOS 26 or later on Apple silicon][requirements].

Your editor, coding agent, and version control tools stay on macOS. Ryoiki
mounts the working directory into the container so both sides see the same
source files. Builds, tests, and services run inside the container. The agent
retains its usual permissions on the Mac.

## Proposed workflow

Ryoiki will use the current directory to find the workspace, preferring
`jj` when both Jujutsu and Git manage the same checkout. Start in an existing
workspace or create one with `jj`.

```sh
jj workspace add ../fix-login
cd ../fix-login

ryoiki up
ryoiki run test
ryoiki exec -- mix test --failed
```

## Project configuration

Check a `ryoiki.toml` into the repository so every workspace starts with the
same configuration. In this Phoenix example, the project’s `Containerfile`
provides Elixir and PostgreSQL.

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

### Lifecycle hooks

Hooks run automatically inside the container. Services start in the
infrastructure phase by default. Here, Ryoiki waits for PostgreSQL to accept
connections before running database setup and migrations, then starts Phoenix.

| Hook | When it runs |
| --- | --- |
| `prepare` | On each startup, before infrastructure services start |
| `setup` | Once per fresh set of persistent data, after infrastructure is ready |
| `start` | On each startup, after setup and before application services start |
| `ready` | Once all application services pass their readiness checks |
| `before_stop` | Before a graceful shutdown, while services are still available |
| `before_destroy` | Before permanent deletion of the environment |

Running `ryoiki up` on a healthy environment skips startup hooks. A failed
hook halts startup, and Ryoiki records `setup` as complete only after it
succeeds. Rebuilding the container with the same data preserves that record.

### Tasks

Tasks run on demand inside the current workspace’s container. In the example
above, `ryoiki run test` runs `mix test`. Use `ryoiki exec --` for a one-off
command that isn’t defined in `[tasks]`.

## Behind the name

Ryoiki is a nod to Jujutsu (`jj`) by way of *Jujutsu Kaisen*. The Japanese
word [領域 (*ryōiki*)][domain] means “domain,” as in the series’ *Domain
Expansion* (領域展開, *ryōiki tenkai*). Here, each working copy gets a domain
of its own.

## License

Copyright © 2026 Duncan Hill

Ryoiki is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`).

[jj]: https://docs.jj-vcs.dev/latest/working-copy/#workspaces
[git]: https://git-scm.com/docs/git-worktree
[container]: https://github.com/apple/container
[requirements]: https://github.com/apple/container#requirements
[domain]: https://dictionary.cambridge.org/dictionary/japanese-english/%E9%A0%98%E5%9F%9F
